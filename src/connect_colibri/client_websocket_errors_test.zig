//! The calls of a `ClientWebSocketCall` that fail (decision 61): a handshake that the server
//! refuses or answers wrongly, a message that breaks the protocol, a connection that closes
//! with no S message, a message past a limit, and a call that the program cancels (Connect
//! protocol, "Handshake Failures and In-Band Rejections", "Protocol Errors" and "Connection
//! Closure").
const std = @import("std");
const testing = std.testing;
const connect = @import("connect");
const http = @import("colibri").http;
const websocket = @import("colibri").websocket;
const support = @import("client_websocket_test_support.zig");

const Chat = support.Fixture(support.chat);
const Gather = support.Fixture(support.gather);
const Note = support.Note;

const texts_len = 64;
/// The close code that Connect registered for a client's errors.
const client_error: websocket.CloseCode = @enumFromInt(@intFromEnum(connect.websocket.CloseCode.client_error));

/// A chat whose handshake the server answered, and whose M frame the pool gave back.
fn opened(fixture: *Chat) !void {
    try fixture.start(&.{});
    fixture.open();
    try fixture.taken();
    _ = try fixture.read_sent();
}

/// The call failed with `code`: it sent one Close frame with `close_code`, which ended the
/// request body, and `read` gives the code.
fn expect_closed(fixture: anytype, code: connect.Code, close_code: websocket.CloseCode) !void {
    const frames = try fixture.read_sent();
    try testing.expectEqual(@as(usize, 1), frames.len);
    try testing.expect(frames[0].kind == .close);
    try testing.expectEqual(close_code, frames[0].code.?);
    try testing.expect(fixture.pool.ended());
    var response = fixture.call.read(fixture.storage());
    try testing.expect(try response.next(Note) == null);
    try testing.expect(response.done);
    try testing.expectEqual(code, response.failure.?.code);
}

test "a response that is no 101 fails the call with the Connect error of its body" {
    var fixture: Chat = .{};
    try fixture.start(&.{});
    var sender = fixture.call.sender();
    fixture.answer(@enumFromInt(400), &.{.{ .name = "content-type", .value = "application/json" }});
    // The server opened no tunnel, so the call writes nothing.
    try testing.expectError(error.BodyStopped, sender.send(&.{ .text = "a" }));
    try testing.expectEqual(@as(usize, 0), fixture.pool.count);
    fixture.arrive("{\"code\":\"permission_denied\",\"message\":\"no\"}");
    // Connect protocol, "Handshake Failures and In-Band Rejections": if the response body is a
    // Connect error, the client reports its code and its message.
    var response = fixture.call.read(fixture.storage());
    try testing.expect(try response.next(Note) == null);
    try testing.expectEqual(connect.Code.permission_denied, response.failure.?.code);
    try testing.expectEqualStrings("no", response.failure.?.message);
    try testing.expectEqual(@as(u32, 1), fixture.seen.responses);
    try testing.expectEqual(connect.Code.permission_denied, fixture.seen.failure.?);
}

test "a response that is no 101 and holds no Connect error takes its code from the status" {
    inline for (.{ .{ 503, connect.Code.unavailable }, .{ 404, connect.Code.unimplemented }, .{ 200, connect.Code.unknown } }) |case| {
        var fixture: Chat = .{};
        try fixture.start(&.{});
        fixture.answer(@enumFromInt(case[0]), &.{});
        fixture.arrive("not found");
        // Connect protocol, "HTTP to Error Code".
        var response = fixture.call.read(fixture.storage());
        try testing.expect(try response.next(Note) == null);
        try testing.expectEqual(case[1], response.failure.?.code);
        try testing.expectEqual(@as(usize, 0), fixture.pool.count);
    }
}

