//! A `ClientWebSocketCall` against a pool that records what the call hands it, and a server's
//! frames written by hand (decision 61): the handshake it asks, the messages it writes into the
//! tunnel, and the response it reads (Connect protocol, "WebSocket Streaming RPCs").
//! `client_websocket_errors_test.zig` holds the calls that fail.
const std = @import("std");
const testing = std.testing;
const connect = @import("connect");
const client = @import("colibri").client;
const websocket = @import("colibri").websocket;
const support = @import("client_websocket_test_support.zig");

const Chat = support.Fixture(support.chat);
const Gather = support.Fixture(support.gather);
const Note = support.Note;

/// A timeout of 2.5 s, which the handshake's query carries in milliseconds.
const timeout_ns = 2_500_000_000;
const texts_len = 64;

fn find(headers: []const connect.Header, name: []const u8) ?[]const u8 {
    for (headers) |header| {
        if (std.mem.eql(u8, header.name, name)) return header.value;
    }
    return null;
}

test "the handshake is a GET of the method's path, with the version, a key and the codec's subprotocol" {
    var fixture: Chat = .{};
    try fixture.start(&.{ .timeout_ns = timeout_ns, .headers = &.{.{ .name = "x-token", .value = "abc" }} });
    const request = fixture.pool.request_seen.?;
    try testing.expectEqualStrings("GET", request.method);
    // Connect protocol, "Deadlines and Keepalive": the timeout goes in the query.
    try testing.expectEqualStrings("/test.Svc/Chat?connect-timeout-ms=2500", request.path);
    try testing.expect(request.websocket);
    try testing.expect(request.streamed.request and request.streamed.response);
    // Connect protocol, "WebSocket-Request": no application header and no `Connect-*` header.
    try testing.expectEqual(@as(usize, 3), request.headers.len);
    try testing.expectEqualStrings("sec-websocket-version", request.headers[0].name);
    try testing.expectEqualStrings("13", request.headers[0].value);
    try testing.expectEqualStrings("sec-websocket-key", request.headers[1].name);
    // RFC 6455 §4.1: the key is the base64 of a nonce of 16 octets, the first the call drew.
    const nonce: websocket.handshake.Nonce = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    try testing.expectEqualStrings(&websocket.handshake.key_of(&nonce), request.headers[1].value);
    try testing.expectEqualStrings("sec-websocket-protocol", request.headers[2].name);
    try testing.expectEqualStrings("connectrpc.1+proto", request.headers[2].value);
    // The interceptors saw the request once, before the handshake left.
    try testing.expectEqual(@as(u32, 1), fixture.seen.requests);
    try testing.expectEqual(@as(usize, 0), fixture.pool.count);
}

test "a call with no timeout asks the path alone, and JSON names its own subprotocol" {
    var fixture: Chat = .{};
    try fixture.start(&.{ .codec = .json });
    const request = fixture.pool.request_seen.?;
    try testing.expectEqualStrings("/test.Svc/Chat", request.path);
    try testing.expectEqualStrings("connectrpc.1+json", request.headers[2].value);
}

test "no message leaves before the 101, and the M message leaves at it with the request's headers" {
    var fixture: Chat = .{};
    try fixture.start(&.{ .headers = &.{.{ .name = "x-token", .value = "abc" }} });
    var sender = fixture.call.sender();
    // Colibri decision 191: the tunnel takes no piece before the 101.
    try testing.expectError(error.TunnelNotOpen, sender.send(&.{ .text = "a" }));
    try testing.expectError(error.TunnelNotOpen, sender.close_send());
    try testing.expectEqual(@as(usize, 0), fixture.pool.count);
    fixture.open();
    try testing.expectEqual(@as(usize, 1), fixture.pool.count);
    try testing.expectEqual(client.PieceEnd.more, fixture.pool.ends[0]);
    const frames = try fixture.read_sent();
    try testing.expectEqual(@as(usize, 1), frames.len);
    // Connect protocol, "WebSocket-Message": M is a text frame, and carries each header of the
    // program and of its interceptors.
    try testing.expect(frames[0].kind == .text);
    try testing.expectEqualStrings("M[[\"x-token\",\"abc\"],[\"x-watch\",\"seen\"]]", frames[0].payload);
}

