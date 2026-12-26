//! What a client call reads of its WebSocket tunnel (decision 61): the server's M message, its B
//! messages and its S message (Connect protocol, "WebSocket-Response"), once
//! `client_websocket_handshake.zig` read the 101. `client_websocket_send.zig` writes the
//! client's half.
//!
//! colibri's `websocket.Connection` reads the frames. The call joins each message in its
//! response buffer, and reads it by its marker. It keeps a B message and the S message there as
//! envelopes, so the reader of a streamed `ClientCall` reads them: a B message as a message, and
//! the S message as Connect's end-stream message, whose JSON it is (Connect protocol,
//! "WebSocket-Message"). A message is decoded once as it arrives, so that one that does not
//! decode ends the stream at once (Connect protocol, "Protocol Errors"), and once more when the
//! program reads it.
const std = @import("std");
const assert = std.debug.assert;
const connect = @import("connect");
const websocket = @import("colibri").websocket;
const send_file = @import("client_websocket_send.zig");
const space_file = @import("client_websocket_space.zig");
const timer_file = @import("client_websocket_timer.zig");
const constants = @import("constants.zig");

const marker_len = connect.constants.protocol.websocket.marker_len;
const prefix_len = connect.constants.protocol.envelope_prefix_len;
/// Where the marker of the message being read stands after the envelopes: the last octet of the
/// space of an envelope's prefix, which the prefix takes once the message ended.
const marker_at = prefix_len - marker_len;

/// The response's messages in the call's response buffer: the envelopes that the program has not
/// read, then the message being read.
pub const Inbox = struct {
    body: []u8 = &.{},
    /// The octets of the whole envelopes.
    envelopes_len: usize = 0,
    /// The frame type of the message being read, and the octets of it that arrived, its marker
    /// included.
    message_type: ?connect.websocket.FrameType = null,
    message_len: usize = 0,
    /// The message being read is compressed, so the connection inflates its octets into the
    /// space.
    message_compressed: bool = false,

    /// Where the next octets of the message being read go. Empty once the buffer is full.
    pub fn space(inbox: *const Inbox) []u8 {
        const start = inbox.envelopes_len + marker_at + inbox.message_len;
        if (start >= inbox.body.len) return inbox.body[inbox.body.len..];
        return inbox.body[start..];
    }

    /// The octets of the message being read that arrived.
    pub fn message(inbox: *const Inbox) []u8 {
        const start = inbox.envelopes_len + marker_at;
        assert(start + inbox.message_len <= inbox.body.len);
        return inbox.body[start..][0..inbox.message_len];
    }

    /// Whether the buffer holds `len` octets more of the message being read once the program
    /// read every envelope.
    pub fn holds(inbox: *const Inbox, len: usize) bool {
        return marker_at + inbox.message_len + len <= inbox.body.len;
    }

    /// Moves the octets from `read_position` on to the buffer's start: the envelopes that the
    /// reader has not read, and the message being read.
    pub fn compact(inbox: *Inbox, read_position: usize) void {
        assert(read_position <= inbox.envelopes_len);
        if (read_position == 0) return;
        // A message that started and has no octet yet takes no space, and its marker's space may
        // pass the buffer's end.
        const reading = inbox.message_type != null and inbox.message_len > 0;
        const end = if (reading) inbox.envelopes_len + marker_at + inbox.message_len else inbox.envelopes_len;
        const kept = inbox.body[read_position..end];
        @memmove(inbox.body[0..kept.len], kept);
        inbox.envelopes_len -= read_position;
    }

    /// Makes an envelope of the message that ended, with `flags`: the prefix takes the marker's
    /// place and the space before it. Returns the envelope.
    pub fn seal(inbox: *Inbox, flags: connect.EnvelopeFlags, message_len: usize) []const u8 {
        assert(message_len >= marker_len);
        const payload_len = message_len - marker_len;
        const start = inbox.envelopes_len;
        connect.envelope.write_prefix(flags, payload_len, inbox.body[start..][0..prefix_len]);
        inbox.envelopes_len = start + prefix_len + payload_len;
        return inbox.body[start..inbox.envelopes_len];
    }
};

/// statuscodes.md, RESOURCE_EXHAUSTED: a response message longer than the client reads.
const too_large: connect.RpcError = .{ .code = .resource_exhausted, .message = "message larger than the client reads" };
const too_many_frames: connect.RpcError = .{ .code = .internal, .message = "more websocket frames in one piece than the client reads" };

