//! A call that `oidc.Interceptor` lets in ends at its token's "exp" (decision 34 as amended on
//! 2026-12-20, design §8 step 78): a POST stream and a WebSocket call of one bidirectional
//! stream, through colibri's router, `connect_colibri`'s routes and an engine of the test's own,
//! which keeps what the server writes. The test signs its token with Zig's standard library.
//! Test-only.
const std = @import("std");
const testing = std.testing;
const proto = @import("connect_zig").protobuf;
const connect = @import("connect_zig").connect;
const rpc = @import("connect_zig").connect_colibri;
const oidc = @import("connect_zig").oidc;
const server = @import("connect_zig").colibri.server;
const http = @import("connect_zig").colibri.http;
const websocket = @import("connect_zig").colibri.websocket;
const CpuFeatures = @import("connect_zig").CpuFeatures;
const stdx = @import("stdx");
const P256 = std.crypto.sign.ecdsa.EcdsaP256Sha256;

/// The CPU features of the build target, which a test names in place of the ones a program
/// detects.
const cpu_features = CpuFeatures.target();
const protobuf_encoder: proto.Encoder = .init(cpu_features);

const issuer = "https://issuer.example";
const audience = "service";
/// The verifier's time, and the token's "exp" a minute later.
const now_s: i64 = 1_700_000_000;
const token_left_s = 60;
const token_left_ns = token_left_s * oidc.constants.ns_per_s;
const payload_text = "{\"iss\":\"" ++ issuer ++ "\",\"sub\":\"user-1\",\"aud\":\"" ++ audience ++ "\",\"exp\":1700000060}";
const header_text = "{\"alg\":\"ES256\",\"typ\":\"JWT\",\"kid\":\"key-1\"}";
/// The octet of the key's seed, and the space of the token, of the key set and of the stream.
const seed_octet = 7;
const seed_bytes = 32;
const text_bytes = 1024;
const stream_bytes = 4096;
const head_bytes = 1024;
/// SEC 1 §2.3.3: an uncompressed point is one octet, then X, then Y.
const point_x_start = 1;
const point_y_start = point_x_start + coordinate_bytes;
const coordinate_bytes = 32;
/// RFC 4648 §5: base64url writes 43 characters for a coordinate's 32 octets, with no padding.
const coordinate_text_bytes = 43;
/// The router's response memory: space for the 101's header lines and a frame after them, as
/// the WebSocket route needs. And a message's space, which an M message that holds the token
/// takes too.
const response_bytes = frames_held * rpc.constants.websocket_frame_bytes;
const frames_held = 2;
const message_bytes = 512;
/// The frames and the events a read of the tunnel takes, at most.
const events_max = 256;
/// RFC 6455 §5.3: a client masks each frame, with any key.
const mask_key: websocket.frame.MaskKey = "\x37\xfa\x21\x3d".*;
const request_id: server.RequestId = @bitCast(@as(u128, 1));
const h2_major = 2;
const h2_version: server.Version = .{ .major = h2_major, .minor = 0 };
const h11_version: server.Version = .{ .major = 1, .minor = 1 };
/// What a call reads at its end: the end-stream message and the S message hold the error.
const expired_error = "{\"error\":{\"code\":\"unauthenticated\",\"message\":\"token expired during the call\"}}";

const Note = struct {
    text: []const u8 = "",
    pub const FieldNumber = enum(u29) { text = 1 };
    pub const protobuf: proto.Descriptor = .{ .full_name = "test.Note", .fields = &.{
        proto.field_of(FieldNumber.text, .string, .{}),
    } };
};

const chat: connect.Method = .{ .service = "test.Svc", .name = "Chat", .Request = Note, .Response = Note, .stream_type = .bidi_stream, .idempotency = .unknown };

