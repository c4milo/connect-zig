//! What the tests of the WebSocket client call share: a pool that records each piece the call
//! hands it, a server that reads those pieces with colibri's `websocket.Connection`, and the
//! frames a server writes. Test-only.
const std = @import("std");
const assert = std.debug.assert;
const connect = @import("connect");
const client = @import("colibri").client;
const http = @import("colibri").http;
const websocket = @import("colibri").websocket;
const rpc = @import("connect_colibri.zig");
const pull_support = @import("pull_test_support.zig");
const write_lines = @import("connect_colibri_test.zig").write_lines;

pub const Note = pull_support.Note;

pub const chat: connect.Method = .{ .service = "test.Svc", .name = "Chat", .Request = Note, .Response = Note, .stream_type = .bidi_stream, .idempotency = .unknown };
pub const gather: connect.Method = .{ .service = "test.Svc", .name = "Gather", .Request = Note, .Response = Note, .stream_type = .client_stream, .idempotency = .unknown };

/// The pieces a test pool records, at most, and the octets of all of them.
const pieces_max = 16;
const log_len = 2048;
/// The id the test pool gives its one call: any id but 0, which no request has.
const test_id_number = 7;
const test_id: client.RequestId = @enumFromInt(test_id_number);

/// A pool that takes one call, and records each piece and each release.
pub const Pool = struct {
    request_seen: ?*const client.Request = null,
    log: [log_len]u8 = undefined,
    log_len: usize = 0,
    ends: [pieces_max]client.PieceEnd = undefined,
    starts: [pieces_max + 1]usize = .{0} ** (pieces_max + 1),
    count: usize = 0,
    released: u32 = 0,
    /// The pool refuses each piece from here on.
    refuses: bool = false,

    pub fn request(pool: *Pool, message: *const client.Request, _: *client.Response) client.RequestError!client.RequestId {
        pool.request_seen = message;
        return test_id;
    }

    pub fn write_body(pool: *Pool, id: client.RequestId, piece: []const u8, end: client.PieceEnd) client.WriteBodyError!void {
        if (id != test_id) return error.UnknownRequest;
        if (pool.refuses) return error.BodyStopped;
        @memcpy(pool.log[pool.log_len..][0..piece.len], piece);
        pool.log_len += piece.len;
        pool.ends[pool.count] = end;
        pool.count += 1;
        pool.starts[pool.count] = pool.log_len;
    }

    pub fn release_body(pool: *Pool, id: client.RequestId) void {
        assert(id == test_id);
        pool.released += 1;
    }

    pub fn piece_at(pool: *const Pool, index: usize) []const u8 {
        return pool.log[pool.starts[index]..pool.starts[index + 1]];
    }

    /// Whether the last piece the pool took ended the request body.
    pub fn ended(pool: *const Pool) bool {
        return pool.count > 0 and pool.ends[pool.count - 1] == .last;
    }
};

/// A source of octets that a test reads back: each one is the count of the octets before it.
pub const Dice = struct {
    drawn: usize = 0,

    pub fn random(dice: *Dice) rpc.ClientWebSocketRandom {
        return .{ .context = dice, .fill_fn = fill };
    }

    fn fill(context: *anyopaque, octets: []u8) void {
        const dice: *Dice = @ptrCast(@alignCast(context));
        for (octets) |*octet| {
            octet.* = @truncate(dice.drawn);
            dice.drawn += 1;
        }
    }
};

/// What the interceptors of a call see, which the call's context holds (decision 44).
pub const Seen = struct {
    requests: u32 = 0,
    responses: u32 = 0,
    /// The response's header `x-reply`, as the interceptor's `on_response` found it.
    reply: [reply_len_max]u8 = undefined,
    reply_len: usize = 0,
    failure: ?connect.Code = null,
};
const reply_len_max = 16;

/// Adds a header to the request, and records the response's.
pub const Watch = struct {
    pub fn on_request(seen: *Seen, request: *connect.client.Request) !void {
        seen.requests += 1;
        try request.add_header("x-watch", "seen");
    }

    pub fn on_response(seen: *Seen, response: *connect.client.Response) void {
        seen.responses += 1;
        if (response.failure) |failure| seen.failure = failure.code;
        // A lookup compares names without case (RFC 9110 §5.1).
        const reply = response.incoming.headers.find("X-Reply") orelse return;
        @memcpy(seen.reply[0..reply.len], reply);
        seen.reply_len = reply.len;
    }
};

