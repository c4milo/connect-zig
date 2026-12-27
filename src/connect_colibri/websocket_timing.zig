//! What a WebSocket route's one timer counts (decision 60; colibri decision 192): the call's
//! deadline, the time that an interceptor left it, the interval of its Ping frames, its idle
//! timeout, and the wait for the client's Close frame. A route reads no clock, so it adds the
//! span of each timer that passed. While the call runs, the route sets its timer to the soonest
//! of the first four.
const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");

/// The spans of the request's timer, and what the route counts of them.
pub const Timing = struct {
    /// What is left of the call's deadline, in nanoseconds: the shorter of the server's and of
    /// the client's (Connect protocol, "Deadlines and Keepalive"), less the timers that passed.
    deadline_left_ns: u64,
    /// What is left of the time that an interceptor's `on_call` left the call, or null for none
    /// (`Context.end_after`, decision 35 as amended on 2026-12-20).
    limit_left_ns: ?u64 = null,
    /// The span of the timer that the route set last while the call runs.
    span_ns: u64 = 0,
    /// The interval of the route's Ping frames, or null to send none.
    ping_interval_ns: ?u64,
    /// The spans of the timers that passed since the route's last Ping, or since the 101.
    ping_elapsed_ns: u64 = 0,
    /// The call's idle timeout, or null for none.
    idle_ns: ?u64,
    /// The spans of the timers that passed since the last timer in whose span the call was active
    /// (`is_active`), or since the 101.
    idle_elapsed_ns: u64 = 0,
    /// Since the route last set its timer, an octet arrived from the client, or the response memory
    /// took a frame that had waited for space.
    is_active: bool = false,
    /// The time limit of the wait for the client's Close frame after this side's.
    close_wait_ns: u64,
    /// The route set the timer of that wait.
    close_timed: bool = false,

    /// What a timer that passed while the call ran ends: the call's deadline, an interceptor's
    /// time limit, its idle timeout, the interval of a Ping, or none of them.
    pub const Passed = enum { deadline, limit, idle, ping, none };

    /// The span of the next timer while the call runs: the soonest of what is left of the
    /// deadline, of the time limit and of the Ping's interval, and the next check of the idle
    /// timeout.
    pub fn span(timing: *const Timing) u64 {
        var soonest = timing.deadline_left_ns;
        if (timing.limit_left_ns) |left_ns| soonest = @min(soonest, left_ns);
        if (timing.ping_interval_ns) |interval| soonest = @min(soonest, interval - timing.ping_elapsed_ns);
        if (timing.idle_ns) |idle_ns| soonest = @min(soonest, idle_check_ns(idle_ns), idle_ns - timing.idle_elapsed_ns);
        return soonest;
    }

    /// Counts the span of the timer that passed, and returns what it ends. The deadline comes
    /// first, then the time limit: a call that either ends closes with its S message.
    pub fn pass(timing: *Timing) Passed {
        // The route set the timer to `span`, which is what is left of the deadline at most.
        assert(timing.span_ns <= timing.deadline_left_ns);
        timing.deadline_left_ns -= timing.span_ns;
        // Connect protocol, "Deadlines and Keepalive": the deadline bounds the entire RPC, and a
        // receiver does not extend or reset it when a message arrives.
        if (timing.deadline_left_ns == 0) return .deadline;
        if (count_limit(timing)) return .limit;
        if (timing.idle_ns) |idle_ns| {
            if (count_idle(timing, idle_ns)) return .idle;
        }
        return if (count_ping(timing)) .ping else .none;
    }
};

/// The longest span of the route's timer while the call has an idle timeout: `idle_ns` over
/// `websocket_idle_checks`, rounded up. The route sees whether the call was active while a
/// timer ran, and not when. So it closes an idle call after `idle_ns` at least, and
/// at most one such span past it.
pub fn idle_check_ns(idle_ns: u64) u64 {
    // An idle timeout of 0 would close each call at its 101.
    assert(idle_ns > 0);
    const checks = constants.websocket_idle_checks;
    return idle_ns / checks + @intFromBool(idle_ns % checks != 0);
}

/// Adds the span of the timer that passed to the idle time, or restarts the idle time when the call
/// was active in it, and returns whether the idle time reached `idle_ns`.
fn count_idle(timing: *Timing, idle_ns: u64) bool {
    timing.idle_elapsed_ns = if (timing.is_active) 0 else timing.idle_elapsed_ns + timing.span_ns;
    timing.is_active = false;
    // `span` keeps each timer within what is left of the idle timeout.
    assert(timing.idle_elapsed_ns <= idle_ns);
    // Connect protocol, "Deadlines and Keepalive": no frame of any kind, data message, Ping or
    // Pong, arrived within the idle timeout. A frame that waited for space and then left counts too
    // (decision 60 as amended on 2026-12-27).
    return timing.idle_elapsed_ns == idle_ns;
}

/// Takes the span of the timer that passed from the time limit, and returns whether none of it
/// is left.
fn count_limit(timing: *Timing) bool {
    const left_ns = timing.limit_left_ns orelse return false;
    // `span` keeps each timer within what is left of the time limit.
    assert(timing.span_ns <= left_ns);
    timing.limit_left_ns = left_ns - timing.span_ns;
    return left_ns == timing.span_ns;
}

/// Adds the span of the timer that passed to the Ping's interval, and returns whether the
/// interval passed.
fn count_ping(timing: *Timing) bool {
    const interval = timing.ping_interval_ns orelse return false;
    timing.ping_elapsed_ns += timing.span_ns;
    // `span` keeps each timer within what is left of the interval.
    assert(timing.ping_elapsed_ns <= interval);
    if (timing.ping_elapsed_ns < interval) return false;
    timing.ping_elapsed_ns = 0;
    return true;
}

