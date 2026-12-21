//! The tests of a call over WebSocket (decision 60): the handshake and a call that runs to its
//! end, through colibri's router. `websocket_errors_test.zig` holds the calls that fail.
//! Test-only.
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
const greet_path = "/test.Svc/Greet";
const count_path = "/test.Svc/Count";
const look_path = "/test.Svc/Look";
const ns_per_ms = 1_000_000;

/// The fixture is too large for a test's stack.
threadlocal var fixture: Fixture align(@alignOf(Fixture)) = undefined;

fn start() *Fixture {
    fixture = .{};
    return &fixture;
}

/// Requires the server's next message to be an S message whose error has `code`.
fn expect_error(fx: *Fixture, comptime code: []const u8) !void {
    const message = (try fx.next()) orelse return error.TestExpectedMessage;
    try testing.expect(message == .text);
    try testing.expectStringStartsWith(message.text, "S{\"error\":{\"code\":\"" ++ code ++ "\"");
}

test "Connect protocol, \"WebSocket-Response\": the 101 holds the key's accept value and the token it chose" {
    const fx = start();
    fx.shake(.{ .path = gather_path });
    try testing.expectEqual(http.Status.switching_protocols, fx.engine.status.?);
    try testing.expect(!fx.engine.ended);
    // RFC 6455 §1.3: the accept value of the example key.
    try testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", fx.engine.header("Sec-WebSocket-Accept").?);
    try testing.expectEqualStrings("connectrpc.1+json", fx.engine.header("Sec-WebSocket-Protocol").?);
    try testing.expectEqual(@as(?[]const u8, null), fx.engine.header("Sec-WebSocket-Extensions"));
    // The server waits for the client's M message, and writes nothing first.
    try fx.expect_quiet();
    try testing.expectEqual(@as(usize, 0), fx.app.calls);
}

test "Connect protocol, \"WebSocket-Response\": the server echoes one token of the ones the client offered" {
    const fx = start();
    fx.shake(.{ .path = gather_path, .protocols = &.{ "chat.v2", "connectrpc.1+proto, connectrpc.1+json" } });
    try testing.expectEqual(http.Status.switching_protocols, fx.engine.status.?);
    try testing.expectEqualStrings("connectrpc.1+proto", fx.engine.header("Sec-WebSocket-Protocol").?);
}

test "RFC 9110 §15.5.6: a GET that asks no upgrade gets 405 and the method the path takes" {
    const fx = start();
    fx.shake(.{ .path = gather_path, .upgrade = false });
    try testing.expectEqual(http.Status.method_not_allowed, fx.engine.status.?);
    try testing.expectEqualStrings("POST", fx.engine.header("allow").?);
    try testing.expect(fx.engine.ended);
    try testing.expectEqual(@as(usize, 0), fx.engine.taken);
}

test "Connect protocol, \"WebSocket-Request\": a path served as a GET answers a handshake with 400, and the GET with its message" {
    // A Unary-Get-Request of the note {"text":"hi"}.
    const query = "encoding=json&message=%7B%22text%22%3A%22hi%22%7D";
    var fx = start();
    fx.shake(.{ .path = look_path, .query = query });
    try testing.expectEqual(http.Status.bad_request, fx.engine.status.?);
    try testing.expect(fx.engine.ended);
    try testing.expectEqual(@as(usize, 0), fx.engine.taken);
    try testing.expectEqual(@as(usize, 0), fx.app.handled);
    fx = start();
    fx.shake(.{ .path = look_path, .query = query, .upgrade = false });
    try testing.expectEqual(http.Status.ok, fx.engine.status.?);
    try testing.expectEqualStrings("{\"text\":\"hi\"}", fx.engine.stream[0..fx.engine.taken]);
    try testing.expectEqual(@as(usize, 1), fx.app.handled);
}

test "RFC 6455 §4.2.2: a handshake with no key gets 400, and one of another version 426 with the version" {
    var fx = start();
    fx.shake(.{ .path = gather_path, .key = null });
    try testing.expectEqual(http.Status.bad_request, fx.engine.status.?);
    try testing.expect(fx.engine.ended);
    fx = start();
    fx.shake(.{ .path = gather_path, .version = "12" });
    try testing.expectEqual(http.Status.upgrade_required, fx.engine.status.?);
    try testing.expectEqualStrings("13", fx.engine.header("Sec-WebSocket-Version").?);
    try testing.expect(fx.engine.ended);
}