/// One frame's worth of what a client sent, as the server's connection read it.
pub const Frame = struct {
    kind: enum { text, binary, ping, pong, close },
    payload: []const u8 = "",
    code: ?websocket.CloseCode = null,
};

/// The opcodes of RFC 6455 §5.2 that the tests write.
pub const Opcode = enum(u4) { continuation = 0x0, text = 0x1, binary = 0x2, close = 0x8, ping = 0x9, pong = 0xa };
const fin_bit = 0x80;
/// RFC 6455 §5.2: a payload of 126 octets and more states its length in two octets more.
const short_len_max = 125;
const extended_len_marker = 126;

/// Octets of each buffer of a test call but the ones named below.
pub const buffer_len = 256;
/// Octets of the request buffer: a few frames, and the call's longest Close frame.
pub const request_len = 96;
/// Octets of the message the call writes, and of its work: a B message long enough to compress.
pub const request_message_len = 2048;
/// Octets of a piece of the tunnel, fewer than most frames.
pub const piece_len = 7;
/// Octets of the response buffer, and of the longest message a test call reads.
pub const inbox_len = 160;
pub const message_len_max = 64;
const entries_max = 8;
const frames_max = 16;
const wire_len = 1024;
const sent_len = 4096;

pub fn Fixture(comptime method: connect.Method) type {
    return struct {
        const Self = @This();
        pub const Call = rpc.ClientWebSocketCall(method, .{ .interceptors = &.{Watch}, .Context = *Seen, .pool = Pool });

        call: Call = undefined,
        /// The options of the call's tunnel.
        tunnel_options: rpc.ClientWebSocketOptions = .{},
        pool: Pool = .{},
        seen: Seen = .{},
        dice: Dice = .{},
        /// The server's end of the tunnel, which reads what the client sent.
        server: websocket.Connection = undefined,
        read_len: usize = 0,
        frames: [frames_max]Frame = undefined,
        sent: [sent_len]u8 = undefined,
        sent_used: usize = 0,
        /// Where the server's connection inflates a compressed message of the client's.
        decoded: [buffer_len]u8 = undefined,
        /// What the server's connection read of a message that the next frames may end.
        reading: SentFrames = .{},
        wire: [wire_len]u8 = undefined,
        request_body: [request_len]u8 = undefined,
        request_message: [request_message_len]u8 = undefined,
        request_work: [request_message_len]u8 = undefined,
        values: [buffer_len]u8 = undefined,
        /// The octets of `values` that the call gets for its handshake's target.
        values_len: usize = buffer_len,
        headers: [buffer_len]u8 = undefined,
        piece: [piece_len]u8 = undefined,
        inbox: [inbox_len]u8 = undefined,
        /// The octets of `inbox` that the call gets for its response buffer.
        inbox_used: usize = inbox_len,
        /// The call holds the piece that arrived last, and the octets after it wait here, as a
        /// pool keeps them until the piece comes back.
        holding: bool = false,
        backlog: [wire_len]u8 = undefined,
        backlog_len: usize = 0,
        metadata_octets: [buffer_len]u8 = undefined,
        metadata_entries: [entries_max]connect.Header = undefined,
        message: [message_len_max]u8 = undefined,
        work: [buffer_len]u8 = undefined,
        tokens: [buffer_len]u8 = undefined,
        octets: [buffer_len]u8 = undefined,
        details: [entries_max]connect.Detail = undefined,
        metadata: [entries_max]connect.Header = undefined,

        /// Builds the call and hands it to the pool.
        pub fn start(fixture: *Self, options: *const connect.client.Options) !void {
            try fixture.call.init(&pull_support.client, &fixture.seen, options, &fixture.tunnel_options, fixture.dice.random(), &.{
                .request = .{
                    .body = &fixture.request_body,
                    .scratch = .{ .message = &fixture.request_message, .work = &fixture.request_work, .tokens = &.{} },
                    .values = fixture.values[0..fixture.values_len],
                },
                .headers = &fixture.headers,
                .body = fixture.inbox[0..fixture.inbox_used],
                .piece = &fixture.piece,
                .metadata = &fixture.metadata_octets,
                .metadata_entries = &fixture.metadata_entries,
            });
            try fixture.call.start(&fixture.pool);
            fixture.server.init(.{ .role = .server, .cpu_features = pull_support.cpu_features });
        }

        pub fn storage(fixture: *Self) connect.client.Storage {
            return .{
                .scratch = .{ .message = &fixture.message, .work = &fixture.work, .tokens = &fixture.tokens },
                .octets = &fixture.octets,
                .details = &fixture.details,
                .metadata = &fixture.metadata,
            };
        }

        /// The head of the handshake's response arrives, with `status` and `lines`.
        pub fn answer(fixture: *Self, status: http.Status, lines: []const connect.Header) void {
            write_lines(&fixture.call.response.headers, lines);
            fixture.call.response.status = status;
            fixture.call.on_headers(fixture.storage());
        }

        /// The 101 that answers the handshake arrives.
        pub fn open(fixture: *Self) void {
            const accept = websocket.handshake.accept_of(&fixture.call.key);
            fixture.answer(.switching_protocols, &.{
                .{ .name = "sec-websocket-accept", .value = &accept },
                .{ .name = "sec-websocket-protocol", .value = connect.websocket.token(fixture.call.options.codec) },
            });
        }

        /// Octets of the response's body arrive, in pieces of the response's piece at most.
        /// While the call holds a piece, they wait behind it.
        pub fn arrive(fixture: *Self, octets: []const u8) void {
            arrive_in_pieces(fixture, octets);
        }

        /// The program read: the call's `on_read`, whose result it returns. Once the call gives
        /// its piece back, the octets that waited behind it arrive.
        pub fn read_on(fixture: *Self) bool {
            const released = fixture.pool.released;
            const took = fixture.call.on_read();
            if (fixture.pool.released == released) return took;
            fixture.holding = false;
            const len = fixture.backlog_len;
            fixture.backlog_len = 0;
            fixture.arrive(fixture.backlog[0..len]);
            return took;
        }

        /// A whole frame of the server arrives: `opcode` with `payload`, and no mask (RFC 6455
        /// §5.1: a server masks no frame).
        pub fn frame(fixture: *Self, opcode: Opcode, payload: []const u8) void {
            fixture.arrive(write_frame(&fixture.wire, fin_bit | @as(u8, @intFromEnum(opcode)), payload));
        }

        /// The server's M message with no header arrives.
        pub fn metadata_arrives(fixture: *Self) void {
            fixture.frame(.text, "M[]");
        }

        /// A B message with `text` arrives, in the frame type of a binary codec.
        pub fn note_arrives(fixture: *Self, text: []const u8) void {
            var body: [note_prefix_len + message_len_max]u8 = @splat(0);
            const prefix = [note_prefix_len]u8{ 'B', note_tag, @intCast(text.len) };
            @memcpy(body[0..note_prefix_len], &prefix);
            @memcpy(body[note_prefix_len..][0..text.len], text);
            fixture.frame(.binary, body[0 .. note_prefix_len + text.len]);
        }

        /// A Close frame with `code` arrives.
        pub fn close_arrives(fixture: *Self, code: u16) void {
            var body: [@sizeOf(u16)]u8 = @splat(0);
            std.mem.writeInt(u16, &body, code, .big);
            fixture.frame(.close, &body);
        }

        /// The pool's `body_taken` event.
        pub fn taken(fixture: *Self) !void {
            try fixture.call.on_body_taken();
        }

        /// The frames the client sent since the last call, as the server's connection reads
        /// them: each message whole, and each control frame.
        pub fn read_sent(fixture: *Self) ![]const Frame {
            return read_sent_frames(fixture);
        }

        /// The texts of the messages the reader gives now, one after another.
        pub fn read_notes(fixture: *Self, texts: []u8) ![]const u8 {
            return read_note_texts(&fixture.call, texts);
        }
    };
}

