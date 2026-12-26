//! The WebSocket echoes: one bidirectional call of Connect over WebSocket (Connect protocol,
//! "WebSocket Streaming RPCs"; decision 60) through `connect_colibri`'s WebSocket route on
//! colibri's `server.Router`, in memory. The program hands the router the events that colibri's
//! engine reports for one h11 connection. The handshake is the request's head, and each piece of
//! the tunnel is a body event (colibri decision 191). A stand-in engine takes each response octet
//! at once.
//!
//! The call is the streaming example's Chat, with its generated `ChatMessage`, in the binary
//! codec. The route takes `connect_colibri`'s default options, as a program that names none does.
//! Its handler sends each message back at once with `ResponseStream.send`.
//!
//! One operation is one echo on an open call. The client's B message goes in as one body event,
//! and the engine takes the server's frames. In a run, the engine keeps no octet, and the run
//! checks only how many it took. So a count holds the router, the route, the protocol, and the
//! codec. It also holds colibri's server end of WebSocket: the copy and the unmask of the client's
//! frame, permessage-deflate where the handshake agreed it, and the server's frames.
//!
//! A count leaves out the client's work. `prepare` writes the client's masked frames once, and
//! each run passes the same octets again. `prepare` reads the server's frames with colibri's
//! client end, before any run. A count also leaves out the handshake, the two M messages, h11,
//! TLS, and the socket.
const std = @import("std");
const platform = @import("stdx").platform;
const assert = std.debug.assert;
const connect = @import("connect");
const rpc = @import("connect_colibri");
const server = @import("colibri").server;
const http = @import("colibri").http;
const websocket = @import("colibri").websocket;
const proto = @import("protobuf");
const streaming = @import("streaming_v1");
const constants = @import("constants.zig");

const Message = streaming.ChatMessage;
const chat = streaming.StreamingService.chat;

/// Whether the handshake agrees permessage-deflate (RFC 7692), which the table names after the
/// operation. The server permits it for each call, and the client offers it for `deflate` alone.
pub const Coding = enum {
    identity,
    deflate,

    /// The name the table prints, beside the message's.
    pub fn label(coding: Coding) []const u8 {
        return switch (coding) {
            .identity => "Connect WebSocket echo",
            .deflate => "Connect WebSocket echo, deflate",
        };
    }
};

/// The one request of each call.
const request_id: server.RequestId = @bitCast(@as(u128, 1));
const h11_version: server.Version = .{ .major = 1, .minor = 1 };
const authority = "bench.example";
/// The key of RFC 6455 §1.3's example handshake.
const example_key = "dGhlIHNhbXBsZSBub25jZQ==";
/// The masking key of RFC 6455 §5.7's masked examples. A browser draws one for each frame, and
/// the unmask costs the same for any key.
const mask_key: websocket.frame.MaskKey = "\x37\xfa\x21\x3d".*;
/// An M message with no metadata (Connect protocol, "Message Ordering and Cardinality").
const empty_metadata = "M[]";
/// The frames of one message the client writes, at most: a compressed message ends in a frame
/// of its own at most.
const frames_per_message_max = 2;
/// The events of one message that read no octet: its start and its end, at most.
const events_without_octets_max = 2;

/// The syllables of the chat text's words, and the most syllables a word holds.
const syllables = [_][]const u8{ "ka", "re", "to", "ni", "sa", "lo", "me", "pu", "ri", "da", "ve", "no", "shi", "te", "mo", "la" };
const syllables_per_word_max = 3;

/// What the route reads: the CPU features, and the WebSocket settings with permessage-deflate.
const App = struct {
    cpu_features: platform.CpuFeatures,
    websocket: rpc.WebSocket,
};

fn on_error(_: *App, _: *server.RequestContext, _: *const server.Request, _: anyerror, response: *server.Response) void {
    response.status = .internal_server_error;
}

/// The Chat handler: it sends each message back while the client still sends.
const Chat = struct {
    pub const State = struct {};

    pub fn on_message(_: *App, _: *rpc.Context, _: *State, request: *const rpc.Request(Message), response: *rpc.ResponseStream(Message)) ?connect.RpcError {
        response.send(&request.message) catch return .{ .code = .resource_exhausted, .message = "no space" };
        return null;
    }

    pub fn on_end(_: *App, _: *rpc.Context, _: *State, _: *const rpc.AnyRequest, _: *rpc.ResponseStream(Message)) ?connect.RpcError {
        return null;
    }
};

