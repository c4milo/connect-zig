//! What a call writes into a WebSocket tunnel (decision 60): the M message with the response's
//! headers, each B message, the S message that ends the stream, and the Close frame after it
//! (Connect protocol, "WebSocket-Response"). `websocket_route.zig` reads the client's half.
//!
//! colibri's `websocket.Connection` writes each frame into the tunnel's `frame`, and the route
//! copies it into the response memory whole: one `writeAll` goes in whole or not at all, and
//! takes memory that colibri released wherever it is. A frame that finds no space stays in
//! `frame` and leaves at a later callback, and each message that waits behind it keeps its
//! place. A message longer than a frame holds leaves as fragments (RFC 6455 §5.4; Connect
//! protocol, "WebSocket-Message": senders may fragment a message).
const std = @import("std");
const assert = std.debug.assert;
const connect = @import("connect");
const websocket = @import("colibri").websocket;
const constants = @import("constants.zig");
const call_file = @import("call.zig");
const route_app = @import("route_app.zig");
const websocket_timing = @import("websocket_timing.zig");
const Call = call_file.Call;

const marker_len = connect.constants.protocol.websocket.marker_len;
const prefix_len = connect.constants.protocol.envelope_prefix_len;

comptime {
    // `Reply.prepare` leaves the octets of an envelope prefix free before a message, and the
    // marker of a B message takes the last of them.
    assert(marker_len <= prefix_len);
}

/// The tunnel of one call: its WebSocket connection, and where the call stands in it.
pub const Tunnel = struct {
    connection: websocket.Connection,
    /// Where the client's messages stand (Connect protocol, "Message Ordering and
    /// Cardinality").
    order: connect.websocket.ServerState,
    phase: Phase,
    /// The status code of the Close frame that follows the S message (Connect protocol,
    /// "Connection Closure").
    close_code: connect.websocket.CloseCode,
    /// The messages that wait for space in `frame`, in the order they leave: the M message, a
    /// slice of the call's memory, one B message, a slice of the reply's scratch, and the S
    /// message, a slice of the call's memory. Each holds the octets that no frame took yet, and is
    /// null once the frame that ends the message is written.
    metadata_unsent: ?[]const u8,
    body_unsent: ?[]const u8,
    end_unsent: ?[]const u8,
    /// The frame type of the B message that waits. Each frame of one message names the same
    /// (RFC 6455 §5.4).
    body_type: connect.websocket.FrameType,
    /// The B message that waits is compressed, so the tunnel holds the loop's encoder: it set
    /// `encoder.busy`, and clears it when the message's last frame is written or dropped.
    body_compressed: bool,
    /// The route's own Close frame waits for space, after the messages.
    close_unsent: bool,
    /// The frame that the connection wrote last, until the response memory takes it whole.
    frame: [constants.websocket_frame_bytes]u8,
    frame_len: usize,
    /// The frame found no space in the response memory.
    is_blocked: bool,
    /// The error that the S message carries in place of the handler's outcome: the response
    /// held a key that a server never sends (Connect protocol, "Response Metadata").
    override: ?connect.RpcError,
    /// The loop's encoder of compressed messages, or null where the handshake agreed no
    /// permessage-deflate.
    encoder: ?*route_app.WebSocket.Encoder,
    /// The octets of the tunnel that wait for the rest of a frame's header or of a control frame.
    input: [constants.websocket_input_bytes]u8,
    input_len: usize,
    /// The frame type of the message being read, and the octets of it that arrived, its marker
    /// included.
    message_type: ?connect.websocket.FrameType,
    message_len: usize,
    /// The octets read after this side's Close frame.
    drained: usize,
    /// The spans of the request's timer (colibri decision 192).
    timing: Timing,

    pub const Timing = websocket_timing.Timing;

    pub const Phase = enum {
        /// The call runs.
        open,
        /// A Close frame left or is pending, and the route reads until the client's.
        closing,
        /// The route ended its response, so colibri closes the connection.
        ended,
    };

    /// Starts the tunnel of a handshake the route answered with 101.
    pub fn init(tunnel: *Tunnel, options: websocket.Connection.Options, encoder: ?*route_app.WebSocket.Encoder, timing: Timing) void {
        assert(options.role == .server);
        // A Ping at an interval of 0 would pass at each of colibri's polls, and an idle timeout
        // of 0 would close each call at its 101.
        assert(timing.ping_interval_ns != 0 and timing.idle_ns != 0);
        assert(timing.span_ns == 0 and timing.ping_elapsed_ns == 0 and timing.idle_elapsed_ns == 0 and !timing.is_active and !timing.close_timed);
        assert(timing.limit_left_ns == null);
        // An agreed extension compresses with the program's encoder.
        assert((options.deflate == null) == (encoder == null));
        tunnel.connection.init(options);
        tunnel.order = .awaiting_metadata;
        tunnel.phase = .open;
        tunnel.close_code = .normal;
        tunnel.metadata_unsent = null;
        tunnel.body_unsent = null;
        tunnel.end_unsent = null;
        tunnel.body_type = .text;
        tunnel.body_compressed = false;
        tunnel.close_unsent = false;
        tunnel.frame_len = 0;
        tunnel.is_blocked = false;
        tunnel.override = null;
        tunnel.encoder = encoder;
        tunnel.input_len = 0;
        tunnel.message_type = null;
        tunnel.message_len = 0;
        tunnel.drained = 0;
        tunnel.timing = timing;
    }

    /// Gives the loop's encoder back, when a compressed message of this tunnel holds it. The
    /// route calls it when the message's last frame is written, and when the request ends.
    pub fn release_encoder(tunnel: *Tunnel) void {
        if (!tunnel.body_compressed) return;
        tunnel.body_compressed = false;
        const shared = tunnel.encoder.?;
        assert(shared.busy);
        shared.busy = false;
    }
};

