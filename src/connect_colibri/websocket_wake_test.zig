//! The tests of a WebSocket call whose server sends at any time (decision 60 as amended on
//! 2026-12-27): a handler with `next`, which the program wakes. Test-only.
const std = @import("std");
const testing = std.testing;
const connect = @import("connect");
const server = @import("colibri").server;
const constants = @import("constants.zig");
const rpc = @import("connect_colibri.zig");
const support = @import("websocket_test_support.zig");

const App = support.App;
const Fixture = support.Fixture;
const Note = support.Note;
const chat_path = "/test.Svc/Chat";
const deadline_ns = 5_000;
const idle_ns = 4_000;
/// The octets that an engine takes for each `writable`.
const window = 1_000;
/// The octets that a slow client reads between two timers.
const slow_read_len = 3_000;
/// The message that the handler answers with an error.
const refused_text = "x";
/// The octets of a Pong with one octet: a frame's header takes two (RFC 6455 §5.2).
const pong_len = 3;

/// Sends the notes that the test published, and waits for the next.
const Feed = struct {
    pub const State = struct {
        given: u32 = 0,
        is_ended: bool = false,
        text: [text_len_max]u8 = undefined,
    };

    pub fn on_message(app: *App, _: *rpc.Context, _: *State, request: *const rpc.Request(Note), _: *rpc.ResponseStream(Note)) ?connect.RpcError {
        app.handled += 1;
        return if (std.mem.eql(u8, request.message.text, refused_text)) .{ .code = .invalid_argument } else null;
    }

    pub fn on_end(app: *App, _: *rpc.Context, state: *State, _: *const rpc.AnyRequest, _: *rpc.ResponseStream(Note)) ?connect.RpcError {
        app.ends += 1;
        state.is_ended = true;
        return if (app.fail_at != null) .{ .code = .data_loss } else null;
    }

    pub fn next(app: *App, ctx: *rpc.Context, state: *State, response: *rpc.Response(Note)) rpc.Next {
        app.next_calls += 1;
        if (app.is_note_too_long) {
            response.message.text = too_long_text;
            return .message;
        }
        if (app.reserved_header) response.add_header("connect-x", "1") catch unreachable;
        if (state.given < app.published) {
            response.message.text = text_of(state.given, &state.text);
            state.given += 1;
            return .message;
        }
        if (app.failure) |failure| return .{ .failure = failure };
        if (app.is_closed) return .end;
        app.handle = ctx.handle();
        return .wait;
    }
};

/// A text that is longer than the route's `message_bytes`.
const too_long_text = "a" ** (support.message_bytes + 1);

/// The text of a note: longer than one frame of the tunnel, so it leaves as fragments.
const text_len_max = constants.websocket_frame_bytes + window;
fn text_of(index: u32, buffer: *[text_len_max]u8) []const u8 {
    support.fill_mixed(buffer);
    buffer[0] = 'a' + @as(u8, @intCast(index));
    return buffer;
}

fn on_error(_: *App, _: *server.RequestContext, _: *const server.Request, _: anyerror, response: *server.Response) void {
    response.status = .internal_server_error;
}

const Router = server.Router(App, .{
    .error_handler = on_error,
    .routes = .{rpc.websocket(App, support.chat, Feed, support.options)},
}, .{ .requests = 1, .response_buffer_bytes = support.response_bytes, .request_body_bytes = support.response_bytes, .request_header_bytes = 0 });

/// Each one is too large for a test's stack.
threadlocal var fixture: Fixture align(@alignOf(Fixture)) = undefined;
threadlocal var test_router: Router align(@alignOf(Router)) = undefined;

/// A tunnel whose handshake the route accepted, and which has no message yet.
fn start() *Fixture {
    test_router = .{};
    fixture = .{ .routed = .init(Router, &test_router, support.response_bytes) };
    fixture.shake(.{ .path = chat_path });
    return &fixture;
}

/// Wakes the call, as a program does.
fn wake(fx: *Fixture) !void {
    try testing.expect(test_router.wake(&fx.engine, fx.app.handle));
    fx.wake();
}

fn expect_published(fx: *Fixture, index: u32) !void {
    var buffer: [text_len_max]u8 = undefined;
    try fx.expect_note(.json, text_of(index, &buffer));
}

test "decision 60: a server sends over WebSocket while its client sends nothing" {
    const fx = start();
    // No handler runs before the client's M message, also when the client sends a Ping first.
    fx.send_ping("a");
    try testing.expectEqual(pong_len, try fx.skip_pongs());
    try testing.expectEqual(0, fx.app.next_calls);
    fx.send_text("M[]");
    try testing.expectEqual(1, fx.app.next_calls);
    try fx.expect_quiet();
    for (0..3) |index| {
        fx.app.published += 1;
        try wake(fx);
        if (index == 0) try fx.expect_text("M[]");
        try expect_published(fx, @intCast(index));
        try fx.expect_quiet();
    }
    // The server may also end the call.
    fx.app.is_closed = true;
    try wake(fx);
    try fx.expect_text("S{}");
    try fx.expect_close(1000);
    try testing.expectEqual(1, fx.app.finishes);
    try testing.expectEqual(null, fx.app.outcome);
    try testing.expectEqual(3, fx.app.sent);
    // A wake of a call that ended does not call the handler.
    const calls = fx.app.next_calls;
    if (test_router.wake(&fx.engine, fx.app.handle)) fx.wake();
    try testing.expectEqual(calls, fx.app.next_calls);
}

