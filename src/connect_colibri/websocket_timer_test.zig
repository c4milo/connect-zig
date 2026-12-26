//! The tests of a WebSocket call's timer (decision 60; colibri decision 192): the call's
//! deadline, the Ping frames at an interval, and the time limit of the wait for the client's
//! Close frame. A route reads no clock, so each test passes the timer that the route set.
//! Test-only.
const std = @import("std");
const testing = std.testing;
const connect = @import("connect");
const http = @import("colibri").http;
const constants = @import("constants.zig");
const support = @import("websocket_test_support.zig");

const Fixture = support.Fixture;
const gather_path = "/test.Svc/Gather";
const chat_path = "/test.Svc/Chat";
const ns_per_ms = connect.constants.protocol.nanos_per_milli;
const ns_per_s = connect.constants.protocol.nanos_per_second;
/// The client's deadline of a test's handshake, and a server's that is shorter.
const client_deadline_ms = 250;
const server_deadline_ms = 100;
const client_deadline_ns = client_deadline_ms * ns_per_ms;
const server_deadline_ns = server_deadline_ms * ns_per_ms;
/// A test's interval of Pings, and a deadline of two intervals and a third of one.
const ping_interval_s = 30;
const pinged_deadline_s = 70;
const intervals_whole = 2;
const ping_interval_ns = ping_interval_s * ns_per_s;
const pinged_deadline_ns = pinged_deadline_s * ns_per_s;
const pinged_rest_ns = pinged_deadline_ns - intervals_whole * ping_interval_ns;
/// A test's time limit of the wait for the client's Close frame.
const close_wait_s = 2;
const close_wait_ns = close_wait_s * ns_per_s;
/// An engine's window that takes each octet a test's server writes.
const window_open = support.stream_len_max;

/// The fixture is too large for a test's stack.
threadlocal var fixture: Fixture align(@alignOf(Fixture)) = undefined;

/// A fixture whose routes send no Ping and have no idle timeout, so that a test reads a call's
/// deadline alone. `websocket_idle_test.zig` holds the tests of the idle timeout.
fn start() *Fixture {
    fixture = .{};
    fixture.app.websocket.ping_interval_ns = null;
    fixture.app.websocket.idle_ns = null;
    return &fixture;
}

/// Requires the server's next message to be an S message whose error has `code`.
fn expect_error(fx: *Fixture, comptime code: []const u8) !void {
    const message = (try fx.next()) orelse return error.TestExpectedMessage;
    try testing.expect(message == .text);
    try testing.expectStringStartsWith(message.text, "S{\"error\":{\"code\":\"" ++ code ++ "\"");
}

/// Requires the server's next frame to be a Ping with no payload.
fn expect_ping(fx: *Fixture) !void {
    const message = (try fx.next()) orelse return error.TestExpectedPing;
    try testing.expect(message == .ping);
    // Connect protocol, "Deadlines and Keepalive": no application data in a Ping frame.
    try testing.expectEqual(@as(usize, 0), message.ping.len);
}

test "Connect protocol, \"Deadlines and Keepalive\": a call's deadline is the shorter of the client's and the server's" {
    // The handshake names no deadline, so the server's holds.
    var fx = start();
    fx.shake(.{ .path = gather_path });
    try testing.expectEqual(@as(?u64, constants.websocket_deadline_ns_default), fx.engine.timer_ns);
    fx = start();
    fx.shake(.{ .path = gather_path, .query = "connect-timeout-ms=250" });
    try testing.expectEqual(@as(?u64, client_deadline_ns), fx.engine.timer_ns);
    fx = start();
    fx.app.websocket.deadline_ns = server_deadline_ns;
    fx.shake(.{ .path = gather_path, .query = "connect-timeout-ms=250" });
    try testing.expectEqual(@as(?u64, server_deadline_ns), fx.engine.timer_ns);
    // A handshake that the route refuses opens no tunnel, and sets no timer.
    fx = start();
    fx.shake(.{ .path = gather_path, .key = null });
    try testing.expectEqual(http.Status.bad_request, fx.engine.status.?);
    try testing.expectEqual(@as(usize, 0), fx.engine.timers);
}

test "Connect protocol, \"Deadlines and Keepalive\": a deadline that passes before the client's M ends the stream with M, S and 1000" {
    const fx = start();
    fx.shake(.{ .path = gather_path, .query = "connect-timeout-ms=250" });
    try fx.expect_quiet();
    fx.pass_timer();
    // Connect protocol, "Connection Closure": the wait for the client's Close frame has a time
    // limit, which takes the request's timer.
    try testing.expectEqual(@as(?u64, constants.websocket_close_wait_ns_default), fx.engine.timer_ns);
    try testing.expect(!fx.engine.ended);
    // The M message that the client had in flight is dropped.
    fx.send_text("M[]");
    try fx.expect_text("M[]");
    try expect_error(fx, "deadline_exceeded");
    try fx.expect_close(1000);
    try fx.expect_quiet();
    // No handler ran, and the interceptors saw no call.
    try testing.expectEqual(@as(usize, 0), fx.app.calls + fx.app.finishes + fx.app.handled);
    fx.answer_close();
    try testing.expect(fx.engine.ended);
    try testing.expectEqual(@as(usize, 0), fx.engine.cancelled);
}