test "each message goes as a B frame of the codec's type, and close_send writes C" {
    var fixture: Chat = .{};
    try fixture.start(&.{});
    fixture.open();
    try fixture.taken();
    _ = try fixture.read_sent();
    var sender = fixture.call.sender();
    try sender.send(&.{ .text = "a" });
    try fixture.taken();
    try sender.send(&.{ .text = "bc" });
    try sender.close_send();
    try fixture.taken();
    const frames = try fixture.read_sent();
    try testing.expectEqual(@as(usize, 3), frames.len);
    // Connect protocol, "WebSocket-Message": B is a binary frame if and only if the codec is
    // binary, and its payload follows the marker.
    try testing.expect(frames[0].kind == .binary);
    try testing.expectEqualSlices(u8, &.{ 'B', 0x0a, 1, 'a' }, frames[0].payload);
    try testing.expect(frames[1].kind == .binary);
    try testing.expectEqualSlices(u8, &.{ 'B', 0x0a, 2, 'b', 'c' }, frames[1].payload);
    // C is a text frame with no payload after its marker.
    try testing.expect(frames[2].kind == .text);
    try testing.expectEqualStrings("C", frames[2].payload);
    // Connect protocol, "End of Stream and Cancellation": no message follows C. The request
    // body stays open, since the tunnel still carries the Close frame.
    try testing.expectError(error.BodyEnded, sender.send(&.{ .text = "d" }));
    try testing.expectError(error.BodyEnded, sender.close_send());
    try testing.expect(!fixture.pool.ended());
}

test "a JSON message goes as a text frame" {
    var fixture: Chat = .{};
    try fixture.start(&.{ .codec = .json });
    fixture.open();
    try fixture.taken();
    _ = try fixture.read_sent();
    var sender = fixture.call.sender();
    try sender.send(&.{ .text = "a" });
    const frames = try fixture.read_sent();
    try testing.expectEqual(@as(usize, 1), frames.len);
    try testing.expect(frames[0].kind == .text);
    try testing.expectEqualStrings("B{\"text\":\"a\"}", frames[0].payload);
}

test "each frame takes a new masking key from the program's source" {
    var fixture: Chat = .{};
    try fixture.start(&.{});
    fixture.open();
    // RFC 6455 §5.3: the M frame's key is the four octets drawn after the nonce.
    const first = fixture.pool.piece_at(0);
    try testing.expectEqualSlices(u8, &.{ 16, 17, 18, 19 }, first[2..6]);
    try fixture.taken();
    const drawn = fixture.dice.drawn;
    var sender = fixture.call.sender();
    try sender.send(&.{ .text = "a" });
    const second = fixture.pool.piece_at(1);
    const key: [4]u8 = .{ @truncate(drawn), @truncate(drawn + 1), @truncate(drawn + 2), @truncate(drawn + 3) };
    try testing.expectEqualSlices(u8, &key, second[2..6]);
    try testing.expect(!std.mem.eql(u8, first[2..6], second[2..6]));
}

test "a message waits for body_taken while the pool holds a piece, and one more is refused" {
    var fixture: Chat = .{};
    try fixture.start(&.{});
    fixture.open();
    var sender = fixture.call.sender();
    // The pool holds the M frame. The request buffer holds one short message more after it,
    // and the first frame of a long one.
    const long = "x" ** 62;
    try sender.send(&.{ .text = "a" });
    try sender.send(&.{ .text = long });
    try testing.expectEqual(@as(usize, 1), fixture.pool.count);
    // The long message's last octets wait in the call's scratch for the space of a frame.
    try testing.expectError(error.PieceHeld, sender.send(&.{ .text = "y" }));
    try fixture.taken();
    try testing.expectEqual(@as(usize, 2), fixture.pool.count);
    try testing.expectError(error.PieceHeld, sender.send(&.{ .text = "y" }));
    try fixture.taken();
    try testing.expectEqual(@as(usize, 3), fixture.pool.count);
    try sender.send(&.{ .text = "y" });
    try fixture.taken();
    try testing.expectEqual(@as(usize, 4), fixture.pool.count);
    const frames = try fixture.read_sent();
    try testing.expectEqual(@as(usize, 4), frames.len);
    try testing.expectEqualSlices(u8, &.{ 'B', 0x0a, 1, 'a' }, frames[1].payload);
    try testing.expectEqualStrings(long, frames[2].payload[support.note_prefix_len..]);
    try testing.expectEqualSlices(u8, &.{ 'B', 0x0a, 1, 'y' }, frames[3].payload);
}

