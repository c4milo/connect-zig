//! The tests of a WebSocket call's idle timeout (decision 60 as amended on 2026-12-20; Connect
//! protocol, "Deadlines and Keepalive"). A route reads no clock, so each test passes the timer
//! that the route set, and sends the client's octets between two timers. Test-only.
const std = @import("std");
const testing = std.testing;
const connect = @import("connect");
const websocket = @import("colibri").websocket;
const rpc = @import("connect_colibri.zig");
const constants = @import("constants.zig");
const support = @import("websocket_test_support.zig");

const Fixture = support.Fixture;
const chat_path = "/test.Svc/Chat";
const ns_per_s = connect.constants.protocol.nanos_per_second;
/// A test's idle timeout, and the longest span of a timer while it runs.
const idle_s = 60;
const idle_ns = idle_s * ns_per_s;
const check_ns = idle_ns / constants.websocket_idle_checks;
/// The route closes a silent call a quarter of its idle timeout past it at most (decision 60).
const late_parts = 4;
/// A Ping interval under the idle timeout.
const ping_interval_s = 20;
const ping_interval_ns = ping_interval_s * ns_per_s;
/// A deadline that no span of a check divides.
const deadline_s = 100;
const deadline_ns = deadline_s * ns_per_s;
/// The idle timeouts that a client that keeps its call open outlasts.
const idle_periods_kept = 10;
const kept_ns = idle_periods_kept * idle_ns;
/// The timers that a test passes at most.
const timers_max = 1000;
/// Connect protocol, "Connection Closure": the codes of a normal closure and of an idle timeout.
const close_normal = 1000;
const close_idle = 1011;
/// RFC 6455 §5.5.1: a Close frame of the server's with a status code and no reason.
const close_code_len = 2;
const close_frame_len = header_len_short + close_code_len;
/// RFC 6455 §5.2: a server's frame header takes two octets for a payload of 125 octets at most.
const header_len_short = 2;
const metadata_frame_len = "M[]".len + header_len_short;
/// RFC 6455 §5.3: a client masks each frame, with a key of its choice.
const mask_key: websocket.frame.MaskKey = "\x37\xfa\x21\x3d".*;
/// The payload of the Pings that a client sends an octet at a time, and the octets of one.
const ping_payload = "keepalive";
const mask_key_len = 4;
const ping_frame_len = header_len_short + mask_key_len + ping_payload.len;
/// The octets of the longest control frame of a client's.
const control_frame_len_max = websocket.constants.protocol.frame_header_len_max + websocket.constants.protocol.control_payload_len_max;
/// An engine's window that takes each octet a test's server writes.
const window_open = support.stream_len_max;
/// The default idle timeout, which the owner ruled on 2026-12-20: three Ping intervals.
const default_idle_s = 90;
const default_pings_per_idle = 3;

/// The fixture is too large for a test's stack.
threadlocal var fixture: Fixture align(@alignOf(Fixture)) = undefined;

/// A fixture whose routes have the test's idle timeout, and send no Ping.
fn start() *Fixture {
    fixture = .{};
    fixture.app.websocket.ping_interval_ns = null;
    fixture.app.websocket.idle_ns = idle_ns;
    return &fixture;
}

/// Passes `count` of the route's timers, and returns the time they took together.
fn pass_timers(fx: *Fixture, count: usize) u64 {
    var elapsed_ns: u64 = 0;
    for (0..count) |_| {
        elapsed_ns += fx.engine.timer_ns.?;
        fx.pass_timer();
    }
    return elapsed_ns;
}

/// Sends the Pong that the client's end must send for the server's Ping (RFC 6455 §5.5.2).
fn answer_ping(fx: *Fixture) !void {
    var frame: [control_frame_len_max]u8 = undefined;
    const len = fx.client.write_pending(&frame, mask_key);
    try testing.expect(len > 0);
    fx.send_octets(frame[0..len]);
}

