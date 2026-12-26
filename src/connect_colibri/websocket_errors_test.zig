//! The tests of a call over WebSocket that fails (decision 60): protocol errors, limits, a call
//! the handler or an interceptor ends, and how the tunnel closes. Test-only.
const std = @import("std");
const testing = std.testing;
const connect = @import("connect");
const websocket = @import("colibri").websocket;
const http = @import("colibri").http;
const constants = @import("constants.zig");
const support = @import("websocket_test_support.zig");

const Fixture = support.Fixture;
const gather_path = "/test.Svc/Gather";
const chat_path = "/test.Svc/Chat";
const sum_path = "/test.Svc/Sum";

/// The fixture is too large for a test's stack.
threadlocal var fixture: Fixture align(@alignOf(Fixture)) = undefined;

fn start() *Fixture {
    fixture = .{};
    return &fixture;
}

/// Requires the server's next message to be the S message of an error with `code` and `message`.
fn expect_error(fx: *Fixture, comptime code: []const u8, comptime message: []const u8) !void {
    try fx.expect_text("S{\"error\":{\"code\":\"" ++ code ++ "\",\"message\":\"" ++ message ++ "\"}}");
}

/// RFC 6455 §7.4.1: the status code of a protocol error.
const close_protocol_error = 1002;

/// Requires what ends a stream at a protocol error: the S message, and a Close frame with 1002
/// (Connect protocol, "Protocol Errors").
fn expect_protocol_error(fx: *Fixture, comptime code: []const u8, comptime message: []const u8) !void {
    try expect_error(fx, code, message);
    try fx.expect_close(close_protocol_error);
    try fx.expect_quiet();
}

test "Connect protocol, \"Message Ordering and Cardinality\": a first message that is not M ends the stream" {
    const fx = start();
    fx.shake(.{ .path = chat_path });
    fx.send_note(.json, "early");
    // The server sends its M message first, as it sent none.
    try fx.expect_text("M[]");
    try expect_protocol_error(fx, "internal", "the first websocket message is not a metadata message");
    try testing.expectEqual(@as(usize, 0), fx.app.handled);
    // The interceptors saw no call, so they see no outcome.
    try testing.expectEqual(@as(usize, 0), fx.app.calls + fx.app.finishes);
    try testing.expect(!fx.engine.ended);
    fx.answer_close();
    try testing.expect(fx.engine.ended);
}

test "Connect protocol, \"Message Ordering and Cardinality\": a second M message ends the stream" {
    const fx = start();
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[]");
    fx.send_note(.json, "one");
    fx.send_text("M[]");
    try fx.expect_text("M[]");
    try fx.expect_note(.json, "one");
    try expect_protocol_error(fx, "internal", "a second metadata message");
    // The interceptors saw the call, so they see how it ended.
    try testing.expectEqual(@as(usize, 1), fx.app.finishes);
    try testing.expectEqual(@as(?connect.Code, .internal), fx.app.outcome);
}

test "Connect protocol, \"WebSocket-Message\": an unknown marker, an empty message and a wrong frame type end the stream" {
    var fx = start();
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[]");
    fx.send_text("X{}");
    try fx.expect_text("M[]");
    try fx.expect_text("S{\"error\":{\"code\":\"internal\",\"message\":\"websocket message has an unknown marker\"}}");
    try fx.expect_close(1002);
    fx = start();
    fx.shake(.{ .path = chat_path });
    fx.send_text("");
    try fx.expect_text("M[]");
    try fx.expect_text("S{\"error\":{\"code\":\"internal\",\"message\":\"websocket message has no marker\"}}");
    try fx.expect_close(1002);
    // M is a text frame, whatever the codec.
    fx = start();
    fx.shake(.{ .path = chat_path });
    fx.send(.binary, "M[]");
    try fx.expect_text("M[]");
    try fx.expect_text("S{\"error\":{\"code\":\"internal\",\"message\":\"websocket message must be a text frame\"}}");
    try fx.expect_close(1002);
    // B is a text frame with the JSON codec, and a binary one with the binary codec.
    fx = start();
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[]");
    fx.send(.binary, "B{}");
    try fx.expect_text("M[]");
    try fx.expect_text("S{\"error\":{\"code\":\"internal\",\"message\":\"websocket message must be a text frame\"}}");
    try fx.expect_close(1002);
    fx = start();
    fx.shake(.{ .path = chat_path, .protocols = &.{"connectrpc.1+proto"} });
    fx.send_text("M[]");
    fx.send_text("B");
    try fx.expect_text("M[]");
    try fx.expect_text("S{\"error\":{\"code\":\"internal\",\"message\":\"websocket message must be a binary frame\"}}");
    try fx.expect_close(1002);
}

