//! The tests of the interceptors' `on_finish` for a WebSocket call that ends with no S message
//! (decision 60 as amended on 2026-12-20, the owner's ruling): the client's connection closes,
//! its Close frame arrives, or it breaks a rule of RFC 6455. `websocket_idle_test.zig` holds the
//! call that its idle timeout cancels. Test-only.
const std = @import("std");
const testing = std.testing;
const connect = @import("connect");
const support = @import("websocket_test_support.zig");

const Fixture = support.Fixture;
const chat_path = "/test.Svc/Chat";
const sum_path = "/test.Svc/Sum";
/// RFC 6455 §7.4.1: the status codes of a closure that goes away, of text that is not UTF-8,
/// and of a message past the limit.
const close_going_away = 1001;
const close_invalid_payload = 1007;
const close_too_big = 1009;

/// The fixture is too large for a test's stack.
threadlocal var fixture: Fixture align(@alignOf(Fixture)) = undefined;

/// A fixture whose call started: the client sent its M message and one note, which the server
/// echoed.
fn start_chat() !*Fixture {
    fixture = .{};
    const fx = &fixture;
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[]");
    fx.send_note(.json, "one");
    try fx.expect_text("M[]");
    try fx.expect_note(.json, "one");
    try testing.expectEqual(@as(usize, 1), fx.app.calls);
    return fx;
}

/// Requires that `on_finish` ran once, with `code`, after the one message of the call, and that
/// the handler's end did not run.
fn expect_finished(fx: *const Fixture, code: connect.Code) !void {
    try testing.expectEqual(@as(usize, 1), fx.app.finishes);
    try testing.expectEqual(@as(?connect.Code, code), fx.app.outcome);
    try testing.expectEqual(@as(u64, 1), fx.app.received);
    try testing.expectEqual(@as(usize, 0), fx.app.ends);
}

test "Connect protocol, \"End of Stream and Cancellation\": a connection that closes before S runs on_finish once, with canceled" {
    const fx = try start_chat();
    fx.finish(.{ .cancelled = .closed });
    try expect_finished(fx, .canceled);
    // No S message and no Close frame left: the connection is gone.
    try fx.expect_quiet();
}

test "Connect protocol, \"End of Stream and Cancellation\": a client's Close frame before S runs on_finish once, with canceled" {
    const fx = try start_chat();
    fx.send_close(.going_away);
    try expect_finished(fx, .canceled);
    // The error that `on_finish` returned is dropped: the server answers the Close frame alone.
    try fx.expect_close(close_going_away);
    try fx.expect_quiet();
    // The close of the transport that follows runs no second `on_finish`.
    fx.finish(.sent);
    try testing.expectEqual(@as(usize, 1), fx.app.finishes);
}

test "decision 60: a connection that closes before the client's M runs no on_finish" {
    fixture = .{};
    const fx = &fixture;
    fx.shake(.{ .path = chat_path });
    fx.finish(.{ .cancelled = .closed });
    try testing.expectEqual(@as(usize, 0), fx.app.calls + fx.app.finishes);
    // A Close frame before the client's M runs none either.
    fixture = .{};
    fx.shake(.{ .path = chat_path });
    fx.send_close(.going_away);
    try fx.expect_close(close_going_away);
    try testing.expectEqual(@as(usize, 0), fx.app.calls + fx.app.finishes);
}

test "decision 60 as amended: a function handler's interceptors see canceled for a call whose connection closes before its C" {
    fixture = .{};
    const fx = &fixture;
    fx.shake(.{ .path = sum_path });
    // The interceptors' `on_call` runs at the M message, whatever the handler.
    fx.send_text("M[]");
    try testing.expectEqual(@as(usize, 1), fx.app.calls);
    fx.send_note(.json, "one");
    fx.finish(.{ .cancelled = .closed });
    try testing.expectEqual(@as(usize, 1), fx.app.finishes);
    try testing.expectEqual(@as(?connect.Code, .canceled), fx.app.outcome);
    try testing.expectEqual(@as(usize, 0), fx.app.handled);
}

test "Connect protocol, \"End of Stream and Cancellation\": a call that ended with S runs no second on_finish when its connection closes" {
    const fx = try start_chat();
    fx.send_text("C");
    try testing.expectEqual(@as(usize, 1), fx.app.ends);
    try testing.expectEqual(@as(usize, 1), fx.app.finishes);
    try testing.expectEqual(@as(?connect.Code, null), fx.app.outcome);
    // The transport closes before the client's Close frame.
    fx.finish(.{ .cancelled = .closed });
    try testing.expectEqual(@as(usize, 1), fx.app.finishes);
    try testing.expectEqual(@as(?connect.Code, null), fx.app.outcome);
}

test "RFC 6455 §8.1: text that is not UTF-8 runs on_finish once, with internal" {
    const fx = try start_chat();
    fx.send_text("B{\"text\":\"\xff\"}");
    try expect_finished(fx, .internal);
    try fx.expect_close(close_invalid_payload);
    try fx.expect_quiet();
    fx.finish(.sent);
    try testing.expectEqual(@as(usize, 1), fx.app.finishes);
}

test "Connect protocol, \"Compression and Size Limits\": a message that colibri finds past the limit runs on_finish with resource_exhausted" {
    fixture = .{};
    const fx = &fixture;
    fx.app.message_receive_limit = "{\"text\":\"one\"}".len;
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[]");
    fx.send_note(.json, "one");
    try fx.expect_text("M[]");
    try fx.expect_note(.json, "one");
    fx.send_note(.json, "longer");
    try expect_finished(fx, .resource_exhausted);
    try fx.expect_close(close_too_big);
    try fx.expect_quiet();
}