/// Gives the fixture's call the octets of its response's body, in pieces of the response's piece
/// at most. A piece that the call does not give back holds the octets after it.
fn arrive_in_pieces(fixture: anytype, octets: []const u8) void {
    const call = &fixture.call;
    var offset: usize = 0;
    for (0..octets.len) |_| {
        if (offset == octets.len) break;
        if (fixture.holding) return wait_behind(fixture, octets[offset..]);
        const len = @min(call.response.body.len, octets.len - offset);
        @memcpy(call.response.body[0..len], octets[offset..][0..len]);
        offset += len;
        const released = fixture.pool.released;
        call.on_body(len);
        fixture.holding = fixture.pool.released == released;
    }
}

/// Keeps `octets` in the backlog, which they may come from.
fn wait_behind(fixture: anytype, octets: []const u8) void {
    @memmove(fixture.backlog[fixture.backlog_len..][0..octets.len], octets);
    fixture.backlog_len += octets.len;
}

/// The most events that one octet of the client's frames makes: the end of a message with no
/// payload after its start.
const events_per_octet_max = 2;
/// The most events of the octets that the server's connection inflates: one for each fill of
/// the fixture's `decoded`.
const inflated_events_max = sent_len / buffer_len;

/// What the server's connection read of the frames that the client sent.
const SentFrames = struct {
    /// The frames that the last `read_sent` read.
    count: usize = 0,
    /// Where the message being read starts in the fixture's `sent`, and its kind. Its fragments
    /// may arrive over several calls of `read_sent`, and a control frame may go between them
    /// (RFC 6455 §5.4).
    message_start: usize = 0,
    message_kind: @FieldType(Frame, "kind") = .text,
};

