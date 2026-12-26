//! The space of a `ClientWebSocketCall`'s buffers (decision 61 as amended on 2026-12-20): a
//! message that waits for space in the response buffer until the program read, a message whose
//! pieces the program reads between, a refusal's body longer than the buffer, and a piece of the
//! tunnel longer than the call's input.
const std = @import("std");
const testing = std.testing;
const connect = @import("connect");
const websocket = @import("colibri").websocket;
const support = @import("client_websocket_test_support.zig");
const receive = @import("client_websocket_receive.zig");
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

/// The tag and the length of a note's text, between its marker and its text.
const note_overhead = support.note_prefix_len - connect.constants.protocol.websocket.marker_len;
const longest = "n" ** (support.message_len_max - note_overhead);
/// The octets of the response buffer that `fill` leaves: fewer than the space that the next
/// message's marker takes.
const left_len = 2;
/// The notes of `longest` that `fill` writes before a third.
const longest_count = 2;
/// The text of a third note after the notes of `longest`, which leaves `left_len` octets of the
/// response buffer.
const third = "t" ** (support.inbox_len - longest_count * (prefix_len + support.message_len_max) - left_len - prefix_len - note_overhead);

/// The notes of `longest` and a third that leaves `left_len` octets of the response buffer
/// arrive.
fn fill(fixture: *Chat) void {
    for (0..longest_count) |_| fixture.note_arrives(longest);
    fixture.note_arrives(third);
}

/// Writes a note with `text` as one whole frame into `wire`.
fn note_frame(wire: []u8, text: []const u8) []const u8 {
    var body: [support.note_prefix_len + texts_len]u8 = @splat(0);
    const prefix = [support.note_prefix_len]u8{ 'B', support.note_tag, @intCast(text.len) };
    @memcpy(body[0..support.note_prefix_len], &prefix);
    @memcpy(body[support.note_prefix_len..][0..text.len], text);
    return support.write_frame(wire, whole_binary, body[0 .. support.note_prefix_len + text.len]);
}

test "a message that the space left does not hold waits until the program read" {
    var fixture: Chat = .{};
    try opened(&fixture);
    var texts: [support.inbox_len]u8 = @splat(0);
    var wire: [texts_len]u8 = @splat(0);
    fill(&fixture);
    const released = fixture.pool.released;
    // Two notes arrive together. The first one waits, and the call holds the piece that carries
    // it, so the pool reads no more.
    var len = note_frame(&wire, "n").len;
    len += note_frame(wire[len..], "o").len;
    fixture.arrive(wire[0..len]);
    try testing.expect(fixture.holding);
    try testing.expectEqual(released, fixture.pool.released);
    try testing.expectEqual(@as(usize, 0), (try fixture.read_sent()).len);
    // The program reads, and the call takes the waiting note, then the note after it.
    try testing.expectEqualStrings(longest ++ longest ++ third, try fixture.read_notes(&texts));
    try testing.expect(fixture.read_on());
    try testing.expect(!fixture.holding);
    try testing.expectEqualStrings("no", try fixture.read_notes(&texts));
    // A call that holds no piece takes nothing.
    try testing.expect(!fixture.read_on());
    fixture.note_arrives("p");
    try testing.expectEqualStrings("p", try fixture.read_notes(&texts));
}

test "the response buffer holds a message that ends at its last octet, and no longer one" {
    var body: [prefix_len + texts_len]u8 = @splat(0);
    // The message being read has 2 octets, after the space of its envelope's prefix but the
    // marker, which is the first of them.
    const message_len = 2;
    var inbox: receive.Inbox = .{ .body = &body, .message_type = .binary, .message_len = message_len };
    const space_len = body.len - (prefix_len - connect.constants.protocol.websocket.marker_len) - message_len;
    try testing.expect(inbox.holds(space_len));
    try testing.expect(!inbox.holds(space_len + 1));
    // Envelopes that the program has not read take no space that a read does not free.
    inbox.envelopes_len = texts_len;
    try testing.expect(inbox.holds(space_len));
}

test "a call that waits reads no frame more, and a read that leaves too little space keeps it waiting" {
    var fixture: Chat = .{};
    try opened(&fixture);
    var texts: [support.inbox_len]u8 = @splat(0);
    var wire: [texts_len]u8 = @splat(0);
    // A note of 8 octets, two of 69, and one of 14 fill the buffer.
    const last = "x" ** 7;
    fixture.note_arrives("a");
    fixture.note_arrives(longest);
    fixture.note_arrives(longest);
    fixture.note_arrives(last);
    // A note whose first piece holds 5 octets of it, and a Ping after it.
    var len = note_frame(&wire, "waits").len;
    len += support.write_frame(wire[len..], whole_ping, "hi").len;
    fixture.arrive(wire[0..len]);
    try testing.expect(fixture.holding);
    // With no read, the call takes nothing. One read frees 8 octets, and the space of the note's
    // prefix takes 4 of them: the 4 left hold less of the note than its first piece.
    try testing.expect(!fixture.read_on());
    const first = (try fixture.call.reader.next(Note)).?;
    try testing.expectEqualStrings("a", first.text);
    try testing.expect(!fixture.read_on());
    try testing.expect(fixture.holding);
    // RFC 6455 §5.5.2: the Pong waits with the Ping, which the call did not read.
    try testing.expectEqual(@as(usize, 0), (try fixture.read_sent()).len);
    // The reader reads from the buffer's start, where the call moved the messages.
    try testing.expectEqualStrings(longest ++ longest ++ last, try fixture.read_notes(&texts));
    try testing.expect(fixture.read_on());
    try testing.expectEqualStrings("waits", try fixture.read_notes(&texts));
    const frames = try fixture.read_sent();
    try testing.expectEqual(@as(usize, 1), frames.len);
    try testing.expect(frames[0].kind == .pong);
}

