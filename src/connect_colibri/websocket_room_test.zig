//! The tests of what a WebSocket route writes while the response memory is short (decision 60):
//! a frame that waits, a message that leaves as fragments, and the messages behind them.
//! Test-only.
const std = @import("std");
const testing = std.testing;
const connect = @import("connect");
const websocket = @import("colibri").websocket;
const http = @import("colibri").http;
const constants = @import("constants.zig");
const support = @import("websocket_test_support.zig");

const Fixture = support.Fixture;
const chat_path = "/test.Svc/Chat";
/// RFC 6455 §5.2: a server's frame header takes two octets for a payload of 125 octets at most,
/// and four for a longer one of 65,535 at most.
const header_len_short = 2;
const header_len_long = 4;
const metadata_frame_len = "M[]".len + header_len_short;
/// An engine's window that takes each octet a test's server writes.
const window_open = support.stream_len_max;

/// The octets of the response memory that the lines of a 101 take: colibri keeps the name and
/// the value of the accept line and of the subprotocol line there.
const head_bytes = websocket.handshake.names.accept.len + @sizeOf(websocket.handshake.Accept) + websocket.handshake.names.protocol.len + "connectrpc.1+json".len;
/// The least response memory a WebSocket route runs in: the 101's lines and one frame.
const memory_bytes_min = head_bytes + constants.websocket_frame_bytes;
const Least = support.RouterOf(memory_bytes_min);
const Short = support.RouterOf(memory_bytes_min - 1);

/// The fixture is too large for a test's stack, and so is each router.
threadlocal var fixture: Fixture align(@alignOf(Fixture)) = undefined;
threadlocal var least_pool: Least align(@alignOf(Least)) = undefined;
threadlocal var short_pool: Short align(@alignOf(Short)) = undefined;

fn start() *Fixture {
    fixture = .{};
    return &fixture;
}

/// Sends Pings whose Pongs take `len` octets of the response memory: each Pong is its Ping's
/// payload after a header of two octets (RFC 6455 §5.5.3).
fn fill_with_pongs(fx: *Fixture, len: usize) void {
    const payload: [websocket.constants.protocol.control_payload_len_max]u8 = @splat('p');
    const pong_len_max = payload.len + header_len_short;
    var left = len;
    // Bounded: each Pong takes two octets at least.
    for (0..len) |_| {
        if (left == 0) return;
        var take = @min(left, pong_len_max);
        // No Pong takes the one octet that would stay.
        if (left - take == 1) take -= header_len_short;
        fx.send_ping(payload[0 .. take - header_len_short]);
        left -= take;
    }
}

/// What the frames of one message are: how many, the octets of the longest, and whether the
/// message is compressed (RFC 7692 §6: the first frame has RSV1 set).
const Frames = struct { count: usize, longest: usize, compressed: bool };

/// Reads the headers of the server's frames in `octets`, which hold whole frames of one message.
fn frames_of(octets: []const u8) !Frames {
    var frames: Frames = .{ .count = 0, .longest = 0, .compressed = false };
    var rest = octets;
    // Bounded: each frame takes two octets at least.
    for (0..octets.len) |_| {
        if (rest.len == 0) return frames;
        const read = (try websocket.frame.read_header(rest)) orelse return error.TestFrameCut;
        const len = read.len + @as(usize, @intCast(read.header.payload_len));
        // RFC 6455 §5.4: the frame that ends a message has FIN set, and each frame after the
        // first is a continuation.
        try testing.expectEqual(len == rest.len, read.header.fin);
        try testing.expectEqual(frames.count != 0, read.header.opcode == .continuation);
        if (frames.count == 0) frames.compressed = read.header.rsv1;
        frames.count += 1;
        frames.longest = @max(frames.longest, len);
        rest = rest[len..];
    }
    return error.TestFramesUnread;
}

