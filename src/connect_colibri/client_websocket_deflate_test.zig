//! The permessage-deflate of a `ClientWebSocketCall` (decision 61 as amended on 2026-12-20):
//! the offer, the 101s that it takes and the ones it fails, the compressed messages it reads,
//! and the ones it writes (Connect protocol, "Compression and Size Limits"; RFC 7692).
const std = @import("std");
const testing = std.testing;
const connect = @import("connect");
const websocket = @import("colibri").websocket;
const rpc = @import("connect_colibri.zig");
const constants = @import("constants.zig");
const support = @import("client_websocket_test_support.zig");
const pull_support = @import("pull_test_support.zig");

const Chat = support.Fixture(support.chat);
const Note = support.Note;

/// The decoders of the client's compressed messages and of the server's, and the encoder of
/// each side, placed outside any stack frame.
const DeflatePool = websocket.deflate.Pool(.{ .count = 1 });
threadlocal var client_pool: DeflatePool align(@alignOf(DeflatePool)) = undefined;
threadlocal var client_encoder: rpc.WebSocket.Encoder align(@alignOf(rpc.WebSocket.Encoder)) = .{};
threadlocal var server_pool: DeflatePool align(@alignOf(DeflatePool)) = undefined;
threadlocal var server_encoder: websocket.deflate.Encoder align(@alignOf(websocket.deflate.Encoder)) = undefined;

/// What colibri's server names in a 101 that accepts the offer (RFC 7692 §7.1.1).
const both = "permessage-deflate; server_no_context_takeover; client_no_context_takeover";
/// The close code that Connect registered for a client's errors.
const client_error: websocket.CloseCode = @enumFromInt(@intFromEnum(connect.websocket.CloseCode.client_error));
const texts_len = 256;
/// The copies of a word in a short text that the server compresses.
const word_repeats = 9;
const wire_len = 512;
/// RFC 6455 §5.2: the bits of a frame's first octet that the tests read.
const fin_bit: u8 = 0x80;
const rsv1_bit: u8 = 0x40;
const opcode_mask: u8 = 0x0f;
/// A B message's octets before its text, where the text is 128 octets or longer: the marker,
/// the tag, and two octets of length.
const long_note_prefix_len = 4;
/// The octets of a client's Close frame with a status code and no reason: its header, its
/// masking key, and the code (RFC 6455 §5.2, §5.5.1).
const close_frame_len = 8;
/// The octets of a client's frame before its payload, for a payload of 125 octets at most, and
/// of a server's.
const short_header_len = 6;
const server_short_header_len = 2;
/// The halves that a test cuts a payload into.
const halves = 2;
/// A response buffer, and the text of the B message that fills it whole after the space of its
/// envelope's prefix.
const full_inbox_len = 32;
const marker_at = connect.constants.protocol.envelope_prefix_len - connect.constants.protocol.websocket.marker_len;
const full_text_len = full_inbox_len - marker_at - support.note_prefix_len;

/// A call that offers permessage-deflate, and the server's end of a tunnel that agreed it.
fn start(fixture: *Chat) !void {
    client_pool.init();
    client_encoder.busy = false;
    server_pool.init();
    try start_sharing(fixture);
}

/// A call that offers permessage-deflate with the pools and the encoders that another call
/// has.
fn start_sharing(fixture: *Chat) !void {
    fixture.tunnel_options.deflate = .{ .decoders = client_pool.storage(), .encoder = &client_encoder };
    try fixture.start(&.{});
    fixture.server.init(.{ .role = .server, .deflate = .{}, .decoders = server_pool.storage(), .cpu_features = pull_support.cpu_features });
}

/// The 101 that answers the handshake arrives, and accepts `extensions`.
fn open(fixture: *Chat, extensions: []const u8) void {
    const accept = websocket.handshake.accept_of(&fixture.call.key);
    fixture.answer(.switching_protocols, &.{
        .{ .name = "sec-websocket-accept", .value = &accept },
        .{ .name = "sec-websocket-protocol", .value = "connectrpc.1+proto" },
        .{ .name = "sec-websocket-extensions", .value = extensions },
    });
}

