//! The client of the WebSocket route's tests: it sends a handshake and masked frames to a router
//! of `websocket_test_support.zig`, and reads the server's frames with colibri's
//! `websocket.Connection`. Test-only.
const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const connect = @import("connect");
const proto = @import("protobuf");
const server = @import("colibri").server;
const http = @import("colibri").http;
const websocket = @import("colibri").websocket;
const rpc = @import("connect_colibri.zig");
const support = @import("websocket_test_support.zig");

const App = support.App;
const Engine = support.Engine;
const Note = support.Note;
const cpu_features = support.cpu_features;
const example_key = support.example_key;
const message_bytes = support.message_bytes;
const stream_len_max = support.stream_len_max;
const protobuf_encoder: proto.Encoder = .init(cpu_features);

/// Octets of a frame a test's client writes or inflates, at most: twice a message hold its
/// header, and what deflate adds to a message it does not shorten.
const frame_len_max = frame_space_per_message * message_bytes;
const frame_space_per_message = 2;
/// The frames of one message a test's client writes, at most.
const frames_per_message_max = 4;
/// The events one read of the tunnel takes at most.
const events_max = 4096;
/// RFC 6455 §5.2: a server's frame header takes two octets for a payload of 125 octets at most.
const server_header_len_short = 2;
/// The masking key of RFC 6455 §5.7's masked examples.
const mask_key: websocket.frame.MaskKey = "\x37\xfa\x21\x3d".*;

/// A request's header section; it is too large for a test's stack.
threadlocal var test_section: http.FieldSection align(@alignOf(http.FieldSection)) = undefined;
/// The lines of a 101 that a client reads.
threadlocal var response_section: http.FieldSection align(@alignOf(http.FieldSection)) = undefined;

/// The decoders and the encoder of the server's compressed messages, and the client's.
const DeflatePool = websocket.deflate.Pool(.{ .count = 1 });
threadlocal var server_pool: DeflatePool align(@alignOf(DeflatePool)) = undefined;
threadlocal var server_encoder: rpc.WebSocket.Encoder align(@alignOf(rpc.WebSocket.Encoder)) = .{};
threadlocal var client_pool: DeflatePool align(@alignOf(DeflatePool)) = undefined;
threadlocal var client_encoder: websocket.deflate.Encoder align(@alignOf(websocket.deflate.Encoder)) = undefined;

const request_id: server.RequestId = @bitCast(@as(u128, 1));
const h11_version: server.Version = .{ .major = 1, .minor = 1 };

/// A handshake a test sends. Each null field leaves its header line out.
pub const Handshake = struct {
    path: []const u8,
    query: ?[]const u8 = null,
    /// Whether colibri read the request as one that asks the upgrade (RFC 6455 §4.2.1).
    upgrade: bool = true,
    key: ?[]const u8 = example_key,
    version: ?[]const u8 = websocket.handshake.version,
    protocols: []const []const u8 = &.{"connectrpc.1+json"},
    origin: ?[]const u8 = null,
    extensions: ?[]const u8 = null,
    /// The call's own headers.
    headers: []const http.Field = &.{},
    /// Whether the request ends with its head. A GET has no content (RFC 9112 §6.3), and a
    /// test's hostile client sends some.
    end: bool = true,
};

/// Writes the B message of a note that holds `text`, in `codec`: the marker, then the note.
pub fn body_of(codec: connect.Codec, text: []const u8, buffer: []u8) []const u8 {
    buffer[0] = 'B';
    const note: Note = .{ .text = text };
    const encoded = switch (codec) {
        .json => protobuf_encoder.encode(Note, &note, buffer[1..], .{ .format = .json, .any_types = &.{} }),
        else => protobuf_encoder.encode(Note, &note, buffer[1..], .{ .format = .binary }),
    } catch unreachable;
    return buffer[0 .. 1 + encoded.len];
}

/// What a client read of the tunnel.
pub const Message = union(enum) {
    text: []const u8,
    binary: []const u8,
    ping: []const u8,
    pong: []const u8,
    close: websocket.Close,
};

/// A router of another response memory, which takes a fixture's events in place of its `pool`.
pub const Routed = struct {
    pool: *anyopaque,
    /// Octets of the router's response memory.
    memory_bytes: usize,
    /// Passes an event to the router, and returns whether the router took it.
    handle: *const fn (pool: *anyopaque, app: *App, engine: *Engine, received: *const server.Event) bool,

    pub fn init(comptime Pool: type, pool: *Pool, memory_bytes: usize) Routed {
        const Typed = struct {
            fn handle(untyped: *anyopaque, app: *App, engine: *Engine, received: *const server.Event) bool {
                const typed: *Pool = @ptrCast(@alignCast(untyped));
                return typed.handle(app, engine, received) == .taken;
            }
        };
        return .{ .pool = pool, .memory_bytes = memory_bytes, .handle = Typed.handle };
    }
};