/// Text that deflate shortens little: each octet a letter that a checksum of its place chooses.
fn fill_mixed(text: []u8) void {
    const letters = 'z' - 'a' + 1;
    for (text, 0..) |*octet, at| octet.* = 'a' + @as(u8, @intCast(std.hash.Crc32.hash(std.mem.asBytes(&at)) % letters));
}

test "RFC 6455 §5.4: a message longer than the tunnel's frame leaves as fragments, and the client reads it whole" {
    const fx = start();
    fx.shake(.{ .path = chat_path });
    fx.send_text("M[]");
    var text: [support.message_bytes - 32]u8 = undefined;
    fill_mixed(&text);
    fx.send_note(.json, &text);
    try fx.expect_text("M[]");
    const from = fx.read_len;
    try fx.expect_note(.json, &text);
    const frames = try frames_of(fx.engine.stream[from..fx.read_len]);
    // The message passes the octets of two frames, and each frame fills the tunnel's.
    try testing.expectEqual(@as(usize, support.message_bytes / constants.websocket_frame_bytes), frames.count);
    try testing.expectEqual(@as(usize, constants.websocket_frame_bytes), frames.longest);
    fx.send_text("C");
    try fx.expect_text("S{\"metadata\":{\"x-count\":[\"1\"]}}");
    try fx.expect_close(1000);
    try fx.expect_quiet();
}

test "RFC 7692 §7.2.1: a compressed message longer than the tunnel's frame leaves as fragments" {
    const fx = start();
    fx.enable_deflate();
    fx.shake(.{ .path = chat_path, .extensions = websocket.deflate.offer });
    fx.send_text("M[]");
    var text: [support.message_bytes - 32]u8 = undefined;
    fill_mixed(&text);
    fx.send_note(.json, &text);
    try fx.expect_text("M[]");
    const from = fx.read_len;
    try fx.expect_note(.json, &text);
    const frames = try frames_of(fx.engine.stream[from..fx.read_len]);
    // The letters compress to more than one frame, and to less than the message.
    try testing.expect(frames.compressed);
    try testing.expect(frames.count > 1);
    try testing.expect(fx.read_len - from < text.len);
    try testing.expect(frames.longest <= constants.websocket_frame_bytes);
}

test "decision 60: a compressed message keeps the loop's encoder until its last frame is written" {
    const fx = start();
    fx.enable_deflate();
    fx.shake(.{ .path = chat_path, .extensions = websocket.deflate.offer });
    fx.engine.window = 0;
    // The response memory has room for the M message alone, so the echo's first frame waits in
    // the tunnel's frame, and the rest of the message in the reply's scratch.
    fill_with_pongs(fx, fx.tunnel_bytes() - metadata_frame_len);
    fx.send_text("M[]");
    var text: [support.message_bytes - 32]u8 = undefined;
    fill_mixed(&text);
    fx.send_note(.json, &text);
    try testing.expect(fx.encoder_busy());
    fx.engine.window = window_open;
    fx.writable();
    try testing.expect(!fx.encoder_busy());
    _ = try fx.skip_pongs();
    try fx.expect_text("M[]");
    const from = fx.read_len;
    try fx.expect_note(.json, &text);
    try testing.expect((try frames_of(fx.engine.stream[from..fx.read_len])).compressed);
    // A message that leaves in one callback gives the encoder back at once.
    fx.send_note(.json, &text);
    try testing.expect(!fx.encoder_busy());
    try fx.expect_note(.json, &text);
}

test "RFC 6455 §7.1.1: the server's Close frame that waits for room leaves before the response ends, after the client's Close frame" {
    const fx = start();
    fx.shake(.{ .path = chat_path });
    fx.engine.window = 0;
    // The response memory has room for the M message and the S message alone, so the server's
    // Close frame waits in the tunnel's frame.
    const end_text = "S{\"metadata\":{\"x-count\":[\"0\"]}}";
    fill_with_pongs(fx, fx.tunnel_bytes() - metadata_frame_len - (end_text.len + header_len_short));
    fx.send_text("M[]");
    fx.send_text("C");
    // The client closes without the server's Close frame, which it did not read. Both Close
    // frames passed then, and the server's is not in the response memory yet.
    fx.send_close(.normal);
    try testing.expect(!fx.engine.ended);
    fx.engine.window = window_open;
    fx.writable();
    try testing.expect(fx.engine.ended);
    _ = try fx.skip_pongs();
    try fx.expect_text("M[]");
    try fx.expect_text(end_text);
    try fx.expect_close(1000);
    try fx.expect_quiet();
}

