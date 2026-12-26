//! The calls that wait (decision 63), through colibri's router: a call answers once its row
//! arrived, each way for a call to end stops its handler, and the handler cleans up after it.
const std = @import("std");
const testing = std.testing;
const connect = @import("connect");
const constants = @import("../constants.zig");
const rpc = @import("../connect_colibri.zig");
const support = @import("../pull_test_support.zig");
const waiting = @import("waiting_test_support.zig");
const waiting_calls = @import("waiting_calls.zig");
const Fixture = support.Fixture;

const grpc = "application/grpc+proto";
const look_up = "/test.Waits/LookUp";
const watch = "/test.Waits/Watch";
const guarded = "/test.Waits/Guarded";
const guarded_look_up = "/test.Waits/GuardedLookUp";

/// It is too large for a test's stack.
threadlocal var fixture: Fixture align(@alignOf(Fixture)) = undefined;

fn code(comptime of: connect.Code) []const u8 {
    return std.fmt.comptimePrint("{d}", .{@intFromEnum(of)});
}

fn expect_closed() !void {
    try testing.expectEqual(0, fixture.app.waiting.count());
    try testing.expectEqual(1, fixture.app.finishes);
}

test "a unary handler waits for its row, and answers with it" {
    waiting.start(&fixture);
    fixture.call(look_up, grpc, 7, true);
    try testing.expectEqual(1, fixture.app.work.begun);
    try testing.expectEqual(0, fixture.engine.heads);
    try testing.expectEqual(constants.wait_unary_ns_max_default, fixture.engine.timer_ns.?);
    try testing.expectEqual(constants.wait_unary_ns_max_default, fixture.app.work.deadline_ns);
    // A wake with no answer runs the handler, which goes on waiting.
    try testing.expect(waiting.wake(&fixture));
    fixture.wake();
    try testing.expectEqual(0, fixture.engine.heads);
    fixture.app.work.row = "Ada";
    try testing.expect(waiting.wake(&fixture));
    fixture.wake();
    var notes = fixture.notes();
    try testing.expectEqualStrings("Ada", (try notes.next()).?.text);
    try testing.expectEqualStrings("0", fixture.engine.status());
    // The request's text outlived the callback that read the body.
    try testing.expectEqualStrings("7", fixture.app.work.asked[0..fixture.app.work.asked_len]);
    try testing.expectEqual(0, fixture.engine.cancelled);
    fixture.finish(.sent);
    try expect_closed();
    try testing.expectEqual(null, fixture.app.outcome);
    try testing.expect(!waiting.wake(&fixture));
}

test "a row that is there already answers with no wait" {
    waiting.start(&fixture);
    fixture.app.work.row = "Ada";
    fixture.call(look_up, grpc, 7, true);
    try testing.expect(fixture.engine.ended);
    try testing.expectEqualStrings("0", fixture.engine.status());
    fixture.finish(.sent);
    try expect_closed();
}

test "a handler's kept error reaches the client, and another error keeps its name" {
    for ([_]bool{ true, false }) |is_kept| {
        waiting.start(&fixture);
        fixture.app.work.row = "Ada";
        fixture.app.work.ending = if (is_kept) .fail else .break_off;
        fixture.call(look_up, grpc, 7, true);
        try testing.expectEqualStrings(if (is_kept) code(.not_found) else code(.internal), fixture.engine.status());
        try testing.expect(std.mem.indexOf(u8, fixture.engine.message(), "OutOfRows") == null);
        fixture.finish(.sent);
        try expect_closed();
    }
}

test "a handler's space holds items of each alignment, until it is full" {
    var octets: [support.note_len]u8 align(waiting_calls.memory_alignment) = undefined;
    var entry: waiting_calls.Entry = .{ .storage = &octets };
    const ctx: rpc.Context = .{ .call = undefined, .entry = &entry };
    const text = try ctx.copy("a");
    const numbers = try ctx.reserve(u64, 1);
    numbers[0] = 1;
    try testing.expectEqualStrings("a", text);
    try testing.expectEqual(octets.len - @sizeOf([2]u64), entry.storage.len);
    try testing.expectError(error.NoSpaceLeft, ctx.reserve(u64, entry.storage.len / @sizeOf(u64) + 1));
    try testing.expectError(error.NoSpaceLeft, ctx.reserve(u64, std.math.maxInt(usize)));
    _ = try ctx.reserve(u8, entry.storage.len);
    try testing.expectError(error.NoSpaceLeft, ctx.reserve(u8, 1));
    try testing.expectError(error.NoSpaceLeft, ctx.copy("a"));
    try testing.expectEqual(0, (try ctx.reserve(u8, 0)).len);
}