/// A call whose 101 accepted the offer, whose M frame the pool gave back.
fn opened(fixture: *Chat) !void {
    try start(fixture);
    open(fixture, both);
    try fixture.taken();
    _ = try fixture.read_sent();
}

/// The Sec-WebSocket-Extensions of the handshake that the call sent, or null.
fn offered(fixture: *const Chat) ?[]const u8 {
    for (fixture.pool.request_seen.?.headers) |field| {
        if (std.ascii.eqlIgnoreCase(field.name, websocket.handshake.names.extensions)) return field.value;
    }
    return null;
}

/// The B message of `text`, of fewer than 128 octets, into `space`.
fn note_body(space: []u8, text: []const u8) []const u8 {
    const prefix = [support.note_prefix_len]u8{ 'B', support.note_tag, @intCast(text.len) };
    @memcpy(space[0..support.note_prefix_len], &prefix);
    @memcpy(space[support.note_prefix_len..][0..text.len], text);
    return space[0 .. support.note_prefix_len + text.len];
}

/// The server's compressed frame of the B message of `text`, into `wire` (RFC 7692 §7.2.1).
fn compressed_note(fixture: *Chat, text: []const u8, wire: []u8) ![]const u8 {
    var space: [texts_len]u8 = @splat(0);
    var rest = note_body(&space, text);
    var used: usize = 0;
    // Bounded: a pass takes an octet of the message, or writes the frame that ends it.
    for (0..rest.len + 1) |_| {
        const sent = try fixture.server.write_data(wire[used..], rest, .{ .kind = .binary, .encoder = &server_encoder });
        used += sent.written;
        rest = rest[sent.consumed..];
        if (sent.ended) return wire[0..used];
    }
    return error.TestUnexpectedResult;
}

/// The call failed with `code`, and sent a Close frame with `close_code`, its last.
fn expect_closed(fixture: *Chat, code: connect.Code, close_code: websocket.CloseCode) !void {
    const frames = try fixture.read_sent();
    try testing.expect(frames.len > 0);
    const last = frames[frames.len - 1];
    try testing.expect(last.kind == .close);
    try testing.expectEqual(close_code, last.code.?);
    try testing.expect(fixture.pool.ended());
    var response = fixture.call.read(fixture.storage());
    try testing.expect(try response.next(Note) == null);
    try testing.expectEqual(code, response.failure.?.code);
}

test "a call with permessage-deflate offers it with no context takeover either way" {
    var fixture: Chat = .{};
    try start(&fixture);
    try testing.expectEqualStrings("permessage-deflate; client_no_context_takeover; server_no_context_takeover", offered(&fixture).?);
    var plain: Chat = .{};
    try plain.start(&.{});
    try testing.expectEqual(null, offered(&plain));
}

test "a compressed message of the server's inflates, and the decoder goes back at its end" {
    var fixture: Chat = .{};
    try opened(&fixture);
    fixture.metadata_arrives();
    const text = "hello " ** word_repeats;
    var wire: [wire_len]u8 = @splat(0);
    const frame = try compressed_note(&fixture, text, &wire);
    // RFC 7692 §6.1: RSV1 marks the message's first frame, and DEFLATE shortened it.
    try testing.expect(frame[0] & rsv1_bit != 0 and frame.len < support.note_prefix_len + text.len);
    fixture.arrive(frame);
    try testing.expectEqual(@as(usize, 1), client_pool.storage().free_count());
    fixture.note_arrives("plain");
    var texts: [texts_len]u8 = @splat(0);
    try testing.expectEqualStrings(text ++ "plain", try fixture.read_notes(&texts));
}

