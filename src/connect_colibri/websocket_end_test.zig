//! The tests of what follows the client's C message over WebSocket (decision 60): a message, a
//! Ping and a Close frame that arrive with it, and a message that arrives after the server's S
//! message. Test-only.
const std = @import("std");
const testing = std.testing;
const connect = @import("connect");
const websocket = @import("colibri").websocket;
const support = @import("websocket_test_support.zig");

const Fixture = support.Fixture;
const chat_path = "/test.Svc/Chat";
const sum_path = "/test.Svc/Sum";
/// The octets of the frames that a test sends at once.
const octets_max = 256;
/// RFC 6455 §7.4.1: the status codes of a normal closure and of a protocol error.
const close_normal = 1000;
const close_protocol_error = 1002;
/// The S message of a chat that read no note.
const ended = "S{\"metadata\":{\"x-count\":[\"0\"]}}";
/// RFC 6455 §5.3: a client masks each frame, with a key of its choice.
const mask_key: websocket.frame.MaskKey = "\x37\xfa\x21\x3d".*;
const violation = "S{\"error\":{\"code\":\"internal\",\"message\":\"a message after the client's end of stream\"}}";

/// The fixture is too large for a test's stack.
threadlocal var fixture: Fixture align(@alignOf(Fixture)) = undefined;

/// A fixture whose routes send no Ping.
fn start(path: []const u8) *Fixture {
    fixture = .{};
    fixture.app.websocket.ping_interval_ns = null;
    fixture.shake(.{ .path = path });
    fixture.send_text("M[]");
    return &fixture;
}

/// Sends the client's C message and the text message `after` as the octets of one read.
fn send_end_with(fx: *Fixture, after: []const u8) void {
    var octets: [octets_max]u8 = undefined;
    const end = fx.write_message(.text, "C", &octets);
    const next = fx.write_message(.text, after, octets[end.len..]);
    fx.send_octets(octets[0 .. end.len + next.len]);
}

test "Connect protocol, \"End of Stream and Cancellation\": a message that arrives with the C message is a protocol error, and the handler's end does not run" {
    var payload: [support.message_bytes + 1]u8 = undefined;
    const fx = start(chat_path);
    fx.send_note(.json, "one");
    send_end_with(fx, support.body_of(.json, "late", &payload));
    try fx.expect_text("M[]");
    try fx.expect_note(.json, "one");
    try fx.expect_text(violation);
    try fx.expect_close(close_protocol_error);
    try fx.expect_quiet();
    // The handler saw the message before the C message alone, and no end of the stream.
    try testing.expectEqual(@as(usize, 1), fx.app.handled);
    try testing.expectEqual(@as(usize, 0), fx.app.ends);
    try testing.expectEqual(@as(usize, 1), fx.app.finishes);
    try testing.expectEqual(@as(?connect.Code, .internal), fx.app.outcome);
}

test "Connect protocol, \"End of Stream and Cancellation\": a second C message and an M message after it are protocol errors" {
    var fx = start(chat_path);
    send_end_with(fx, "C");
    try fx.expect_text("M[]");
    try fx.expect_text(violation);
    try fx.expect_close(close_protocol_error);
    try testing.expectEqual(@as(usize, 0), fx.app.ends);
    fx = start(chat_path);
    send_end_with(fx, "M[]");
    try fx.expect_text("M[]");
    try fx.expect_text(violation);
    try fx.expect_close(close_protocol_error);
    try testing.expectEqual(@as(usize, 0), fx.app.ends);
}

test "Connect protocol, \"End of Stream and Cancellation\": a function handler does not run when a message arrives with the C message" {
    var payload: [support.message_bytes + 1]u8 = undefined;
    const fx = start(sum_path);
    fx.send_note(.json, "one");
    send_end_with(fx, support.body_of(.json, "late", &payload));
    try fx.expect_text("M[]");
    try fx.expect_text(violation);
    try fx.expect_close(close_protocol_error);
    try fx.expect_quiet();
    try testing.expectEqual(@as(usize, 0), fx.app.handled);
}

test "Connect protocol, \"End of Stream and Cancellation\": a Ping that arrives with the C message is answered, and the handler's end runs" {
    const fx = start(chat_path);
    var octets: [octets_max]u8 = undefined;
    const end = fx.write_message(.text, "C", &octets);
    const ping_len = try fx.client.write_ping(octets[end.len..], "", mask_key);
    fx.send_octets(octets[0 .. end.len + ping_len]);
    try testing.expectEqual(@as(usize, 1), fx.app.ends);
    // RFC 6455 §5.5.2: the Pong leaves before the server's own Close frame.
    try testing.expect(try fx.skip_pongs() > 0);
    try fx.expect_text("M[]");
    try fx.expect_text(ended);
    try fx.expect_close(close_normal);
    try fx.expect_quiet();
    try testing.expectEqual(@as(?connect.Code, null), fx.app.outcome);
}

test "Connect protocol, \"End of Stream and Cancellation\": a connection that closes with the C message cancels the call, and the server sends no S" {
    const fx = start(chat_path);
    var octets: [octets_max]u8 = undefined;
    const end = fx.write_message(.text, "C", &octets);
    const close_len = try fx.client.write_close(octets[end.len..], .{ .code = .normal }, mask_key);
    fx.send_octets(octets[0 .. end.len + close_len]);
    // The handler's end did not run: the connection closed before the server's S message.
    try testing.expectEqual(@as(usize, 0), fx.app.ends);
    try fx.expect_close(close_normal);
    try fx.expect_quiet();
    try testing.expect(fx.engine.ended);
}

test "Connect protocol, \"Message Ordering and Cardinality\": a message that arrives after the server's S message is discarded" {
    var payload: [support.message_bytes + 1]u8 = undefined;
    const fx = start(chat_path);
    fx.send_text("C");
    // The handler's end ran with the octets of the C message, and made the S message.
    try testing.expectEqual(@as(usize, 1), fx.app.ends);
    fx.send(.text, support.body_of(.json, "late", &payload));
    try fx.expect_text("M[]");
    try fx.expect_text(ended);
    try fx.expect_close(close_normal);
    try fx.expect_quiet();
    try testing.expectEqual(@as(usize, 0), fx.app.handled);
    try testing.expectEqual(@as(?connect.Code, null), fx.app.outcome);
}
