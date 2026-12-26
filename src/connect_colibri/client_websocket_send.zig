//! What a client call writes into its WebSocket tunnel (decision 61): the M message with the
//! request's headers, each B message, the C message that ends the client's stream, the Pong of
//! each Ping, the Ping of its own timer, and the Close frame (Connect protocol,
//! "WebSocket-Request", "Deadlines and Keepalive", and "Connection Closure").
//! `client_websocket_receive.zig` reads the server's half.
//!
//! colibri's pool holds one piece of a request body at a time, until its `body_taken` event. The
//! call writes each frame into its request buffer after the piece the pool holds, and hands
//! those frames as the next piece, as a streamed `ClientCall` hands its envelopes. A message
//! that the buffer does not hold whole leaves as fragments (RFC 6455 §5.4; Connect protocol,
//! "WebSocket-Message": senders may fragment a message), and waits in the call's scratch for
//! the space of its next frame. Where the 101 accepted permessage-deflate, a long B message
//! leaves compressed (RFC 7692 §7.2.1).
const std = @import("std");
const assert = std.debug.assert;
const connect = @import("connect");
const websocket = @import("colibri").websocket;
const client_call = @import("client_call.zig");
const constants = @import("constants.zig");

const marker_len = connect.constants.protocol.websocket.marker_len;
const prefix_len = connect.constants.protocol.envelope_prefix_len;

comptime {
    // `Client.write_message` leaves the octets of an envelope's prefix before a message, and the
    // marker of a B message takes the last of them.
    assert(marker_len <= prefix_len);
}

/// Writes `message` as the next B message of `call`'s stream.
pub fn send(comptime T: type, call: anytype, message: *const T) client_call.SendError!void {
    const tunnel = &call.tunnel;
    try check_sends(tunnel);
    // The message before this one keeps the scratch until its last octet is in a frame.
    if (tunnel.unsent != null) return error.PieceHeld;
    const space = call.scratch.message;
    const len = try call.client.write_message(T, &call.call, &call.options, message, space, call.scratch.work);
    const marker_at = prefix_len - marker_len;
    space[marker_at] = @intFromEnum(connect.websocket.Marker.body);
    tunnel.unsent = space[marker_at..len];
    // Connect protocol, "WebSocket-Message": B is a binary frame if and only if the codec is
    // binary.
    tunnel.unsent_type = connect.websocket.frame_type(.body, call.call.wire_format.codec);
    tunnel.unsent_compressed = take_encoder(tunnel, len - marker_at);
    try pump(call);
}

/// Takes the program's encoder for a B message of `len` octets, and returns whether the message
/// leaves compressed: the 101 accepted permessage-deflate, the message is long enough to gain
/// from it, and no other message holds the encoder.
fn take_encoder(tunnel: anytype, len: usize) bool {
    assert(!tunnel.unsent_compressed);
    const shared = tunnel.encoder orelse return false;
    if (len < constants.websocket_compress_len_min or shared.busy) return false;
    shared.busy = true;
    return true;
}

/// Gives the program's encoder back, when a compressed message of the call holds it: once the
/// message's last frame is written, and once the tunnel closes, which drops the message.
fn release_encoder(tunnel: anytype) void {
    if (!tunnel.unsent_compressed) return;
    tunnel.unsent_compressed = false;
    const shared = tunnel.encoder.?;
    assert(shared.busy);
    shared.busy = false;
}

/// The call writes no frame more: its Close frame left, or its exchange ended. The
/// encoder goes back, and the connection gives back the decoder of a compressed message that
/// the tunnel's close cut (colibri's `transport_closed`). The call reads no frame after it.
pub fn stop_tunnel(call: anytype) void {
    call.outgoing.closed = true;
    release_encoder(&call.tunnel);
    _ = call.connection.transport_closed();
}

/// Ends `call`'s request stream with the C message, after the message that waits.
pub fn close_send(call: anytype) client_call.SendError!void {
    const tunnel = &call.tunnel;
    try check_sends(tunnel);
    tunnel.end_pending = true;
    try pump(call);
}

