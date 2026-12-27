//! The tests of a stream that the program wakes (decision 33 as amended on 2026-12-27): a handler
//! whose `next` answers `.wait`, and goes on when the program passes `Context.handle` to the
//! router's `wake` (colibri decision 199). The client sends nothing in between.
const std = @import("std");
const testing = std.testing;
const connect = @import("connect");
const server = @import("colibri").server;
const constants = @import("constants.zig");
const rpc = @import("connect_colibri.zig");
const support = @import("pull_test_support.zig");

const App = support.App;
const Note = support.Note;
const Fixture = support.Fixture;

/// The longest that a stream of the route `Limited` waits once its request ended.
const route_wait_ns = 5_000;
/// The grpc-timeout of a request, in the unit of PROTOCOL-HTTP2.md, "Requests", and in ns.
const client_timeout = "3u";
const client_timeout_ns = 3_000;
const interceptor_limit_ns = 4_000;
/// The notes of a long stream, and the octets that the engine takes for each `writable`.
const notes_long = 60;
const window = 100;
/// The message of a client that the handler answers with an error.
const refused_text = "x";
/// The message of an error that fits in the response memory only when the memory holds no note.
const long_message_len = 176;
const long_message: [long_message_len]u8 = @splat('m');

/// It sends the notes that the test published, and waits for the next.
const Feed = struct {
    pub const State = struct {
        given: u32 = 0,
        text: [support.note_len]u8 = undefined,
    };

    pub fn on_request(_: *App, _: *rpc.Context, _: *State, _: *const rpc.Request(Note)) ?connect.RpcError {
        return null;
    }

    /// The message `refused_text` is an error, and another asks for nothing.
    pub fn on_message(app: *App, _: *rpc.Context, _: *State, request: *const rpc.Request(Note), _: *rpc.ResponseStream(Note)) ?connect.RpcError {
        app.messages += 1;
        return if (std.mem.eql(u8, request.message.text, refused_text)) .{ .code = .invalid_argument } else null;
    }

    pub fn on_end(_: *App, _: *rpc.Context, _: *State, _: *const rpc.AnyRequest, _: *rpc.ResponseStream(Note)) ?connect.RpcError {
        return null;
    }

    pub fn next(app: *App, ctx: *rpc.Context, state: *State, response: *rpc.Response(Note)) rpc.Next {
        app.next_calls += 1;
        if (state.given < app.published) {
            response.message.text = support.note_text(state.given, &state.text);
            state.given += 1;
            return .message;
        }
        if (app.is_closed) return if (app.failure) |failure| .{ .failure = failure } else .end;
        app.handle = ctx.handle();
        return .wait;
    }
};

const limited: connect.Method = .{ .service = "test.Svc", .name = "Limited", .Request = Note, .Response = Note, .stream_type = .bidi_stream, .idempotency = .unknown };

fn on_error(_: *App, _: *server.RequestContext, _: *const server.Request, _: anyerror, response: *server.Response) void {
    response.status = .internal_server_error;
}

const Router = server.Router(App, .{
    .error_handler = on_error,
    .routes = .{
        rpc.post(App, support.count, Feed, support.options),
        rpc.post(App, support.chat, Feed, support.options),
        rpc.post(App, limited, Feed, .{ .message_bytes = support.options.message_bytes, .token_bytes = support.options.token_bytes, .interceptors = support.options.interceptors, .wait_ns_max = route_wait_ns }),
    },
}, .{ .requests = 1, .response_buffer_bytes = support.response_bytes, .request_body_bytes = support.response_bytes, .request_header_bytes = 0 });

threadlocal var test_router: Router align(@alignOf(Router)) = undefined;

fn started() Fixture {
    test_router = .{};
    return .{ .engine = .{ .window = support.stream_len_max }, .routed = .init(Router, &test_router) };
}

/// Publishes one more note and wakes the stream, as a program does.
fn publish(fixture: *Fixture) !void {
    fixture.app.published += 1;
    try testing.expect(test_router.wake(&fixture.engine, fixture.app.handle));
    fixture.wake();
}

fn expect_notes(fixture: *const Fixture, total: u32) !void {
    var notes = fixture.notes();
    try notes.expect_count(total);
}

test "a server sends on an open stream while its client sends nothing" {
    for ([_][]const u8{ "application/connect+proto", "application/grpc+proto", "application/grpc-web+proto" }) |content_type| {
        var fixture = started();
        // The client sent no message yet, and `next` waits.
        fixture.open("/test.Svc/Chat", content_type);
        try testing.expectEqual(0, fixture.engine.taken);
        // Each wake sends one note at once.
        for (1..4) |total| {
            try publish(&fixture);
            try expect_notes(&fixture, @intCast(total));
        }
        try testing.expect(!fixture.engine.ended);
        // A stream whose client still sends has no time limit of its own.
        try testing.expectEqual(0, fixture.engine.timers);
        // The server may also end the stream.
        fixture.app.is_closed = true;
        try publish(&fixture);
        try expect_notes(&fixture, 4);
        try testing.expect(fixture.engine.ended);
        try testing.expectEqual(null, fixture.app.outcome);
        try testing.expectEqual(1, fixture.app.finishes);
        try testing.expectEqual(0, fixture.engine.cancelled);
    }
}