test "a 101 whose permessage-deflate the call does not take closes with 3102 and names it" {
    const values = [_][]const u8{
        // Connect protocol, "Compression and Size Limits": both context takeover parameters.
        "permessage-deflate; server_no_context_takeover",
        "permessage-deflate; client_no_context_takeover",
        "permessage-deflate",
        // RFC 7692 §7: a parameter that is not defined, and §5: the extension twice.
        "permessage-deflate; server_no_context_takeover; client_no_context_takeover; foo",
        both ++ ", permessage-deflate",
    };
    for (values) |value| {
        var fixture: Chat = .{};
        try start(&fixture);
        open(&fixture, value);
        const frames = try fixture.read_sent();
        try testing.expectEqual(@as(usize, 1), frames.len);
        try testing.expectEqual(client_error, frames[0].code.?);
        try testing.expectEqualStrings("permessage-deflate needs client_no_context_takeover and server_no_context_takeover", frames[0].payload);
        var response = fixture.call.read(fixture.storage());
        try testing.expect(try response.next(Note) == null);
        try testing.expectEqual(connect.Code.internal, response.failure.?.code);
    }
}

test "a 101 that accepts another extension than the offer closes with 3102 and names the offer" {
    var fixture: Chat = .{};
    try start(&fixture);
    open(&fixture, "x-webkit-deflate-frame");
    const frames = try fixture.read_sent();
    try testing.expectEqual(@as(usize, 1), frames.len);
    try testing.expectEqual(client_error, frames[0].code.?);
    try testing.expectEqualStrings("the client offered permessage-deflate alone", frames[0].payload);
    var response = fixture.call.read(fixture.storage());
    try testing.expect(try response.next(Note) == null);
    try testing.expectEqual(connect.Code.internal, response.failure.?.code);
}

/// The first octet of the next frame that the call hands the pool, once it sent `text`.
fn first_octet_of(fixture: *Chat, text: []const u8) !u8 {
    const start_len = fixture.pool.log_len;
    var sender = fixture.call.sender();
    try sender.send(&.{ .text = text });
    try testing.expect(fixture.pool.log_len > start_len);
    return fixture.pool.log[start_len];
}

test "a B message of websocket_compress_len_min octets leaves compressed, and a shorter one as it is" {
    const long_len = constants.websocket_compress_len_min - long_note_prefix_len;
    var fixture: Chat = .{};
    try opened(&fixture);
    const text = "a" ** long_len;
    // RFC 7692 §6.1: one frame, which ends the message, with RSV1.
    try testing.expectEqual(@as(u8, fin_bit | rsv1_bit | @intFromEnum(support.Opcode.binary)), try first_octet_of(&fixture, text));
    try testing.expect(!client_encoder.busy);
    const frames = try fixture.read_sent();
    try testing.expectEqual(@as(usize, 1), frames.len);
    try testing.expectEqualSlices(u8, "B\x0a\xfc\x07" ++ text, frames[0].payload);
    try fixture.taken();
    const shorter = try first_octet_of(&fixture, text[1..]);
    try testing.expectEqual(@as(u8, @intFromEnum(support.Opcode.binary)), shorter & (rsv1_bit | opcode_mask));
}

test "a long message leaves as it is where the 101 accepted no extension, or another holds the encoder" {
    const text = "a" ** (constants.websocket_compress_len_min - long_note_prefix_len);
    var fixture: Chat = .{};
    try start(&fixture);
    fixture.open();
    try fixture.taken();
    try testing.expectEqual(@as(u8, 0), try first_octet_of(&fixture, text) & rsv1_bit);
    var shared: Chat = .{};
    try opened(&shared);
    client_encoder.busy = true;
    try testing.expectEqual(@as(u8, 0), try first_octet_of(&shared, text) & rsv1_bit);
    try testing.expect(client_encoder.busy);
}