/// Requires the server's next message to be an S message whose error has `code`.
fn expect_error(fx: *Fixture, comptime code: []const u8) !void {
    const message = (try fx.next()) orelse return error.TestExpectedMessage;
    try testing.expect(message == .text);
    try testing.expectStringStartsWith(message.text, "S{\"error\":{\"code\":\"" ++ code ++ "\"");
}

/// Requires the route's Close frame with 1011 after its Pings and Pongs, and nothing else, and
/// that the route waits for the client's Close frame and cancels nothing. A client that read a
/// Close frame reads nothing after it, so the Pings and Pongs are read here.
fn expect_closed_idle(fx: *Fixture) !void {
    // Bounded by the octets of the tunnel.
    for (0..support.stream_len_max) |_| {
        const message = (try fx.next()) orelse return error.TestExpectedClose;
        if (message == .pong or message == .ping) continue;
        try testing.expect(message == .close);
        try testing.expectEqual(@as(?u16, close_idle), if (message.close.code) |code| @intFromEnum(code) else null);
        break;
    } else return error.TestExpectedClose;
    try fx.expect_quiet();
    try testing.expectEqual(@as(?u64, constants.websocket_close_wait_ns_default), fx.engine.timer_ns);
    try testing.expect(!fx.engine.ended);
    fx.answer_close();
    try testing.expect(fx.engine.ended);
    try testing.expectEqual(@as(usize, 0), fx.engine.cancelled);
}

test "Connect protocol, \"Deadlines and Keepalive\": a client silent since the 101 is closed with 1011 at its idle timeout" {
    const fx = start();
    fx.shake(.{ .path = chat_path });
    try testing.expectEqual(@as(?u64, check_ns), fx.engine.timer_ns);
    var idle_elapsed_ns: u64 = 0;
    for (0..constants.websocket_idle_checks) |_| {
        try fx.expect_quiet();
        idle_elapsed_ns += pass_timers(fx, 1);
    }
    // The handshake is the client's last octet, and the idle time counts from it.
    try testing.expectEqual(@as(u64, idle_ns), idle_elapsed_ns);
    try expect_closed_idle(fx);
    // No M message started the call, so the interceptors saw none, and see no end of one.
    try testing.expectEqual(@as(usize, 0), fx.app.calls + fx.app.finishes);
}

test "Connect protocol, \"Deadlines and Keepalive\": a silent client is closed after its idle timeout, a quarter of it past at most, with no S" {
    const fx = start();
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[]");
    fx.send_note(.json, "one");
    try fx.expect_text("M[]");
    try fx.expect_note(.json, "one");
    // The octets arrived in the first span, so the idle time counts from its end.
    const received_ns = pass_timers(fx, 1);
    try testing.expect(received_ns <= idle_ns / late_parts);
    var idle_elapsed_ns: u64 = 0;
    for (0..constants.websocket_idle_checks) |_| {
        try fx.expect_quiet();
        idle_elapsed_ns += pass_timers(fx, 1);
    }
    try testing.expectEqual(@as(u64, idle_ns), idle_elapsed_ns);
    // Connect protocol, "Connection Closure": an idle timeout closes with 1011, and no S message
    // comes before it.
    try expect_closed_idle(fx);
    // The call is canceled: the handler's end did not run, and the interceptors' `on_finish`
    // saw `unavailable`, as the client reads it (decision 60 as amended on 2026-12-20).
    try testing.expectEqual(@as(usize, 1), fx.app.calls);
    try testing.expectEqual(@as(usize, 0), fx.app.ends);
    try testing.expectEqual(@as(usize, 1), fx.app.finishes);
    try testing.expectEqual(@as(?connect.Code, .unavailable), fx.app.outcome);
    try testing.expectEqual(@as(u64, 1), fx.app.received);
    // The close of the connection that follows runs no second `on_finish`.
    fx.finish(.sent);
    try testing.expectEqual(@as(usize, 1), fx.app.finishes);
}