test "Connect protocol, \"Deadlines and Keepalive\": a deadline that passes while the call runs ends it once, with S alone" {
    const fx = start();
    fx.shake(.{ .path = chat_path, .query = "connect-timeout-ms=250" });
    fx.send_text("M[]");
    fx.send_note(.json, "one");
    try fx.expect_text("M[]");
    try fx.expect_note(.json, "one");
    fx.pass_timer();
    // Connect protocol, "Message Ordering and Cardinality": after S the server drops the
    // client's messages that were in flight.
    fx.send_note(.json, "two");
    try testing.expectEqual(@as(usize, 1), fx.app.handled);
    // The server's M message left with its first B, so the S message follows alone.
    try expect_error(fx, "deadline_exceeded");
    try fx.expect_close(1000);
    try fx.expect_quiet();
    // The interceptors saw the call, so they see how it ended.
    try testing.expectEqual(@as(usize, 1), fx.app.finishes);
    try testing.expectEqual(@as(?connect.Code, .deadline_exceeded), fx.app.outcome);
}

test "Connect protocol, \"Connection Closure\": the wait for the client's Close frame ends at its time limit" {
    const fx = start();
    fx.app.websocket.close_wait_ns = close_wait_ns;
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[]");
    fx.send_text("C");
    // The call's timer gave way to the wait's.
    try testing.expectEqual(@as(?u64, close_wait_ns), fx.engine.timer_ns);
    const timers = fx.engine.timers;
    // A client that goes on sending does not start the wait again.
    fx.send_ping("");
    try testing.expectEqual(timers, fx.engine.timers);
    try fx.expect_text("M[]");
    try fx.expect_text("S{\"metadata\":{\"x-count\":[\"0\"]}}");
    try fx.expect_close(1000);
    try testing.expect(!fx.engine.ended);
    fx.pass_timer();
    // The route ended its response, so colibri closes the connection, and cancels nothing.
    try testing.expect(fx.engine.ended);
    try testing.expectEqual(@as(usize, 0), fx.engine.cancelled);
}

test "Connect protocol, \"Handshake Failures and In-Band Rejections\": a rejected call's wait for the Close frame has the time limit" {
    const fx = start();
    fx.shake(.{ .path = gather_path, .query = "connect-timeout-ms=0" });
    try testing.expectEqual(@as(?u64, constants.websocket_close_wait_ns_default), fx.engine.timer_ns);
    try testing.expectEqual(@as(usize, 1), fx.engine.timers);
    try testing.expect(!fx.engine.ended);
    fx.pass_timer();
    try testing.expect(fx.engine.ended);
}

test "Connect protocol, \"Deadlines and Keepalive\": a Ping leaves at each interval, and the deadline counts the intervals" {
    const fx = start();
    fx.app.websocket.ping_interval_ns = ping_interval_ns;
    fx.app.websocket.deadline_ns = pinged_deadline_ns;
    fx.shake(.{ .path = chat_path });
    try testing.expectEqual(@as(?u64, ping_interval_ns), fx.engine.timer_ns);
    fx.pass_timer();
    try expect_ping(fx);
    try fx.expect_quiet();
    try testing.expectEqual(@as(?u64, ping_interval_ns), fx.engine.timer_ns);
    fx.pass_timer();
    try expect_ping(fx);
    // What is left of the deadline is shorter than an interval.
    try testing.expectEqual(@as(?u64, pinged_rest_ns), fx.engine.timer_ns);
    fx.pass_timer();
    try fx.expect_text("M[]");
    try expect_error(fx, "deadline_exceeded");
    try fx.expect_close(1000);
    try fx.expect_quiet();
}

test "Connect protocol, \"Deadlines and Keepalive\": a tunnel whose frame waits for space sends no Ping" {
    const fx = start();
    fx.app.websocket.ping_interval_ns = ping_interval_ns;
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[]");
    // The engine takes no octet, so the answer fills the response memory and its last frame
    // waits in the tunnel.
    fx.engine.window = 0;
    var text: [support.message_bytes - 32]u8 = @splat('a');
    fx.send_note(.json, &text);
    fx.pass_timer();
    // The route waits for the next interval all the same.
    try testing.expectEqual(@as(?u64, ping_interval_ns), fx.engine.timer_ns);
    fx.engine.window = window_open;
    fx.writable();
    try fx.expect_text("M[]");
    try fx.expect_note(.json, &text);
    try fx.expect_quiet();
}