/// Sends a message whose frame leaves less space in the request buffer than a Close frame, while
/// the pool holds the M frame, and which the pool then holds.
fn fill_requests(fixture: *Chat) !void {
    const left = support.request_len - fixture.call.outgoing.queued_end;
    const overhead = short_header_len + support.note_prefix_len;
    var sender = fixture.call.sender();
    try sender.send(&.{ .text = ("f" ** support.request_len)[0 .. left - overhead - close_frame_len + 1] });
    try testing.expect(support.request_len - fixture.call.outgoing.queued_end < close_frame_len);
    try fixture.taken();
}

/// The first half of the server's compressed message arrives, in a frame with no FIN.
fn first_half_arrives(fixture: *Chat) !void {
    var whole: [wire_len]u8 = @splat(0);
    const frame = try compressed_note(fixture, "half " ** word_repeats, &whole);
    var wire: [wire_len]u8 = @splat(0);
    // The frame's header holds its first octet and its length (RFC 6455 §5.2).
    const payload = frame[server_short_header_len..];
    fixture.arrive(support.write_frame(&wire, rsv1_bit | @intFromEnum(support.Opcode.binary), payload[0 .. payload.len / halves]));
    try testing.expectEqual(@as(usize, 0), client_pool.storage().free_count());
}

test "a cancel gives the decoder of a cut message back once its Close frame leaves" {
    var fixture: Chat = .{};
    try opened(&fixture);
    fixture.metadata_arrives();
    try first_half_arrives(&fixture);
    fixture.call.cancel(.{ .code = .canceled, .message = "" });
    try testing.expectEqual(@as(usize, 1), client_pool.storage().free_count());
    try expect_closed(&fixture, .canceled, .normal);
}

test "a call that closes gives the encoder back at once, and the decoder once its exchange ends" {
    var fixture: Chat = .{};
    try hold_both(&fixture);
    fixture.call.cancel(.{ .code = .canceled, .message = "" });
    try testing.expect(!client_encoder.busy);
    // The Close frame waits for space too, so the connection holds the decoder.
    try testing.expectEqual(@as(usize, 0), client_pool.storage().free_count());
    _ = fixture.call.read(fixture.storage());
    try testing.expectEqual(@as(usize, 1), client_pool.storage().free_count());
}

test "a compressed message that the unread messages leave no space for waits until the program read" {
    var fixture: Chat = .{};
    try opened(&fixture);
    fixture.metadata_arrives();
    const longest = "n" ** (support.message_len_max - support.note_prefix_len);
    fixture.note_arrives(longest);
    fixture.note_arrives(longest);
    const text = "w" ** (support.message_len_max / halves);
    var wire: [wire_len]u8 = @splat(0);
    fixture.arrive(try compressed_note(&fixture, text, &wire));
    try testing.expect(fixture.holding);
    // A read that leaves the space empty takes nothing.
    try testing.expect(!fixture.read_on());
    var texts: [texts_len]u8 = @splat(0);
    try testing.expectEqualStrings(longest ++ longest, try fixture.read_notes(&texts));
    try testing.expect(fixture.read_on());
    try testing.expect(!fixture.holding);
    try testing.expectEqualStrings(text, try fixture.read_notes(&texts));
}

test "a compressed message that fills the whole buffer fails the call with 1009" {
    // A plain message of this text fills the buffer and passes (client_websocket_errors_test.zig).
    var fixture: Chat = .{ .inbox_used = full_inbox_len };
    try opened(&fixture);
    fixture.metadata_arrives();
    var wire: [wire_len]u8 = @splat(0);
    fixture.arrive(try compressed_note(&fixture, "c" ** full_text_len, &wire));
    try expect_closed(&fixture, .resource_exhausted, .message_too_big);
    try testing.expectEqual(@as(usize, 1), client_pool.storage().free_count());
}

test "a compressed message longer than the call reads fails it with 1009" {
    var fixture: Chat = .{};
    try opened(&fixture);
    fixture.metadata_arrives();
    var wire: [wire_len]u8 = @splat(0);
    fixture.arrive(try compressed_note(&fixture, "l" ** (support.message_len_max + 1), &wire));
    try expect_closed(&fixture, .resource_exhausted, .message_too_big);
    try testing.expectEqual(@as(usize, 1), client_pool.storage().free_count());
}