test "Connect protocol, \"WebSocket-Response\": a handshake that offers no token the server reads gets 400" {
    var fx = start();
    fx.shake(.{ .path = gather_path, .protocols = &.{} });
    try testing.expectEqual(http.Status.bad_request, fx.engine.status.?);
    try testing.expect(fx.engine.ended);
    fx = start();
    fx.shake(.{ .path = gather_path, .protocols = &.{"connectrpc.2+json"} });
    try testing.expectEqual(http.Status.bad_request, fx.engine.status.?);
    // A handshake with more lines of tokens than the route reads is refused the same way.
    fx = start();
    const token = "connectrpc.1+json";
    fx.shake(.{ .path = gather_path, .protocols = &.{ "a", "b", "c", "d", "e", "f", "g", "h", token } });
    try testing.expectEqual(http.Status.bad_request, fx.engine.status.?);
    fx = start();
    fx.shake(.{ .path = gather_path, .protocols = &.{ "a", "b", "c", "d", "e", "f", "g", token } });
    try testing.expectEqual(http.Status.switching_protocols, fx.engine.status.?);
}

test "RFC 9110 §5.1: the route reads the subprotocol header by its name in any case" {
    const fx = start();
    fx.shake(.{ .path = chat_path, .protocols = &.{}, .headers = &.{.{ .name = "sec-websocket-protocol", .value = "connectrpc.1+proto" }} });
    try testing.expectEqual(http.Status.switching_protocols, fx.engine.status.?);
    try testing.expectEqualStrings("connectrpc.1+proto", fx.engine.header("Sec-WebSocket-Protocol").?);
}

test "Connect protocol, \"Origin Validation\": a page of another origin gets 403, and a permitted one the upgrade" {
    var fx = start();
    fx.shake(.{ .path = gather_path, .origin = "https://evil.example" });
    try testing.expectEqual(http.Status.forbidden, fx.engine.status.?);
    try testing.expect(fx.engine.ended);
    try testing.expectEqual(@as(usize, 0), fx.engine.taken);
    // The deployment's own origin, by the Host field.
    fx = start();
    fx.shake(.{ .path = gather_path, .origin = "http://example.com" });
    try testing.expectEqual(http.Status.switching_protocols, fx.engine.status.?);
    // An origin the program permits.
    fx = start();
    fx.app.websocket.origins = &.{"https://app.example"};
    fx.shake(.{ .path = gather_path, .origin = "https://app.example" });
    try testing.expectEqual(http.Status.switching_protocols, fx.engine.status.?);
}

test "Connect protocol, \"Handshake Failures and In-Band Rejections\": a method that WebSocket does not carry gets unimplemented in band" {
    for ([_][]const u8{ greet_path, count_path }) |path| {
        const fx = start();
        fx.shake(.{ .path = path });
        try testing.expectEqual(http.Status.switching_protocols, fx.engine.status.?);
        // The rejection left with the 101, before any message of the client.
        const rejection_len = fx.engine.taken;
        try testing.expect(rejection_len > 0);
        // The messages the client had in flight are dropped.
        fx.send_text("M[]");
        fx.send_note(.json, "ab");
        fx.send_text("C");
        // The server waits for no M message of the client.
        try fx.expect_text("M[]");
        try expect_error(fx, "unimplemented");
        try fx.expect_close(1000);
        try fx.expect_quiet();
        // No handler ran, and the interceptors saw no call.
        try testing.expectEqual(@as(usize, 0), fx.app.handled);
        try testing.expectEqual(@as(usize, 0), fx.app.calls + fx.app.finishes);
        try testing.expectEqual(rejection_len, fx.engine.taken);
        try testing.expect(!fx.engine.ended);
        fx.answer_close();
        try testing.expect(fx.engine.ended);
        try testing.expectEqual(@as(usize, 0), fx.engine.cancelled);
    }
}