test "a read that leaves the space of the octets that wait, and no more, takes them" {
    var fixture: Chat = .{};
    try opened(&fixture);
    var texts: [support.inbox_len]u8 = @splat(0);
    var wire: [texts_len]u8 = @splat(0);
    // A note of 9 octets, two of 69, and one of 13 fill the buffer.
    const last = "x" ** 6;
    fixture.note_arrives("ab");
    fixture.note_arrives(longest);
    fixture.note_arrives(longest);
    fixture.note_arrives(last);
    // The note's first piece holds 5 octets of it, which the space of 9 octets less the 4 of the
    // note's prefix holds once the program read the first note.
    fixture.arrive(note_frame(&wire, "waits"));
    try testing.expect(fixture.holding);
    try testing.expectEqualStrings("ab", (try fixture.call.reader.next(Note)).?.text);
    try testing.expect(fixture.read_on());
    // The rest of the note waits for the space that the next reads leave.
    try testing.expect(fixture.holding);
    try testing.expectEqualStrings(longest ++ longest ++ last, try fixture.read_notes(&texts));
    try testing.expect(fixture.read_on());
    try testing.expectEqualStrings("waits", try fixture.read_notes(&texts));
}

test "a piece longer than the call's input keeps its rest while the call waits" {
    var fixture: Chat = .{};
    try opened(&fixture);
    var texts: [support.inbox_len]u8 = @splat(0);
    fill(&fixture);
    // One piece of the tunnel: a note that waits, more Pong frames than the input holds, and a
    // second note, which the call reads from the rest of the piece once the first one fit.
    const pong_len = 2;
    const pongs = constants.websocket_input_bytes / pong_len + 1;
    var octets: [2 * constants.websocket_input_bytes]u8 = @splat(0);
    var piece: [2 * constants.websocket_input_bytes]u8 = @splat(0);
    var len = note_frame(&octets, "n").len;
    for (0..pongs) |_| len += support.write_frame(octets[len..], whole_pong, "").len;
    len += note_frame(octets[len..], "o").len;
    try testing.expect(len > constants.websocket_input_bytes and len <= piece.len);
    fixture.call.response.body = &piece;
    fixture.arrive(octets[0..len]);
    try testing.expect(fixture.holding);
    try testing.expectEqualStrings(longest ++ longest ++ third, try fixture.read_notes(&texts));
    try testing.expect(fixture.read_on());
    try testing.expect(!fixture.holding);
    try testing.expectEqualStrings("no", try fixture.read_notes(&texts));
}

test "a fragment that the space does not hold waits, and its message stays whole" {
    var fixture: Chat = .{};
    try opened(&fixture);
    var texts: [support.inbox_len]u8 = @splat(0);
    var wire: [texts_len]u8 = @splat(0);
    // 146 octets of envelopes leave the message being read 10 octets of space.
    fixture.note_arrives("a");
    fixture.note_arrives(longest);
    fixture.note_arrives(longest);
    // A note of 11 octets in two fragments (RFC 6455 §5.4). The second one's header and its 4
    // octets arrive in one piece, and the 4 octets do not fit the 3 left.
    fixture.arrive(support.write_fragment(&wire, .binary, &.{ 'B', 0x0a, 8, 'a', 'b', 'c', 'd' }));
    fixture.arrive(support.write_frame(&wire, 0x80 | @as(u8, @intFromEnum(support.Opcode.continuation)), "efgh"));
    try testing.expect(fixture.holding);
    try testing.expectEqualStrings("a" ++ longest ++ longest, try fixture.read_notes(&texts));
    try testing.expect(fixture.read_on());
    try testing.expectEqualStrings("abcdefgh", try fixture.read_notes(&texts));
}

test "a message that starts as the buffer fills reads once the program read" {
    var fixture: Chat = .{};
    try opened(&fixture);
    var texts: [support.inbox_len]u8 = @splat(0);
    var wire: [texts_len]u8 = @splat(0);
    fill(&fixture);
    // The next note's header arrives alone: its message starts with no octet, and the space of its
    // marker passes the buffer's end.
    const frame = note_frame(&wire, "s");
    const header_len = 2;
    fixture.arrive(frame[0..header_len]);
    try testing.expectEqualStrings(longest ++ longest ++ third, try fixture.read_notes(&texts));
    fixture.arrive(frame[header_len..]);
    try testing.expect(!fixture.holding);
    try testing.expectEqualStrings("s", try fixture.read_notes(&texts));
}

test "a cancel while the call waits gives the piece back, and the Close frame leaves" {
    var fixture: Chat = .{};
    try opened(&fixture);
    var wire: [texts_len]u8 = @splat(0);
    fill(&fixture);
    fixture.arrive(note_frame(&wire, "n"));
    try testing.expect(fixture.holding);
    const released = fixture.pool.released;
    fixture.call.cancel(.{ .code = .canceled, .message = "the program canceled the call" });
    try testing.expectEqual(released + 1, fixture.pool.released);
    // The call that closed holds no piece, and takes nothing more.
    try testing.expect(!fixture.call.on_read());
    const frames = try fixture.read_sent();
    try testing.expectEqual(@as(usize, 1), frames.len);
    try testing.expectEqual(websocket.CloseCode.normal, frames[0].code.?);
    var response = fixture.call.read(fixture.storage());
    for (0..3) |_| try testing.expect(try response.next(Note) != null);
    try testing.expect(try response.next(Note) == null);
    try testing.expectEqual(connect.Code.canceled, response.failure.?.code);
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