test "at the deadline the client reads the error, and the handler cleans up after the request" {
    waiting.start(&fixture);
    fixture.call(look_up, grpc, 7, true);
    fixture.pass_timer();
    try testing.expectEqualStrings(code(.deadline_exceeded), fixture.engine.status());
    try testing.expectEqual(1, fixture.app.work.rollbacks);
    // The request's end does not wait for the rollback, and the rollback keeps the call.
    fixture.finish(.sent);
    try testing.expectEqual(1, fixture.app.waiting.count());
    try testing.expect(waiting.wake(&fixture));
    try testing.expectEqual(0, fixture.app.work.ended);
    fixture.app.work.is_rolled_back = true;
    try testing.expect(waiting.wake(&fixture));
    try testing.expect(!fixture.engine.woken);
    try testing.expectEqual(1, fixture.app.work.ended);
    try expect_closed();
    try testing.expectEqual(connect.Code.deadline_exceeded, fixture.app.outcome.?);
}

test "a rollback that ends before the request keeps the call until the request finished" {
    waiting.start(&fixture);
    fixture.call(look_up, grpc, 7, true);
    fixture.pass_timer();
    fixture.app.work.is_rolled_back = true;
    try testing.expect(waiting.wake(&fixture));
    try testing.expectEqual(1, fixture.app.work.ended);
    try testing.expectEqual(1, fixture.app.waiting.count());
    // One more answer runs nothing.
    try testing.expect(waiting.wake(&fixture));
    try testing.expectEqual(1, fixture.app.work.ended);
    fixture.finish(.sent);
    try expect_closed();
}

test "a client that leaves stops the handler, whose row then goes nowhere" {
    waiting.start(&fixture);
    fixture.call(look_up, grpc, 7, true);
    fixture.finish(.{ .cancelled = .peer_reset });
    try testing.expectEqual(connect.Code.canceled, fixture.app.outcome.?);
    try testing.expectEqual(1, fixture.app.work.rollbacks);
    fixture.app.work.row = "Ada";
    fixture.app.work.is_rolled_back = true;
    try testing.expect(waiting.wake(&fixture));
    try testing.expectEqual(0, fixture.engine.heads);
    // The handler read its request once the client was gone.
    try testing.expectEqualStrings("7", fixture.app.work.asked[0..fixture.app.work.asked_len]);
    try expect_closed();
}

test "a call that cleans up keeps its request while the next one takes colibri's entry" {
    waiting.start(&fixture);
    fixture.call(look_up, grpc, 7, true);
    const first = fixture.app.work.token;
    fixture.finish(.{ .cancelled = .peer_reset });
    fixture.call(look_up, grpc, 8, true);
    try testing.expectEqual(2, fixture.app.waiting.count());
    fixture.app.work.is_rolled_back = true;
    try testing.expect(waiting.wake_token(&fixture, first));
    try testing.expectEqualStrings("7", fixture.app.work.asked[0..fixture.app.work.asked_len]);
    try testing.expectEqual(1, fixture.app.waiting.count());
    try testing.expect(!waiting.wake_token(&fixture, first));
    fixture.app.work.row = "Ada";
    try testing.expect(waiting.wake(&fixture));
    fixture.wake();
    try testing.expectEqualStrings("8", fixture.app.work.asked[0..fixture.app.work.asked_len]);
    try testing.expectEqualStrings("0", fixture.engine.status());
    fixture.finish(.sent);
    try testing.expectEqual(0, fixture.app.waiting.count());
}

test "a client that leaves before its body arrived whole ends a call that never started" {
    waiting.start(&fixture);
    fixture.open(look_up, grpc);
    try testing.expectEqual(1, fixture.app.waiting.count());
    fixture.finish(.{ .cancelled = .peer_reset });
    try testing.expectEqual(0, fixture.app.waiting.count());
    try testing.expectEqual(0, fixture.app.finishes);
    try testing.expectEqual(0, fixture.app.work.begun);
}

test "a request past the pool gets 503, and one that the route refuses gives its call back" {
    waiting.start(&fixture);
    for (0..support.waiting_calls_max) |_| _ = fixture.app.waiting.open(.none, 0).?;
    fixture.call(look_up, grpc, 7, true);
    try testing.expect(fixture.engine.ended);
    try testing.expectEqual(0, fixture.app.work.begun);
    fixture.finish(.sent);
    try testing.expectEqual(support.waiting_calls_max, fixture.app.waiting.count());

    waiting.start(&fixture);
    fixture.call(look_up, "text/plain", 7, true);
    try testing.expect(fixture.engine.ended);
    fixture.finish(.sent);
    try testing.expectEqual(0, fixture.app.waiting.count());
}