/// Records the outcome of a call whose S message did not arrive. The first one stays. The
/// reader still gives the program each message that arrived whole before it, and the call's
/// `read` gives the outcome once the exchange finished. Connect protocol, "Message Ordering and
/// Cardinality": once S has arrived, the RPC's outcome is the result carried in S, which the
/// reader gives whatever a later `cancel` records here.
pub fn fail(call: anytype, failure: connect.RpcError) void {
    const tunnel = &call.tunnel;
    if (tunnel.failure != null) return;
    tunnel.failure = failure;
}

/// Connect protocol, "Protocol Errors": a client MUST fail the RPC with code `internal` and
/// close with 3102. The message describes the violation.
fn protocol_error(call: anytype, violation: []const u8) void {
    fail(call, .{ .code = .internal, .message = violation });
    send_file.close(call, connect.websocket.close_of_protocol_error(.client), "");
}

/// Reads a piece of `len` octets of the tunnel, or of the body of a response that refused the
/// handshake, and gives the piece back to the pool. A call that waits for space in its response
/// buffer holds the piece until the program read (`client_websocket_space.zig`).
pub fn on_body(call: anytype, len: usize) void {
    const tunnel = &call.tunnel;
    // The pool reports no piece while the call holds one.
    assert(!tunnel.hold.waiting);
    switch (tunnel.phase) {
        // colibri reports a response's head before a piece of its body.
        .handshake => unreachable,
        .refused => keep_refusal(call, call.response.body[0..len]),
        // RFC 6455 §5.5.1, §7.1.7: after its Close frame, or after the server's, the client
        // reads no message.
        .closing => {},
        .open => {
            // The reader ends at the S message, and the call closes when that message arrives.
            assert(!call.reader.done);
            if (len > 0) timer_file.on_receive(call);
            call.inbox.compact(call.reader.reader.position);
            return space_file.finish(call, space_file.take_rest(call, 0, len));
        },
    }
    // The call copied the piece, so the pool reads on at once.
    call.pool.release_body(call.id);
}

/// Gives the reader the whole envelopes it has not read, from the buffer's start.
pub fn feed(call: anytype) void {
    const inbox = &call.inbox;
    // The call wrote each envelope whole, with a payload of the reader's limit at most.
    const whole_len = call.reader.feed(inbox.body[0..inbox.envelopes_len]) catch unreachable;
    assert(whole_len == inbox.envelopes_len);
}

/// Keeps the body of a response that refused the handshake, as much as the buffer holds: a
/// Connect error in JSON, which `read` reads (Connect protocol, "Handshake Failures and In-Band
/// Rejections").
fn keep_refusal(call: anytype, piece: []const u8) void {
    const inbox = &call.inbox;
    const len = @min(piece.len, inbox.body.len - inbox.envelopes_len);
    @memcpy(inbox.body[inbox.envelopes_len..][0..len], piece[0..len]);
    inbox.envelopes_len += len;
}

comptime {
    // RFC 6455 §5.2, §5.5: the input holds a frame's longest header and a control frame's
    // longest payload whole, so the connection always reads on.
    assert(constants.websocket_input_bytes > websocket.constants.protocol.frame_header_len_max + websocket.constants.protocol.control_payload_len_max);
}

/// Copies `piece` into the tunnel's input, as much as fits at a time, and reads its frames, until
/// the call closes or waits for space. Returns the octets it copied.
pub fn take_piece(call: anytype, piece: []const u8) usize {
    const tunnel = &call.tunnel;
    var copied: usize = 0;
    // Bounded: each pass copies one octet at least.
    for (0..piece.len) |_| {
        if (copied == piece.len or tunnel.phase != .open or tunnel.hold.waiting) break;
        const space = tunnel.input[tunnel.input_len..];
        // The frames read before left less than a frame's header, or than a control frame.
        assert(space.len > 0);
        const len = @min(space.len, piece.len - copied);
        @memcpy(space[0..len], piece[copied..][0..len]);
        tunnel.input_len += len;
        copied += len;
        read_frames(call);
    }
    return copied;
}

