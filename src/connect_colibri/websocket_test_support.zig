//! What the tests of the WebSocket route share: a route table of WebSocket routes, and an engine
//! that keeps the head of each response and the octets of the tunnel.
//! `websocket_test_support_fixture.zig` holds the client that drives them. Test-only.
const std = @import("std");
const assert = std.debug.assert;
const connect = @import("connect");
const proto = @import("protobuf");
const platform = @import("stdx").platform;
const server = @import("colibri").server;
const http = @import("colibri").http;
const rpc = @import("connect_colibri.zig");
const constants = @import("constants.zig");
const pull_support = @import("pull_test_support.zig");

pub const Note = pull_support.Note;
pub const cpu_features = pull_support.cpu_features;

pub const gather: connect.Method = .{ .service = "test.Svc", .name = "Gather", .Request = Note, .Response = Note, .stream_type = .client_stream, .idempotency = .unknown };
pub const chat: connect.Method = .{ .service = "test.Svc", .name = "Chat", .Request = Note, .Response = Note, .stream_type = .bidi_stream, .idempotency = .unknown };
pub const sum: connect.Method = .{ .service = "test.Svc", .name = "Sum", .Request = Note, .Response = Note, .stream_type = .client_stream, .idempotency = .unknown };
pub const greet: connect.Method = .{ .service = "test.Svc", .name = "Greet", .Request = Note, .Response = Note, .stream_type = .unary, .idempotency = .unknown };
pub const count: connect.Method = .{ .service = "test.Svc", .name = "Count", .Request = Note, .Response = Note, .stream_type = .server_stream, .idempotency = .unknown };
/// A message with a repeated field, which a decode reads into the route's storage.
pub const Bag = struct {
    numbers: proto.Repeated(u32, .uint32) = .{},
    text: []const u8 = "",
    pub const FieldNumber = enum(u29) { numbers = 1, text = 2 };
    pub const protobuf: proto.Descriptor = .{ .full_name = "test.Bag", .fields = &.{
        proto.field_of(FieldNumber.numbers, .uint32, .{}),
        proto.field_of(FieldNumber.text, .string, .{}),
    } };
};
pub const tally: connect.Method = .{ .service = "test.Svc", .name = "Tally", .Request = Bag, .Response = Note, .stream_type = .client_stream, .idempotency = .unknown };
/// A method that Connect over HTTP serves as a GET.
pub const look: connect.Method = .{ .service = "test.Svc", .name = "Look", .Request = Note, .Response = Note, .stream_type = .unary, .idempotency = .no_side_effects };

/// Octets of the router's response memory: two of the frames a route writes.
pub const response_bytes = frames_held * constants.websocket_frame_bytes;
const frames_held = 2;
/// Octets of the longest message a route reads or writes.
pub const message_bytes = frames_per_message * constants.websocket_frame_bytes;
/// The frames that the longest message takes, so that a message passes the response memory.
const frames_per_message = 3;
/// A JSON message's tokens take about the message's octets, so twice those hold them.
const token_bytes = tokens_per_message * message_bytes;
const tokens_per_message = 2;
/// Octets of the whole request a function handler's route keeps, and of its longest message.
pub const request_bytes = 256;
pub const whole_message_bytes = 64;
/// Octets of one JSON token that the tally route reads, and the numbers that its storage holds.
pub const tally_token_bytes = 16;
pub const tally_numbers_stored = 2;
/// Octets of every tunnel a test reads back, at most.
pub const stream_len_max = memories_read * response_bytes;
const memories_read = 4;
/// Octets of the text a `Gatherer` joins, at most.
const joined_len_max = message_bytes;
/// Octets of the head lines the engine keeps.
const head_len_max = 1024;
/// The base of the counts a handler writes.
const decimal = 10;
/// The digits of a u64, at most: space for the count a handler writes.
const count_len_max = 20;
/// A text longer than the space of a call's M message and of its S message.
const long_text = "a" ** constants.trailer_bytes;
/// The key of RFC 6455 §1.3's example handshake.
pub const example_key = "dGhlIHNhbXBsZSBub25jZQ==";

