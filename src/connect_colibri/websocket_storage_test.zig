//! The tests of a call over WebSocket that passes a limit of the route's storage (decision 60):
//! the metadata the call keeps, the decode's tokens and storage, and the head of the handshake.
//! Test-only.
const std = @import("std");
const testing = std.testing;
const http = @import("colibri").http;
const constants = @import("constants.zig");
const support = @import("websocket_test_support.zig");

const Fixture = support.Fixture;
const gather_path = "/test.Svc/Gather";
const sum_path = "/test.Svc/Sum";
const tally_path = "/test.Svc/Tally";
/// RFC 6455 §7.4.1: the status code of a message too big to process.
const close_too_big = 1009;
const close_normal = 1000;
const too_much_metadata = "S{\"error\":{\"code\":\"resource_exhausted\",\"message\":\"request metadata larger than the server keeps\"}}";

/// The fixture is too large for a test's stack.
threadlocal var fixture: Fixture align(@alignOf(Fixture)) = undefined;

fn start() *Fixture {
    fixture = .{};
    return &fixture;
}

/// An M message of the key x-token with `values` values, each "v".
fn metadata_of(comptime values: usize) []const u8 {
    return "M[[\"x-token\"" ++ ",\"v\"" ** values ++ "]]";
}

test "statuscodes.md, RESOURCE_EXHAUSTED: an M message with more values than the call keeps ends the stream with 1009" {
    // The call keeps the handshake's Host line too, so the M message's values pass its space
    // by one.
    var fx = start();
    fx.app.websocket.allowed_metadata = &.{"x-token"};
    fx.shake(.{ .path = gather_path });
    fx.send_text(comptime metadata_of(constants.request_headers_max));
    try fx.expect_text("M[]");
    try fx.expect_text(too_much_metadata);
    try fx.expect_close(close_too_big);
    try fx.expect_quiet();
    try testing.expectEqual(@as(usize, 0), fx.app.calls);
    // One value fewer fits, and the call runs.
    fx = start();
    fx.app.websocket.allowed_metadata = &.{"x-token"};
    fx.shake(.{ .path = gather_path });
    fx.send_text(comptime metadata_of(constants.request_headers_max - 1));
    fx.send_text("C");
    try fx.expect_text("M[[\"x-seen\",\"v\"]]");
    try testing.expectEqual(@as(usize, 1), fx.app.calls);
    // One value more passes the space of the M message itself.
    fx = start();
    fx.app.websocket.allowed_metadata = &.{"x-token"};
    fx.shake(.{ .path = gather_path });
    fx.send_text(comptime metadata_of(constants.request_headers_max + 1));
    try fx.expect_text("M[]");
    try fx.expect_text(too_much_metadata);
    try fx.expect_close(close_too_big);
    try testing.expectEqual(@as(usize, 0), fx.app.calls);
}

test "statuscodes.md, RESOURCE_EXHAUSTED: an M message with a value longer than the route's tokens ends the stream with 1009" {
    const fx = start();
    fx.app.websocket.allowed_metadata = &.{"x-token"};
    fx.shake(.{ .path = tally_path });
    fx.send_text("M[[\"x-token\",\"" ++ "v" ** (support.tally_token_bytes + 1) ++ "\"]]");
    try fx.expect_text("M[]");
    try fx.expect_text(too_much_metadata);
    try fx.expect_close(close_too_big);
    try fx.expect_quiet();
    try testing.expectEqual(@as(usize, 0), fx.app.handled);
}

test "Connect protocol, \"Protocol Errors\": a message with a token longer than the route's tokens gets resource_exhausted and 1009" {
    const fx = start();
    fx.shake(.{ .path = tally_path });
    fx.send_text("M[]");
    fx.send_text("B{\"text\":\"" ++ "a" ** (support.tally_token_bytes + 1) ++ "\"}");
    try fx.expect_text("M[]");
    try fx.expect_text("S{\"error\":{\"code\":\"resource_exhausted\",\"message\":\"message larger than the server reads\"}}");
    try fx.expect_close(close_too_big);
    try fx.expect_quiet();
    try testing.expectEqual(@as(usize, 0), fx.app.handled);
}

test "decision 60: a function handler's message whose repeated fields pass the storage is counted once" {
    var fx = start();
    fx.shake(.{ .path = tally_path });
    fx.send_text("M[]");
    // The storage holds two numbers, and the route reads this message before the handler does.
    fx.send_text("B{\"numbers\":[1,2,3]}");
    fx.send_text("C");
    try fx.expect_text("M[]");
    try fx.expect_note(.json, "one");
    try fx.expect_text("S{}");
    try fx.expect_close(close_normal);
    try testing.expectEqual(@as(u64, 1), fx.app.messages_past_storage);
    // A message whose numbers fit is not counted.
    fx = start();
    fx.shake(.{ .path = tally_path });
    fx.send_text("M[]");
    fx.send_text("B{\"numbers\":[1,2]}");
    fx.send_text("C");
    try fx.expect_text("M[]");
    try fx.expect_note(.json, "one");
    try testing.expectEqual(@as(u64, 0), fx.app.messages_past_storage);
}

test "RFC 6585 §5: a handshake with more headers than the call keeps gets 431, and a query past its space 414" {
    var fx = start();
    const lines = [_]http.Field{.{ .name = "x-extra", .value = "1" }} ** constants.request_headers_max;
    fx.shake(.{ .path = gather_path, .headers = &lines });
    try testing.expectEqual(@as(?http.Status, constants.status_headers_too_large), fx.engine.status);
    try testing.expect(fx.engine.ended);
    // One line fewer fits beside the Host line.
    fx = start();
    fx.shake(.{ .path = gather_path, .headers = lines[1..] });
    try testing.expectEqual(@as(?http.Status, .switching_protocols), fx.engine.status);
    // RFC 9110 §15.5.15: a target longer than the server reads gets 414.
    fx = start();
    fx.shake(.{ .path = gather_path, .query = "q=" ++ "a" ** constants.request_query_bytes });
    try testing.expectEqual(@as(?http.Status, constants.status_uri_too_long), fx.engine.status);
    try testing.expect(fx.engine.ended);
}

test "decision 60: a message of one octet more than the space after a full request gets resource_exhausted" {
    const fx = start();
    fx.shake(.{ .path = sum_path });
    fx.send_text("M[]");
    // Four notes fill the request's storage, as in the test of the errors that fills it.
    const text: [support.whole_message_bytes - 16]u8 = @splat('a');
    for (0..4) |_| fx.send_note(.json, &text);
    try fx.expect_quiet();
    // The space that is left holds a marker and one octet, and this message has two after its
    // marker.
    fx.send_text("B{}");
    try fx.expect_text("M[]");
    try fx.expect_text("S{\"error\":{\"code\":\"resource_exhausted\",\"message\":\"request larger than the server reads\"}}");
    try fx.expect_close(close_too_big);
    try testing.expectEqual(@as(usize, 0), fx.app.handled);
}