test "Connect protocol, \"Handshake Failures and In-Band Rejections\": a timeout that is no number, or 0, is rejected in band" {
    var fx = start();
    fx.shake(.{ .path = gather_path, .query = "connect-timeout-ms=soon" });
    try testing.expectEqual(http.Status.switching_protocols, fx.engine.status.?);
    try fx.expect_text("M[]");
    try expect_error(fx, "invalid_argument");
    try fx.expect_close(1000);
    fx = start();
    fx.shake(.{ .path = gather_path, .query = "connect-timeout-ms=0" });
    try fx.expect_text("M[]");
    try expect_error(fx, "deadline_exceeded");
    try fx.expect_close(1000);
    try testing.expectEqual(@as(usize, 0), fx.app.calls);
    // A timeout the server reads is the call's.
    fx = start();
    fx.shake(.{ .path = gather_path, .query = "connect-timeout-ms=250" });
    try fx.expect_quiet();
    fx.send_text("M[]");
    try testing.expectEqual(@as(?u64, 250 * ns_per_ms), fx.app.timeout_ns);
}

test "Connect protocol, \"WebSocket Streaming RPCs\": a client stream's handler takes each message and answers once" {
    const fx = start();
    fx.shake(.{ .path = gather_path, .headers = &.{.{ .name = "X-Path", .value = "from-handshake" }} });
    fx.send_text("M[]");
    try testing.expectEqual(@as(usize, 1), fx.app.calls);
    try testing.expectEqual(@as(?u64, null), fx.app.timeout_ns);
    fx.send_note(.json, "ab");
    fx.send_note(.json, "cd");
    try testing.expectEqual(@as(usize, 2), fx.app.handled);
    try testing.expectEqual(@as(usize, 2), fx.app.messages);
    // The handler answers at the client's end of stream, so nothing left yet.
    try fx.expect_quiet();
    fx.send_text("C");
    try fx.expect_text("M[[\"x-seen\",\"none\"]]");
    try fx.expect_note(.json, "abcd");
    try fx.expect_text("S{\"metadata\":{\"x-path\":[\"from-handshake\"]}}");
    try fx.expect_close(1000);
    try fx.expect_quiet();
    try testing.expectEqual(@as(usize, 1), fx.app.ends);
    try testing.expectEqual(@as(usize, 1), fx.app.finishes);
    try testing.expectEqual(@as(?connect.Code, null), fx.app.outcome);
    try testing.expectEqual(@as(u64, 2), fx.app.received);
    // Connect protocol, "Connection Closure": the server reads on until the client's Close frame,
    // and then ends its response, which closes the connection.
    try testing.expect(!fx.engine.ended);
    fx.answer_close();
    try testing.expect(fx.engine.ended);
    try testing.expectEqual(@as(usize, 0), fx.engine.cancelled);
}

test "Connect protocol, \"WebSocket-Message\": with the binary codec B is a binary frame, and M and S stay text" {
    const fx = start();
    fx.shake(.{ .path = gather_path, .protocols = &.{"connectrpc.1+proto"} });
    fx.send_text("M[]");
    fx.send_note(.proto, "ab");
    // A note with no text is a message of no octets.
    fx.send(.binary, "B");
    fx.send_note(.proto, "cd");
    fx.send_text("C");
    try testing.expectEqual(@as(usize, 3), fx.app.handled);
    try fx.expect_text("M[[\"x-seen\",\"none\"]]");
    try fx.expect_note(.proto, "abcd");
    try fx.expect_text("S{\"metadata\":{\"x-path\":[\"none\"]}}");
    try fx.expect_close(1000);
}

test "Connect protocol, \"Message Ordering and Cardinality\": a bidirectional stream answers each message while the client sends" {
    const fx = start();
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[]");
    try fx.expect_quiet();
    fx.send_note(.json, "one");
    // The server's M message leaves before its first B.
    try fx.expect_text("M[]");
    try fx.expect_note(.json, "one");
    try fx.expect_quiet();
    fx.send_note(.json, "two");
    try fx.expect_note(.json, "two");
    fx.send_text("C");
    try fx.expect_text("S{\"metadata\":{\"x-count\":[\"2\"]}}");
    try fx.expect_close(1000);
    try testing.expectEqual(@as(u64, 2), fx.app.sent);
    try testing.expectEqual(@as(u64, 2), fx.app.received);
    try testing.expectEqual(@as(?connect.Code, null), fx.app.outcome);
}