test "Connect protocol, \"Deadlines and Keepalive\": a client that answers each Ping with a Pong stays open" {
    const fx = start();
    fx.app.websocket.ping_interval_ns = ping_interval_ns;
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[]");
    var elapsed_ns: u64 = 0;
    var pings: usize = 0;
    // Bounded: each span lasts a few seconds at least.
    for (0..timers_max) |_| {
        if (elapsed_ns >= kept_ns) break;
        elapsed_ns += pass_timers(fx, 1);
        const message = (try fx.next()) orelse continue;
        // The route writes its Pings alone, and no Close frame.
        try testing.expect(message == .ping);
        pings += 1;
        try answer_ping(fx);
    } else return error.TestTimersExceeded;
    try testing.expectEqual(@as(usize, kept_ns / ping_interval_ns), pings);
    try fx.expect_quiet();
    try testing.expect(fx.engine.timer_ns.? <= check_ns);
}

test "Connect protocol, \"Deadlines and Keepalive\": a client that sends one octet of a frame in each span stays open" {
    const fx = start();
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[]");
    // Pings, sent one octet at each timer, which outlast the idle timeouts. The last one is cut.
    const spans = idle_periods_kept * constants.websocket_idle_checks;
    var octets: [spans + ping_frame_len]u8 = undefined;
    var len: usize = 0;
    // Bounded: each Ping takes several octets.
    for (0..spans) |_| {
        if (len >= spans) break;
        len += try fx.client.write_ping(octets[len..], ping_payload, mask_key);
    }
    for (0..spans) |at| {
        fx.send_octets(octets[at .. at + 1]);
        try testing.expectEqual(@as(u64, check_ns), pass_timers(fx, 1));
    }
    // The route answered each whole Ping, and wrote nothing else.
    try testing.expectEqual(@as(usize, spans / ping_frame_len * (header_len_short + ping_payload.len)), try fx.skip_pongs());
    try fx.expect_quiet();
    try testing.expectEqual(@as(?u64, check_ns), fx.engine.timer_ns);
}

test "decision 60: the default idle timeout is 90 s, three Ping intervals, and closes a silent client" {
    const settings: rpc.WebSocket = .{};
    try testing.expectEqual(@as(?u64, constants.websocket_idle_ns_default), settings.idle_ns);
    try testing.expectEqual(@as(u64, default_idle_s * ns_per_s), constants.websocket_idle_ns_default);
    try testing.expectEqual(@as(u64, default_pings_per_idle * settings.ping_interval_ns.?), settings.idle_ns.?);
    fixture = .{};
    const fx = &fixture;
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[]");
    // The M message arrived in the first span, so the idle time counts from its end.
    try testing.expect(pass_timers(fx, 1) <= constants.websocket_idle_ns_default / late_parts);
    // Bounded: each span lasts several seconds. The client answers no Ping.
    var idle_elapsed_ns: u64 = 0;
    for (0..timers_max) |_| {
        if (fx.app.finishes != 0) break;
        idle_elapsed_ns += pass_timers(fx, 1);
    } else return error.TestTimersExceeded;
    try testing.expectEqual(@as(u64, constants.websocket_idle_ns_default), idle_elapsed_ns);
    try expect_closed_idle(fx);
    try testing.expectEqual(@as(?connect.Code, .unavailable), fx.app.outcome);
}

test "decision 60: with no idle timeout, a silent client gets Pings alone" {
    fixture = .{};
    const fx = &fixture;
    fx.app.websocket.ping_interval_ns = ping_interval_ns;
    fx.app.websocket.idle_ns = null;
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[]");
    // Silence longer than the test's idle timeouts: each timer is the Ping's interval.
    for (0..kept_ns / ping_interval_ns) |_| {
        try testing.expectEqual(@as(?u64, ping_interval_ns), fx.engine.timer_ns);
        fx.pass_timer();
        const message = (try fx.next()) orelse return error.TestExpectedPing;
        try testing.expect(message == .ping);
        try fx.expect_quiet();
    }
}