/// A bidirectional stream that echoes each note, and ends when its client ends.
const Echoer = struct {
    pub const State = struct {};

    pub fn on_message(_: *App, _: *rpc.Context, _: *State, request: *const rpc.Request(Note), response: *rpc.ResponseStream(Note)) ?connect.RpcError {
        response.send(&request.message) catch return .{ .code = .resource_exhausted };
        return null;
    }

    pub fn on_end(_: *App, _: *rpc.Context, _: *State, _: *const rpc.AnyRequest, _: *rpc.ResponseStream(Note)) ?connect.RpcError {
        return null;
    }
};

const App = struct {
    cpu_features: CpuFeatures = cpu_features,
    oidc: oidc.Verifier = undefined,
    /// The call's token goes in its M message, and the route sends no Ping and checks no idle
    /// timeout, so the token's end is the call's one timer.
    websocket: rpc.WebSocket = .{ .allowed_metadata = &.{"authorization"}, .ping_interval_ns = null, .idle_ns = null },
};

const Values = struct {
    oidc: ?oidc.Claims = null,
};

const Auth = oidc.Interceptor(Values, .{});
const options: rpc.RouteOptions = .{ .message_bytes = message_bytes, .token_bytes = message_bytes, .interceptors = &.{Auth} };

fn on_error(_: *App, _: *server.RequestContext, _: *const server.Request, _: anyerror, response: *server.Response) void {
    response.status = .internal_server_error;
}

const Router = server.Router(App, .{
    .error_handler = on_error,
    .Values = Values,
    .routes = .{ rpc.post(App, chat, Echoer, options), rpc.websocket(App, chat, Echoer, options) },
}, .{ .requests = 1, .response_buffer_bytes = response_bytes, .request_body_bytes = response_bytes, .request_header_bytes = 0 });

/// An engine that takes each octet the router gives it, and keeps the head's status, the body
/// and the request's timer.
const Engine = struct {
    status: ?http.Status = null,
    stream: [stream_bytes]u8 = undefined,
    taken: usize = 0,
    ended: bool = false,
    user_data: usize = 0,
    timer_ns: ?u64 = null,

    pub fn respond(engine: *Engine, _: server.RequestId, response: server.ResponseHeader) server.SendError!void {
        engine.status = response.status;
        engine.ended = response.end;
    }

    pub fn write_body(engine: *Engine, _: server.RequestId, body: server.ResponseBody) server.SendError!usize {
        @memcpy(engine.stream[engine.taken..][0..body.bytes.len], body.bytes);
        engine.taken += body.bytes.len;
        engine.ended = engine.ended or body.end;
        return body.bytes.len;
    }

    pub fn write_trailers(engine: *Engine, _: server.RequestId, _: []const http.Field) server.SendError!void {
        engine.ended = true;
    }

    pub fn set_user_data(engine: *Engine, _: server.RequestId, user_data: usize) error{RequestUnknown}!void {
        engine.user_data = user_data;
    }

    pub fn set_timer(engine: *Engine, _: server.RequestId, after_ns: ?u64) error{RequestUnknown}!void {
        engine.timer_ns = after_ns;
    }

    pub fn cancel(_: *Engine, _: server.RequestId) void {
        unreachable;
    }

    pub fn expect_body(_: *Engine, _: server.RequestId, _: u64) void {}
};

/// The router, its engine and the program's context, too large for a test's stack.
const Fixture = struct {
    /// The source of the verifier's `stdx.crypto` context. A check of a signature draws nothing,
    /// so a fixed seed serves.
    prng: std.Random.DefaultPrng = .init(0),
    app: App = .{},
    engine: Engine = .{},
    pool: Router = .{},
    token: [text_bytes]u8 = undefined,
    token_len: usize = 0,
    client: websocket.Connection = undefined,
    read_len: usize = 0,
    /// The payload of the message the client read last.
    decoded: [message_bytes]u8 = undefined,

    fn handle(fixture: *Fixture, received: server.Event) void {
        std.debug.assert(fixture.pool.handle(&fixture.app, &fixture.engine, &received) == .taken);
    }

    fn pass_timer(fixture: *Fixture) void {
        std.debug.assert(fixture.engine.timer_ns != null);
        fixture.engine.timer_ns = null;
        fixture.handle(.{ .timer = .{ .id = request_id, .user_data = fixture.engine.user_data } });
    }

    fn send_body(fixture: *Fixture, bytes: []const u8) void {
        fixture.handle(.{ .body = .{ .id = request_id, .user_data = fixture.engine.user_data, .bytes = bytes, .end = false } });
    }
};