test "a message after close_send is refused, while the C message waits and after it left" {
    var fixture: Chat = .{};
    try fixture.start(&.{});
    fixture.open();
    var sender = fixture.call.sender();
    // The pool holds the M frame, and the request buffer the first frame of a long message. So
    // the C message waits behind the rest of that message.
    try sender.send(&.{ .text = "x" ** 62 });
    try sender.close_send();
    // Connect protocol, "End of Stream and Cancellation": a client MUST NOT send any message
    // after C.
    try testing.expectError(error.BodyEnded, sender.send(&.{ .text = "y" }));
    try fixture.taken();
    try fixture.taken();
    const frames = try fixture.read_sent();
    try testing.expectEqual(@as(usize, 3), frames.len);
    try testing.expectEqualStrings("C", frames[2].payload);
    try testing.expectError(error.BodyEnded, sender.send(&.{ .text = "y" }));
}

test "a handshake's target that its space does not hold fails init" {
    const digits_max = connect.constants.protocol.connect_timeout_digits_max;
    const prefix_len = "/test.Svc/Chat?connect-timeout-ms=".len;
    // The space holds the path, the query's name and the longest timeout, or init fails.
    var short: Chat = .{ .values_len = prefix_len + digits_max - 1 };
    try testing.expectError(error.NoSpaceLeft, short.start(&.{ .timeout_ns = timeout_ns }));
    var whole: Chat = .{ .values_len = prefix_len + digits_max };
    try whole.start(&.{ .timeout_ns = timeout_ns });
    // A call with no timeout asks the path alone, which takes no space.
    var none: Chat = .{ .values_len = 0 };
    try none.start(&.{});
}

test "a message longer than the request buffer leaves as fragments" {
    var fixture: Chat = .{};
    try fixture.start(&.{});
    fixture.open();
    try fixture.taken();
    _ = try fixture.read_sent();
    var sender = fixture.call.sender();
    const long = "z" ** 100;
    try sender.send(&.{ .text = long });
    // RFC 6455 §5.4: the first fragment holds what the buffer holds, with FIN clear.
    try testing.expectEqual(@as(usize, 2), fixture.pool.count);
    try testing.expectEqual(@as(usize, support.request_len), fixture.pool.piece_at(1).len);
    const fin_bit = 0x80;
    try testing.expect(fixture.pool.piece_at(1)[0] & fin_bit == 0);
    try fixture.taken();
    try testing.expectEqual(@as(usize, 3), fixture.pool.count);
    const frames = try fixture.read_sent();
    try testing.expectEqual(@as(usize, 1), frames.len);
    try testing.expect(frames[0].kind == .binary);
    try testing.expectEqualStrings(long, frames[0].payload[support.note_prefix_len..]);
    try fixture.taken();
    try sender.send(&.{ .text = "a" });
}