/// What a test asks of the handlers, and what they did.
pub const App = struct {
    cpu_features: platform.CpuFeatures = cpu_features,
    websocket: rpc.WebSocket = .{},
    message_receive_limit: u32 = 0,
    /// The request messages whose repeated fields did not all fit a route's storage.
    messages_past_storage: u64 = 0,
    /// The message at which `on_message` fails, counted from 1.
    fail_at: ?u64 = null,
    /// The interceptor refuses the call.
    refuse_call: bool = false,
    /// The time that the interceptor leaves a call it lets in (`Context.end_after`).
    time_limit_ns: ?u64 = null,
    /// The handler adds a header, or a trailer, that a server never sends over WebSocket.
    reserved_header: bool = false,
    reserved_trailer: bool = false,
    /// The handler's `next` gives a message that is longer than the route's `message_bytes`.
    is_note_too_long: bool = false,
    /// The handler adds a header that no M message holds, or fails with a message that no S
    /// message holds.
    long_header: bool = false,
    long_failure: bool = false,
    /// What the interceptor saw: the calls it let in, each message, and each call's outcome.
    calls: usize = 0,
    timeout_ns: ?u64 = null,
    messages: usize = 0,
    finishes: usize = 0,
    outcome: ?connect.Code = null,
    received: u64 = 0,
    sent: u64 = 0,
    /// What `on_call` adds to both counts, so a test starts them at a u32's largest value.
    count_start: u64 = 0,
    /// The handlers' calls.
    handled: usize = 0,
    ends: usize = 0,
    /// What the calls of `websocket_wake_test.zig` send, and the handle of the last one that waited.
    published: u32 = 0,
    is_closed: bool = false,
    failure: ?connect.RpcError = null,
    handle: server.RequestHandle = .none,
    next_calls: usize = 0,
};

/// The error of a call that ends at the time that the interceptor left it.
pub const time_is_up: connect.RpcError = .{ .code = .unauthenticated, .message = "time is up" };

/// An interceptor that counts the calls and the messages, and records how each call ended.
pub const Watch = struct {
    pub fn on_call(app: *App, ctx: *rpc.Context, _: *const rpc.AnyRequest, _: *rpc.AnyResponse) ?connect.RpcError {
        // The time limit comes first, so a test sees that a refused call keeps none.
        if (app.time_limit_ns) |span_ns| ctx.end_after(span_ns, time_is_up);
        if (app.refuse_call) return .{ .code = .permission_denied, .message = "not you" };
        app.calls += 1;
        app.timeout_ns = ctx.timeout_ns();
        ctx.call.received += app.count_start;
        ctx.call.sent += app.count_start;
        return null;
    }

    pub fn on_message(app: *App, _: *rpc.Context, comptime _: type, _: anytype) ?connect.RpcError {
        app.messages += 1;
        return null;
    }

    pub fn on_finish(app: *App, ctx: *rpc.Context, _: *rpc.AnyResponse, failure: ?connect.RpcError) ?connect.RpcError {
        app.finishes += 1;
        app.received = ctx.received();
        app.sent = ctx.sent();
        app.outcome = if (failure) |rpc_failure| rpc_failure.code else null;
        return failure;
    }
};

/// A client stream that answers with the texts of its notes, joined.
pub const Gatherer = struct {
    pub const State = struct {
        len: usize = 0,
        text: [joined_len_max]u8 = undefined,
    };

    pub fn on_message(app: *App, ctx: *rpc.Context, state: *State, request: *const rpc.Request(Note)) ?connect.RpcError {
        app.handled += 1;
        if (app.fail_at == ctx.received()) return .{ .code = .aborted, .message = "gave up" };
        if (app.long_failure) return .{ .code = .aborted, .message = long_text };
        const text = request.message.text;
        if (text.len > state.text.len - state.len) return .{ .code = .out_of_range };
        @memcpy(state.text[state.len..][0..text.len], text);
        state.len += text.len;
        return null;
    }

    pub fn on_end(app: *App, _: *rpc.Context, state: *State, request: *const rpc.AnyRequest, response: *rpc.Response(Note)) ?connect.RpcError {
        app.ends += 1;
        response.add_header("x-seen", request.header("x-token") orelse "none") catch return .{ .code = .internal };
        response.add_trailer("x-path", request.header("x-path") orelse "none") catch return .{ .code = .internal };
        if (app.reserved_header) response.add_header("connect-secret", "1") catch return .{ .code = .internal };
        if (app.reserved_trailer) response.add_trailer("Connect-Secret", "1") catch return .{ .code = .internal };
        if (app.long_header) response.add_header("x-long", long_text) catch return .{ .code = .internal };
        response.message.text = state.text[0..state.len];
        return null;
    }
};