/// Reads each event the tunnel's input makes, and keeps the octets of a cut frame and the octets
/// that wait for space.
pub fn read_frames(call: anytype) void {
    const tunnel = &call.tunnel;
    var offset: usize = 0;
    // Bounded: each pass reads an octet, or one of the two events of a message's ends.
    for (0..constants.websocket_events_per_piece_max) |_| {
        // A call that closed reads no frame more, and a compressed message waits for space.
        if (tunnel.phase != .open or space_file.inflater_waits(call)) break;
        // The connection inflates a compressed message's octets into the space, and leaves a
        // plain message's octets in the input.
        const start = offset;
        const received = call.connection.receive(tunnel.input[offset..tunnel.input_len], call.inbox.space()) catch return connection_failed(call);
        offset += received.consumed;
        const event = received.event orelse {
            if (received.consumed == 0) break;
            continue;
        };
        take_event(call, event, tunnel.input[start..offset]);
        // The event's octets end where the connection stopped, and stay in the input.
        if (tunnel.hold.waiting) {
            offset -= tunnel.hold.pending_len;
            break;
        }
    } else return fail_frames(call);
    const left = tunnel.input_len - offset;
    @memmove(tunnel.input[0..left], tunnel.input[offset..tunnel.input_len]);
    tunnel.input_len = left;
}

fn fail_frames(call: anytype) void {
    // The last event may have closed the call.
    if (call.tunnel.phase != .open) return;
    fail(call, too_many_frames);
    send_file.close(call, .client_error, "");
}

/// Connect protocol, "Compression and Size Limits": a client rejecting an oversized server
/// message fails the RPC with `resource_exhausted`, and a client that is no browser closes with
/// 1009.
pub fn refuse_too_large(call: anytype) void {
    fail(call, too_large);
    send_file.close(call, .message_too_big, "");
}

/// The server's octets broke a rule of RFC 6455, so the connection failed (§7.1.7): it must send a
/// Close frame with the rule's status code.
fn connection_failed(call: anytype) void {
    fail(call, switch (call.connection.failure.?) {
        // Connect protocol, "WebSocket-Message": a client that validates UTF-8 itself fails the
        // RPC with `internal`. The connection closes with 1007.
        error.TextInvalid => .{ .code = .internal, .message = "a websocket text message is not UTF-8" },
        // Connect protocol, "Compression and Size Limits": an oversized server message fails
        // the RPC with `resource_exhausted`. The connection closes with 1009.
        error.MessageTooBig => too_large,
        // statuscodes.md, RESOURCE_EXHAUSTED: the program's pool has no decoder free for a
        // compressed message. The connection closes with 1011.
        error.DecodersExhausted => .{ .code = .resource_exhausted, .message = "no decoder of compressed messages is free" },
        else => .{ .code = .internal, .message = "the server broke a rule of the websocket protocol" },
    });
    send_file.answer_close(call);
}

/// Takes one event of the connection, whose octets in the tunnel's input are `octets`.
fn take_event(call: anytype, event: websocket.Connection.Event, octets: []const u8) void {
    const inbox = &call.inbox;
    switch (event) {
        .message => |kind| {
            inbox.message_type = switch (kind) {
                .text => .text,
                .binary => .binary,
            };
            inbox.message_len = 0;
            inbox.message_compressed = starts_compressed(octets);
        },
        .data => |bytes| space_file.keep(call, bytes),
        .end => take_message(call),
        // RFC 6455 §5.5.2, §5.5.3: the connection must send the Pong of a Ping, and a Pong asks none.
        .ping, .pong => {},
        .close => |frame| server_closed(call, frame),
    }
}

/// Whether the frame header that starts a message marks it compressed (RFC 7692 §6: RSV1 on a
/// message's first frame). The connection read the header whole, and takes RSV1 only where the
/// handshake agreed the extension.
fn starts_compressed(header: []const u8) bool {
    const read = websocket.frame.read_header(header) catch unreachable;
    return read.?.header.rsv1;
}

/// The server's Close frame arrived (RFC 6455 §5.5.1): the connection must send the Close frame that
/// answers it.
fn server_closed(call: anytype, frame: websocket.Close) void {
    const code: ?connect.websocket.CloseCode = if (frame.code) |sent| @enumFromInt(@intFromEnum(sent)) else null;
    // Connect protocol, "Connection Closure": a client MUST treat a connection closing without
    // S as a failed RPC, and MUST NOT infer success from close code 1000.
    fail(call, .{ .code = connect.websocket.code_without_end(code), .message = "the server closed the connection before the end of the stream" });
    send_file.answer_close(call);
}