const testing = std.testing;

/// A test's times: a deadline, a Ping's interval and an idle timeout, in nanoseconds.
const test_deadline_ns = 1000;
const test_interval_ns = 300;
const test_idle_ns = 200;
/// An idle timeout that `websocket_idle_checks` does not divide.
const test_idle_odd_ns = 201;

/// Passes one timer of the span that `timing` asks for, in which the call was active or not.
fn pass_span(timing: *Timing, is_active: bool) Timing.Passed {
    timing.span_ns = timing.span();
    timing.is_active = is_active;
    return timing.pass();
}

test "Connect protocol, \"Deadlines and Keepalive\": with no idle timeout and no Ping, the one timer is the deadline" {
    var timing: Timing = .{ .deadline_left_ns = test_deadline_ns, .ping_interval_ns = null, .idle_ns = null, .close_wait_ns = 0 };
    try testing.expectEqual(@as(u64, test_deadline_ns), timing.span());
    try testing.expectEqual(Timing.Passed.deadline, pass_span(&timing, false));
}

test "Connect protocol, \"Deadlines and Keepalive\": a silent client's idle timeout passes after its checks, and an active one's starts again" {
    var timing: Timing = .{ .deadline_left_ns = test_deadline_ns, .ping_interval_ns = null, .idle_ns = test_idle_ns, .close_wait_ns = 0 };
    const check_ns = test_idle_ns / constants.websocket_idle_checks;
    // An octet in the first span restarts the idle time at its end.
    try testing.expectEqual(Timing.Passed.none, pass_span(&timing, true));
    try testing.expectEqual(@as(u64, 0), timing.idle_elapsed_ns);
    for (1..constants.websocket_idle_checks) |checked| {
        try testing.expectEqual(@as(u64, check_ns), timing.span());
        try testing.expectEqual(Timing.Passed.none, pass_span(&timing, false));
        try testing.expectEqual(@as(u64, checked * check_ns), timing.idle_elapsed_ns);
    }
    try testing.expectEqual(Timing.Passed.idle, pass_span(&timing, false));
    // Each span the deadline lost.
    try testing.expectEqual(@as(u64, test_deadline_ns - test_idle_ns - check_ns), timing.deadline_left_ns);
}

test "Connect protocol, \"Deadlines and Keepalive\": the last check of an idle timeout ends at the timeout, not past it" {
    var timing: Timing = .{ .deadline_left_ns = test_deadline_ns, .ping_interval_ns = null, .idle_ns = test_idle_odd_ns, .close_wait_ns = 0 };
    // A span is the timeout over the checks, rounded up.
    const check_ns = test_idle_odd_ns / constants.websocket_idle_checks + 1;
    try testing.expectEqual(@as(u64, check_ns), idle_check_ns(test_idle_odd_ns));
    var idle_elapsed_ns: u64 = 0;
    // Bounded: each check adds one span to the idle time.
    for (0..constants.websocket_idle_checks) |_| {
        const span_ns = timing.span();
        try testing.expectEqual(@min(check_ns, test_idle_odd_ns - idle_elapsed_ns), span_ns);
        idle_elapsed_ns += span_ns;
        if (pass_span(&timing, false) == .idle) break;
    } else return error.TestIdleNotPassed;
    try testing.expectEqual(@as(u64, test_idle_odd_ns), idle_elapsed_ns);
}

test "Connect protocol, \"Deadlines and Keepalive\": a Ping leaves at each interval while the idle timeout's checks run" {
    var timing: Timing = .{ .deadline_left_ns = test_deadline_ns, .ping_interval_ns = test_interval_ns, .idle_ns = test_idle_ns, .close_wait_ns = 0 };
    var elapsed_ns: u64 = 0;
    var pings: usize = 0;
    // Bounded: each span takes a check's time at least, and the deadline ends them.
    for (0..test_deadline_ns) |_| {
        const passed = pass_span(&timing, true);
        elapsed_ns += timing.span_ns;
        if (passed == .deadline) break;
        try testing.expect(passed != .idle);
        if (passed == .ping) {
            pings += 1;
            try testing.expectEqual(@as(u64, pings * test_interval_ns), elapsed_ns);
        }
    } else return error.TestDeadlineNotPassed;
    // The deadline passed at its instant, after a Ping at each whole interval before it.
    try testing.expectEqual(@as(u64, test_deadline_ns), elapsed_ns);
    try testing.expectEqual(@as(usize, test_deadline_ns / test_interval_ns), pings);
}

test "decision 35 as amended: an interceptor's time limit ends the call at its instant, after the deadline" {
    const limit_ns = test_interval_ns + test_idle_ns;
    var timing: Timing = .{ .deadline_left_ns = test_deadline_ns, .limit_left_ns = limit_ns, .ping_interval_ns = test_interval_ns, .idle_ns = null, .close_wait_ns = 0 };
    // The Ping's interval comes first, and the time limit loses its span.
    try testing.expectEqual(Timing.Passed.ping, pass_span(&timing, false));
    try testing.expectEqual(@as(?u64, test_idle_ns), timing.limit_left_ns);
    try testing.expectEqual(@as(u64, test_idle_ns), timing.span());
    try testing.expectEqual(Timing.Passed.limit, pass_span(&timing, false));
    try testing.expectEqual(@as(u64, test_deadline_ns - limit_ns), timing.deadline_left_ns);
    // A deadline that passes at the same instant ends the call first.
    var both: Timing = .{ .deadline_left_ns = test_deadline_ns, .limit_left_ns = test_deadline_ns, .ping_interval_ns = null, .idle_ns = null, .close_wait_ns = 0 };
    try testing.expectEqual(Timing.Passed.deadline, pass_span(&both, false));
}
