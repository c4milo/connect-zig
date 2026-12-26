//! The timer of a `ClientWebSocketCall` (decision 61 as amended on 2026-12-20; Connect protocol,
//! "Deadlines and Keepalive"): the Ping frames of its interval, and the idle timeout that ends a
//! call whose server sends nothing. The tests call `on_timer` as a program does when the span
//! that `timer_ns` named passed.
const std = @import("std");
const testing = std.testing;
const connect = @import("connect");
const websocket = @import("colibri").websocket;
const rpc = @import("connect_colibri.zig");
const support = @import("client_websocket_test_support.zig");

const Chat = support.Fixture(support.chat);
const Note = support.Note;

const second = connect.constants.protocol.nanos_per_second;
const client_error: websocket.CloseCode = @enumFromInt(@intFromEnum(connect.websocket.CloseCode.client_error));
/// The first octet of a whole Pong frame: FIN and the opcode (RFC 6455 §5.2).
const whole_pong = 0x8a;

/// A chat whose handshake the server answered, and whose M frame the pool gave back.
fn opened(fixture: *Chat) !void {
    try fixture.start(&.{});
    try testing.expect(fixture.call.timer_ns() == null);
    fixture.open();
    try fixture.taken();
    _ = try fixture.read_sent();
}

/// The span the call asks for is `span_ns`, and passes: the program calls `on_timer`.
fn pass(fixture: *Chat, span_ns: u64) !void {
    try testing.expectEqual(span_ns, fixture.call.timer_ns().?);
    fixture.call.on_timer();
}

/// The call failed with `unavailable`, closed with 3102, and asks for no timer more.
fn expect_timed_out(fixture: *Chat) !void {
    const frames = try fixture.read_sent();
    try testing.expectEqual(@as(usize, 1), frames.len);
    try testing.expectEqual(client_error, frames[0].code.?);
    try testing.expect(fixture.call.timer_ns() == null);
    var response = fixture.call.read(fixture.storage());
    try testing.expect(try response.next(Note) == null);
    try testing.expectEqual(connect.Code.unavailable, response.failure.?.code);
    try testing.expect(std.mem.indexOf(u8, response.failure.?.message, "idle timeout") != null);
}

test "a call takes a route's Ping interval and idle timeout by default" {
    // The owner ruled a route's defaults for a client on 2026-12-20 (decision 61 as amended).
    const defaults: rpc.ClientWebSocketOptions = .{};
    try testing.expectEqual(30 * second, defaults.ping_interval_ns.?);
    try testing.expectEqual(90 * second, defaults.idle_ns.?);
    try testing.expect(defaults.deflate == null);
    var fixture: Chat = .{};
    try opened(&fixture);
    // The idle timeout's span, a quarter of 90 seconds, comes before the first Ping's.
    try pass(&fixture, 90 * second / 4);
}

test "a call with no Ping interval and no idle timeout asks for no timer" {
    var fixture: Chat = .{ .tunnel_options = .{ .ping_interval_ns = null, .idle_ns = null } };
    try opened(&fixture);
    try testing.expect(fixture.call.timer_ns() == null);
    fixture.call.on_timer();
    try testing.expectEqual(@as(usize, 0), (try fixture.read_sent()).len);
}

test "the call writes a masked Ping with no payload at each interval" {
    const interval = 10 * second;
    var fixture: Chat = .{ .tunnel_options = .{ .ping_interval_ns = interval, .idle_ns = null } };
    try opened(&fixture);
    for (0..2) |_| {
        try pass(&fixture, interval);
        // The server's connection fails at a frame of the client's with no mask (RFC 6455
        // §5.1). Connect protocol, "Deadlines and Keepalive": no application data in PING.
        const frames = try fixture.read_sent();
        try testing.expectEqual(@as(usize, 1), frames.len);
        try testing.expect(frames[0].kind == .ping);
        try testing.expectEqualStrings("", frames[0].payload);
        try fixture.taken();
    }
}

test "the idle timeout ends a silent call with unavailable and 3102 when it passed" {
    const idle = 8 * second;
    var fixture: Chat = .{ .tunnel_options = .{ .ping_interval_ns = null, .idle_ns = idle } };
    try opened(&fixture);
    // The call counts the idle time in spans of a quarter of the timeout.
    for (0..3) |_| try pass(&fixture, idle / 4);
    try testing.expectEqual(@as(usize, 0), (try fixture.read_sent()).len);
    try pass(&fixture, idle / 4);
    try expect_timed_out(&fixture);
    fixture.call.on_timer();
    try testing.expectEqual(@as(usize, 0), (try fixture.read_sent()).len);
}