test "decision 60: a server sends over WebSocket after its client ended the stream" {
    const fx = start();
    fx.send_text("M[]");
    fx.send_text("C");
    try testing.expectEqual(1, fx.app.ends);
    try fx.expect_quiet();
    // `on_end` ran once, and a Ping after the C message does not run it again.
    fx.send_ping("a");
    try testing.expectEqual(1, fx.app.ends);
    try testing.expectEqual(pong_len, try fx.skip_pongs());
    fx.app.published = 1;
    fx.app.is_closed = true;
    try wake(fx);
    try fx.expect_text("M[]");
    try expect_published(fx, 0);
    try fx.expect_text("S{}");
    try fx.expect_close(1000);
}

test "decision 60: messages that find no space wait in order, and the handler is asked again at a writable" {
    const fx = start();
    fx.engine.window = window;
    fx.app.published = 5;
    fx.app.is_closed = true;
    // The client's M message starts the call, so the route calls `next`. The program wakes nothing.
    fx.send_text("M[]");
    // The response memory fills before the handler has made every note.
    try testing.expect(fx.app.next_calls < fx.app.published);
    // Bounded: each round takes `window` octets.
    for (0..support.stream_len_max / window) |_| {
        if (!fx.engine.pending) break;
        fx.engine.window = window;
        fx.writable();
    }
    try fx.expect_text("M[]");
    for (0..fx.app.published) |index| try expect_published(fx, @intCast(index));
    try fx.expect_text("S{}");
    try fx.expect_close(1000);
    try testing.expectEqual(fx.app.published + 1, fx.app.next_calls);
}

test "decision 60: messages that waited leave at a timer, and the handler is asked again" {
    const fx = start();
    fx.engine.window = 0;
    fx.app.published = 5;
    fx.send_text("M[]");
    // The space comes back, and the timer passes before the engine reports the `writable`.
    fx.engine.window = support.stream_len_max;
    fx.pass_timer();
    try fx.expect_text("M[]");
    for (0..fx.app.published) |index| try expect_published(fx, @intCast(index));
    try testing.expectEqual(fx.app.published + 1, fx.app.next_calls);
}

test "decision 60: a call whose messages wait for space is idle only when none of them leaves" {
    test_router = .{};
    fixture = .{ .routed = .init(Router, &test_router, support.response_bytes), .app = .{ .websocket = .{ .idle_ns = idle_ns, .ping_interval_ns = null } } };
    const fx = &fixture;
    fx.shake(.{ .path = chat_path });
    fx.engine.window = 0;
    fx.app.published = 5;
    fx.send_text("M[]");
    // The client reads and sends nothing, for longer than the idle timeout.
    for (0..constants.websocket_idle_checks * 2) |_| {
        fx.engine.window = slow_read_len;
        fx.writable();
        try testing.expect(fx.engine.pending);
        fx.pass_timer();
    }
    try testing.expectEqual(0, fx.app.finishes);
    // The client reads no more.
    fx.engine.window = 0;
    for (0..constants.websocket_idle_checks) |_| fx.pass_timer();
    try testing.expectEqual(1, fx.app.finishes);
    try testing.expectEqual(.unavailable, fx.app.outcome);
}

test "decision 60: an error of next, on_message or on_end, a reserved header and a message that is too long each end the WebSocket call once" {
    const cases = [_]struct { kind: enum { next, message, end, header, length }, text: []const u8 }{
        .{ .kind = .next, .text = "S{\"error\":{\"code\":\"aborted\"}}" },
        .{ .kind = .message, .text = "S{\"error\":{\"code\":\"invalid_argument\"}}" },
        .{ .kind = .end, .text = "S{\"error\":{\"code\":\"data_loss\"}}" },
        .{ .kind = .length, .text = "S{\"error\":{\"code\":\"resource_exhausted\",\"message\":\"message larger than the server writes\"}}" },
        .{ .kind = .header, .text = "S{\"error\":{\"code\":\"internal\",\"message\":\"the response holds a metadata key that begins with connect-\"}}" },
    };
    for (cases) |case| {
        const fx = start();
        switch (case.kind) {
            .next => fx.app.failure = .{ .code = .aborted },
            .end => fx.app.fail_at = 1,
            .message => {},
            .length => fx.app.is_note_too_long = true,
            .header => {
                fx.app.reserved_header = true;
                fx.app.published = 1;
            },
        }
        fx.send_text("M[]");
        if (case.kind == .message) fx.send_note(.json, refused_text);
        if (case.kind == .end) fx.send_text("C");
        try fx.expect_text("M[]");
        try fx.expect_text(case.text);
        try fx.expect_close(1000);
        try testing.expectEqual(1, fx.app.finishes);
    }
}

test "decision 60: a WebSocket call that waits ends at its deadline, and a refused one is asked for no message" {
    test_router = .{};
    fixture = .{ .routed = .init(Router, &test_router, support.response_bytes), .app = .{ .websocket = .{ .deadline_ns = deadline_ns, .idle_ns = null, .ping_interval_ns = null } } };
    fixture.shake(.{ .path = chat_path });
    fixture.send_text("M[]");
    fixture.send_text("C");
    try testing.expectEqual(deadline_ns, fixture.engine.timer_ns);
    fixture.pass_timer();
    try fixture.expect_text("M[]");
    try fixture.expect_text("S{\"error\":{\"code\":\"deadline_exceeded\",\"message\":\"the deadline passed\"}}");
    try testing.expectEqual(1, fixture.app.finishes);

    const fx = start();
    fx.app.refuse_call = true;
    fx.send_text("M[]");
    try testing.expectEqual(0, fx.app.next_calls);
}