test "Connect protocol, \"Message Ordering and Cardinality\": a stream of no message gets M and S alone" {
    const fx = start();
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[]");
    fx.send_text("C");
    try fx.expect_text("M[]");
    try fx.expect_text("S{\"metadata\":{\"x-count\":[\"0\"]}}");
    try fx.expect_close(1000);
    try fx.expect_quiet();
}

test "decision 60: a function handler takes its whole request at the client's end of stream" {
    const fx = start();
    fx.shake(.{ .path = sum_path });
    fx.send_text("M[]");
    // Decision 60 as amended on 2026-12-20: the interceptors start at the M message, and the
    // handler takes the whole request at the client's C.
    try testing.expectEqual(@as(usize, 1), fx.app.calls);
    fx.send_note(.json, "a");
    fx.send_note(.json, "b");
    try testing.expectEqual(@as(usize, 0), fx.app.handled);
    try fx.expect_quiet();
    fx.send_text("C");
    try testing.expectEqual(@as(usize, 1), fx.app.calls);
    try testing.expectEqual(@as(usize, 1), fx.app.handled);
    try testing.expectEqual(@as(usize, 2), fx.app.messages);
    try fx.expect_text("M[[\"x-seen\",\"none\"]]");
    try fx.expect_note(.json, "many");
    try fx.expect_text("S{}");
    try fx.expect_close(1000);
    try testing.expectEqual(@as(u64, 2), fx.app.received);
    try testing.expectEqual(@as(usize, 1), fx.app.finishes);
}

test "decision 60: a function handler of a request with no message answers too" {
    const fx = start();
    fx.shake(.{ .path = sum_path, .protocols = &.{"connectrpc.1+proto"} });
    fx.send_text("M[]");
    fx.send_text("C");
    try fx.expect_text("M[[\"x-seen\",\"none\"]]");
    try fx.expect_note(.proto, "none");
    try fx.expect_text("S{}");
    try fx.expect_close(1000);
}

test "RFC 6455 §5.4: a message in fragments, and frames cut at each octet, read as whole messages" {
    const fx = start();
    fx.shake(.{ .path = chat_path });
    fx.send_fragments(.text, "M[]", 1);
    var payload: [support.message_bytes]u8 = undefined;
    const body = support.body_of(.json, "split", &payload);
    fx.send_fragments(.text, body, body.len / 2);
    try fx.expect_text("M[]");
    try fx.expect_note(.json, "split");
    var frames: [support.message_bytes]u8 = undefined;
    for (fx.write_message(.text, support.body_of(.json, "bytes", &payload), &frames)) |octet| fx.send_octets(&.{octet});
    try fx.expect_note(.json, "bytes");
    // Two frames in one piece of the tunnel.
    const first = fx.write_message(.text, support.body_of(.json, "x", &payload), &frames);
    const both = fx.write_message(.text, "C", frames[first.len..]);
    fx.send_octets(frames[0 .. first.len + both.len]);
    try fx.expect_note(.json, "x");
    try fx.expect_text("S{\"metadata\":{\"x-count\":[\"3\"]}}");
    try fx.expect_close(1000);
}

test "RFC 6455 §5.5.3: the server answers a Ping with a Pong of the same payload, in the stream" {
    const fx = start();
    fx.shake(.{ .path = chat_path });
    fx.send_ping("first");
    const pong = (try fx.next()).?;
    try testing.expectEqualStrings("first", pong.pong);
    fx.send_text("M[]");
    fx.send_ping("");
    try testing.expectEqualStrings("", (try fx.next()).?.pong);
    fx.send_note(.json, "one");
    try fx.expect_text("M[]");
    try fx.expect_note(.json, "one");
}

test "Connect protocol, \"Request Metadata and Allow List\": a key on the allow list replaces the handshake's header" {
    const fx = start();
    fx.app.websocket.allowed_metadata = &.{ "x-token", "x-other" };
    fx.shake(.{ .path = gather_path, .headers = &.{
        .{ .name = "X-Token", .value = "from-handshake" },
        .{ .name = "X-Path", .value = "kept" },
    } });
    fx.send_text("M[[\"x-token\",\"from-metadata\"]]");
    fx.send_text("C");
    try fx.expect_text("M[[\"x-seen\",\"from-metadata\"]]");
    try fx.expect_note(.json, "");
    try fx.expect_text("S{\"metadata\":{\"x-path\":[\"kept\"]}}");
    try fx.expect_close(1000);
}