threadlocal var test_fixture: Fixture align(@alignOf(Fixture)) = undefined;
threadlocal var section: http.FieldSection align(@alignOf(http.FieldSection)) = undefined;

/// Starts the fixture: a verifier at `now_s` that holds the key of a fixed seed, and the
/// authorization of a token that key signed, whose "exp" is `token_left_s` later.
fn start() !*Fixture {
    test_fixture = .{};
    const pair = try P256.KeyPair.generateDeterministic(@splat(seed_octet));
    var keys: [text_bytes]u8 = undefined;
    const point = pair.public_key.toUncompressedSec1();
    var x: [coordinate_text_bytes]u8 = undefined;
    var y: [coordinate_text_bytes]u8 = undefined;
    const keys_text = try std.fmt.bufPrint(&keys, "{{\"keys\":[{{\"kty\":\"EC\",\"crv\":\"P-256\",\"x\":\"{s}\",\"y\":\"{s}\",\"kid\":\"key-1\"}}]}}", .{
        std.base64.url_safe_no_pad.Encoder.encode(&x, point[point_x_start..point_y_start]),
        std.base64.url_safe_no_pad.Encoder.encode(&y, point[point_y_start..]),
    });
    try test_fixture.app.oidc.init(&.{ .issuer = issuer, .audience = audience, .crypto = stdx.crypto.init(cpu_features, test_fixture.prng.random()) });
    try test_fixture.app.oidc.set_keys(keys_text);
    test_fixture.app.oidc.set_time(now_s);
    test_fixture.token_len = mint(&test_fixture.token, &pair).len;
    return &test_fixture;
}

/// Writes "Bearer ", then the token of `header_text` and `payload_text` that `pair` signed.
fn mint(buffer: []u8, pair: *const P256.KeyPair) []const u8 {
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const prefix = "Bearer ";
    @memcpy(buffer[0..prefix.len], prefix);
    var len = prefix.len;
    len += encoder.encode(buffer[len..], header_text).len;
    buffer[len] = '.';
    len += 1;
    len += encoder.encode(buffer[len..], payload_text).len;
    // RFC 7515 §5.1: the signature covers the two encoded parts and the period between them.
    const signature = (pair.sign(buffer[prefix.len..len], null) catch unreachable).toBytes();
    buffer[len] = '.';
    len += 1;
    len += encoder.encode(buffer[len..], &signature).len;
    return buffer[0..len];
}

fn authorization(fx: *const Fixture) []const u8 {
    return fx.token[0..fx.token_len];
}

test "decision 34 as amended: a POST stream that a token let in ends at the token's exp, with unauthenticated" {
    const fx = try start();
    section.init();
    try section.append("content-type", "application/connect+json");
    try section.append("authorization", authorization(fx));
    const lines = section.slice();
    var head_body: std.Io.Reader = .fixed(&.{});
    fx.handle(.{ .request = .{ .id = request_id, .method = "POST", .version = h2_version, .target = chat.path(), .scheme = "https", .authority = "example.com", .path = chat.path(), .query = null, .headers = .init(&lines), .body = &head_body, .end = false } });
    var payload: [message_bytes]u8 = undefined;
    const note = try protobuf_encoder.encode(Note, &.{ .text = "hi" }, &payload, .{ .format = .json, .any_types = &.{} });
    var envelope: [message_bytes]u8 = undefined;
    fx.send_body(try connect.envelope.write(.{}, note, &envelope));
    // The call runs until the token's "exp", which the verifier's time leaves a minute away.
    try testing.expectEqual(@as(?u64, token_left_ns), fx.engine.timer_ns);
    fx.pass_timer();
    try testing.expect(fx.engine.ended);
    var reader: connect.EnvelopeReader = .{ .body = fx.engine.stream[0..fx.engine.taken], .payload_len_max = message_bytes };
    try testing.expectEqualStrings("{\"text\":\"hi\"}", (try reader.next()).?.payload);
    // Connect protocol, "Streaming-Response": the end-stream message holds the error.
    const end = (try reader.next()).?;
    try testing.expect(end.flags.end_stream);
    try testing.expectEqualStrings(expired_error, end.payload);
}