test "a compressed message that finds every decoder taken fails the call with resource_exhausted" {
    var first: Chat = .{};
    try opened(&first);
    first.metadata_arrives();
    // The first call's cut message holds the pool's one decoder.
    try first_half_arrives(&first);
    var second: Chat = .{};
    try start_sharing(&second);
    open(&second, both);
    try second.taken();
    _ = try second.read_sent();
    second.metadata_arrives();
    var wire: [wire_len]u8 = @splat(0);
    second.arrive(try compressed_note(&second, "e" ** support.note_prefix_len, &wire));
    try expect_closed(&second, .resource_exhausted, .internal_error);
}

/// A call whose compressed message waits for space in the request buffer, and holds the encoder,
/// while the server's cut message holds the decoder.
fn hold_both(fixture: *Chat) !void {
    try start(fixture);
    open(fixture, both);
    fixture.metadata_arrives();
    try fill_requests(fixture);
    var sender = fixture.call.sender();
    try sender.send(&.{ .text = "a" ** (constants.websocket_compress_len_min - long_note_prefix_len) });
    try testing.expect(fixture.call.tunnel.unsent != null and client_encoder.busy);
    try first_half_arrives(fixture);
}

test "a Close frame of the server's gives the encoder back at once" {
    var fixture: Chat = .{};
    try hold_both(&fixture);
    // The server's Close frame gives the decoder back, and the one that answers it waits.
    fixture.close_arrives(@intFromEnum(connect.websocket.CloseCode.normal));
    try testing.expect(!client_encoder.busy);
    try testing.expectEqual(@as(usize, 1), client_pool.storage().free_count());
}

test "an exchange that ends while a compressed message waits gives the encoder and the decoder back" {
    var fixture: Chat = .{};
    try hold_both(&fixture);
    _ = fixture.call.read(fixture.storage());
    try testing.expect(!client_encoder.busy);
    try testing.expectEqual(@as(usize, 1), client_pool.storage().free_count());
}

/// The octets of a text whose compressed form the request buffer does not hold in one frame.
const long_text_len = 1200;

/// A text of `long_text_len` octets at most that DEFLATE finds few matches in: the cubes, in
/// decimal.
fn cubes_text(space: *[long_text_len]u8) []const u8 {
    var used: usize = 0;
    for (0..long_text_len) |i| {
        const written = std.fmt.bufPrint(space[used..], "{d} ", .{i * i * i}) catch break;
        used += written.len;
    }
    return space[0..used];
}

test "a compressed message longer than the request buffer leaves in frames, and inflates whole" {
    var fixture: Chat = .{};
    try opened(&fixture);
    const pieces_before = fixture.pool.count;
    var space: [long_text_len]u8 = @splat(0);
    const text = cubes_text(&space);
    var sender = fixture.call.sender();
    try sender.send(&.{ .text = text });
    // Bounded: each piece that the pool gives back makes space for a frame of the message.
    for (0..fixture.pool.ends.len) |_| {
        if (fixture.call.tunnel.unsent == null) break;
        try fixture.taken();
    }
    try testing.expect(fixture.call.tunnel.unsent == null and !client_encoder.busy);
    // RFC 7692 §6.1: the first frame has RSV1, and no FIN, since more frames follow.
    try testing.expectEqual(@as(u8, rsv1_bit | @intFromEnum(support.Opcode.binary)), fixture.pool.piece_at(pieces_before)[0]);
    try testing.expect(fixture.pool.count - pieces_before > 1);
    const frames = try fixture.read_sent();
    try testing.expectEqual(@as(usize, 1), frames.len);
    try testing.expectEqualSlices(u8, text, frames[0].payload[long_note_prefix_len..]);
}