test "RFC 7692 §6: a call that finds the loop's encoder busy sends its message as it is" {
    const fx = start();
    fx.enable_deflate();
    fx.shake(.{ .path = chat_path, .extensions = websocket.deflate.offer });
    fx.send_text("M[]");
    const text: [constants.websocket_compress_len_min]u8 = @splat('a');
    // Another call's message holds the encoder.
    fx.hold_encoder(true);
    fx.send_note(.json, &text);
    try fx.expect_text("M[]");
    var from = fx.read_len;
    try fx.expect_note(.json, &text);
    try testing.expect(!(try frames_of(fx.engine.stream[from..fx.read_len])).compressed);
    // The call did not take the encoder, so it does not give it back.
    try testing.expect(fx.encoder_busy());
    fx.hold_encoder(false);
    from = fx.read_len;
    fx.send_note(.json, &text);
    try fx.expect_note(.json, &text);
    try testing.expect((try frames_of(fx.engine.stream[from..fx.read_len])).compressed);
}

test "decision 60: a compressed message that never ends gives the loop's encoder back" {
    var text: [support.message_bytes - 32]u8 = undefined;
    fill_mixed(&text);
    // The transport closes while the message waits.
    var fx = start();
    fx.enable_deflate();
    fx.shake(.{ .path = chat_path, .extensions = websocket.deflate.offer });
    fx.engine.window = 0;
    fill_with_pongs(fx, fx.tunnel_bytes() - metadata_frame_len);
    fx.send_text("M[]");
    fx.send_note(.json, &text);
    try testing.expect(fx.encoder_busy());
    fx.finish(.{ .cancelled = .closed });
    try testing.expect(!fx.encoder_busy());
    // The client's Close frame arrives while the message waits: the connection takes no more of
    // its frames (RFC 6455 §5.5.1), and the route drops the rest.
    fx = start();
    fx.enable_deflate();
    fx.shake(.{ .path = chat_path, .extensions = websocket.deflate.offer });
    fx.engine.window = 0;
    fill_with_pongs(fx, fx.tunnel_bytes() - metadata_frame_len);
    fx.send_text("M[]");
    fx.send_note(.json, &text);
    fx.send_close(.going_away);
    try testing.expect(fx.encoder_busy());
    fx.engine.window = window_open;
    fx.writable();
    try testing.expect(!fx.encoder_busy());
    try testing.expect(fx.engine.ended);
}

test "decision 60: the messages that end a call wait for room in the response memory, in their order" {
    // The M message, the S message and the Close frame of a stream with no message.
    const ending_len = metadata_frame_len + "S{\"metadata\":{\"x-count\":[\"0\"]}}".len + header_len_short + header_len_long;
    // Each count of free octets from none to the whole ending and one more: each frame of the
    // ending finds no room at some count.
    for (0..ending_len + 2) |free_len| {
        const fx = start();
        fx.shake(.{ .path = chat_path });
        // The engine takes no octet, so the response memory holds each frame.
        fx.engine.window = 0;
        const fill_len = fx.tunnel_bytes() - free_len;
        fill_with_pongs(fx, fill_len);
        fx.send_text("M[]");
        fx.send_text("C");
        try testing.expectEqual(@as(usize, 0), fx.engine.taken);
        try testing.expect(fx.engine.owed);
        try testing.expectEqual(@as(usize, 0), fx.engine.cancelled);
        fx.engine.window = window_open;
        fx.writable();
        try testing.expectEqual(fill_len, try fx.skip_pongs());
        try fx.expect_text("M[]");
        try fx.expect_text("S{\"metadata\":{\"x-count\":[\"0\"]}}");
        try fx.expect_close(1000);
        try fx.expect_quiet();
        try testing.expect(!fx.engine.ended);
        fx.answer_close();
        try testing.expect(fx.engine.ended);
        try testing.expectEqual(@as(usize, 0), fx.engine.cancelled);
    }
}