test "Connect protocol, \"Request Metadata and Allow List\": a function handler reads the M message's keys too" {
    const fx = start();
    fx.app.websocket.allowed_metadata = &.{"x-token"};
    fx.shake(.{ .path = sum_path });
    fx.send_text("M[[\"x-token\",\"t1\"]]");
    fx.send_note(.json, "a");
    fx.send_text("C");
    try fx.expect_text("M[[\"x-seen\",\"t1\"]]");
    try fx.expect_note(.json, "one");
}

test "Connect protocol, \"Compression and Size Limits\": compression stays off unless the program and the client agree" {
    // The program gave no decoders, so the server declines the client's offer.
    var fx = start();
    fx.shake(.{ .path = chat_path, .extensions = websocket.deflate.offer });
    try testing.expectEqual(http.Status.switching_protocols, fx.engine.status.?);
    try testing.expectEqual(@as(?[]const u8, null), fx.engine.header("Sec-WebSocket-Extensions"));
    // The client offered nothing.
    fx = start();
    fx.enable_deflate();
    fx.shake(.{ .path = chat_path });
    try testing.expectEqual(@as(?[]const u8, null), fx.engine.header("Sec-WebSocket-Extensions"));
}

test "RFC 7692 §7: permessage-deflate with no context takeover compresses the messages of both sides" {
    const fx = start();
    fx.enable_deflate();
    fx.shake(.{ .path = chat_path, .extensions = websocket.deflate.offer });
    try testing.expectEqualStrings("permessage-deflate; server_no_context_takeover; client_no_context_takeover", fx.engine.header("Sec-WebSocket-Extensions").?);
    fx.send_text("M[]");
    const text: [support.message_bytes - 32]u8 = @splat('a');
    fx.send_note(.json, &text);
    try fx.expect_text("M[]");
    try fx.expect_note(.json, &text);
    // The server's long message left compressed: in fewer octets than its text.
    try testing.expect(fx.engine.taken < text.len / 2);
    // A short message leaves as it is.
    const before = fx.engine.taken;
    fx.send_note(.json, "short");
    try fx.expect_note(.json, "short");
    const frame_header_len = 2;
    try testing.expectEqual("B{\"text\":\"short\"}".len + frame_header_len, fx.engine.taken - before);
    // A message of `websocket_compress_len_min` octets, its marker included, leaves compressed,
    // and one of an octet less leaves as it is.
    const letters: [constants.websocket_compress_len_min - "B{\"text\":\"\"}".len]u8 = @splat('a');
    var sent = fx.engine.taken;
    fx.send_note(.json, &letters);
    try fx.expect_note(.json, &letters);
    try testing.expect(fx.engine.taken - sent < letters.len);
    sent = fx.engine.taken;
    fx.send_note(.json, letters[1..]);
    try fx.expect_note(.json, letters[1..]);
    try testing.expect(fx.engine.taken - sent > letters.len);
    fx.send_text("C");
    try fx.expect_text("S{\"metadata\":{\"x-count\":[\"4\"]}}");
    try fx.expect_close(1000);
    try testing.expectEqual(@as(usize, 1), fx.decoders_free());
}

test "a WebSocket call counts its messages past a u32's largest value" {
    const fx = start();
    fx.app.count_start = std.math.maxInt(u32);
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[]");
    fx.send_note(.json, "one");
    try fx.expect_text("M[]");
    try fx.expect_note(.json, "one");
    fx.send_note(.json, "two");
    try fx.expect_note(.json, "two");
    fx.send_text("C");
    try fx.expect_text("S{\"metadata\":{\"x-count\":[\"4294967297\"]}}");
    try fx.expect_close(1000);
    try testing.expectEqual(@as(u64, std.math.maxInt(u32)) + 2, fx.app.received);
    try testing.expectEqual(@as(u64, std.math.maxInt(u32)) + 2, fx.app.sent);
}