comptime {
    // RFC 6455 §5.2, §5.5: the frame holds a control frame whole, and a data frame's longest
    // header with octets of its payload, so each write of the connection writes a frame.
    assert(constants.websocket_frame_bytes > websocket.constants.protocol.frame_header_len_max + websocket.constants.protocol.control_payload_len_max);
}

/// statuscodes.md, INTERNAL: the handler set a response header or trailer that a server never
/// sends over WebSocket.
const reserved_key: connect.RpcError = .{ .code = .internal, .message = "the response holds a metadata key that begins with connect-" };
/// statuscodes.md, INTERNAL: the response's headers do not make an M message.
const metadata_unwritten: connect.RpcError = .{ .code = .internal, .message = "the response's headers do not fit a websocket metadata message" };
/// An M message with no metadata (Connect protocol, "Message Ordering and Cardinality": each
/// peer sends its M first, even when it has no metadata).
const empty_metadata = "M[]";

/// Sends one message of a stream at once, so a client reads it before the stream ends.
pub fn send_message(comptime T: type, call: *Call, tunnel: *Tunnel, message: *const T) !void {
    return send_one(T, call, tunnel, message);
}

/// Sends one B message, after the M message when that did not leave yet.
pub fn send_one(comptime T: type, call: *Call, tunnel: *Tunnel, message: *const T) !void {
    // Connect protocol, "Message Ordering and Cardinality": a server MUST NOT send any message
    // after S. The route calls a handler while the tunnel is open alone, and the tunnel does
    // not close inside a handler's call.
    assert(tunnel.phase == .open);
    // The message before this one keeps the reply's scratch until its last octet is in a frame.
    if (tunnel.body_unsent != null) return error.NoSpaceLeft;
    queue_metadata(call, tunnel);
    // Connect protocol, "Response Metadata": a call that tried to send a `connect-` key fails
    // with `internal`, so its messages do not leave. `finish` writes the S message.
    if (tunnel.override != null) return;
    const prepared = try call.reply.prepare(T, message);
    // Connect protocol, "Compression and Size Limits": no message-level compression.
    assert(!prepared.compressed);
    const scratch = call.reply.scratch.message;
    // `prepare` wrote the message right after the prefix's octets. An empty message points nowhere.
    assert(prepared.octets.len == 0 or prepared.octets.ptr == scratch.ptr + prefix_len);
    const marker_at = prefix_len - marker_len;
    scratch[marker_at] = @intFromEnum(connect.websocket.Marker.body);
    const whole = scratch[marker_at .. prefix_len + prepared.octets.len];
    tunnel.body_unsent = whole;
    // Connect protocol, "WebSocket-Message": B is a binary frame if and only if the codec is
    // binary.
    tunnel.body_type = connect.websocket.frame_type(.body, call.codec());
    tunnel.body_compressed = take_encoder(tunnel, whole.len);
    write_pending(call, tunnel);
    call.reply.sent = true;
    call.sent += 1;
}