test "a 101 that does not answer the handshake ends the connection with no Close frame" {
    const Case = struct { accept: ?[]const u8, protocol: ?[]const u8 };
    const cases = [_]Case{
        // RFC 6455 §4.1: the accept value of another key.
        .{ .accept = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", .protocol = "connectrpc.1+proto" },
        // Connect protocol, "WebSocket-Response": an unoffered token, or no token.
        .{ .accept = null, .protocol = "connectrpc.1+json" },
        .{ .accept = null, .protocol = null },
    };
    for (cases) |case| {
        var fixture: Chat = .{};
        try fixture.start(&.{});
        const accept = websocket.handshake.accept_of(&fixture.call.key);
        var lines: [2]connect.Header = undefined;
        lines[0] = .{ .name = "sec-websocket-accept", .value = case.accept orelse &accept };
        var count: usize = 1;
        if (case.protocol) |token| {
            lines[count] = .{ .name = "sec-websocket-protocol", .value = token };
            count += 1;
        }
        fixture.answer(.switching_protocols, lines[0..count]);
        // Connect protocol, "WebSocket-Response": any non-browser client MUST fail the
        // connection without a Close frame and fail the RPC with `internal`.
        try testing.expectEqual(@as(usize, 1), fixture.pool.count);
        try testing.expectEqual(@as(usize, 0), fixture.pool.piece_at(0).len);
        try testing.expect(fixture.pool.ended());
        var sender = fixture.call.sender();
        try testing.expectError(error.BodyStopped, sender.send(&.{ .text = "a" }));
        var response = fixture.call.read(fixture.storage());
        try testing.expect(try response.next(Note) == null);
        try testing.expectEqual(connect.Code.internal, response.failure.?.code);
    }
}

test "a 101 that accepts an extension closes with 3102 and names it" {
    var fixture: Chat = .{};
    try fixture.start(&.{});
    const accept = websocket.handshake.accept_of(&fixture.call.key);
    fixture.answer(.switching_protocols, &.{
        .{ .name = "sec-websocket-accept", .value = &accept },
        .{ .name = "sec-websocket-protocol", .value = "connectrpc.1+proto" },
        .{ .name = "sec-websocket-extensions", .value = "permessage-deflate; server_no_context_takeover" },
    });
    // Connect protocol, "Compression and Size Limits": a client closes with 3102 at compression
    // parameters it does not accept, and its M message does not leave.
    const frames = try fixture.read_sent();
    try testing.expectEqual(@as(usize, 1), frames.len);
    try testing.expect(frames[0].kind == .close);
    try testing.expectEqual(client_error, frames[0].code.?);
    try testing.expectEqualStrings("the client offered no websocket extension", frames[0].payload);
    try testing.expect(fixture.pool.ended());
    var response = fixture.call.read(fixture.storage());
    try testing.expect(try response.next(Note) == null);
    try testing.expectEqual(connect.Code.internal, response.failure.?.code);
}

test "a message that breaks the protocol fails the call internal and closes with 3102" {
    const Case = struct { first: bool = true, kind: support.Opcode = .text, text: []const u8, violation: []const u8 };
    const cases = [_]Case{
        // Connect protocol, "Message Ordering and Cardinality": M is the first message, once.
        .{ .first = false, .kind = .binary, .text = "B\x0a\x01a", .violation = "the first websocket message is not a metadata message" },
        .{ .first = false, .text = "S{}", .violation = "the first websocket message is not a metadata message" },
        .{ .text = "M[]", .violation = "a second metadata message" },
        // Connect protocol, "WebSocket-Message": the frame type of each marker, and the markers.
        .{ .text = "B\x0a\x01a", .violation = "websocket message must be a binary frame" },
        .{ .kind = .binary, .text = "S{}", .violation = "websocket message must be a text frame" },
        .{ .text = "X", .violation = "websocket message has an unknown marker" },
        .{ .text = "", .violation = "websocket message has no marker" },
        .{ .text = "C", .violation = "websocket message has a marker of the other direction" },
        // Connect protocol, "Protocol Errors": a malformed M or S payload.
        .{ .first = false, .text = "M{}", .violation = "malformed websocket metadata message" },
        .{ .text = "S[]", .violation = "malformed end-stream message" },
    };
    for (cases) |case| {
        var fixture: Chat = .{};
        try opened(&fixture);
        if (case.first) fixture.metadata_arrives();
        fixture.frame(case.kind, case.text);
        // A message after the failure changes nothing.
        fixture.frame(.text, "S{}");
        try expect_closed(&fixture, .internal, client_error);
        var response = fixture.call.read(fixture.storage());
        try testing.expect(try response.next(Note) == null);
        testing.expectEqualStrings(case.violation, response.failure.?.message) catch |failure| {
            std.debug.print("case: {s}\n", .{case.text});
            return failure;
        };
        var sender = fixture.call.sender();
        try testing.expectError(error.BodyStopped, sender.send(&.{ .text = "a" }));
    }
}

test "a B message that does not decode is invalid_argument, after the messages before it" {
    var fixture: Chat = .{};
    try opened(&fixture);
    var texts: [texts_len]u8 = @splat(0);
    var wire: [texts_len]u8 = @splat(0);
    // The M message, a message that decodes and one whose field has no value, in one piece.
    var len = support.write_frame(&wire, 0x81, "M[]").len;
    len += support.write_frame(wire[len..], 0x82, &.{ 'B', 0x0a, 1, 'a' }).len;
    len += support.write_frame(wire[len..], 0x82, &.{ 'B', 0x0a, 9, 'b' }).len;
    fixture.arrive(wire[0..len]);
    fixture.note_arrives("late");
    // The reader still gives the message that arrived whole before the failure.
    try testing.expectEqualStrings("a", try fixture.read_notes(&texts));
    try testing.expect(!fixture.call.reader.done);
    // Connect protocol, "Protocol Errors": a B payload that fails codec decoding is reported
    // with code `invalid_argument`, while the client still closes with 3102.
    try expect_closed(&fixture, .invalid_argument, client_error);
}

test "a second B message of a client stream is unimplemented, and closes with 3102" {
    var fixture: Gather = .{};
    try fixture.start(&.{});
    fixture.open();
    try fixture.taken();
    _ = try fixture.read_sent();
    var texts: [texts_len]u8 = @splat(0);
    fixture.metadata_arrives();
    fixture.note_arrives("a");
    fixture.note_arrives("b");
    fixture.frame(.text, "S{}");
    try testing.expectEqualStrings("a", try fixture.read_notes(&texts));
    // Connect protocol, "Message Ordering and Cardinality": a client that receives a second B
    // message on a client-streaming RPC MUST fail the RPC and close with 3102.
    try expect_closed(&fixture, .unimplemented, client_error);
}

test "a connection that the server closes with no S message fails the call by its close code" {
    const Case = struct { close: ?u16, code: connect.Code };
    const cases = [_]Case{
        // Connect protocol, "Connection Closure": a client MUST NOT infer success from 1000.
        .{ .close = 1000, .code = .unavailable },
        .{ .close = 1001, .code = .unavailable },
        .{ .close = 1011, .code = .unavailable },
        .{ .close = 1007, .code = .internal },
        .{ .close = 1009, .code = .resource_exhausted },
        .{ .close = null, .code = .unavailable },
    };
    for (cases) |case| {
        var fixture: Chat = .{};
        try opened(&fixture);
        var texts: [texts_len]u8 = @splat(0);
        var sender = fixture.call.sender();
        fixture.metadata_arrives();
        fixture.note_arrives("a");
        if (case.close) |code| fixture.close_arrives(code) else fixture.frame(.close, "");
        // A message after the Close frame is not read, and none leaves (RFC 6455 §5.5.1).
        fixture.note_arrives("late");
        try testing.expectError(error.BodyStopped, sender.send(&.{ .text = "b" }));
        try testing.expectEqualStrings("a", try fixture.read_notes(&texts));
        // RFC 6455 §5.5.1: the client answers with a Close frame, which echoes the status code.
        const frames = try fixture.read_sent();
        try testing.expectEqual(@as(usize, 1), frames.len);
        try testing.expect(frames[0].kind == .close);
        try testing.expect(fixture.pool.ended());
        var response = fixture.call.read(fixture.storage());
        try testing.expect(try response.next(Note) == null);
        try testing.expectEqual(case.code, response.failure.?.code);
    }
}

test "a connection that ends with no Close frame and no S message is unavailable" {
    var fixture: Chat = .{};
    try opened(&fixture);
    fixture.metadata_arrives();
    fixture.note_arrives("a");
    // The transport closed: colibri reports the exchange finished, and the program reads.
    var response = fixture.call.read(fixture.storage());
    const note = (try response.next(Note)).?;
    try testing.expectEqualStrings("a", note.text);
    try testing.expect(try response.next(Note) == null);
    try testing.expect(response.done);
    // Connect protocol, "Connection Closure": a client MUST treat a connection closing without
    // S as a failed RPC, and MUST report `unavailable`.
    try testing.expectEqual(connect.Code.unavailable, response.failure.?.code);
    try testing.expectEqual(@as(u32, 1), fixture.seen.responses);
}

test "a call whose handshake got no response runs the interceptors once, at read" {
    var fixture: Chat = .{};
    try fixture.start(&.{});
    fixture.call.cancel(.{ .code = .canceled, .message = "stop" });
    fixture.call.response.result = .closed;
    var response = fixture.call.read(fixture.storage());
    try testing.expect(try response.next(Note) == null);
    try testing.expectEqual(connect.Code.canceled, response.failure.?.code);
    try testing.expectEqual(@as(u32, 1), fixture.seen.responses);
    try testing.expectEqual(@as(usize, 0), fixture.pool.count);
    // With no cancel, the outcome is what colibri says of the exchange.
    var malformed: Chat = .{};
    try malformed.start(&.{});
    malformed.call.response.result = .malformed;
    var unread = malformed.call.read(malformed.storage());
    try testing.expect(try unread.next(Note) == null);
    try testing.expectEqual(connect.Code.internal, unread.failure.?.code);
    try testing.expectEqual(connect.Code.internal, malformed.seen.failure.?);
}

test "a tunnel that ends before the M message runs the interceptors once, at read" {
    var fixture: Chat = .{};
    try opened(&fixture);
    try testing.expectEqual(@as(u32, 0), fixture.seen.responses);
    var response = fixture.call.read(fixture.storage());
    try testing.expect(try response.next(Note) == null);
    try testing.expectEqual(connect.Code.unavailable, response.failure.?.code);
    try testing.expectEqual(@as(u32, 1), fixture.seen.responses);
}

test "a cancel before a response that refuses the handshake stays the call's outcome" {
    var fixture: Chat = .{};
    try fixture.start(&.{});
    fixture.call.cancel(.{ .code = .deadline_exceeded, .message = "late" });
    fixture.answer(@enumFromInt(503), &.{});
    var response = fixture.call.read(fixture.storage());
    try testing.expect(try response.next(Note) == null);
    try testing.expectEqual(connect.Code.deadline_exceeded, response.failure.?.code);
    try testing.expectEqual(@as(usize, 0), fixture.pool.count);
}

test "the marker does not count toward the longest message, and one octet more closes with 1009" {
    const longest = "m" ** (support.message_len_max - 2);
    {
        var fixture: Chat = .{};
        try opened(&fixture);
        var texts: [support.message_len_max]u8 = @splat(0);
        fixture.metadata_arrives();
        // Connect protocol, "Compression and Size Limits": the marker byte MUST NOT count
        // toward the limit.
        fixture.note_arrives(longest);
        try testing.expectEqualStrings(longest, try fixture.read_notes(&texts));
        try testing.expectEqual(@as(usize, 0), (try fixture.read_sent()).len);
    }
    var fixture: Chat = .{};
    try opened(&fixture);
    fixture.metadata_arrives();
    fixture.note_arrives(longest ++ "m");
    // Connect protocol, "Compression and Size Limits": a client rejecting an oversized server
    // message fails the RPC with `resource_exhausted`, and closes with 1009.
    try expect_closed(&fixture, .resource_exhausted, .message_too_big);
}

test "a message longer than the whole response buffer fails the call, which closes with 1009" {
    // The response buffer holds the envelope of a note of 25 octets of text, a shorter message
    // than the longest that the reader takes.
    const buffer_len = 32;
    const prefix_len = connect.constants.protocol.envelope_prefix_len;
    const marker_len = connect.constants.protocol.websocket.marker_len;
    const longest = "n" ** (buffer_len - prefix_len - (support.note_prefix_len - marker_len) + 1);
    for ([_][]const u8{ longest[1..], longest }) |text| {
        var fixture: Chat = .{ .inbox_used = buffer_len };
        try opened(&fixture);
        fixture.metadata_arrives();
        fixture.note_arrives(text);
        if (text.len < longest.len) {
            var texts: [buffer_len]u8 = @splat(0);
            try testing.expectEqualStrings(text, try fixture.read_notes(&texts));
            continue;
        }
        // Connect protocol, "Compression and Size Limits": `resource_exhausted`, and 1009. No
        // read of the program makes space for it, so the call does not wait.
        try testing.expect(!fixture.holding);
        try expect_closed(&fixture, .resource_exhausted, .message_too_big);
    }
}

test "a text message that is not UTF-8 is internal, and the connection closes with 1007" {
    var fixture: Chat = .{};
    try opened(&fixture);
    var sender = fixture.call.sender();
    fixture.metadata_arrives();
    fixture.frame(.text, "S\xff");
    // RFC 6455 §7.1.7: a connection that failed takes no message more.
    try testing.expectError(error.BodyStopped, sender.send(&.{ .text = "a" }));
    // Connect protocol, "WebSocket-Message": a client that validates UTF-8 itself fails the
    // RPC with `internal`. RFC 6455 §8.1: the connection fails with 1007.
    try expect_closed(&fixture, .internal, .invalid_payload);
}

test "a frame that breaks RFC 6455 is internal, and the connection closes with 1002" {
    var fixture: Chat = .{};
    try opened(&fixture);
    var wire: [texts_len]u8 = @splat(0);
    fixture.metadata_arrives();
    // RFC 6455 §5.2: a reserved bit that no extension defined.
    const reserved_bit = 0x40;
    fixture.arrive(support.write_frame(&wire, 0x82 | reserved_bit, "B"));
    try expect_closed(&fixture, .internal, .protocol_error);
}

test "a cancel closes with 1000, and the call's outcome is the failure the program names" {
    inline for (.{ connect.Code.canceled, connect.Code.deadline_exceeded }) |code| {
        var fixture: Chat = .{};
        try opened(&fixture);
        var sender = fixture.call.sender();
        fixture.metadata_arrives();
        try sender.send(&.{ .text = "a" });
        try sender.send(&.{ .text = "b" });
        fixture.call.cancel(.{ .code = code, .message = "stop" });
        // A second cancel, and a failure after it, change nothing.
        fixture.call.cancel(.{ .code = .unknown, .message = "again" });
        try testing.expectError(error.BodyStopped, sender.send(&.{ .text = "c" }));
        try fixture.taken();
        // Connect protocol, "Connection Closure": a client that cancels before S, or whose
        // deadline expires, closes with 1000. The message that waited does not leave.
        const frames = try fixture.read_sent();
        try testing.expectEqual(@as(usize, 2), frames.len);
        try testing.expect(frames[0].kind == .binary);
        try testing.expect(frames[1].kind == .close);
        try testing.expectEqual(websocket.CloseCode.normal, frames[1].code.?);
        try testing.expect(fixture.pool.ended());
        // The server's messages after the cancel are not read.
        fixture.note_arrives("late");
        fixture.frame(.text, "S{}");
        var response = fixture.call.read(fixture.storage());
        try testing.expect(try response.next(Note) == null);
        try testing.expectEqual(code, response.failure.?.code);
        try testing.expectEqualStrings("stop", response.failure.?.message);
    }
}

test "a cancel before the 101 closes with 1000 at the 101, and no M message leaves" {
    var fixture: Chat = .{};
    try fixture.start(&.{});
    fixture.call.cancel(.{ .code = .canceled, .message = "stop" });
    try testing.expectEqual(@as(usize, 0), fixture.pool.count);
    fixture.open();
    try expect_closed(&fixture, .canceled, .normal);
}

test "a cancel after S changes nothing: the call closed with 1000, and keeps the outcome of S" {
    var fixture: Chat = .{};
    try opened(&fixture);
    fixture.metadata_arrives();
    fixture.frame(.text, "S{}");
    fixture.call.cancel(.{ .code = .canceled, .message = "stop" });
    // Connect protocol, "Message Ordering and Cardinality": once S has arrived, the RPC's
    // outcome is the result carried in S.
    const frames = try fixture.read_sent();
    try testing.expectEqual(@as(usize, 1), frames.len);
    try testing.expectEqual(websocket.CloseCode.normal, frames[0].code.?);
    try testing.expect(fixture.pool.ended());
    var response = fixture.call.read(fixture.storage());
    try testing.expect(try response.next(Note) == null);
    try testing.expect(response.done);
    try testing.expect(response.failure == null);
}

test "a piece that the pool refuses is the sender's error, and the tunnel's own frames drop it" {
    var fixture: Chat = .{};
    try fixture.start(&.{});
    fixture.pool.refuses = true;
    // The M message does not leave, and the 101's callback reports nothing.
    fixture.open();
    try testing.expectEqual(@as(usize, 0), fixture.pool.count);
    var sender = fixture.call.sender();
    try testing.expectError(error.BodyStopped, sender.send(&.{ .text = "a" }));
    try testing.expectError(error.BodyStopped, sender.close_send());
    fixture.frame(.ping, "");
    try testing.expectEqual(@as(usize, 0), fixture.pool.count);
}
