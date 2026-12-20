//! The tests of the time that an interceptor's `on_call` leaves a WebSocket call
//! (`Context.end_after`, decision 35 as amended on 2026-12-20): the route's one timer ends the
//! call there as at its deadline, with the interceptor's error in S and a Close frame with 1000.
//! Test-only.
const std = @import("std");
const testing = std.testing;
const connect = @import("connect");
const constants = @import("constants.zig");
const support = @import("websocket_test_support.zig");

const Fixture = support.Fixture;
const gather_path = "/test.Svc/Gather";
const chat_path = "/test.Svc/Chat";
const sum_path = "/test.Svc/Sum";
const ns_per_ms = connect.constants.protocol.nanos_per_milli;
const ns_per_s = connect.constants.protocol.nanos_per_second;
/// A test's time limit, and a client's deadline that is shorter than it.
const limit_ms = 500;
const limit_ns = limit_ms * ns_per_ms;
const client_deadline_ms = 250;
const client_deadline_ns = client_deadline_ms * ns_per_ms;
/// A test's interval of Pings, and a time limit of two intervals and a third of one.
const ping_interval_s = 30;
const pinged_limit_s = 70;
const ping_interval_ns = ping_interval_s * ns_per_s;
const pinged_limit_ns = pinged_limit_s * ns_per_s;
const intervals_whole = 2;
const pinged_rest_ns = pinged_limit_ns - intervals_whole * ping_interval_ns;
/// RFC 6455 §7.4.1: the status code of a normal closure.
const close_normal = 1000;
/// The S message of a call that ends at the interceptor's time limit.
const time_is_up_end = "S{\"error\":{\"code\":\"unauthenticated\",\"message\":\"time is up\"}}";

/// The fixture is too large for a test's stack.
threadlocal var fixture: Fixture align(@alignOf(Fixture)) = undefined;

/// A fixture whose routes send no Ping and have no idle timeout, and whose interceptor leaves
/// each call `span_ns`.
fn start(span_ns: ?u64) *Fixture {
    fixture = .{};
    fixture.app.websocket.ping_interval_ns = null;
    fixture.app.websocket.idle_ns = null;
    fixture.app.time_limit_ns = span_ns;
    return &fixture;
}

/// Requires the call to have ended at its time limit: S with the interceptor's error, a Close
/// frame with 1000, and `on_finish` once with that error.
fn expect_time_is_up(fx: *Fixture) !void {
    try fx.expect_text(time_is_up_end);
    try fx.expect_close(close_normal);
    try fx.expect_quiet();
    try testing.expectEqual(@as(usize, 1), fx.app.finishes);
    try testing.expectEqual(@as(?connect.Code, .unauthenticated), fx.app.outcome);
    // The wait for the client's Close frame took the request's timer.
    try testing.expectEqual(@as(?u64, constants.websocket_close_wait_ns_default), fx.engine.timer_ns);
}

test "decision 35 as amended: a time limit that on_call sets ends a running call at its instant, with S and 1000" {
    const fx = start(limit_ns);
    fx.shake(.{ .path = chat_path });
    try testing.expectEqual(@as(?u64, constants.websocket_deadline_ns_default), fx.engine.timer_ns);
    fx.send_text("M[]");
    // The time limit counts from the M message, whose event `on_call` runs in.
    try testing.expectEqual(@as(?u64, limit_ns), fx.engine.timer_ns);
    fx.send_note(.json, "one");
    try fx.expect_text("M[]");
    try fx.expect_note(.json, "one");
    fx.pass_timer();
    // Connect protocol, "Message Ordering and Cardinality": after S the server drops the
    // client's messages that were in flight.
    fx.send_note(.json, "two");
    try testing.expectEqual(@as(usize, 1), fx.app.handled);
    try expect_time_is_up(fx);
    fx.answer_close();
    try testing.expect(fx.engine.ended);
    try testing.expectEqual(@as(usize, 0), fx.engine.cancelled);
}