/// Reads the whole message that ended, by its marker and by the order of the server's messages.
fn take_message(call: anytype) void {
    const inbox = &call.inbox;
    const tunnel = &call.tunnel;
    const frame_type = inbox.message_type.?;
    const whole = inbox.message();
    inbox.message_type = null;
    // `read_frames` reads no frame of a call that closed.
    assert(tunnel.phase == .open);
    const message = connect.websocket.read(.server, call.call.wire_format.codec, frame_type, whole) catch |failure|
        return protocol_error(call, connect.websocket.describe(failure));
    const before = tunnel.order;
    switch (tunnel.order.receive(std.meta.activeTag(message))) {
        .accept => {},
        // The call closes at its S message, and reads no message after it.
        .discard => unreachable,
        .refuse => return protocol_error(call, order_violation(before)),
    }
    switch (message) {
        .metadata => |text| take_metadata(call, text),
        .body => take_body(call, whole.len),
        .server_end => |text| take_end(call, text, whole.len),
        // `read` refuses a C message from a server.
        .client_end => unreachable,
    }
}

/// What a message out of order violated (Connect protocol, "Message Ordering and Cardinality").
fn order_violation(before: connect.websocket.ClientState) []const u8 {
    return switch (before) {
        .awaiting_metadata => "the first websocket message is not a metadata message",
        .open => "a second metadata message",
        // `take_message` reads no message after the S message.
        .done => unreachable,
    };
}

/// Reads the server's M message: the response's headers (Connect protocol, "Response
/// Metadata"). The interceptors' `on_response` then runs.
fn take_metadata(call: anytype, text: []const u8) void {
    const storage: connect.websocket.metadata.Storage = .{
        .tokens = call.reader.storage.scratch.tokens,
        .octets = call.metadata_octets,
        .metadata = call.metadata_entries,
        .cpu_features = call.client.cpu_features,
    };
    // Connect protocol, "Protocol Errors": a malformed or invalid M payload is reported as
    // `internal`.
    call.metadata = connect.websocket.metadata.decode(text, &storage) catch return protocol_error(call, "malformed websocket metadata message");
    call.see_response();
}

/// Keeps a B message as an envelope, once it decodes.
fn take_body(call: anytype, message_len: usize) void {
    const tunnel = &call.tunnel;
    const method = @TypeOf(call.*).rpc_method;
    // Connect protocol, "Message Ordering and Cardinality": a client that receives a second B
    // message on a client-streaming RPC MUST fail the RPC, close with 3102, and SHOULD use code
    // `unimplemented`.
    connect.websocket.check_response_body(method.stream_type, tunnel.bodies) catch {
        fail(call, .{ .code = .unimplemented, .message = "a client-streaming response has two messages" });
        return send_file.close(call, .client_error, "");
    };
    tunnel.bodies += 1;
    const sealed_len = call.inbox.envelopes_len;
    const envelope = call.inbox.seal(.{}, message_len);
    if (call.decodes(envelope)) return;
    // The reader does not read the message that does not decode.
    call.inbox.envelopes_len = sealed_len;
    // Connect protocol, "Protocol Errors": a B payload that fails codec decoding is a protocol
    // error, reported with code `invalid_argument`, while the client still closes with 3102.
    fail(call, .{ .code = .invalid_argument, .message = "a message of the response does not decode" });
    send_file.close(call, connect.websocket.close_of_protocol_error(.client), "");
}

/// Keeps the S message as Connect's end-stream envelope, once its JSON reads. The reader gives
/// its outcome as the call's, and the client closes the connection. It reads no message after
/// S (Connect protocol, "Message Ordering and Cardinality": a client discards one).
fn take_end(call: anytype, text: []const u8, message_len: usize) void {
    const storage = &call.reader.storage;
    // Connect protocol, "Protocol Errors": a malformed or invalid S payload is reported as
    // `internal`.
    _ = connect.end_stream.decode(text, &.{
        .tokens = storage.scratch.tokens,
        .octets = storage.octets,
        .details = storage.details,
        .metadata = storage.metadata,
        .cpu_features = call.client.cpu_features,
    }) catch return protocol_error(call, "malformed end-stream message");
    _ = call.inbox.seal(.{ .end_stream = true }, message_len);
    // Connect protocol, "Message Ordering and Cardinality": after a client receives S, it MUST
    // NOT send anything more except a Close frame, its own C included. "Connection Closure": S
    // completes the RPC, whether or not it carries an error, so the client closes with 1000.
    send_file.close(call, .normal, "");
}