/// Whether the tunnel takes a message of the program's.
fn check_sends(tunnel: anytype) client_call.SendError!void {
    switch (tunnel.phase) {
        // Colibri decision 191: the tunnel takes no piece before the 101.
        .handshake => return error.TunnelNotOpen,
        .open => {},
        // The server refused the handshake, or the call closes. Connect protocol, "Message
        // Ordering and Cardinality": after a client receives S, it MUST NOT send anything more
        // except a Close frame, and the call closes at S.
        .refused, .closing => return error.BodyStopped,
    }
    // Connect protocol, "End of Stream and Cancellation": a client MUST NOT send any message
    // after C.
    if (tunnel.end_pending or tunnel.end_sent) return error.BodyEnded;
}

/// The pool reads `call`'s held piece no more: the frames that wait go as the next piece.
pub fn on_body_taken(call: anytype) client_call.SendError!void {
    call.outgoing.taken();
    try pump(call);
}

/// Starts the tunnel's closing handshake with `code` (RFC 6455 §7.1.2). No data frame leaves
/// after it: each frame that the pool does not hold is dropped, and the message that waits
/// stays unwritten. The piece that holds the Close frame ends the request body, and colibri
/// then closes the connection. The call reads no frame after it, the server's Close frame
/// included.
pub fn close(call: anytype, code: connect.websocket.CloseCode, reason: []const u8) void {
    const tunnel = &call.tunnel;
    assert(tunnel.phase == .open);
    tunnel.phase = .closing;
    release_encoder(tunnel);
    tunnel.close_code = code;
    tunnel.close_reason = reason;
    call.outgoing.queued_end = call.outgoing.held_end;
    // A piece that the pool refuses ends the exchange, which its `finished` event reports.
    pump(call) catch {};
}

/// The server's Close frame arrived, or the connection failed (RFC 6455 §7.1.7): the connection
/// must send one Close frame, and the call takes no message of the program's more.
pub fn answer_close(call: anytype) void {
    const tunnel = &call.tunnel;
    assert(tunnel.phase == .open);
    tunnel.phase = .closing;
    release_encoder(tunnel);
    pump(call) catch {};
}

/// Ends the request body with no frame, so colibri closes the connection (Connect protocol,
/// "WebSocket-Response": a client that is no browser fails the connection without a Close
/// frame).
pub fn hang_up(call: anytype) void {
    const tunnel = &call.tunnel;
    assert(tunnel.phase == .open);
    tunnel.phase = .closing;
    call.outgoing.closed = true;
    pump(call) catch {};
}

/// Writes each frame the tunnel has to send while the request buffer holds it, and hands them to the
/// pool when it holds no piece: the Pong of a Ping and the Close that answers the server's (RFC
/// 6455 §5.5.2, §5.5.1), this side's Close frame, the Ping of the call's timer, the message that
/// waits, and the C message.
pub fn pump(call: anytype) client_call.SendError!void {
    // Bounded: each pass writes one frame, and a frame takes two octets of the buffer at least.
    for (0..constants.websocket_frames_per_callback_max) |_| {
        if (call.outgoing.closed) break;
        const written = write_next(call, frame_space(call)) orelse break;
        if (written == 0) break;
        call.outgoing.queue(written);
        // RFC 6455 §5.5.1: after its Close frame an endpoint sends no more data, so the piece
        // that holds it is the body's last.
        if (call.connection.close_sent) stop_tunnel(call);
    }
    const piece = call.outgoing.pending() orelse return;
    try call.pool.write_body(call.id, piece.octets, piece.end);
    call.outgoing.handed(piece);
}

/// Where the next frame goes: after the frames that wait for the pool. With no piece held and
/// no frame waiting, the buffer starts over.
fn frame_space(call: anytype) []u8 {
    const outgoing = &call.outgoing;
    assert(outgoing.held_end <= outgoing.queued_end and outgoing.queued_end <= outgoing.buffer.len);
    if (!outgoing.holding and outgoing.queued_end == outgoing.held_end) {
        outgoing.held_start = 0;
        outgoing.held_end = 0;
        outgoing.queued_end = 0;
    }
    return outgoing.buffer[outgoing.queued_end..];
}