test "Connect protocol, \"Protocol Errors\": a B payload that does not decode gets invalid_argument and 1002" {
    for ([_][]const u8{ chat_path, sum_path }) |path| {
        const fx = start();
        fx.shake(.{ .path = path });
        fx.send_text("M[]");
        fx.send_text("B{\"text\":");
        try fx.expect_text("M[]");
        const message = (try fx.next()).?;
        try testing.expectStringStartsWith(message.text, "S{\"error\":{\"code\":\"invalid_argument\"");
        try fx.expect_close(1002);
        try fx.expect_quiet();
        try testing.expectEqual(@as(usize, 0), fx.app.handled);
    }
}

test "Connect protocol, \"Protocol Errors\": an M payload that is no metadata gets internal and 1002" {
    for ([_][]const u8{ "M{}", "M[[\"a\"]]", "M[[\"a\",1]]", "M[[\"X-Upper\",\"v\"]]" }) |text| {
        const fx = start();
        fx.app.websocket.allowed_metadata = &.{ "a", "x-upper" };
        fx.shake(.{ .path = chat_path });
        fx.send_text(text);
        try fx.expect_text("M[]");
        try expect_protocol_error(fx, "internal", "the websocket metadata message is not valid");
        try testing.expectEqual(@as(usize, 0), fx.app.calls);
    }
}