/// Ends the call: the M message when it did not leave, the S message with the error or with
/// success, and the Close frame. Each leaves now when the response memory has space, and else at
/// a later callback (`write_pending`).
pub fn finish(call: *Call, tunnel: *Tunnel, failure: ?connect.RpcError) void {
    // Connect protocol, "End of Stream and Cancellation": exactly one S message. The route ends
    // a call while its tunnel is open alone: a connection that closed before the server's S
    // canceled the call, and the route calls no handler then.
    assert(tunnel.phase == .open);
    queue_metadata(call, tunnel);
    // Connect protocol, "Response Metadata": a server MUST NOT send a key that begins with
    // "connect-" in its S message. The call fails with `internal`, and S leaves without the key.
    if (drop_protocol_keys(&call.memory.metadata, &call.memory.metadata_count)) tunnel.override = reserved_key;
    const end: connect.EndStream = .{ .failure = tunnel.override orelse failure, .metadata = call.memory.metadata[0..call.memory.metadata_count] };
    if (connect.websocket.write_end(&end, &call.memory.storage, call.reply.accepted.cpu_features)) |text| {
        tunnel.end_unsent = text;
        tunnel.order.end();
    } else |_| {
        // Connect protocol, "Connection Closure": a server that could not marshal its S message
        // closes with 1011.
        tunnel.close_code = .internal_error;
    }
    tunnel.phase = .closing;
    tunnel.close_unsent = true;
    write_pending(call, tunnel);
}

/// Answers a handshake that the server rejects in band, with no handler and with no wait for the
/// client's M: `M[]`, an S message with `failure`, and a Close frame with 1000 (Connect
/// protocol, "Handshake Failures and In-Band Rejections").
pub fn reject(call: *Call, tunnel: *Tunnel, failure: connect.RpcError) void {
    assert(tunnel.phase == .open and !call.head_written);
    assert(call.memory.response_header_count == 0 and call.memory.metadata_count == 0);
    finish(call, tunnel, failure);
}

/// Cancels the call with no S message, and must send the Close frame with `code`. The messages that
/// no frame holds yet are dropped: no message of a canceled call leaves. The frame that waits for
/// space leaves first, since the connection wrote it.
pub fn cancel(tunnel: *Tunnel, code: connect.websocket.CloseCode) void {
    // The route cancels a call from its timer, while the tunnel is open, and the S message and
    // the Close frame wait from the call's end alone.
    assert(tunnel.phase == .open);
    assert(tunnel.end_unsent == null and !tunnel.close_unsent);
    tunnel.metadata_unsent = null;
    tunnel.body_unsent = null;
    tunnel.release_encoder();
    tunnel.close_code = code;
    tunnel.phase = .closing;
    tunnel.close_unsent = true;
}

/// Writes each frame the tunnel has to send while the response memory takes it: the messages that
/// wait, this side's Close frame after them, the Pong of a Ping, and the Close that answers the
/// client's or reports a failed connection (RFC 6455 §5.5.2, §5.5.1, §7.1.7).
pub fn write_pending(call: *Call, tunnel: *Tunnel) void {
    const body = call.response.body();
    // Bounded: each pass moves one frame into the response memory, or drops one message.
    for (0..constants.websocket_frames_per_callback_max) |_| {
        if (!release(body, tunnel)) break;
        if (!write_next(tunnel)) break;
    }
    // A flush that fails keeps its octets in the writer, which sends them later.
    body.flush() catch {};
}

/// Copies the frame that waits into the response memory, whole, and returns whether none waits
/// then. colibri's writer takes one slice whole, into memory that the engine released, or takes
/// nothing and brings a later callback once the memory has space.
fn release(body: *std.Io.Writer, tunnel: *Tunnel) bool {
    if (tunnel.frame_len == 0) return true;
    body.writeAll(tunnel.frame[0..tunnel.frame_len]) catch {
        tunnel.is_blocked = true;
        return false;
    };
    tunnel.frame_len = 0;
    // colibri sent octets, which freed the space, so the call is active. No octet of the client's can
    // show it, because colibri reads nothing of a tunnel whose response waits (colibri decision 196).
    if (tunnel.is_blocked) tunnel.timing.is_active = true;
    tunnel.is_blocked = false;
    return true;
}

/// Writes the next frame that the tunnel has to send into `frame`, or drops a message that the
/// connection takes no more. It returns false once nothing waits.
fn write_next(tunnel: *Tunnel) bool {
    assert(tunnel.frame_len == 0);
    // Connect protocol, "WebSocket-Message": M and S are always text frames.
    if (tunnel.metadata_unsent != null) {
        write_piece(tunnel, &tunnel.metadata_unsent, .text, null);
    } else if (tunnel.body_unsent != null) {
        write_piece(tunnel, &tunnel.body_unsent, tunnel.body_type, if (tunnel.body_compressed) &tunnel.encoder.?.state else null);
        if (tunnel.body_unsent == null) tunnel.release_encoder();
    } else if (tunnel.end_unsent != null) {
        write_piece(tunnel, &tunnel.end_unsent, .text, null);
    } else if (tunnel.close_unsent) {
        write_close(tunnel);
    } else if (tunnel.connection.has_unsent_frames()) {
        tunnel.frame_len = tunnel.connection.write_pending(&tunnel.frame, null);
        // The frame's space holds each control frame, so the connection wrote one.
        assert(tunnel.frame_len != 0);
    } else return false;
    return true;
}