/// Writes the next frame that the tunnel has to send into `space`, and returns its octets: 0 when the
/// space does not hold it, and null when nothing waits. A tunnel that closes must send a Close frame,
/// which is the last frame of the request body, so no data frame follows it.
fn write_next(call: anytype, space: []u8) ?usize {
    const tunnel = &call.tunnel;
    if (call.connection.has_unsent_frames()) return call.connection.write_pending(space, mask_key(call));
    if (tunnel.close_code != null) return write_close(call, space);
    // RFC 6455 §5.4: a control frame may go between the fragments of a message.
    if (tunnel.timing.ping_pending) return write_ping(call, space);
    if (tunnel.unsent != null) return write_piece(call, space);
    if (!tunnel.end_pending) return null;
    // Connect protocol, "WebSocket-Message": C is a text frame with no payload after its marker.
    tunnel.unsent = connect.websocket.client_end_message;
    tunnel.unsent_type = .text;
    tunnel.end_pending = false;
    tunnel.end_sent = true;
    return write_piece(call, space);
}

/// Writes one frame of the message that waits, with as much of it as `space` holds.
fn write_piece(call: anytype, space: []u8) usize {
    const tunnel = &call.tunnel;
    const kind: websocket.Kind = switch (tunnel.unsent_type) {
        .text => .text,
        .binary => .binary,
    };
    // RFC 6455 §5.5.1: a tunnel that closes writes its Close frame first, and no frame after it.
    assert(tunnel.phase == .open);
    const encoder = if (tunnel.unsent_compressed) &tunnel.encoder.?.state else null;
    const data: websocket.Connection.Data = .{ .kind = kind, .mask_key = mask_key(call), .encoder = encoder };
    // Bounded: a pass that writes no frame takes an octet of the payload at least, and a pass
    // with no octet left writes a frame or returns.
    for (0..tunnel.unsent.?.len + 1) |_| {
        if (write_pass(call, space, data)) |written| return written;
    }
    unreachable;
}

/// Gives colibri the rest of the message that waits, once, and returns the octets of the frame
/// it wrote, or null where its encoder took octets and wrote no frame.
fn write_pass(call: anytype, space: []u8, data: websocket.Connection.Data) ?usize {
    const tunnel = &call.tunnel;
    const payload = tunnel.unsent.?;
    const sent = call.connection.write_data(space, payload, data) catch |failure| switch (failure) {
        // The space holds less than a frame's header and one octet: the frame waits.
        error.NoSpaceLeft => return 0,
        // The tunnel writes one message at a time, each frame with the message's type and
        // coding, and compresses only where the 101 accepted the extension. It is open, so the
        // connection takes data. The other errors are a control frame's.
        else => unreachable,
    };
    assert(sent.consumed <= payload.len);
    tunnel.unsent = if (sent.ended) null else payload[sent.consumed..];
    if (sent.ended) release_encoder(tunnel);
    // colibri's encoder may take octets and hold them, and write no frame yet: the next pass
    // gives it the rest.
    if (sent.written > 0 or sent.ended or sent.consumed == 0) return sent.written;
    return null;
}

/// Writes the Ping that the timer asked for.
fn write_ping(call: anytype, space: []u8) usize {
    // A tunnel that closes must send a Close frame, which leaves before a Ping and ends the body.
    assert(call.tunnel.phase == .open);
    // Connect protocol, "Deadlines and Keepalive": implementations MUST NOT place application
    // data in PING frames.
    const written = call.connection.write_ping(space, "", mask_key(call)) catch |failure| switch (failure) {
        error.NoSpaceLeft => return 0,
        // The payload is empty, and the tunnel is open, so the connection takes a Ping.
        else => unreachable,
    };
    call.tunnel.timing.ping_pending = false;
    return written;
}

/// Writes this side's Close frame with the tunnel's status code and reason.
fn write_close(call: anytype, space: []u8) usize {
    const tunnel = &call.tunnel;
    const code: websocket.CloseCode = @enumFromInt(@intFromEnum(tunnel.close_code.?));
    const written = call.connection.write_close(space, .{ .code = code, .reason = tunnel.close_reason }, mask_key(call)) catch |failure| switch (failure) {
        error.NoSpaceLeft => return 0,
        // The call's codes are ones a Close frame carries, and its reasons are ASCII of 123
        // octets at most. `close` ran on an open tunnel, so the server's Close frame did not
        // arrive first, and the connection takes this one.
        else => unreachable,
    };
    // `pump` writes no frame after it.
    assert(call.connection.close_sent);
    return written;
}

/// A new masking key for one frame, from the program's random source (RFC 6455 §5.3: a client
/// masks each frame, with a key that it derives from a strong source of entropy).
fn mask_key(call: anytype) websocket.frame.MaskKey {
    var key: websocket.frame.MaskKey = @splat(0);
    call.random.fill(&key);
    return key;
}