test "decision 35 as amended: a time limit that passes before the handler writes ends the call with M, S and 1000" {
    const fx = start(limit_ns);
    fx.shake(.{ .path = gather_path });
    fx.send_text("M[]");
    fx.send_note(.json, "one");
    try fx.expect_quiet();
    fx.pass_timer();
    try fx.expect_text("M[]");
    try expect_time_is_up(fx);
}

test "decision 35 as amended: a function handler's call ends at its time limit before its C" {
    const fx = start(limit_ns);
    fx.shake(.{ .path = sum_path });
    fx.send_text("M[]");
    try testing.expectEqual(@as(?u64, limit_ns), fx.engine.timer_ns);
    fx.send_note(.json, "a");
    fx.pass_timer();
    // The client's C, in flight, runs no handler.
    fx.send_text("C");
    try testing.expectEqual(@as(usize, 0), fx.app.handled);
    try fx.expect_text("M[]");
    try expect_time_is_up(fx);
}

test "Connect protocol, \"Deadlines and Keepalive\": a deadline sooner than the time limit ends the call with deadline_exceeded" {
    const fx = start(limit_ns);
    fx.shake(.{ .path = chat_path, .query = "connect-timeout-ms=250" });
    fx.send_text("M[]");
    try testing.expectEqual(@as(?u64, client_deadline_ns), fx.engine.timer_ns);
    fx.pass_timer();
    try fx.expect_text("M[]");
    try fx.expect_text("S{\"error\":{\"code\":\"deadline_exceeded\",\"message\":\"the deadline passed\"}}");
    try fx.expect_close(close_normal);
    try testing.expectEqual(@as(?connect.Code, .deadline_exceeded), fx.app.outcome);
}

test "decision 35 as amended: the time limit counts the intervals of the Pings" {
    const fx = start(pinged_limit_ns);
    fx.app.websocket.ping_interval_ns = ping_interval_ns;
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[]");
    try testing.expectEqual(@as(?u64, ping_interval_ns), fx.engine.timer_ns);
    for (0..intervals_whole) |_| {
        fx.pass_timer();
        const message = (try fx.next()) orelse return error.TestExpectedPing;
        try testing.expect(message == .ping);
    }
    // What is left of the time limit is shorter than an interval.
    try testing.expectEqual(@as(?u64, pinged_rest_ns), fx.engine.timer_ns);
    fx.pass_timer();
    try fx.expect_text("M[]");
    try expect_time_is_up(fx);
}

test "decision 35 as amended: a call that ends first, or that on_call refuses, never ends at the time limit" {
    // The client's C ends the call, and the wait for its Close frame takes the timer.
    var fx = start(limit_ns);
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[]");
    fx.send_text("C");
    try fx.expect_text("M[]");
    try fx.expect_text("S{\"metadata\":{\"x-count\":[\"0\"]}}");
    try fx.expect_close(close_normal);
    try testing.expectEqual(@as(?u64, constants.websocket_close_wait_ns_default), fx.engine.timer_ns);
    fx.pass_timer();
    try fx.expect_quiet();
    try testing.expectEqual(@as(?connect.Code, null), fx.app.outcome);
    // A refusal ends the call at its M message, and sets no time limit.
    fx = start(limit_ns);
    fx.app.refuse_call = true;
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[]");
    try fx.expect_text("M[]");
    try fx.expect_text("S{\"error\":{\"code\":\"permission_denied\",\"message\":\"not you\"}}");
    try testing.expectEqual(@as(?u64, constants.websocket_close_wait_ns_default), fx.engine.timer_ns);
    // A call with no time limit keeps the timer of its handshake.
    fx = start(null);
    fx.shake(.{ .path = chat_path });
    const timers = fx.engine.timers;
    fx.send_text("M[]");
    try testing.expectEqual(timers, fx.engine.timers);
}