test "an octet of the server's in a span starts the idle time again" {
    const idle = 8 * second;
    var fixture: Chat = .{ .tunnel_options = .{ .ping_interval_ns = null, .idle_ns = idle } };
    try opened(&fixture);
    for (0..3) |_| try pass(&fixture, idle / 4);
    // Connect protocol, "Deadlines and Keepalive": a PONG counts as a received frame.
    fixture.frame(.pong, "");
    try pass(&fixture, idle / 4);
    for (0..3) |_| try pass(&fixture, idle / 4);
    try testing.expectEqual(@as(usize, 0), (try fixture.read_sent()).len);
    try pass(&fixture, idle / 4);
    try expect_timed_out(&fixture);
}

test "an idle timeout that its spans do not divide ends when it passed" {
    const idle = 10;
    var fixture: Chat = .{ .tunnel_options = .{ .ping_interval_ns = null, .idle_ns = idle } };
    try opened(&fixture);
    // A quarter of 10 ns, rounded up, three times, and the last nanosecond.
    const quarter = 3;
    for (0..3) |_| try pass(&fixture, quarter);
    try testing.expectEqual(@as(usize, 0), (try fixture.read_sent()).len);
    try pass(&fixture, idle - 3 * quarter);
    try expect_timed_out(&fixture);
}

test "a Ping interval and an idle timeout share one timer" {
    var fixture: Chat = .{ .tunnel_options = .{ .ping_interval_ns = 3 * second, .idle_ns = 8 * second } };
    try opened(&fixture);
    // Each span ends at the next Ping or the next count of the idle time, whichever comes first:
    // Pings at 3 s and 6 s, and the timeout at 8 s. The client's own Pings count no octet of
    // the server's.
    const spans = [_]u64{ 2 * second, second, 2 * second, second };
    const pings = [_]bool{ false, true, false, true };
    for (spans, pings) |span, ping| {
        try pass(&fixture, span);
        try testing.expectEqual(@as(usize, @intFromBool(ping)), (try fixture.read_sent()).len);
        if (ping) try fixture.taken();
    }
    try pass(&fixture, 2 * second);
    try expect_timed_out(&fixture);
}

test "a call that waits for space in its response buffer counts no idle time" {
    const idle = 8 * second;
    var fixture: Chat = .{ .tunnel_options = .{ .ping_interval_ns = null, .idle_ns = idle } };
    try opened(&fixture);
    var texts: [support.inbox_len]u8 = @splat(0);
    fixture.metadata_arrives();
    const longest = "n" ** (support.message_len_max - 2);
    for (0..2) |_| fixture.note_arrives(longest);
    fixture.note_arrives("n" ** 20);
    try testing.expect(fixture.holding);
    for (0..8) |_| try pass(&fixture, idle / 4);
    try testing.expectEqual(@as(usize, 0), (try fixture.read_sent()).len);
    _ = try fixture.read_notes(&texts);
    try testing.expect(fixture.read_on());
    try testing.expectEqualStrings("n" ** 20, try fixture.read_notes(&texts));
}

test "a Ping that the request buffer has no space for leaves between a message's fragments" {
    const interval = 10 * second;
    var fixture: Chat = .{ .tunnel_options = .{ .ping_interval_ns = interval, .idle_ns = null } };
    try opened(&fixture);
    // The message's first frame fills the request buffer, which the pool holds.
    const text = "p" ** (support.request_len - support.note_prefix_len);
    var sender = fixture.call.sender();
    try sender.send(&.{ .text = text });
    try pass(&fixture, interval);
    try testing.expectEqual(@as(usize, 0), (try fixture.read_sent()).len);
    // RFC 6455 §5.4: a control frame may go between the fragments of a message.
    try fixture.taken();
    const frames = try fixture.read_sent();
    try testing.expectEqual(@as(usize, 2), frames.len);
    try testing.expect(frames[0].kind == .ping);
    try testing.expect(frames[1].kind == .binary);
    try testing.expectEqual(support.note_prefix_len + text.len, frames[1].payload.len);
}

test "the timer stops once the call closed" {
    const interval = 10 * second;
    var fixture: Chat = .{ .tunnel_options = .{ .ping_interval_ns = interval, .idle_ns = interval } };
    try opened(&fixture);
    try testing.expect(fixture.call.timer_ns() != null);
    fixture.metadata_arrives();
    fixture.frame(.text, "S{}");
    // The call closed with 1000 at the S message.
    const frames = try fixture.read_sent();
    try testing.expectEqual(@as(usize, 1), frames.len);
    try testing.expectEqual(websocket.CloseCode.normal, frames[0].code.?);
    try testing.expect(fixture.call.timer_ns() == null);
    fixture.call.on_timer();
    try testing.expectEqual(@as(usize, 0), (try fixture.read_sent()).len);
}