/// A bidirectional stream that echoes each note at once, and counts them in a trailer.
pub const Chatter = struct {
    pub const State = struct {
        digits: [count_len_max]u8 = undefined,
    };

    pub fn on_message(app: *App, ctx: *rpc.Context, _: *State, request: *const rpc.Request(Note), response: *rpc.ResponseStream(Note)) ?connect.RpcError {
        app.handled += 1;
        if (app.fail_at == ctx.received()) return .{ .code = .aborted, .message = "gave up" };
        if (app.reserved_header) response.add_header("connect-secret", "1") catch {};
        response.send(&request.message) catch return .{ .code = .resource_exhausted, .message = "no space" };
        return null;
    }

    pub fn on_end(app: *App, ctx: *rpc.Context, state: *State, _: *const rpc.AnyRequest, response: *rpc.ResponseStream(Note)) ?connect.RpcError {
        app.ends += 1;
        const digits = std.fmt.bufPrint(&state.digits, "{d}", .{ctx.received()}) catch unreachable;
        response.add_trailer("x-count", digits) catch return .{ .code = .internal };
        return null;
    }
};

/// A client stream as a function, which reads its whole request and answers with the count of
/// its notes.
pub fn on_sum(app: *App, _: *rpc.Context, request: *rpc.RequestStream(Note), response: *rpc.Response(Note)) ?connect.RpcError {
    app.handled += 1;
    var total: u32 = 0;
    // Bounded by the notes the route's request storage holds.
    for (0..request_bytes) |_| {
        _ = request.next() orelse break;
        total += 1;
    }
    response.add_header("x-seen", request.header("x-token") orelse "none") catch return .{ .code = .internal };
    response.message.text = switch (total) {
        0 => "none",
        1 => "one",
        else => "many",
    };
    return null;
}

/// A client stream as a function over bags, which answers with the count of its bags.
pub fn on_tally(app: *App, _: *rpc.Context, request: *rpc.RequestStream(Bag), response: *rpc.Response(Note)) ?connect.RpcError {
    app.handled += 1;
    var total: u32 = 0;
    // Bounded by the bags the route's request storage holds.
    for (0..request_bytes) |_| {
        _ = request.next() orelse break;
        total += 1;
    }
    response.message.text = if (total == 1) "one" else "many";
    return null;
}

/// The handlers of the methods that WebSocket does not carry, which no route calls.
pub fn on_greet(app: *App, _: *rpc.Context, request: *const rpc.Request(Note), response: *rpc.Response(Note)) ?connect.RpcError {
    app.handled += 1;
    response.message = request.message;
    return null;
}

fn on_error(_: *App, _: *server.RequestContext, _: *const server.Request, _: anyerror, response: *server.Response) void {
    response.status = .internal_server_error;
}

pub const options: rpc.RouteOptions = .{ .message_bytes = message_bytes, .token_bytes = token_bytes, .interceptors = &.{Watch} };
const options_whole: rpc.RouteOptions = .{ .message_bytes = whole_message_bytes, .token_bytes = token_bytes, .request_bytes = request_bytes, .interceptors = &.{Watch} };
const options_tally: rpc.RouteOptions = .{ .message_bytes = whole_message_bytes, .token_bytes = tally_token_bytes, .storage_bytes = tally_numbers_stored * @sizeOf(u32), .request_bytes = request_bytes, .interceptors = &.{Watch} };

pub const Router = server.Router(App, .{
    .error_handler = on_error,
    .routes = .{
        rpc.websocket(App, gather, Gatherer, options),
        rpc.websocket(App, chat, Chatter, options),
        rpc.websocket(App, sum, on_sum, options_whole),
        rpc.websocket(App, tally, on_tally, options_tally),
        rpc.websocket(App, greet, on_greet, options),
        rpc.websocket(App, count, pull_support.Counter, options),
        rpc.get(App, look, on_greet, options),
    },
}, .{ .requests = 1, .response_buffer_bytes = response_bytes, .request_body_bytes = response_bytes, .request_header_bytes = 0 });

/// A router of the chat route alone, whose response memory holds `memory_bytes`.
pub fn RouterOf(comptime memory_bytes: usize) type {
    return server.Router(App, .{
        .error_handler = on_error,
        .routes = .{rpc.websocket(App, chat, Chatter, options)},
    }, .{ .requests = 1, .response_buffer_bytes = memory_bytes, .request_body_bytes = response_bytes, .request_header_bytes = 0 });
}