const Router = server.Router(App, .{
    .error_handler = on_error,
    .routes = .{rpc.websocket(App, chat, Chat, .{})},
}, .{ .requests = constants.websocket_requests, .response_buffer_bytes = constants.websocket_response_bytes, .request_body_bytes = constants.websocket_body_bytes, .request_header_bytes = 0 });

/// The decoders of compressed messages: an echo holds one at a time.
const DeflatePool = websocket.deflate.Pool(.{ .count = constants.websocket_decoders });

/// What the calls share, as the calls of one event loop do: the server's decoders and encoder of
/// compressed messages, and the client's. `lines` holds the handshake's header lines, then the
/// line of the 101 that names the extension.
pub const Shared = struct {
    server_decoders: DeflatePool,
    server_encoder: rpc.WebSocket.Encoder,
    client_decoders: DeflatePool,
    client_encoder: websocket.deflate.Encoder,
    lines: http.FieldSection,

    pub fn init(shared: *Shared) void {
        shared.server_decoders.init();
        shared.server_encoder = .{};
        shared.client_decoders.init();
    }
};

/// One open call and its two ends. `main` holds one for each operation in its `State`
/// (decision 42).
pub const Call = struct {
    app: App,
    router: Router,
    engine: Engine,
    coding: Coding,
    /// The client's end of the tunnel, which `prepare` writes and reads with.
    client: websocket.Connection,
    /// The client's B message: its marker, then the encoded message.
    payload: [constants.websocket_message_len]u8,
    payload_len: usize,
    /// The client's masked frames of one message, which each run passes to the route again.
    frames: [constants.websocket_message_len]u8,
    frames_len: usize,
    /// The octets of the server's frames of one echo, which each run checks.
    echo_len: usize,
    /// The server's frames that the engine keeps while `prepare` checks an echo.
    kept: [constants.websocket_message_len]u8,
    /// A message of the server's, as the client's end reads it.
    read: [constants.websocket_message_len]u8,

    /// Opens the call with a handshake and the client's M message. Then it writes the client's
    /// frames of a B message that holds `text`, and checks two echoes.
    pub fn prepare(call: *Call, shared: *Shared, text: []const u8, coding: Coding) !void {
        // The build target's features, so that `tools/perf_check.sh` counts the same paths on
        // every machine of an architecture. A program detects its CPU's.
        const cpu_features: platform.CpuFeatures = .target();
        call.app = .{ .cpu_features = cpu_features, .websocket = .{ .deflate = .{
            .decoders = shared.server_decoders.storage(),
            .encoder = &shared.server_encoder,
        } } };
        call.router.init();
        call.engine = .{};
        call.coding = coding;
        try call.shake(shared);
        // Connect protocol, "Message Ordering and Cardinality": each peer sends its M first. The
        // server's M leaves before its first B, so the server writes nothing yet.
        try call.pass(try call.write_frames(shared, .text, empty_metadata));
        if (call.engine.body_len != 0) return error.ServerSpokeFirst;
        const encoder: proto.Encoder = .init(cpu_features);
        call.payload[0] = @intFromEnum(connect.websocket.Marker.body);
        const encoded = try encoder.encode(Message, &.{ .text = text }, call.payload[1..], .{ .format = .binary });
        call.payload_len = 1 + encoded.len;
        call.frames_len = (try call.write_frames(shared, .binary, call.payload[0..call.payload_len])).len;
        try call.check_echo(true);
        try call.check_echo(false);
    }

    /// Sends the handshake, and starts the client's end once the server answered with 101.
    fn shake(call: *Call, shared: *Shared) !void {
        const section = &shared.lines;
        section.init();
        try section.append("host", authority);
        try section.append(websocket.handshake.names.key, example_key);
        try section.append(websocket.handshake.names.version, websocket.handshake.version);
        try section.append(websocket.handshake.names.protocol, connect.websocket.token(.proto));
        // RFC 7692 §7: the client offers permessage-deflate with no context takeover either way.
        if (call.coding == .deflate) try section.append(websocket.handshake.names.extensions, websocket.deflate.offer);
        // colibri's `Headers` reads the lines through this slice while the router handles the head.
        const lines = section.slice();
        var head_body: std.Io.Reader = .fixed(&.{});
        try call.handle(.{ .request = .{
            .id = request_id,
            .method = "GET",
            .version = h11_version,
            .target = comptime chat.path(),
            .scheme = "http",
            .authority = authority,
            .path = comptime chat.path(),
            .query = null,
            .headers = .init(&lines),
            .body = &head_body,
            .end = true,
            .websocket = true,
        } });
        // RFC 6455 §4.2.2 item 5: a server that accepts the handshake answers with 101.
        if (call.engine.status != .switching_protocols or call.engine.ended) return error.HandshakeRefused;
        const agreed = try call.read_agreed(section);
        if ((agreed != null) != (call.coding == .deflate)) return error.DeflateNotAgreed;
        call.client.init(.{
            .role = .client,
            .message_len_max = constants.websocket_message_len,
            .deflate = agreed,
            .decoders = if (agreed != null) shared.client_decoders.storage() else null,
            .cpu_features = call.app.cpu_features,
        });
    }

    /// What the 101 agreed of permessage-deflate (RFC 7692 §7), as the client reads it.
    fn read_agreed(call: *const Call, section: *http.FieldSection) !?websocket.deflate.Agreed {
        section.init();
        const value = call.engine.extension[0 .. call.engine.extension_len orelse return null];
        try section.append(websocket.handshake.names.extensions, value);
        return try websocket.deflate.read_response(section, call.coding == .deflate);
    }

    /// Writes the client's masked frames of one message into `frames`, compressed where the
    /// handshake agreed permessage-deflate. A browser compresses each message then.
    fn write_frames(call: *Call, shared: *Shared, kind: websocket.Kind, payload: []const u8) ![]const u8 {
        const encoder = if (call.coding == .deflate) &shared.client_encoder else null;
        var len: usize = 0;
        var rest = payload;
        for (0..frames_per_message_max) |_| {
            const sent = try call.client.write_data(call.frames[len..], rest, .{ .kind = kind, .mask_key = mask_key, .encoder = encoder });
            len += sent.written;
            rest = rest[sent.consumed..];
            if (sent.ended) return call.frames[0..len];
        }
        return error.MessageUnended;
    }

    /// Passes one echo, and reads the server's frames with the client's end. The first echo
    /// carries the server's M message before its B. The second gives the octets of each run.
    fn check_echo(call: *Call, first: bool) !void {
        call.engine.kept = &call.kept;
        defer call.engine.kept = null;
        call.engine.body_len = 0;
        try call.pass(call.frames[0..call.frames_len]);
        var octets: []const u8 = call.kept[0..call.engine.body_len];
        if (first) octets = try call.expect_message(octets, .text, empty_metadata);
        const read = (try websocket.frame.read_header(octets)) orelse return error.EchoShort;
        // RFC 6455 §5.1: a server masks no frame.
        if (read.header.mask_key != null) return error.EchoMasked;
        // RFC 7692 §6: RSV1 on a message's first frame marks it compressed. The route
        // compresses a message of `websocket_compress_len_min` octets or more.
        const compressed = call.coding == .deflate and call.payload_len >= rpc.constants.websocket_compress_len_min;
        if (read.header.rsv1 != compressed) return error.EchoCoding;
        // Connect protocol, "WebSocket-Message": B is a binary frame with the binary codec.
        const rest = try call.expect_message(octets, .binary, call.payload[0..call.payload_len]);
        if (rest.len != 0) return error.EchoLong;
        if (!first) call.echo_len = call.engine.body_len;
    }

    /// Reads the server's next message from `octets` with the client's end, and requires it to
    /// be `expected` of `kind`. Returns the octets after the message.
    fn expect_message(call: *Call, octets: []const u8, kind: websocket.Kind, expected: []const u8) ![]const u8 {
        var offset: usize = 0;
        var len: usize = 0;
        // Bounded: each event reads an octet, or starts or ends the message.
        for (0..octets.len + events_without_octets_max) |_| {
            const received = try call.client.receive_into(octets[offset..], call.read[len..]);
            offset += received.consumed;
            const event = received.event orelse {
                if (received.consumed == 0) return error.EchoShort;
                continue;
            };
            switch (event) {
                .message => |started| if (started != kind) return error.EchoKind,
                .data => |piece| len += piece.len,
                .end => break,
                .ping, .pong, .close => return error.EchoUnexpected,
            }
        } else return error.EchoUnended;
        if (!std.mem.eql(u8, call.read[0..len], expected)) return error.EchoDiffers;
        return octets[offset..];
    }

    /// One echo: the client's B message, and the server's frames, which the engine takes and
    /// drops. So the next echo starts from the same state.
    pub fn echo(call: *Call) !void {
        call.engine.body_len = 0;
        try call.pass(call.frames[0..call.frames_len]);
        if (call.engine.body_len != call.echo_len) return error.EchoDiffers;
    }

    /// Passes octets of the tunnel to the route, as colibri reports them. Out of line, so the
    /// router's code makes a function of its own (bench/call_main.zig says why).
    noinline fn pass(call: *Call, octets: []const u8) !void {
        assert(octets.len > 0);
        try call.handle(.{ .body = .{ .id = request_id, .user_data = call.engine.user_data, .bytes = octets, .end = false } });
    }

    fn handle(call: *Call, received: server.Event) !void {
        if (call.router.handle(&call.app, &call.engine, &received) != .taken) return error.EventRefused;
    }

    /// The octets of the client's B message, which the table reports.
    pub fn bytes(call: *const Call) usize {
        return call.payload_len;
    }

    /// What `measure` and the instruction count run: `iterations` echoes.
    pub fn runner(call: *Call) Runner {
        return .{ .call = call };
    }
};