test "a server stream holds its handler back while the client reads slowly" {
    waiting.start(&fixture);
    fixture.engine.window = 0;
    const total = 40;
    fixture.call(watch, grpc, total, true);
    try testing.expectEqual(constants.wait_stream_ns_max_default, fixture.engine.timer_ns.?);
    try testing.expect(fixture.app.work.messages < total);
    try fixture.drain(support.note_len);
    try testing.expectEqual(total, fixture.app.work.messages);
    var notes = fixture.notes();
    try notes.expect_count(total);
    try testing.expect(notes.at_end());
    try testing.expectEqualStrings("0", fixture.engine.status());
    fixture.finish(.sent);
    try expect_closed();
    try testing.expectEqual(total, fixture.app.sent);
}

test "a stream that passes its deadline ends after the messages that it sent" {
    waiting.start(&fixture);
    fixture.engine.window = 0;
    fixture.call(watch, grpc, 40, true);
    const sent = fixture.app.work.messages;
    fixture.pass_timer();
    try testing.expectEqual(1, fixture.app.work.ended);
    try fixture.drain(support.note_len);
    var notes = fixture.notes();
    // The message that waited for space was written before the stop, so it goes out too.
    try notes.expect_count(sent + 1);
    try testing.expect(notes.at_end());
    try testing.expectEqualStrings(code(.deadline_exceeded), fixture.engine.status());
    fixture.finish(.sent);
    try expect_closed();
}

test "an interceptor waits before a handler that waits, or one that does not" {
    for ([_][]const u8{ guarded, guarded_look_up }) |path| {
        waiting.start(&fixture);
        fixture.app.work.row = "7";
        fixture.call(path, grpc, 7, true);
        try testing.expectEqual(0, fixture.engine.heads);
        try testing.expectEqual(0, fixture.app.work.begun);
        fixture.app.work.session = .good;
        try testing.expect(waiting.wake(&fixture));
        fixture.wake();
        try testing.expectEqual(1, fixture.app.work.sessions);
        var notes = fixture.notes();
        try testing.expectEqualStrings("7", (try notes.next()).?.text);
        fixture.finish(.sent);
        try expect_closed();
    }
}

test "an interceptor that waits refuses the call, and its handler never runs" {
    waiting.start(&fixture);
    fixture.call(guarded_look_up, grpc, 7, true);
    fixture.app.work.session = .bad;
    try testing.expect(waiting.wake(&fixture));
    fixture.wake();
    try testing.expectEqualStrings(code(.unauthenticated), fixture.engine.status());
    try testing.expectEqual(0, fixture.app.work.begun);
    fixture.finish(.sent);
    try expect_closed();
}

test "a deadline that passes in an interceptor ends the call there" {
    waiting.start(&fixture);
    fixture.call(guarded_look_up, grpc, 7, true);
    fixture.pass_timer();
    try testing.expectEqualStrings(code(.deadline_exceeded), fixture.engine.status());
    try testing.expectEqual(0, fixture.app.work.begun);
    fixture.finish(.sent);
    try expect_closed();
}

test "a time limit that an interceptor left shortens the call, and its error ends it" {
    waiting.start(&fixture);
    const span_ns = 1000;
    fixture.app.time_limit_ns = span_ns;
    fixture.app.work.session = .good;
    fixture.call(guarded_look_up, grpc, 7, true);
    try testing.expectEqual(span_ns, fixture.engine.timer_ns.?);
    try testing.expectEqual(span_ns, fixture.app.work.deadline_ns);
    fixture.pass_timer();
    try testing.expectEqualStrings(code(.unauthenticated), fixture.engine.status());
}

test "a malformed request reaches the interceptors, and no handler" {
    waiting.start(&fixture);
    fixture.app.work.row = "Ada";
    fixture.app.work.session = .good;
    fixture.open(guarded_look_up, grpc);
    fixture.send_octets(&.{ 0, 0, 0, 0, 1, 0xff }, true);
    try testing.expectEqualStrings(code(.invalid_argument), fixture.engine.status());
    try testing.expectEqual(1, fixture.app.work.sessions);
    try testing.expectEqual(0, fixture.app.work.begun);
    fixture.finish(.sent);
    try expect_closed();
}