test "Connect protocol, \"Deadlines and Keepalive\": the deadline ends a call at its time while the idle timeout's checks run" {
    var fx = start();
    fx.app.websocket.deadline_ns = deadline_ns;
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[]");
    var elapsed_ns: u64 = 0;
    // Bounded: each span lasts a few seconds at least. The client sends a Ping in each span, so
    // the idle timeout never passes, and the deadline loses each span.
    for (0..timers_max) |_| {
        elapsed_ns += pass_timers(fx, 1);
        if (fx.app.finishes != 0) break;
        fx.send_ping("");
    } else return error.TestTimersExceeded;
    try testing.expectEqual(@as(u64, deadline_ns), elapsed_ns);
    _ = try fx.skip_pongs();
    try fx.expect_text("M[]");
    try expect_error(fx, "deadline_exceeded");
    try fx.expect_close(close_normal);
    try fx.expect_quiet();
    try testing.expectEqual(@as(?connect.Code, .deadline_exceeded), fx.app.outcome);
    // A deadline and an idle timeout that pass at one instant: the deadline ends the call, with
    // its S message.
    fx = start();
    fx.app.websocket.deadline_ns = idle_ns;
    fx.shake(.{ .path = chat_path });
    try testing.expectEqual(@as(u64, idle_ns), pass_timers(fx, constants.websocket_idle_checks));
    try fx.expect_text("M[]");
    try expect_error(fx, "deadline_exceeded");
    try fx.expect_close(close_normal);
    try fx.expect_quiet();
}

test "Connect protocol, \"Deadlines and Keepalive\": an idle timeout drops the messages that wait, and its Close frame follows the frame that waits" {
    const fx = start();
    fx.shake(.{ .path = chat_path });
    // The engine takes no octet, and Pongs fill the response memory. One more Pong waits in the
    // tunnel's frame, and the M message and the echo behind it.
    fx.engine.window = 0;
    fx.fill_with_pongs(fx.tunnel_bytes());
    fx.send_ping("");
    fx.send_text("M[]");
    fx.send_note(.json, "one");
    try testing.expectEqual(@as(usize, 1), fx.app.handled);
    _ = pass_timers(fx, constants.websocket_idle_checks + 1);
    // The route waits for space for its Close frame, as long as for the client's Close frame.
    try testing.expectEqual(@as(?u64, constants.websocket_close_wait_ns_default), fx.engine.timer_ns);
    fx.engine.window = window_open;
    fx.writable();
    // The Pongs, the one that waited among them, and the Close frame left, and nothing else.
    try testing.expectEqual(fx.tunnel_bytes() + header_len_short + close_frame_len, fx.engine.taken);
    try expect_closed_idle(fx);
}

test "decision 60: a compressed message that waits gives the loop's encoder back at the idle timeout" {
    const fx = start();
    fx.enable_deflate();
    fx.shake(.{ .path = chat_path, .extensions = websocket.deflate.offer });
    fx.engine.window = 0;
    // The response memory has space for the M message alone, so the echo's first frame waits in
    // the tunnel's frame, and the rest of the message in the reply's scratch.
    fx.fill_with_pongs(fx.tunnel_bytes() - metadata_frame_len);
    fx.send_text("M[]");
    var text: [support.message_bytes - 32]u8 = undefined;
    support.fill_mixed(&text);
    fx.send_note(.json, &text);
    try testing.expect(fx.encoder_busy());
    _ = pass_timers(fx, constants.websocket_idle_checks + 1);
    try testing.expect(!fx.encoder_busy());
    fx.engine.window = window_open;
    fx.writable();
    _ = try fx.skip_pongs();
    try fx.expect_text("M[]");
    // The client reads the echo's first frame, and the Close frame in the middle of its message
    // (RFC 6455 §5.4: control frames MAY be injected in the middle of a fragmented message).
    try expect_closed_idle(fx);
}