test "a message of the client asks for the next note, and a full memory goes on at a writable" {
    for ([_]bool{ false, true }) |holds| {
        var fixture = started();
        fixture.engine.holds = holds;
        fixture.open("/test.Svc/Chat", "application/grpc+proto");
        // The program published the notes and woke nothing.
        fixture.app.published = notes_long;
        fixture.engine.window = window;
        fixture.send("", false);
        // The memory is full long before the last note. The engine then has a `writable` to report,
        // and the client sends nothing more.
        fixture.app.is_closed = true;
        try testing.expect(!fixture.engine.ended and fixture.engine.pending);
        if (holds) try fixture.acknowledge_late() else try fixture.drain(window);
        try expect_notes(&fixture, notes_long);
        try testing.expectEqualStrings("0", fixture.engine.status());
        try testing.expectEqual(0, fixture.engine.cancelled);
    }
}

test "a stream that its server ended takes no more messages, also while its end waits for space" {
    var fixture = started();
    fixture.app.published = 1;
    fixture.app.is_closed = true;
    fixture.app.failure = .{ .code = .aborted, .message = &long_message };
    // The engine takes nothing after the first octet, so the end finds no space after the note.
    fixture.engine.window = 1;
    fixture.open("/test.Svc/Chat", "application/grpc-web+proto");
    try testing.expectEqual(1, fixture.app.finishes);
    fixture.send(refused_text, false);
    try testing.expectEqual(0, fixture.app.messages);
    try fixture.drain(window);
    try expect_notes(&fixture, 1);
    try testing.expectEqual(connect.Code.aborted, fixture.app.outcome);
    try testing.expectEqual(1, fixture.app.finishes);
}

test "a wake with nothing to send asks the handler once and sends nothing" {
    var fixture = started();
    fixture.open("/test.Svc/Chat", "application/grpc+proto");
    const calls = fixture.app.next_calls;
    try testing.expect(test_router.wake(&fixture.engine, fixture.app.handle));
    fixture.wake();
    try testing.expectEqual(calls + 1, fixture.app.next_calls);
    try testing.expectEqual(0, fixture.engine.taken);
    try testing.expect(!fixture.engine.ended);
}

test "a stream waits after its request ended, and a wake goes on with it" {
    for ([_][]const u8{ "/test.Svc/Chat", "/test.Svc/Count" }) |path| {
        var fixture = started();
        fixture.call(path, "application/grpc+proto", 0, true);
        try testing.expectEqual(constants.wait_stream_ns_max_default, fixture.engine.timer_ns);
        try publish(&fixture);
        try publish(&fixture);
        try expect_notes(&fixture, 2);
        try testing.expect(!fixture.engine.ended);
        // The limit counts from the first wait, so a later one sets no timer.
        try testing.expectEqual(1, fixture.engine.timers);
        fixture.app.is_closed = true;
        try publish(&fixture);
        try testing.expectEqualStrings("0", fixture.engine.status());
        try testing.expectEqual(0, fixture.engine.cancelled);
    }
}

test "a stream that waits for space alone gets no time limit" {
    var fixture = started();
    fixture.app.published = notes_long;
    fixture.app.is_closed = true;
    fixture.engine.window = window;
    fixture.call("/test.Svc/Count", "application/grpc+proto", 0, true);
    try fixture.drain(window);
    try expect_notes(&fixture, notes_long);
    try testing.expectEqual(0, fixture.engine.timers);
}

test "a stream that waits too long after its request ended reads deadline_exceeded" {
    var fixture = started();
    fixture.call("/test.Svc/Limited", "application/grpc+proto", 0, true);
    try testing.expectEqual(route_wait_ns, fixture.engine.timer_ns);
    try publish(&fixture);
    fixture.pass_timer();
    try expect_notes(&fixture, 1);
    // statuscodes.md: DEADLINE_EXCEEDED is 4.
    try testing.expectEqualStrings("4", fixture.engine.status());
    try testing.expectEqual(connect.Code.deadline_exceeded, fixture.app.outcome);
    try testing.expectEqual(1, fixture.app.finishes);
}

test "the shorter of the client's timeout, the route's limit and an interceptor's limit stands" {
    var short = started();
    short.timeout = client_timeout;
    short.call("/test.Svc/Limited", "application/grpc+proto", 0, true);
    try testing.expectEqual(client_timeout_ns, short.engine.timer_ns);
    // The interceptor's error stands with its limit when that is the shorter one.
    var intercepted = started();
    intercepted.app.time_limit_ns = interceptor_limit_ns;
    intercepted.call("/test.Svc/Limited", "application/grpc+proto", 0, true);
    try testing.expectEqual(interceptor_limit_ns, intercepted.engine.timer_ns);
    try testing.expectEqual(1, intercepted.engine.timers);
    intercepted.pass_timer();
    try testing.expectEqual(support.time_is_up.code, intercepted.app.outcome);
    // The client's timeout stands against an interceptor's longer limit.
    var both = started();
    both.timeout = client_timeout;
    both.app.time_limit_ns = interceptor_limit_ns;
    both.call("/test.Svc/Limited", "application/grpc+proto", 0, true);
    try testing.expectEqual(client_timeout_ns, both.engine.timer_ns);
    both.pass_timer();
    try testing.expectEqual(connect.Code.deadline_exceeded, both.app.outcome);
}

test "the handle of a call that ended wakes nothing, nor the next call" {
    var fixture = started();
    fixture.open("/test.Svc/Chat", "application/grpc+proto");
    const old = fixture.app.handle;
    fixture.finish(.{ .cancelled = .peer_reset });
    try testing.expect(!test_router.wake(&fixture.engine, old));
    fixture.open("/test.Svc/Chat", "application/grpc+proto");
    try testing.expect(!test_router.wake(&fixture.engine, old));
    try testing.expect(!fixture.engine.woken);
    try testing.expect(test_router.wake(&fixture.engine, fixture.app.handle));
}