pub const Runner = struct {
    call: *Call,

    pub fn run(runner: Runner, iterations: u64) !void {
        assert(iterations > 0);
        for (0..iterations) |_| try runner.call.echo();
    }
};

/// Writes words and spaces into `text`. A checksum of each word's place chooses one to three
/// syllables. Deflate at colibri's level shortens it about 2.5 times, as it shortens English prose.
pub fn fill_words(text: []u8) void {
    var len: usize = 0;
    // Bounded: each word writes two octets at least.
    for (0..text.len) |index| {
        if (len == text.len) return;
        var hash = std.hash.Crc32.hash(std.mem.asBytes(&index));
        const count = 1 + hash % syllables_per_word_max;
        hash /= syllables_per_word_max;
        for (0..count) |_| {
            len += append(text[len..], syllables[hash % syllables.len]);
            hash /= syllables.len;
        }
        len += append(text[len..], " ");
    }
}

/// Copies as much of `piece` as `space` holds, and returns the octets it copied.
fn append(space: []u8, piece: []const u8) usize {
    const len = @min(space.len, piece.len);
    @memcpy(space[0..len], piece[0..len]);
    return len;
}

/// An engine that takes each response octet at once. It keeps the octets only while `prepare`
/// checks an echo, and the 101's extension line.
pub const Engine = struct {
    user_data: usize = 0,
    status: http.Status = .ok,
    ended: bool = false,
    body_len: usize = 0,
    kept: ?[]u8 = null,
    extension: [websocket.deflate.response_len_max]u8 = undefined,
    extension_len: ?usize = null,

    pub fn respond(engine: *Engine, _: server.RequestId, response: server.ResponseHeader) server.SendError!void {
        engine.status = response.status;
        engine.ended = response.end;
        for (response.headers) |field| {
            if (!std.ascii.eqlIgnoreCase(field.name, websocket.handshake.names.extensions)) continue;
            // The route writes the value in `response_len_max` octets at most.
            assert(field.value.len <= engine.extension.len);
            @memcpy(engine.extension[0..field.value.len], field.value);
            engine.extension_len = field.value.len;
        }
    }

    pub fn write_body(engine: *Engine, _: server.RequestId, body: server.ResponseBody) server.SendError!usize {
        if (engine.kept) |kept| {
            if (body.bytes.len > kept.len - engine.body_len) return error.NoSpaceLeft;
            @memcpy(kept[engine.body_len..][0..body.bytes.len], body.bytes);
        }
        engine.body_len += body.bytes.len;
        engine.ended = body.end;
        return body.bytes.len;
    }

    pub fn write_trailers(engine: *Engine, _: server.RequestId, _: []const http.Field) server.SendError!void {
        engine.ended = true;
    }

    pub fn set_user_data(engine: *Engine, _: server.RequestId, user_data: usize) error{RequestUnknown}!void {
        engine.user_data = user_data;
    }

    pub fn cancel(_: *Engine, _: server.RequestId) void {}

    pub fn expect_body(_: *Engine, _: server.RequestId, _: u64) void {}

    pub fn held_len(_: *Engine, _: server.RequestId) usize {
        return 0;
    }

    pub fn wait_release(_: *Engine, _: server.RequestId) void {}
};