test "the response's headers are the M message, each B is a message, and S ends the stream" {
    var fixture: Chat = .{};
    try fixture.start(&.{});
    fixture.open();
    var texts: [texts_len]u8 = @splat(0);
    try testing.expectEqual(@as(usize, 0), fixture.call.metadata.len);
    try testing.expectEqual(@as(u32, 0), fixture.seen.responses);
    fixture.frame(.text, "M[[\"x-reply\",\"one\",\"two\"],[\"x-other\",\"v\"]]");
    // Connect protocol, "Response Metadata": the M message holds the response's headers.
    try testing.expectEqual(@as(usize, 3), fixture.call.metadata.len);
    try testing.expectEqualStrings("one", find(fixture.call.metadata, "x-reply").?);
    try testing.expectEqualStrings("v", find(fixture.call.metadata, "x-other").?);
    // The interceptors see the response once its headers arrived.
    try testing.expectEqual(@as(u32, 1), fixture.seen.responses);
    try testing.expectEqualStrings("one", fixture.seen.reply[0..fixture.seen.reply_len]);
    try testing.expectEqualStrings("", try fixture.read_notes(&texts));
    fixture.note_arrives("ab");
    fixture.note_arrives("c");
    try testing.expectEqualStrings("abc", try fixture.read_notes(&texts));
    try testing.expect(!fixture.call.reader.done);
    fixture.note_arrives("d");
    fixture.frame(.text, "S{\"metadata\":{\"x-count\":[\"3\"]}}");
    try testing.expectEqualStrings("d", try fixture.read_notes(&texts));
    try testing.expect(fixture.call.reader.done);
    try testing.expect(fixture.call.reader.failure == null);
    // Connect protocol, "WebSocket-Message": the S message's metadata is the trailers.
    try testing.expectEqualStrings("3", find(fixture.call.reader.metadata, "x-count").?);
    try testing.expectEqual(@as(u32, 1), fixture.seen.responses);
    // The pool got each piece back.
    try testing.expect(fixture.pool.released > 0);
    // The call closed at S: it reads no frame more, the server's Close frame included.
    const released = fixture.pool.released;
    fixture.close_arrives(1000);
    try testing.expect(fixture.pool.released > released);
    try testing.expect(fixture.call.reader.failure == null);
}

test "S closes the connection with 1000, and the client sends nothing more" {
    var fixture: Chat = .{};
    try fixture.start(&.{});
    fixture.open();
    try fixture.taken();
    var sender = fixture.call.sender();
    fixture.metadata_arrives();
    try testing.expect(!fixture.pool.ended());
    fixture.frame(.text, "S{}");
    // Connect protocol, "Connection Closure": S completes the RPC normally, so the client's
    // Close frame carries 1000. The piece that holds it ends the request body.
    try testing.expect(fixture.pool.ended());
    const frames = try fixture.read_sent();
    try testing.expectEqual(@as(usize, 2), frames.len);
    try testing.expect(frames[1].kind == .close);
    try testing.expectEqual(websocket.CloseCode.normal, frames[1].code.?);
    // Connect protocol, "Message Ordering and Cardinality": after a client receives S, it MUST
    // NOT send anything more except a Close frame.
    try testing.expectError(error.BodyStopped, sender.send(&.{ .text = "a" }));
    try testing.expectError(error.BodyStopped, sender.close_send());
    try testing.expectEqual(@as(usize, 2), fixture.pool.count);
    var response = fixture.call.read(fixture.storage());
    try testing.expect(try response.next(Note) == null);
    try testing.expect(response.done);
    try testing.expect(response.failure == null);
}

test "a message that waits is dropped when S arrives" {
    var fixture: Chat = .{};
    try fixture.start(&.{});
    fixture.open();
    var sender = fixture.call.sender();
    // The pool still holds the M frame, so the B frame and the C frame wait.
    try sender.send(&.{ .text = "a" });
    try sender.close_send();
    fixture.metadata_arrives();
    fixture.frame(.text, "S{}");
    try testing.expectEqual(@as(usize, 1), fixture.pool.count);
    try fixture.taken();
    // Connect protocol, "Message Ordering and Cardinality": not even the client's own C.
    const frames = try fixture.read_sent();
    try testing.expectEqual(@as(usize, 2), frames.len);
    try testing.expect(frames[0].kind == .text);
    try testing.expect(frames[1].kind == .close);
    try testing.expect(fixture.pool.ended());
}

