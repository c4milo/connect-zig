//! The tests of the time that an interceptor's `on_call` leaves a POST stream
//! (`Context.end_after`, decision 35 as amended on 2026-12-20): the request's one timer ends the
//! stream there with the interceptor's error, in its end-of-stream message or its trailers, in
//! Connect, gRPC, and gRPC-Web, through colibri's router and the engine of
//! `pull_test_support.zig`. Test-only.
const std = @import("std");
const testing = std.testing;
const connect = @import("connect");
const support = @import("pull_test_support.zig");
const streams = @import("route_test_support.zig");

const Fixture = support.Fixture;
const fixture_of = streams.fixture_of;
const shapes = streams.shapes;
const content_types = streams.content_types;
const notes_long = streams.notes_long;
/// A test's time limit.
const limit_s = 3;
const limit_ns = limit_s * connect.constants.protocol.nanos_per_second;
/// The envelopes of a response a test reads, at most: more than its notes and its end.
const envelopes_max = notes_long + 1;
/// The notes of a server stream after which an end that holds `support.message_long` finds no
/// space in the response memory.
const notes_filling = 4;

/// Requires the stream to end with the interceptor's error once the engine takes each octet,
/// and the interceptors to have seen that error once.
fn expect_time_is_up(fixture: *Fixture, content_type: []const u8) !void {
    try fixture.drain(support.response_bytes);
    try testing.expectEqual(@as(usize, 1), fixture.app.finishes);
    try testing.expectEqual(@as(?connect.Code, .unauthenticated), fixture.app.outcome);
    try testing.expectEqual(@as(usize, 0), fixture.engine.cancelled);
    if (std.mem.eql(u8, content_type, "application/grpc+proto")) {
        // gRPC PROTOCOL-HTTP2.md, "Responses": the status goes in the trailers; statuscodes.md:
        // UNAUTHENTICATED is 16.
        try testing.expectEqualStrings("16", fixture.engine.status());
        try testing.expectEqualStrings("time is up", fixture.engine.message());
        return;
    }
    const end = try last_envelope(fixture);
    if (std.mem.eql(u8, content_type, "application/connect+proto")) {
        // Connect protocol, "Streaming-Response": the end-stream message holds the error.
        try testing.expect(end.flags.end_stream);
        try testing.expectEqualStrings("{\"error\":{\"code\":\"unauthenticated\",\"message\":\"time is up\"}}", end.payload);
        return;
    }
    // PROTOCOL-WEB.md, "Message framing": the trailers are the body's last frame.
    try testing.expect(end.flags.trailers);
    try testing.expectEqualStrings("grpc-status: 16\r\ngrpc-message: time is up\r\n", end.payload);
}

/// The body's last envelope, after the notes before it.
fn last_envelope(fixture: *Fixture) !connect.Envelope {
    var notes = fixture.notes();
    var last: ?connect.Envelope = null;
    // Bounded: a test's response holds fewer envelopes.
    for (0..envelopes_max) |_| {
        last = (try notes.reader.next()) orelse break;
    }
    try testing.expect(notes.at_end());
    return last orelse error.TestExpectedEnd;
}

test "decision 35 as amended: a time limit that on_call sets ends a POST stream at its instant, with the interceptor's error" {
    for (shapes) |shape| for (content_types) |content_type| {
        var fixture = fixture_of(.{ .time_limit_ns = limit_ns });
        // The engine takes no octet, so a stream of `notes_long` notes waits for space. A
        // server stream's call starts once its request ended, and every other with its first
        // note.
        fixture.call(shape.path, content_type, notes_long, shape.whole_request);
        try testing.expectEqual(@as(?u64, limit_ns), fixture.engine.timer_ns);
        try testing.expectEqual(@as(usize, 1), fixture.engine.timers);
        try testing.expectEqual(@as(usize, 0), fixture.app.finishes);
        fixture.pass_timer();
        try expect_time_is_up(&fixture, content_type);
        // A request that ends after the call ended reaches no interceptor.
        fixture.finish(.sent);
        try testing.expectEqual(@as(usize, 1), fixture.app.finishes);
    };
}

test "decision 35 as amended: a POST stream whose end waits for space ignores its timer" {
    for (content_types) |content_type| {
        var fixture = fixture_of(.{ .time_limit_ns = limit_ns, .fail_after = notes_filling, .fail_message = support.message_long });
        fixture.call("/test.Svc/Count", content_type, notes_long, true);
        // The handler failed after the notes that leave no space for its end, so the call ended,
        // and its end waits for space.
        try testing.expectEqual(@as(usize, 1), fixture.app.finishes);
        try testing.expectEqual(@as(?connect.Code, .aborted), fixture.app.outcome);
        fixture.pass_timer();
        try fixture.drain(support.response_bytes);
        try testing.expectEqual(@as(usize, 1), fixture.app.finishes);
        try testing.expectEqual(@as(?connect.Code, .aborted), fixture.app.outcome);
        var notes = fixture.notes();
        try notes.expect_count(notes_filling);
    }
}

test "decision 35 as amended: a refused call, a function handler, and a call that ends first set no timer that ends them" {
    for (content_types) |content_type| {
        // `on_call` set a time limit, then refused the call.
        var refused = fixture_of(.{ .time_limit_ns = limit_ns, .refuse_call = true });
        refused.call("/test.Svc/Chat", content_type, 1, false);
        try testing.expectEqual(@as(usize, 0), refused.engine.timers);
        // A function handler's call ends in the callback of its `on_call`.
        var whole = fixture_of(.{ .time_limit_ns = limit_ns });
        whole.call("/test.Fn/Count", content_type, 1, true);
        try testing.expectEqual(@as(usize, 0), whole.engine.timers);
        try testing.expectEqual(@as(usize, 1), whole.app.finishes);
        try testing.expectEqual(@as(?connect.Code, null), whole.app.outcome);
        // A client stream that ends with its request.
        var gathered = fixture_of(.{ .time_limit_ns = limit_ns });
        gathered.call("/test.Svc/Gather", content_type, 1, true);
        try gathered.drain(support.response_bytes);
        try testing.expectEqual(@as(usize, 1), gathered.app.finishes);
        try testing.expectEqual(@as(?connect.Code, null), gathered.app.outcome);
    }
}