test "decision 60: a message waits in the tunnel's frame, the next in the reply's scratch, and the one after them fails its send" {
    const fx = start();
    fx.shake(.{ .path = chat_path });
    fx.engine.window = 0;
    fx.send_text("M[]");
    const text: [1000]u8 = @splat('a');
    var payload: [support.message_bytes + 1]u8 = undefined;
    // Each echo is one frame.
    const frame_len = support.body_of(.json, &text, &payload).len + header_len_long;
    // The response memory holds the M message and `held` echoes. The next echo waits in the
    // tunnel's frame, and the one after it in the reply's scratch.
    const held = (fx.tunnel_bytes() - metadata_frame_len) / frame_len;
    const accepted = held + 2;
    for (0..accepted + 1) |_| fx.send_note(.json, &text);
    try testing.expectEqual(accepted + 1, fx.app.handled);
    try testing.expectEqual(@as(?connect.Code, .resource_exhausted), fx.app.outcome);
    try testing.expectEqual(@as(usize, 0), fx.engine.cancelled);
    try testing.expectEqual(@as(usize, 0), fx.engine.taken);
    fx.engine.window = window_open;
    fx.writable();
    try fx.expect_text("M[]");
    for (0..accepted) |_| try fx.expect_note(.json, &text);
    // The echo that failed left no octet, so the S message follows whole messages.
    try fx.expect_text("S{\"error\":{\"code\":\"resource_exhausted\",\"message\":\"no room\"}}");
    try fx.expect_close(1000);
    try fx.expect_quiet();
    try testing.expectEqual(@as(u32, @intCast(accepted)), fx.app.sent);
}

test "decision 60: the rest of a long message waits in the reply's scratch, and leaves before the S message" {
    const fx = start();
    fx.shake(.{ .path = chat_path });
    fx.engine.window = 0;
    fx.send_text("M[]");
    var text: [support.message_bytes - 32]u8 = undefined;
    fill_mixed(&text);
    // The response memory holds the echo's first frame, the tunnel's frame its second, and the
    // reply's scratch the rest. So the next echo fails its send.
    fx.send_note(.json, &text);
    fx.send_note(.json, "next");
    try testing.expectEqual(@as(usize, 2), fx.app.handled);
    try testing.expectEqual(@as(?connect.Code, .resource_exhausted), fx.app.outcome);
    try testing.expectEqual(@as(usize, 0), fx.engine.taken);
    // The engine takes one frame's octets a callback, so the rest leaves over several.
    for (0..support.message_bytes / constants.websocket_frame_bytes + 2) |_| {
        fx.engine.window = constants.websocket_frame_bytes;
        fx.writable();
    }
    fx.engine.window = window_open;
    fx.writable();
    try fx.expect_text("M[]");
    try fx.expect_note(.json, &text);
    try fx.expect_text("S{\"error\":{\"code\":\"resource_exhausted\",\"message\":\"no room\"}}");
    try fx.expect_close(1000);
    try fx.expect_quiet();
    try testing.expectEqual(@as(usize, 0), fx.engine.cancelled);
}