test "Connect protocol, \"Request Metadata and Allow List\": a key off the allow list, and a reserved key, end the stream" {
    var fx = start();
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[[\"x-token\",\"t1\"]]");
    try fx.expect_text("M[]");
    try expect_protocol_error(fx, "internal", "metadata key \\\"x-token\\\" is not on the allow list");
    try testing.expectEqual(@as(usize, 0), fx.app.calls);
    // The allow list admits no reserved key.
    fx = start();
    fx.app.websocket.allowed_metadata = &.{ "x-token", "connect-timeout-ms" };
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[[\"x-token\",\"t1\"],[\"connect-timeout-ms\",\"5\"]]");
    try fx.expect_text("M[]");
    try expect_protocol_error(fx, "internal", "metadata key \\\"connect-timeout-ms\\\" is a reserved name");
}

test "RFC 6455 §8.1: text that is not UTF-8 fails the connection with 1007, and no S message" {
    const fx = start();
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[]");
    fx.send_note(.json, "one");
    fx.send_text("B{\"text\":\"\xff\"}");
    try fx.expect_text("M[]");
    try fx.expect_note(.json, "one");
    try fx.expect_close(1007);
    try fx.expect_quiet();
    // RFC 6455 §7.1.7: a server that failed the connection closes it, and reads no more.
    try testing.expect(fx.engine.ended);
    try testing.expectEqual(@as(usize, 1), fx.app.handled);
}

test "RFC 6455 §5.1: a client's frame with no mask fails the connection with 1002, and no S message" {
    const fx = start();
    fx.shake(.{ .path = chat_path });
    // A text frame of "M[]" whose mask bit is clear.
    fx.send_octets("\x81\x03M[]");
    try fx.expect_close(1002);
    try fx.expect_quiet();
    try testing.expect(fx.engine.ended);
    // What the client sends after it is dropped.
    fx.send_octets("\x81\x03M[]");
    try fx.expect_quiet();
    try testing.expectEqual(@as(usize, 0), fx.engine.cancelled);
}

test "Connect protocol, \"Compression and Size Limits\": a message past the limit closes with 1009, and the marker does not count" {
    const limit = "{\"text\":\"abcde\"}".len;
    var fx = start();
    fx.app.message_receive_limit = limit;
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[]");
    fx.send_note(.json, "abcde");
    try fx.expect_text("M[]");
    try fx.expect_note(.json, "abcde");
    fx.send_note(.json, "abcdef");
    try fx.expect_close(1009);
    try fx.expect_quiet();
    try testing.expect(fx.engine.ended);
    try testing.expectEqual(@as(usize, 1), fx.app.handled);
    // The same message in two frames passes the limit at its second frame.
    fx = start();
    fx.app.message_receive_limit = limit;
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[]");
    var payload: [support.message_bytes]u8 = undefined;
    fx.send_fragments(.text, support.body_of(.json, "abcdef", &payload), limit);
    try fx.expect_close(1009);
    try testing.expectEqual(@as(usize, 0), fx.app.handled);
}

test "Connect protocol, \"Compression and Size Limits\": a compressed message that inflates past the limit closes with 1009" {
    const fx = start();
    fx.enable_deflate();
    fx.app.message_receive_limit = 64;
    fx.shake(.{ .path = chat_path, .extensions = websocket.deflate.offer });
    fx.send_text("M[]");
    const text: [support.message_bytes - 32]u8 = @splat('a');
    fx.send_note(.json, &text);
    try fx.expect_close(1009);
    try fx.expect_quiet();
    try testing.expectEqual(@as(usize, 0), fx.app.handled);
    // The decoder of the message that failed is free again.
    try testing.expectEqual(@as(usize, 1), fx.decoders_free());
}

test "decision 60: a request longer than a function handler's storage gets resource_exhausted and 1009" {
    const fx = start();
    fx.shake(.{ .path = sum_path });
    fx.send_text("M[]");
    const text: [support.whole_message_bytes - 16]u8 = @splat('a');
    // Each message takes its octets and the five of an envelope's prefix.
    const fitting = support.request_bytes / (text.len + "{\"text\":\"\"}".len + 5);
    for (0..fitting) |_| fx.send_note(.json, &text);
    try fx.expect_quiet();
    fx.send_note(.json, &text);
    try fx.expect_text("M[]");
    try expect_error(fx, "resource_exhausted", "request larger than the server reads");
    try fx.expect_close(1009);
    try fx.expect_quiet();
    try testing.expectEqual(@as(usize, 0), fx.app.handled);
}

test "Connect protocol, \"End of Stream and Cancellation\": an error of the handler or of an interceptor ends the stream with S and 1000" {
    var fx = start();
    fx.app.fail_at = 2;
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[]");
    fx.send_note(.json, "one");
    fx.send_note(.json, "two");
    // The client's messages in flight after the S message are dropped.
    fx.send_note(.json, "three");
    fx.send_text("C");
    try fx.expect_text("M[]");
    try fx.expect_note(.json, "one");
    try expect_error(fx, "aborted", "gave up");
    try fx.expect_close(1000);
    try fx.expect_quiet();
    try testing.expectEqual(@as(usize, 2), fx.app.handled);
    try testing.expectEqual(@as(usize, 0), fx.app.ends);
    try testing.expectEqual(@as(?connect.Code, .aborted), fx.app.outcome);
    try testing.expectEqual(@as(usize, 1), fx.app.finishes);
    // An interceptor that refuses the call.
    fx = start();
    fx.app.refuse_call = true;
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[]");
    try fx.expect_text("M[]");
    try expect_error(fx, "permission_denied", "not you");
    try fx.expect_close(1000);
    try testing.expectEqual(@as(usize, 1), fx.app.finishes);
    // Decision 60 as amended on 2026-12-20: the same for a function handler, whose interceptors
    // start at the M message too, so the refusal leaves before the rest of the request.
    fx = start();
    fx.app.refuse_call = true;
    fx.shake(.{ .path = sum_path });
    fx.send_text("M[]");
    try fx.expect_text("M[]");
    try expect_error(fx, "permission_denied", "not you");
    try fx.expect_close(1000);
    try testing.expectEqual(@as(usize, 1), fx.app.finishes);
    try testing.expectEqual(@as(usize, 0), fx.app.handled);
}

test "Connect protocol, \"Response Metadata\": a response key that begins with connect- fails the call with internal" {
    const reserved = "the response holds a metadata key that begins with connect-";
    // In the M message of a client stream: the message does not leave.
    var fx = start();
    fx.app.reserved_header = true;
    fx.shake(.{ .path = gather_path });
    fx.send_text("M[]");
    fx.send_note(.json, "ab");
    fx.send_text("C");
    try fx.expect_text("M[[\"x-seen\",\"none\"]]");
    try fx.expect_text("S{\"error\":{\"code\":\"internal\",\"message\":\"" ++ reserved ++ "\"},\"metadata\":{\"x-path\":[\"none\"]}}");
    try fx.expect_close(1000);
    try fx.expect_quiet();
    // In the S message.
    fx = start();
    fx.app.reserved_trailer = true;
    fx.shake(.{ .path = gather_path });
    fx.send_text("M[]");
    fx.send_text("C");
    try fx.expect_text("M[[\"x-seen\",\"none\"]]");
    try fx.expect_note(.json, "");
    try fx.expect_text("S{\"error\":{\"code\":\"internal\",\"message\":\"" ++ reserved ++ "\"},\"metadata\":{\"x-path\":[\"none\"]}}");
    try fx.expect_close(1000);
    // In the M message of a bidirectional stream, whose handler goes on.
    fx = start();
    fx.app.reserved_header = true;
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[]");
    fx.send_note(.json, "one");
    try fx.expect_text("M[]");
    try fx.expect_quiet();
    fx.send_text("C");
    try fx.expect_text("S{\"error\":{\"code\":\"internal\",\"message\":\"" ++ reserved ++ "\"},\"metadata\":{\"x-count\":[\"1\"]}}");
    try fx.expect_close(1000);
}

test "Connect protocol, \"End of Stream and Cancellation\": a client's Close frame before S cancels the call, with no S" {
    const fx = start();
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[]");
    fx.send_note(.json, "one");
    fx.send_close(.going_away);
    try fx.expect_text("M[]");
    try fx.expect_note(.json, "one");
    // RFC 6455 §5.5.1: the server answers the Close frame, and closes the connection.
    try fx.expect_close(1001);
    try fx.expect_quiet();
    try testing.expect(fx.engine.ended);
    try testing.expectEqual(@as(usize, 0), fx.app.ends);
    try testing.expectEqual(@as(usize, 0), fx.engine.cancelled);
}

test "Connect protocol, \"Connection Closure\": after its Close frame the server reads a bounded count of octets, and closes" {
    const fx = start();
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[]");
    fx.send_text("C");
    const closing_len = fx.engine.taken;
    // Messages of the limit's octets together: the server still reads.
    const text: [constants.websocket_frame_bytes]u8 = @splat('a');
    for (0..constants.websocket_drain_bytes_max / text.len) |_| fx.send_text(&text);
    try testing.expect(!fx.engine.ended);
    // One octet more passes the limit, and the server closes.
    fx.send_text("a");
    try testing.expect(fx.engine.ended);
    // The server wrote nothing for what it dropped.
    try testing.expectEqual(closing_len, fx.engine.taken);
    try testing.expectEqual(@as(usize, 0), fx.app.handled);
}

test "decision 60: a request that fills a function handler's storage to its last octet ends as any other" {
    const fx = start();
    fx.shake(.{ .path = sum_path });
    fx.send_text("M[]");
    // Four notes fill the storage: each is an envelope of five octets, and `{"text":""}` around
    // 48 letters.
    const text: [support.whole_message_bytes - 16]u8 = @splat('a');
    for (0..4) |_| fx.send_note(.json, &text);
    fx.send_text("C");
    try fx.expect_text("M[[\"x-seen\",\"none\"]]");
    try fx.expect_note(.json, "many");
    try fx.expect_text("S{}");
    try fx.expect_close(1000);
    try testing.expectEqual(@as(usize, 1), fx.app.handled);
}

test "decision 60: a request of one octet more than a function handler's storage gets resource_exhausted" {
    const fx = start();
    fx.shake(.{ .path = sum_path });
    fx.send_text("M[]");
    const text: [support.whole_message_bytes - 16 + 1]u8 = @splat('a');
    for (0..3) |_| fx.send_note(.json, text[1..]);
    try fx.expect_quiet();
    // The fourth note holds one letter more, which the storage has space for and the request
    // has not.
    fx.send_note(.json, &text);
    try fx.expect_text("M[]");
    try expect_error(fx, "resource_exhausted", "request larger than the server reads");
    try fx.expect_close(1009);
    try testing.expectEqual(@as(usize, 0), fx.app.handled);
}

test "decision 60: the rest of a compressed message that passed the storage is dropped, and the server reads on" {
    const fx = start();
    fx.enable_deflate();
    fx.shake(.{ .path = sum_path, .extensions = websocket.deflate.offer });
    fx.send_text("M[]");
    const text: [support.whole_message_bytes - 16]u8 = @splat('a');
    for (0..4) |_| fx.send_note(.json, &text);
    // The fifth note passes the storage at its second octet, while the client's frame still
    // holds the rest of it.
    fx.send_note(.json, &text);
    try fx.expect_text("M[]");
    try expect_error(fx, "resource_exhausted", "request larger than the server reads");
    try fx.expect_close(1009);
    try fx.expect_quiet();
    // The server inflated the rest over the storage's start, so it reads the client's Close
    // frame behind it.
    try testing.expect(!fx.engine.ended);
    fx.answer_close();
    try testing.expect(fx.engine.ended);
    try testing.expectEqual(@as(usize, 0), fx.app.handled);
    try testing.expectEqual(@as(usize, 1), fx.decoders_free());
}

test "Connect protocol, \"Connection Closure\": an S message that the server cannot write closes with 1011" {
    const fx = start();
    fx.app.long_failure = true;
    fx.shake(.{ .path = gather_path });
    fx.send_text("M[]");
    fx.send_note(.json, "one");
    // The error's message passes the space of an S message, so the M message and the Close frame
    // leave alone.
    try fx.expect_text("M[]");
    try fx.expect_close(1011);
    try fx.expect_quiet();
    try testing.expectEqual(@as(?connect.Code, .aborted), fx.app.outcome);
}

test "Connect protocol, \"Response Metadata\": response headers that no M message holds fail the call with internal" {
    const fx = start();
    fx.app.long_header = true;
    fx.shake(.{ .path = gather_path });
    fx.send_text("M[]");
    fx.send_note(.json, "one");
    fx.send_text("C");
    // The M message leaves with no metadata, and no B message follows it.
    try fx.expect_text("M[]");
    try fx.expect_text("S{\"error\":{\"code\":\"internal\",\"message\":\"the response's headers do not fit a websocket metadata message\"},\"metadata\":{\"x-path\":[\"none\"]}}");
    try fx.expect_close(1000);
    try fx.expect_quiet();
}

test "decision 60: a handshake that the route refused has no tunnel, whatever follows it" {
    const fx = start();
    // A hostile client sends content after a GET that the route answers with 400.
    fx.shake(.{ .path = chat_path, .key = null, .end = false });
    try testing.expectEqual(http.Status.bad_request, fx.engine.status.?);
    fx.send_octets("\x81\x83\x37\xfa\x21\x3dM[]");
    try testing.expectEqual(@as(usize, 0), fx.engine.taken);
    try testing.expectEqual(@as(usize, 0), fx.engine.cancelled);
    fx.finish(.{ .cancelled = .closed });
    try testing.expectEqual(@as(usize, 0), fx.app.calls);
}

test "decision 60: the close of the transport gives the decoder of a message in progress back" {
    const fx = start();
    fx.enable_deflate();
    fx.shake(.{ .path = chat_path, .extensions = websocket.deflate.offer });
    fx.send_text("M[]");
    const text: [support.message_bytes - 32]u8 = @splat('a');
    var payload: [support.message_bytes + 1]u8 = undefined;
    var frames: [support.message_bytes * 2]u8 = undefined;
    const frame = fx.write_message(.text, support.body_of(.json, &text, &payload), &frames);
    fx.send_octets(frame[0 .. frame.len / 2]);
    try testing.expectEqual(@as(usize, 0), fx.decoders_free());
    fx.finish(.{ .cancelled = .closed });
    try testing.expectEqual(@as(usize, 1), fx.decoders_free());
}
