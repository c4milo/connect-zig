//! How a route ends a call: with an error, at the call's time limit, or once its request ended.
const std = @import("std");
const assert = std.debug.assert;
const connect = @import("connect");
const server = @import("colibri").server;
const call_file = @import("call.zig");
const pull = @import("pull.zig");
const request_end = @import("request_end.zig");

/// Ends the call at its time limit, with the limit's error: the time that an interceptor's `on_call`
/// left it, or the longest that a stream waits once its request ended (`pull.zig`). A call that
/// ended first waits for space to write its end, and the timer changes nothing (decision 35 as
/// amended on 2026-12-20).
pub fn at_time_limit(comptime I: type, app: anytype, ctx: *server.RequestContext, state: anytype, response: *server.Response) !void {
    // The route sets a timer only once `on_call` let the call in, and with a time limit.
    assert(state.started);
    const limit = state.call.time_limit.?;
    if (state.call.stage == .finished) return;
    state.call.response = response;
    state.call.context = ctx;
    return stop(I, app, state, limit.failure);
}

/// Gives a stream whose request ended, and whose handler answered `.wait`, a time limit (decision 33
/// as amended on 2026-12-27). colibri cancels a response that waits with no timer once its request
/// ended (colibri decisions 127 and 199).
pub fn limit_wait(call: *call_file.Call, longest_ns: u64) void {
    const run_ns = call.context.now_ns() -| call.started_ns;
    const limit = shorter_limit(call.time_limit, run_ns, longest_ns, call.timeout_ns()) orelse return;
    call.time_limit = limit;
    call.response.set_timer(limit.span_ns -| run_ns);
}

/// The limit that takes the place of `held` for a call that ran for `run_ns`, or null when `held` ends
/// the call no later. The client's timeout counts from the call's start, and `longest_ns` from now. A
/// limit that an earlier wait set ends the call before a new one would, so it stays.
fn shorter_limit(held: ?call_file.TimeLimit, run_ns: u64, longest_ns: u64, timeout_ns: ?u64) ?call_file.TimeLimit {
    const longest_span_ns = run_ns +| longest_ns;
    const span_ns = @min(timeout_ns orelse longest_span_ns, longest_span_ns);
    if (held) |limit| if (limit.span_ns <= span_ns) return null;
    // statuscodes.md, DEADLINE_EXCEEDED: the deadline expired before the call completed.
    return .{ .span_ns = span_ns, .failure = .{ .code = .deadline_exceeded, .message = "the stream passed its deadline" } };
}

/// Ends the call with `failure`. A route with `next` may hold a message, and may have no space
/// for the end, so its stream writes the end (`pull.end`).
pub fn stop(comptime I: type, app: anytype, state: anytype, failure: connect.RpcError) !void {
    state.done = true;
    if (comptime @TypeOf(state.*).pulls) return pull.end(I, app, &state.call, &state.outgoing, failure);
    return call_file.finish(&state.call, I.on_finish(app, &state.call, failure));
}

/// Runs the interceptors' `on_finish` for a call whose request ended before the route ended
/// the call, when their `on_call` ran. Each end of a call that the route writes runs `on_finish`
/// first, so `on_finish` runs once for each call. No end leaves, so the outcome that `on_finish`
/// returns, and a trailer that it adds, are dropped. The protocols name no such call: connect-zig
/// runs it so that an interceptor sees how each call that it let in ended, as the WebSocket
/// route does (decision 60 as amended on 2026-12-20).
pub fn finish_unended(comptime I: type, app: anytype, state: anytype, result: server.Result) void {
    // A request that the route refused at its head has no call, and the call of one whose
    // `on_call` did not run has no interceptor that let it in.
    if (!state.started) return;
    if (state.call.stage == .finished) return;
    assert(state.call.stage == .running);
    _ = I.on_finish(app, &state.call, request_end.unended_failure(result));
}

test "decision 33: a stream that waits ends at the earliest of its limits, which no later wait moves" {
    const testing = std.testing;
    try testing.expectEqual(110, shorter_limit(null, 10, 100, null).?.span_ns);
    // The client's timeout counts from the start of the call, and may have passed.
    try testing.expectEqual(30, shorter_limit(null, 10, 100, 30).?.span_ns);
    try testing.expectEqual(30, shorter_limit(null, 40, 100, 30).?.span_ns);
    try testing.expectEqual(110, shorter_limit(null, 10, 100, 500).?.span_ns);
    // The limit of an interceptor stays when it is the shorter one.
    const held: call_file.TimeLimit = .{ .span_ns = 50, .failure = .{ .code = .unauthenticated } };
    try testing.expectEqual(null, shorter_limit(held, 10, 100, null));
    try testing.expectEqual(30, shorter_limit(held, 10, 100, 30).?.span_ns);
    // A second wait keeps the limit of the first.
    const first = shorter_limit(null, 10, 100, null).?;
    try testing.expectEqual(null, shorter_limit(first, 60, 100, null));
    try testing.expectEqual(std.math.maxInt(u64), shorter_limit(null, 10, std.math.maxInt(u64), null).?.span_ns);
}