/// Writes a Ping frame with no payload into the tunnel's frame when no frame waits there for
/// space (RFC 6455 §5.5.2; Connect protocol, "Deadlines and Keepalive": no application data in a
/// Ping frame). A frame that waits shows that the connection is not idle, so the tunnel then
/// writes none. `write_pending` moves the Ping into the response memory.
pub fn ping(tunnel: *Tunnel) void {
    assert(tunnel.phase == .open);
    if (tunnel.frame_len != 0) return;
    // A connection that closes or failed takes no Ping, and the route reads its end at once.
    tunnel.frame_len = tunnel.connection.write_ping(&tunnel.frame, "", null) catch return;
}

/// Takes the loop's encoder for a message of `len` octets, and returns whether the message is
/// compressed: the handshake agreed the extension, the message is long enough to gain from it,
/// and no other call's message holds the encoder.
fn take_encoder(tunnel: *Tunnel, len: usize) bool {
    assert(!tunnel.body_compressed);
    const shared = tunnel.encoder orelse return false;
    if (len < constants.websocket_compress_len_min or shared.busy) return false;
    shared.busy = true;
    return true;
}

/// Writes one frame of the message `unsent`, with as much of it as the frame holds.
fn write_piece(tunnel: *Tunnel, unsent: *?[]const u8, frame_type: connect.websocket.FrameType, encoder: ?*websocket.deflate.Encoder) void {
    const payload = unsent.*.?;
    const kind: websocket.Kind = switch (frame_type) {
        .text => .text,
        .binary => .binary,
    };
    const sent = tunnel.connection.write_data(&tunnel.frame, payload, .{ .kind = kind, .encoder = encoder }) catch |failure| switch (failure) {
        // RFC 6455 §5.5.1: the client's Close frame arrived, or the connection failed, so no
        // data frame follows. Connect protocol, "End of Stream and Cancellation": the call is
        // canceled, and the server does not attempt to send S.
        error.Closing => {
            unsent.* = null;
            return;
        },
        // The frame's space is empty. The tunnel writes one message at a time, each frame with
        // the message's type and coding, and compresses only where the handshake agreed it. The
        // other errors are a control frame's.
        else => unreachable,
    };
    tunnel.frame_len = sent.written;
    unsent.* = if (sent.ended) null else payload[sent.consumed..];
}

/// Writes this side's Close frame with the tunnel's status code. It also answers a Close frame
/// of the client's that arrived first (RFC 6455 §5.5.1).
fn write_close(tunnel: *Tunnel) void {
    assert(tunnel.close_unsent);
    tunnel.close_unsent = false;
    const code: websocket.CloseCode = @enumFromInt(@intFromEnum(tunnel.close_code));
    tunnel.frame_len = tunnel.connection.write_close(&tunnel.frame, .{ .code = code }, null) catch |failure| switch (failure) {
        // RFC 6455 §7.1.7: the connection failed. It must send the Close frame that reports its
        // failure, and takes no other.
        error.Closing => 0,
        // The frame's space holds each control frame, and no message is in progress in a Close.
        else => unreachable,
    };
}

/// Makes the M message wait, once, before the first B or the S (Connect protocol, "Response
/// Metadata").
fn queue_metadata(call: *Call, tunnel: *Tunnel) void {
    if (call.head_written) return;
    call.head_written = true;
    tunnel.metadata_unsent = metadata_text(call, tunnel);
}

/// The M message of the response's headers, in the call's memory.
fn metadata_text(call: *Call, tunnel: *Tunnel) []const u8 {
    // Connect protocol, "Response Metadata": a server MUST NOT send a key that begins with
    // "connect-" in its M message. The call fails with `internal`, and M leaves without the key.
    if (drop_protocol_keys(&call.memory.response_headers, &call.memory.response_header_count)) tunnel.override = reserved_key;
    const headers = call.memory.response_headers[0..call.memory.response_header_count];
    return connect.websocket.write_metadata(.server, headers, &call.memory.prefixed, call.reply.accepted.cpu_features) catch {
        tunnel.override = metadata_unwritten;
        return empty_metadata;
    };
}

/// Removes each header whose name begins with "connect-" from `headers`, and returns whether it
/// removed one.
fn drop_protocol_keys(headers: []connect.Header, count: *usize) bool {
    assert(count.* <= headers.len);
    var kept: usize = 0;
    for (headers[0..count.*]) |header| {
        if (connect.websocket.metadata.is_protocol_key(header.name)) continue;
        headers[kept] = header;
        kept += 1;
    }
    const dropped = kept != count.*;
    count.* = kept;
    return dropped;
}