test "RFC 6455 §5.5.1: a client's Close frame drops each message that no frame holds yet" {
    var fx = start();
    fx.shake(.{ .path = chat_path });
    fx.engine.window = 0;
    // The response memory has no room: the M message waits in the tunnel's frame, and the S
    // message behind it in the call's room.
    fill_with_pongs(fx, fx.tunnel_bytes());
    fx.send_text("M[]");
    fx.send_text("C");
    fx.send_close(.going_away);
    fx.engine.window = window_open;
    fx.writable();
    _ = try fx.skip_pongs();
    // The frame that the connection wrote before leaves. Connect protocol, "End of Stream and
    // Cancellation": the call is canceled, and the server does not attempt to send S. The
    // route's Close frame, with its own code, answers the client's (RFC 6455 §5.5.1).
    try fx.expect_text("M[]");
    try fx.expect_close(1000);
    try fx.expect_quiet();
    try testing.expect(fx.engine.ended);
    try testing.expectEqual(@as(usize, 0), fx.engine.cancelled);
    // With room for the M message alone, the S message is in the tunnel's frame before the
    // client's Close frame arrives, so it leaves too.
    fx = start();
    fx.shake(.{ .path = chat_path });
    fx.engine.window = 0;
    fill_with_pongs(fx, fx.tunnel_bytes() - metadata_frame_len);
    fx.send_text("M[]");
    fx.send_text("C");
    fx.send_close(.going_away);
    fx.engine.window = window_open;
    fx.writable();
    _ = try fx.skip_pongs();
    try fx.expect_text("M[]");
    try fx.expect_text("S{\"metadata\":{\"x-count\":[\"0\"]}}");
    try fx.expect_close(1000);
    try fx.expect_quiet();
    try testing.expect(fx.engine.ended);
}

test "RFC 6455 §7.1.7: a connection that fails while the route's Close frame waits reports its failure" {
    const fx = start();
    fx.shake(.{ .path = chat_path });
    fx.engine.window = 0;
    fill_with_pongs(fx, fx.tunnel_bytes());
    fx.send_text("M[]");
    fx.send_text("C");
    // RFC 6455 §5.1: a server fails the connection at a frame with no mask.
    fx.send_octets("\x81\x01C");
    fx.engine.window = window_open;
    fx.writable();
    _ = try fx.skip_pongs();
    // The M message was in the tunnel's frame. The failed connection takes no S message and no
    // Close frame of the route's, and writes the Close frame of its failure.
    try fx.expect_text("M[]");
    try fx.expect_close(1002);
    try fx.expect_quiet();
    try testing.expect(fx.engine.ended);
    try testing.expectEqual(@as(usize, 0), fx.engine.cancelled);
}

test "decision 60: a response memory that holds no whole frame after the 101's lines cancels the call" {
    // The least memory holds one frame, and a message of several leaves through it.
    least_pool = .{};
    const least = start();
    least.routed = .init(Least, &least_pool, memory_bytes_min);
    least.shake(.{ .path = chat_path });
    try testing.expectEqual(@as(usize, constants.websocket_frame_bytes), least.tunnel_bytes());
    least.send_text("M[]");
    var text: [support.message_bytes - 32]u8 = undefined;
    fill_mixed(&text);
    least.send_note(.json, &text);
    least.send_text("C");
    try least.expect_text("M[]");
    try least.expect_note(.json, &text);
    try least.expect_text("S{\"metadata\":{\"x-count\":[\"1\"]}}");
    try least.expect_close(1000);
    try testing.expectEqual(@as(usize, 0), least.engine.cancelled);
    // With one octet less, a frame that fills the tunnel's would wait with no end. The route
    // fails at the first octets of the tunnel, and colibri cancels the request.
    short_pool = .{};
    const short = start();
    short.routed = .init(Short, &short_pool, memory_bytes_min - 1);
    short.shake(.{ .path = chat_path });
    try testing.expectEqual(@as(?http.Status, .switching_protocols), short.engine.status);
    try testing.expectEqual(@as(usize, 0), short.engine.cancelled);
    short.send_text("M[]");
    try testing.expectEqual(@as(usize, 1), short.engine.cancelled);
    try testing.expectEqual(@as(usize, 0), short.app.calls);
}