test "a message after S is not read, and the call keeps the outcome of S" {
    var fixture: Chat = .{};
    try fixture.start(&.{});
    fixture.open();
    var texts: [texts_len]u8 = @splat(0);
    var wire: [texts_len * 2]u8 = @splat(0);
    fixture.metadata_arrives();
    fixture.note_arrives("a");
    // The S message, and a message after it in the same piece and in the next.
    var len = support.write_frame(&wire, 0x81, "S{\"error\":{\"code\":\"aborted\",\"message\":\"gone\"}}").len;
    len += support.write_frame(wire[len..], 0x82, &.{ 'B', 0x0a, 1, 'x' }).len;
    fixture.arrive(wire[0..len]);
    // Connect protocol, "Message Ordering and Cardinality": a client that receives a message
    // after S MUST discard it rather than treat it as a protocol error.
    fixture.note_arrives("late");
    fixture.frame(.text, "S{}");
    fixture.frame(.binary, "?");
    fixture.frame(.text, "M[]");
    fixture.close_arrives(1002);
    try testing.expectEqualStrings("a", try fixture.read_notes(&texts));
    try testing.expect(fixture.call.reader.done);
    try testing.expectEqual(connect.Code.aborted, fixture.call.reader.failure.?.code);
    try testing.expectEqualStrings("gone", fixture.call.reader.failure.?.message);
    // The client's one Close frame carries 1000.
    try fixture.taken();
    const frames = try fixture.read_sent();
    try testing.expectEqual(@as(usize, 2), frames.len);
    try testing.expectEqual(websocket.CloseCode.normal, frames[1].code.?);
    var response = fixture.call.read(fixture.storage());
    try testing.expect(try response.next(Note) == null);
    try testing.expectEqual(connect.Code.aborted, response.failure.?.code);
}

test "frames that pieces split, and a message in fragments, read as whole messages" {
    var fixture: Chat = .{};
    try fixture.start(&.{});
    fixture.open();
    var texts: [texts_len]u8 = @splat(0);
    var wire: [texts_len]u8 = @splat(0);
    fixture.metadata_arrives();
    try fixture.taken();
    // RFC 6455 §5.4: a message in three fragments, with a Ping between two of them.
    fixture.arrive(support.write_fragment(&wire, .binary, &.{ 'B', 0x0a }));
    fixture.frame(.ping, "hi");
    // RFC 6455 §5.5.2: the Pong leaves as soon as practical, with the piece that held the Ping.
    try testing.expectEqual(@as(usize, 2), fixture.pool.count);
    fixture.arrive(support.write_fragment(&wire, .continuation, &.{ 5, 'h', 'e' }));
    try testing.expectEqualStrings("", try fixture.read_notes(&texts));
    fixture.frame(.continuation, "llo");
    try testing.expectEqualStrings("hello", try fixture.read_notes(&texts));
    const frames = try fixture.read_sent();
    // RFC 6455 §5.5.3: the Pong carries the Ping's payload.
    try testing.expectEqual(@as(usize, 2), frames.len);
    try testing.expect(frames[1].kind == .pong);
    try testing.expectEqualStrings("hi", frames[1].payload);
}

test "a client stream reads its one message, and the reader refuses none" {
    var fixture: Gather = .{};
    try fixture.start(&.{});
    fixture.open();
    var texts: [texts_len]u8 = @splat(0);
    fixture.metadata_arrives();
    fixture.note_arrives("sum");
    fixture.frame(.text, "S{}");
    try testing.expectEqualStrings("sum", try fixture.read_notes(&texts));
    try testing.expect(fixture.call.reader.done);
    try testing.expect(fixture.call.reader.failure == null);
}

test "a client stream that ends in success with no message is unimplemented" {
    var fixture: Gather = .{};
    try fixture.start(&.{});
    fixture.open();
    var texts: [texts_len]u8 = @splat(0);
    fixture.metadata_arrives();
    fixture.frame(.text, "S{}");
    try testing.expectEqualStrings("", try fixture.read_notes(&texts));
    // Connect protocol, "Message Ordering and Cardinality": zero B messages before an S with
    // no error fail a client-streaming RPC with `unimplemented`.
    try testing.expect(fixture.call.reader.done);
    try testing.expectEqual(connect.Code.unimplemented, fixture.call.reader.failure.?.code);
}