test "decision 34 as amended: a WebSocket call that a token let in ends at the token's exp, with S and 1000" {
    const fx = try start();
    section.init();
    try section.append("host", "example.com");
    try section.append("Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ==");
    try section.append("Sec-WebSocket-Version", websocket.handshake.version);
    try section.append("Sec-WebSocket-Protocol", "connectrpc.1+json");
    const lines = section.slice();
    var head_body: std.Io.Reader = .fixed(&.{});
    fx.handle(.{ .request = .{ .id = request_id, .method = "GET", .version = h11_version, .target = chat.path(), .scheme = "http", .authority = "example.com", .path = chat.path(), .query = null, .headers = .init(&lines), .body = &head_body, .end = true, .websocket = true } });
    try testing.expectEqual(@as(?http.Status, .switching_protocols), fx.engine.status);
    fx.client.init(.{ .role = .client, .message_len_max = stream_bytes, .deflate = null, .decoders = null, .cpu_features = cpu_features });
    // Connect protocol, "Request Metadata and Allow List": the token travels in the M message.
    var metadata: [text_bytes]u8 = undefined;
    try send_text(fx, try std.fmt.bufPrint(&metadata, "M[[\"authorization\",\"{s}\"]]", .{authorization(fx)}));
    try testing.expectEqual(@as(?u64, token_left_ns), fx.engine.timer_ns);
    try send_text(fx, "B{\"text\":\"hi\"}");
    try expect_text(fx, "M[]");
    try expect_text(fx, "B{\"text\":\"hi\"}");
    fx.pass_timer();
    try expect_text(fx, "S" ++ expired_error);
    const close = (try next_message(fx)).?;
    try testing.expect(close == .close);
    try testing.expectEqual(websocket.CloseCode.normal, close.close.code.?);
}

/// Sends one masked text message of the client.
fn send_text(fx: *Fixture, text: []const u8) !void {
    var frame: [text_bytes + message_bytes]u8 = undefined;
    const sent = try fx.client.write_data(&frame, text, .{ .kind = .text, .mask_key = mask_key, .encoder = null });
    try testing.expect(sent.ended);
    fx.send_body(frame[0..sent.written]);
}

const Message = union(enum) { text: []const u8, close: websocket.Close };

/// The server's next text message or Close frame that the client reads, or null.
fn next_message(fx: *Fixture) !?Message {
    // Bounded: each event takes an octet of the tunnel, or ends a message.
    for (0..events_max) |_| {
        const received = try fx.client.receive(fx.engine.stream[fx.read_len..fx.engine.taken], &fx.decoded);
        fx.read_len += received.consumed;
        const event = received.event orelse {
            if (received.consumed == 0) return null;
            continue;
        };
        switch (event) {
            .data => |bytes| return .{ .text = bytes },
            .close => |close| return .{ .close = close },
            else => {},
        }
    }
    return error.TestTooManyEvents;
}

/// Requires the server's next message to be the text `expected`, in one frame.
fn expect_text(fx: *Fixture, expected: []const u8) !void {
    const message = (try next_message(fx)) orelse return error.TestExpectedMessage;
    try testing.expect(message == .text);
    try testing.expectEqualStrings(expected, message.text);
}