/// Text that deflate shortens little: each octet a letter that a checksum of its place chooses.
pub fn fill_mixed(text: []u8) void {
    const letters = 'z' - 'a' + 1;
    for (text, 0..) |*octet, at| octet.* = 'a' + @as(u8, @intCast(std.hash.Crc32.hash(std.mem.asBytes(&at)) % letters));
}

const fixture_file = @import("websocket_test_support_fixture.zig");
pub const Fixture = fixture_file.Fixture;
pub const Routed = fixture_file.Routed;
pub const Handshake = fixture_file.Handshake;
pub const Message = fixture_file.Message;
pub const body_of = fixture_file.body_of;

/// An engine that keeps each head and each octet of the body it takes. It takes `window` octets
/// before it blocks.
pub const Engine = struct {
    window: usize = stream_len_max,
    stream: [stream_len_max]u8 = undefined,
    taken: usize = 0,
    heads: usize = 0,
    status: ?http.Status = null,
    ended: bool = false,
    cancelled: usize = 0,
    /// Whether the engine still has to report a `writable`.
    pending: bool = false,
    user_data: usize = 0,
    /// The head's lines, each as its name, a colon, its value and a line feed.
    head: [head_len_max]u8 = undefined,
    head_len: usize = 0,
    /// The span of the request's timer, or null with none (colibri decision 192), and the
    /// calls that set one.
    timer_ns: ?u64 = null,
    timers: usize = 0,
    /// The program or the router asked for a wake (colibri decision 199).
    woken: bool = false,

    pub fn respond(engine: *Engine, _: server.RequestId, response: server.ResponseHeader) server.SendError!void {
        engine.heads += 1;
        engine.status = response.status;
        engine.ended = response.end;
        for (response.headers) |field| {
            const line = std.fmt.bufPrint(engine.head[engine.head_len..], "{s}:{s}\n", .{ field.name, field.value }) catch unreachable;
            engine.head_len += line.len;
        }
    }

    pub fn write_body(engine: *Engine, _: server.RequestId, body: server.ResponseBody) server.SendError!usize {
        if (body.bytes.len == 0) {
            engine.ended = engine.ended or body.end;
            return 0;
        }
        const len = @min(engine.window, body.bytes.len);
        engine.pending = len < body.bytes.len;
        // RFC 9112 §9.3: a connection whose socket takes no more holds the response's octets.
        if (len == 0) return error.Blocked;
        engine.window -= len;
        @memcpy(engine.stream[engine.taken..][0..len], body.bytes[0..len]);
        engine.taken += len;
        engine.ended = body.end and len == body.bytes.len;
        return len;
    }

    pub fn write_trailers(_: *Engine, _: server.RequestId, _: []const http.Field) server.SendError!void {
        unreachable;
    }

    pub fn set_user_data(engine: *Engine, _: server.RequestId, user_data: usize) error{RequestUnknown}!void {
        engine.user_data = user_data;
    }

    pub fn cancel(engine: *Engine, _: server.RequestId) void {
        engine.cancelled += 1;
    }

    pub fn set_timer(engine: *Engine, _: server.RequestId, after_ns: ?u64) error{RequestUnknown}!void {
        engine.timer_ns = after_ns;
        engine.timers += @intFromBool(after_ns != null);
    }

    pub fn wake(engine: *Engine, _: server.RequestId) error{RequestUnknown}!void {
        engine.woken = true;
    }

    pub fn expect_body(_: *Engine, _: server.RequestId, _: u64) void {}

    pub fn held_len(_: *Engine, _: server.RequestId) usize {
        return 0;
    }

    pub fn wait_release(engine: *Engine, _: server.RequestId) void {
        engine.pending = true;
    }

    /// The value of the head's first line named `name`, or null.
    pub fn header(engine: *const Engine, name: []const u8) ?[]const u8 {
        var lines = std.mem.splitScalar(u8, engine.head[0..engine.head_len], '\n');
        // Bounded by the octets of the head.
        for (0..head_len_max) |_| {
            const line = lines.next() orelse return null;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.mem.eql(u8, line[0..colon], name)) return line[colon + 1 ..];
        }
        return null;
    }
};