fn read_sent_frames(fixture: anytype) ![]const Frame {
    const input = fixture.pool.log[fixture.read_len..fixture.pool.log_len];
    fixture.read_len = fixture.pool.log_len;
    const frames = &fixture.reading;
    frames.count = 0;
    var offset: usize = 0;
    for (0..input.len * events_per_octet_max + inflated_events_max + 1) |_| {
        const received = try fixture.server.receive(input[offset..], &fixture.decoded);
        offset += received.consumed;
        if (received.event) |event| {
            keep_event(fixture, frames, event);
        } else if (received.consumed == 0) break;
    }
    // The client sent whole frames.
    assert(offset == input.len);
    return fixture.frames[0..frames.count];
}

/// Keeps one event of the client's frames: a whole message or a control frame is one `Frame`.
fn keep_event(fixture: anytype, frames: *SentFrames, event: websocket.Connection.Event) void {
    const next = &fixture.frames[frames.count];
    switch (event) {
        .message => |kind| {
            frames.message_start = fixture.sent_used;
            frames.message_kind = if (kind == .text) .text else .binary;
            return;
        },
        .data => |bytes| {
            _ = keep(fixture, bytes);
            return;
        },
        .end => next.* = .{ .kind = frames.message_kind, .payload = fixture.sent[frames.message_start..fixture.sent_used] },
        .ping => |bytes| next.* = .{ .kind = .ping, .payload = keep(fixture, bytes) },
        .pong => |bytes| next.* = .{ .kind = .pong, .payload = keep(fixture, bytes) },
        .close => |close| next.* = .{ .kind = .close, .payload = keep(fixture, close.reason), .code = close.code },
    }
    frames.count += 1;
}

/// Copies `bytes` after what the fixture kept of the client's frames, and returns the copy.
fn keep(fixture: anytype, bytes: []const u8) []const u8 {
    const kept_start = fixture.sent_used;
    @memcpy(fixture.sent[kept_start..][0..bytes.len], bytes);
    fixture.sent_used += bytes.len;
    return fixture.sent[kept_start..fixture.sent_used];
}

fn read_note_texts(call: anytype, texts: []u8) ![]const u8 {
    var texts_len: usize = 0;
    for (0..frames_max) |_| {
        const note = try call.reader.next(Note) orelse break;
        @memcpy(texts[texts_len..][0..note.text.len], note.text);
        texts_len += note.text.len;
    }
    return texts[0..texts_len];
}

/// The tag of `Note.text` on the wire: field 1, a length-delimited value.
pub const note_tag = 0x0a;
/// A B message's marker, the tag and the length of a short text.
pub const note_prefix_len = 3;

/// Writes one frame with its first octet `first`, no mask, and `payload`, into `wire`.
pub fn write_frame(wire: []u8, first: u8, payload: []const u8) []const u8 {
    wire[0] = first;
    var used: usize = 1;
    if (payload.len <= short_len_max) {
        wire[used] = @intCast(payload.len);
        used += 1;
    } else {
        wire[used] = extended_len_marker;
        std.mem.writeInt(u16, wire[used + 1 ..][0..@sizeOf(u16)], @intCast(payload.len), .big);
        used += 1 + @sizeOf(u16);
    }
    @memcpy(wire[used..][0..payload.len], payload);
    return wire[0 .. used + payload.len];
}

/// A frame whose FIN bit is clear: a fragment that is not a message's last (RFC 6455 §5.4).
pub fn write_fragment(wire: []u8, opcode: Opcode, payload: []const u8) []const u8 {
    return write_frame(wire, @intFromEnum(opcode), payload);
}
