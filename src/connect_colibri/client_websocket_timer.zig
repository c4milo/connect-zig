//! The timer of a client call over WebSocket (decision 61 as amended on 2026-12-20): the Ping
//! frames that it writes at an interval, and the idle timeout that ends a call whose server sends
//! nothing (Connect protocol, "Deadlines and Keepalive"). Both are off by default.
//!
//! The call reads no clock (CLAUDE.md, non-negotiable 4). It asks for one timer, as a route of
//! colibri does (colibri decision 192): `timer_ns` names the span after which the call wants
//! `on_timer`, and the call adds up the spans that passed. The program arms its own timer with
//! the span from the `headers` event on, and again after each `on_timer`.
const std = @import("std");
const assert = std.debug.assert;
const connect = @import("connect");
const send_file = @import("client_websocket_send.zig");
const receive_file = @import("client_websocket_receive.zig");
const constants = @import("constants.zig");

/// What a call keeps of its timer.
pub const Timing = struct {
    /// The span that the call asked for last, or null when it wants no `on_timer`.
    span_ns: ?u64 = null,
    /// The time left until the next Ping.
    ping_left_ns: u64 = 0,
    /// The server's idle time: the spans that passed since the last one in which an octet of its
    /// arrived.
    idle_elapsed_ns: u64 = 0,
    /// An octet of the server's arrived in the span that runs.
    received: bool = false,
    /// A Ping waits for space in the request buffer.
    ping_pending: bool = false,
};

/// statuscodes.md, UNAVAILABLE; Connect protocol, "Deadlines and Keepalive": a client whose idle
/// timeout passed fails the RPC with `unavailable`.
const silent_server: connect.RpcError = .{ .code = .unavailable, .message = "the server sent nothing for the call's idle timeout" };

/// Starts the timer at the 101 that opens the tunnel.
pub fn start(call: anytype) void {
    const timing = &call.tunnel.timing;
    timing.* = .{ .ping_left_ns = call.tunnel_options.ping_interval_ns orelse 0 };
    timing.span_ns = next_span(call);
}

/// The span after which the call wants `on_timer`, or null while the tunnel is not open.
pub fn timer_ns(call: anytype) ?u64 {
    if (call.tunnel.phase != .open) return null;
    return call.tunnel.timing.span_ns;
}

/// Octets of the server's arrived.
pub fn on_receive(call: anytype) void {
    call.tunnel.timing.received = true;
}

/// The span that `timer_ns` named passed. The call counts the server's idle time, writes the Ping
/// that falls due, or ends the call whose server was silent for its idle timeout.
pub fn on_timer(call: anytype) void {
    const span = timer_ns(call) orelse return;
    const timing = &call.tunnel.timing;
    // Connect protocol, "Deadlines and Keepalive": a frame of any kind, a PONG included, keeps
    // the connection alive. The call counts a span with any octet of the server's. A call that
    // waits for space reads nothing, and counts no idle time either.
    timing.idle_elapsed_ns = if (timing.received or call.tunnel.hold.waiting) 0 else timing.idle_elapsed_ns + span;
    timing.received = false;
    if (call.tunnel_options.idle_ns) |idle_ns| {
        // Connect protocol, "Deadlines and Keepalive": if no frame arrives within the idle
        // timeout, a client fails the RPC with `unavailable` and closes with 3102.
        if (timing.idle_elapsed_ns >= idle_ns) return time_out(call);
    }
    count_ping(call, span);
    timing.span_ns = next_span(call);
    // The Ping leaves with the frames that wait.
    if (timing.ping_pending) send_file.pump(call) catch {};
}

/// Counts `span` toward the next Ping, which falls due at the end of its interval.
fn count_ping(call: anytype, span: u64) void {
    const interval = call.tunnel_options.ping_interval_ns orelse return;
    const timing = &call.tunnel.timing;
    // `next_span` asks for no span past the next Ping.
    assert(span <= timing.ping_left_ns);
    timing.ping_left_ns -= span;
    if (timing.ping_left_ns > 0) return;
    timing.ping_pending = true;
    timing.ping_left_ns = interval;
}

/// The next span: to the next Ping, or to the next count of the server's idle time, whichever
/// comes first. Null with neither.
fn next_span(call: anytype) ?u64 {
    const timing = &call.tunnel.timing;
    var span: ?u64 = if (call.tunnel_options.ping_interval_ns != null) timing.ping_left_ns else null;
    if (call.tunnel_options.idle_ns) |idle_ns| {
        // `on_timer` ended the call whose idle time reached the timeout.
        assert(timing.idle_elapsed_ns < idle_ns);
        // The last span of an idle time ends at the timeout itself.
        const step = @min(idle_step(idle_ns), idle_ns - timing.idle_elapsed_ns);
        span = if (span) |to_ping| @min(to_ping, step) else step;
    }
    return span;
}

/// A span that counts the server's idle time: the timeout over `websocket_idle_spans`, rounded up.
fn idle_step(idle_ns: u64) u64 {
    const spans = constants.websocket_idle_spans;
    return idle_ns / spans + @intFromBool(idle_ns % spans != 0);
}

/// The server sent nothing for the idle timeout: the call fails and closes, and `timer_ns` then
/// names no span.
fn time_out(call: anytype) void {
    // `on_timer` counts no idle time while the call waits for space, so it holds no piece.
    assert(!call.tunnel.hold.waiting);
    receive_file.fail(call, silent_server);
    send_file.close(call, .client_error, "");
}
