//! The room of a `ClientWebSocketCall`'s buffers (decision 61): a response buffer that is nearly
//! full, a message whose pieces the program reads between, a refusal's body longer than the
//! buffer, and a piece of the tunnel longer than the call's input.
const std = @import("std");
const testing = std.testing;
const connect = @import("connect");
const websocket = @import("colibri").websocket;
const support = @import("client_websocket_test_support.zig");
const constants = @import("constants.zig");

const Chat = support.Fixture(support.chat);
const Note = support.Note;

const prefix_len = connect.constants.protocol.envelope_prefix_len;
const texts_len = 64;
/// The first octet of a whole frame: FIN and the opcode (RFC 6455 §5.2).
const whole_text = 0x81;
const whole_binary = 0x82;
const whole_ping = 0x89;
const whole_pong = 0x8a;

/// A chat whose handshake the server answered, and whose M frame the pool gave back.
fn opened(fixture: *Chat) !void {
    try fixture.start(&.{});
    fixture.open();
    try fixture.taken();
    _ = try fixture.read_sent();
    fixture.metadata_arrives();
}

test "envelopes that leave less than a prefix's room leave the next message none" {
    var fixture: Chat = .{};
    try opened(&fixture);
    var texts: [support.inbox_len]u8 = @splat(0);
    // Two messages of the longest payload, and a third that leaves two octets of the buffer:
    // fewer than the room that the next message's marker takes.
    const longest = "n" ** (support.message_len_max - 2);
    const left = 2;
    const third_len = support.inbox_len - 2 * (prefix_len + support.message_len_max) - left;
    const third = "n" ** (third_len - prefix_len - 2);
    fixture.note_arrives(longest);
    fixture.note_arrives(longest);
    fixture.note_arrives(third);
    try testing.expectEqual(@as(usize, 0), (try fixture.read_sent()).len);
    fixture.note_arrives("n");
    // Connect protocol, "Compression and Size Limits": `resource_exhausted`, and 1009.
    const frames = try fixture.read_sent();
    try testing.expectEqual(@as(usize, 1), frames.len);
    try testing.expectEqual(websocket.CloseCode.message_too_big, frames[0].code.?);
    // The messages that arrived whole stay readable.
    try testing.expectEqualStrings(longest ++ longest ++ third, try fixture.read_notes(&texts));
    var response = fixture.call.read(fixture.storage());
    try testing.expect(try response.next(Note) == null);
    try testing.expectEqual(connect.Code.resource_exhausted, response.failure.?.code);
}

test "a message that pieces split stays whole when the program reads between them" {
    var fixture: Chat = .{};
    try opened(&fixture);
    var texts: [texts_len]u8 = @splat(0);
    var wire: [texts_len]u8 = @splat(0);
    fixture.note_arrives("a");
    // The first octets of a second message arrive, and the program reads the first one.
    const second = support.write_frame(&wire, whole_binary, &.{ 'B', 0x0a, 3, 'b', 'c', 'd' });
    const cut = 5;
    fixture.arrive(second[0..cut]);
    try testing.expectEqualStrings("a", try fixture.read_notes(&texts));
    // The buffer starts over at what the program has not read: the message being read.
    fixture.arrive(second[cut..]);
    try testing.expectEqualStrings("bcd", try fixture.read_notes(&texts));
    fixture.note_arrives("e");
    try testing.expectEqualStrings("e", try fixture.read_notes(&texts));
}

test "a frame whose header a piece cuts is read once its rest arrived" {
    var fixture: Chat = .{};
    try opened(&fixture);
    var texts: [texts_len]u8 = @splat(0);
    var wire: [texts_len]u8 = @splat(0);
    // A message's frame of one octet less than a piece, and a Ping: the first piece ends after
    // the first octet of the Ping's header, which waits in the call's input for the second.
    var len = support.write_frame(&wire, whole_binary, &.{ 'B', 0x0a, 1, 'a' }).len;
    try testing.expectEqual(support.piece_len - 1, len);
    len += support.write_frame(wire[len..], whole_ping, "hi").len;
    fixture.arrive(wire[0..len]);
    try testing.expectEqualStrings("a", try fixture.read_notes(&texts));
    const frames = try fixture.read_sent();
    try testing.expectEqual(@as(usize, 1), frames.len);
    try testing.expect(frames[0].kind == .pong);
    try testing.expectEqualStrings("hi", frames[0].payload);
}

test "a refusal's body longer than the response buffer is cut, and the status gives the code" {
    var fixture: Chat = .{};
    try fixture.start(&.{});
    const unavailable = 503;
    fixture.answer(@enumFromInt(unavailable), &.{});
    fixture.arrive("x" ** (support.inbox_len + texts_len));
    // Connect protocol, "Handshake Failures and In-Band Rejections": with no Connect error in
    // the body, the client infers the code from the HTTP status.
    var response = fixture.call.read(fixture.storage());
    try testing.expect(try response.next(Note) == null);
    try testing.expectEqual(connect.Code.unavailable, response.failure.?.code);
}

test "a piece longer than the call's input is read in parts, and dropped once the call closed" {
    var fixture: Chat = .{};
    try opened(&fixture);
    // One piece of the tunnel: the S message, then more frames than the input holds.
    const late = "l" ** 100;
    const late_frames = constants.websocket_input_bytes / late.len + 1;
    var octets: [2 * constants.websocket_input_bytes]u8 = @splat(0);
    var piece: [2 * constants.websocket_input_bytes]u8 = @splat(0);
    var len = support.write_frame(&octets, whole_text, "S{}").len;
    for (0..late_frames) |_| len += support.write_frame(octets[len..], whole_binary, late).len;
    try testing.expect(len > constants.websocket_input_bytes);
    fixture.call.response.body = &piece;
    fixture.arrive(octets[0..len]);
    // Connect protocol, "Message Ordering and Cardinality": a client discards a message after
    // S. The call closed with 1000 at S.
    const frames = try fixture.read_sent();
    try testing.expectEqual(@as(usize, 1), frames.len);
    try testing.expectEqual(websocket.CloseCode.normal, frames[0].code.?);
    var response = fixture.call.read(fixture.storage());
    try testing.expect(try response.next(Note) == null);
    try testing.expect(response.failure == null);
}

test "a piece longer than the call's input reads whole while the call runs" {
    var fixture: Chat = .{};
    try opened(&fixture);
    var texts: [texts_len]u8 = @splat(0);
    // More Pong frames than the input holds, and then a message, all in one piece. RFC 6455
    // §5.5.3: a Pong that answers no Ping asks no response.
    const pong_len = 2;
    const pongs = constants.websocket_input_bytes / pong_len + 1;
    var octets: [2 * constants.websocket_input_bytes]u8 = @splat(0);
    var piece: [2 * constants.websocket_input_bytes]u8 = @splat(0);
    var len: usize = 0;
    for (0..pongs) |_| len += support.write_frame(octets[len..], whole_pong, "").len;
    len += support.write_frame(octets[len..], whole_binary, &.{ 'B', 0x0a, 1, 'z' }).len;
    try testing.expect(len > constants.websocket_input_bytes);
    fixture.call.response.body = &piece;
    fixture.arrive(octets[0..len]);
    try testing.expectEqualStrings("z", try fixture.read_notes(&texts));
    try testing.expectEqual(@as(usize, 0), (try fixture.read_sent()).len);
}