/// Writes the header lines of `handshake` into the request's section.
fn write_lines(handshake: *const Handshake) void {
    test_section.init();
    add_line("host", "example.com");
    add_line("Sec-WebSocket-Key", handshake.key);
    add_line("Sec-WebSocket-Version", handshake.version);
    for (handshake.protocols) |protocol| add_line("Sec-WebSocket-Protocol", protocol);
    add_line("Origin", handshake.origin);
    add_line("Sec-WebSocket-Extensions", handshake.extensions);
    for (handshake.headers) |header| add_line(header.name, header.value);
}

/// Adds one line to the request's section, or none for a value that is null.
fn add_line(name: []const u8, value: ?[]const u8) void {
    test_section.append(name, value orelse return) catch unreachable;
}

/// The client's end of a tunnel, and the router and the engine of its server's end.
pub const Fixture = struct {
    app: App = .{},
    engine: Engine = .{},
    pool: support.Router = .{},
    /// The router that takes the events in place of `pool`, when a test names one.
    routed: ?Routed = null,
    /// The client's end of the tunnel.
    client: websocket.Connection = undefined,
    /// The octets of the tunnel the client read.
    read_len: usize = 0,
    message: [stream_len_max]u8 = undefined,
    /// The client compresses the messages it sends.
    compresses: bool = false,
    /// The router ended the request.
    finished: bool = false,

    /// Lets the server agree permessage-deflate, with a pool and an encoder of the tests.
    pub fn enable_deflate(fixture: *Fixture) void {
        server_pool.init();
        server_encoder.busy = false;
        fixture.app.websocket.deflate = .{ .decoders = server_pool.storage(), .encoder = &server_encoder };
    }

    /// Whether a message holds the server's encoder.
    pub fn encoder_busy(_: *const Fixture) bool {
        return server_encoder.busy;
    }

    /// Marks the server's encoder as another call's message does that holds it, or frees it.
    pub fn hold_encoder(_: *Fixture, busy: bool) void {
        server_encoder.busy = busy;
    }

    /// Sends a handshake, and starts the client's end when the server answered with 101.
    pub fn shake(fixture: *Fixture, handshake: Handshake) void {
        write_lines(&handshake);
        // colibri's `Headers` reads the lines through this slice while the router handles the head.
        const lines = test_section.slice();
        var head_body: std.Io.Reader = .fixed(&.{});
        fixture.handle(.{
            .request = .{
                .id = request_id,
                .method = "GET",
                .version = h11_version,
                .target = handshake.path,
                .scheme = "http",
                .authority = "example.com",
                .path = handshake.path,
                .query = handshake.query,
                .headers = .init(&lines),
                .body = &head_body,
                .end = handshake.end,
                .websocket = handshake.upgrade,
            },
        });
        if (fixture.engine.status == .switching_protocols) fixture.start_client();
    }

    /// Starts the client's end of the tunnel that a 101 opened.
    fn start_client(fixture: *Fixture) void {
        const extension = fixture.agreed();
        if (extension != null) client_pool.init();
        fixture.client.init(.{
            .role = .client,
            .message_len_max = stream_len_max,
            .deflate = extension,
            .decoders = if (extension != null) client_pool.storage() else null,
            .cpu_features = cpu_features,
        });
        fixture.compresses = extension != null;
    }

    /// What the 101 agreed of permessage-deflate (RFC 7692 §7).
    fn agreed(fixture: *const Fixture) ?websocket.deflate.Agreed {
        const value = fixture.engine.header(websocket.handshake.names.extensions) orelse return null;
        response_section.init();
        response_section.append(websocket.handshake.names.extensions, value) catch unreachable;
        return websocket.deflate.read_response(&response_section, true) catch unreachable;
    }

    /// Sends one text message of the client.
    pub fn send_text(fixture: *Fixture, text: []const u8) void {
        fixture.send(.text, text);
    }

    /// Sends a B message that holds `text` in a note, in the codec `codec`.
    pub fn send_note(fixture: *Fixture, codec: connect.Codec, text: []const u8) void {
        var payload: [message_bytes + 1]u8 = undefined;
        fixture.send(if (codec == .json) .text else .binary, body_of(codec, text, &payload));
    }

    /// Sends one message of the client, compressed when the handshake agreed the extension.
    pub fn send(fixture: *Fixture, kind: websocket.Kind, payload: []const u8) void {
        var frames: [frame_len_max]u8 = undefined;
        fixture.send_octets(fixture.write_message(kind, payload, &frames));
    }

    /// Writes the masked frames of one message of the client into `frames`.
    pub fn write_message(fixture: *Fixture, kind: websocket.Kind, payload: []const u8, frames: []u8) []const u8 {
        var len: usize = 0;
        var rest = payload;
        // Bounded: a compressed message ends in a frame of its own at most.
        for (0..frames_per_message_max) |_| {
            const sent = fixture.client.write_data(frames[len..], rest, .{
                .kind = kind,
                .mask_key = mask_key,
                .encoder = if (fixture.compresses) &client_encoder else null,
            }) catch unreachable;
            len += sent.written;
            rest = rest[sent.consumed..];
            if (sent.ended) return frames[0..len];
        }
        unreachable;
    }

    /// The decoders of the server's pool that no message holds.
    pub fn decoders_free(_: *const Fixture) usize {
        return server_pool.storage().free_count();
    }

    /// Sends one message of the client in two frames, cut after `first_len` octets.
    pub fn send_fragments(fixture: *Fixture, kind: websocket.Kind, payload: []const u8, first_len: usize) void {
        var frame: [frame_len_max]u8 = undefined;
        const first = fixture.client.write_data(&frame, payload[0..first_len], .{ .kind = kind, .last = false, .mask_key = mask_key }) catch unreachable;
        fixture.send_octets(frame[0..first.written]);
        const second = fixture.client.write_data(&frame, payload[first_len..], .{ .kind = kind, .mask_key = mask_key }) catch unreachable;
        assert(second.ended);
        fixture.send_octets(frame[0..second.written]);
    }

    pub fn send_ping(fixture: *Fixture, payload: []const u8) void {
        var frame: [frame_len_max]u8 = undefined;
        fixture.send_octets(frame[0 .. fixture.client.write_ping(&frame, payload, mask_key) catch unreachable]);
    }

    pub fn send_close(fixture: *Fixture, code: websocket.CloseCode) void {
        var frame: [frame_len_max]u8 = undefined;
        fixture.send_octets(frame[0 .. fixture.client.write_close(&frame, .{ .code = code }, mask_key) catch unreachable]);
    }

    /// Sends Pings whose Pongs take `len` octets of the response memory: each Pong is its Ping's
    /// payload after a header of two octets (RFC 6455 §5.5.3).
    pub fn fill_with_pongs(fixture: *Fixture, len: usize) void {
        const payload: [websocket.constants.protocol.control_payload_len_max]u8 = @splat('p');
        const pong_len_max = payload.len + server_header_len_short;
        var left = len;
        // Bounded: each Pong takes two octets at least.
        for (0..len) |_| {
            if (left == 0) return;
            var take = @min(left, pong_len_max);
            // No Pong takes the one octet that would stay.
            if (left - take == 1) take -= server_header_len_short;
            fixture.send_ping(payload[0 .. take - server_header_len_short]);
            left -= take;
        }
    }

    /// Writes the Close frame that answers the server's, as a client's endpoint does.
    pub fn answer_close(fixture: *Fixture) void {
        var frame: [frame_len_max]u8 = undefined;
        const len = fixture.client.write_pending(&frame, mask_key);
        assert(len > 0);
        fixture.send_octets(frame[0..len]);
    }

    /// Passes octets of the tunnel to the route, as colibri reports them.
    pub fn send_octets(fixture: *Fixture, bytes: []const u8) void {
        fixture.handle(.{ .body = .{ .id = request_id, .user_data = fixture.engine.user_data, .bytes = bytes, .end = false } });
    }

    /// Reports the `writable` that the engine still has to report, as a program passes it to the router.
    pub fn writable(fixture: *Fixture) void {
        fixture.engine.pending = false;
        fixture.handle(.{ .writable = .{ .id = request_id, .user_data = fixture.engine.user_data } });
    }

    /// Reports the wake that the program or the router asked for (colibri decision 199).
    pub fn wake(fixture: *Fixture) void {
        assert(fixture.engine.woken);
        fixture.engine.woken = false;
        fixture.handle(.{ .wake = .{ .id = request_id, .user_data = fixture.engine.user_data } });
    }

    /// Reports that the request's timer passed, as colibri does once, at the timer's instant
    /// or later (colibri decision 192).
    pub fn pass_timer(fixture: *Fixture) void {
        assert(fixture.engine.timer_ns != null);
        fixture.engine.timer_ns = null;
        fixture.handle(.{ .timer = .{ .id = request_id, .user_data = fixture.engine.user_data } });
    }

    /// Ends the request as the engine does once the response is whole, or once the transport
    /// closed.
    pub fn finish(fixture: *Fixture, result: server.Result) void {
        assert(!fixture.finished);
        fixture.finished = true;
        fixture.handle(.{ .finished = .{ .id = request_id, .user_data = fixture.engine.user_data, .result = result } });
    }

    fn handle(fixture: *Fixture, received: server.Event) void {
        const taken = if (fixture.routed) |routed| routed.handle(routed.pool, &fixture.app, &fixture.engine, &received) else fixture.pool.handle(&fixture.app, &fixture.engine, &received) == .taken;
        assert(taken);
    }

    /// The next message or control frame of the server that the client reads, or null when the
    /// tunnel holds no whole one.
    pub fn next(fixture: *Fixture) !?Message {
        var kind: websocket.Kind = undefined;
        var len: usize = 0;
        var decoded: [frame_len_max]u8 = undefined;
        // Bounded: each event takes an octet of the tunnel, or ends a message.
        for (0..events_max) |_| {
            const input = fixture.engine.stream[fixture.read_len..fixture.engine.taken];
            const received = try fixture.client.receive(input, &decoded);
            fixture.read_len += received.consumed;
            const event = received.event orelse {
                if (received.consumed == 0) return null;
                continue;
            };
            switch (event) {
                .message => |message_kind| kind = message_kind,
                .data => |bytes| {
                    @memcpy(fixture.message[len..][0..bytes.len], bytes);
                    len += bytes.len;
                },
                .end => return switch (kind) {
                    .text => .{ .text = fixture.message[0..len] },
                    .binary => .{ .binary = fixture.message[0..len] },
                },
                .ping => |bytes| return .{ .ping = bytes },
                .pong => |bytes| return .{ .pong = bytes },
                .close => |close| return .{ .close = close },
            }
        }
        return error.TestTooManyEvents;
    }

    /// Requires the server's next message to be the text `expected`.
    pub fn expect_text(fixture: *Fixture, expected: []const u8) !void {
        const message = (try fixture.next()) orelse return error.TestExpectedMessage;
        try testing.expect(message == .text);
        try testing.expectEqualStrings(expected, message.text);
    }

    /// Requires the server's next message to be a B message with `text` in a note, in `codec`.
    pub fn expect_note(fixture: *Fixture, codec: connect.Codec, text: []const u8) !void {
        var payload: [message_bytes + 1]u8 = undefined;
        const expected = body_of(codec, text, &payload);
        const message = (try fixture.next()) orelse return error.TestExpectedMessage;
        // Connect protocol, "WebSocket-Message": B is binary if and only if the codec is binary.
        try testing.expect(if (codec == .json) message == .text else message == .binary);
        try testing.expectEqualStrings(expected, if (codec == .json) message.text else message.binary);
    }

    /// Requires the server's next frame to be a Close frame with `code`.
    pub fn expect_close(fixture: *Fixture, code: u16) !void {
        const message = (try fixture.next()) orelse return error.TestExpectedClose;
        try testing.expect(message == .close);
        try testing.expectEqual(@as(?u16, code), if (message.close.code) |close_code| @intFromEnum(close_code) else null);
    }

    /// Reads each Pong the server wrote, and returns the octets of their frames.
    pub fn skip_pongs(fixture: *Fixture) !usize {
        const start = fixture.read_len;
        // Bounded by the octets of the tunnel.
        for (0..stream_len_max) |_| {
            const before = fixture.read_len;
            const message = (try fixture.next()) orelse return fixture.read_len - start;
            if (message == .pong) continue;
            // The message after the Pongs is read again by the test.
            fixture.read_len = before;
            return before - start;
        }
        unreachable;
    }

    /// The octets of the response memory that the tunnel's frames take: colibri keeps the 101's
    /// header lines in the same memory.
    pub fn tunnel_bytes(fixture: *const Fixture) usize {
        const separators_per_line = 2;
        const lines = std.mem.count(u8, fixture.engine.head[0..fixture.engine.head_len], "\n");
        const memory_bytes = if (fixture.routed) |routed| routed.memory_bytes else support.response_bytes;
        return memory_bytes - (fixture.engine.head_len - lines * separators_per_line);
    }

    /// Requires the tunnel to hold no more of the server's frames.
    pub fn expect_quiet(fixture: *Fixture) !void {
        try testing.expectEqual(@as(?Message, null), try fixture.next());
        try testing.expectEqual(fixture.engine.taken, fixture.read_len);
    }
};
