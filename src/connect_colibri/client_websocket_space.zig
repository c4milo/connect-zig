//! The space of a client call's response buffer (decision 61 as amended on 2026-12-20). A message
//! longer than the whole buffer fails the call. A message that the buffer holds, but not in the
//! space that the program's unread messages leave, waits for the program to read: the call holds
//! the piece of the tunnel that carries it and gives it back to the pool later. So colibri reads
//! no more of the connection, and the server's writes wait on the transport's flow control.
//!
//! The octets that the connection gave and that wait stay at the start of the tunnel's input,
//! and the rest of the held piece stays in the response's piece, which the pool does not write
//! while the call holds it. The program tells the call that it read with `on_read`, and the call
//! then takes the octets again where it stopped.
const std = @import("std");
const assert = std.debug.assert;
const receive_file = @import("client_websocket_receive.zig");
const send_file = @import("client_websocket_send.zig");

/// What a call keeps while it waits for space in its response buffer.
pub const Hold = struct {
    /// The call waits, and holds the piece that the pool reported last.
    waiting: bool = false,
    /// The octets of the message being read that wait at the start of the tunnel's input.
    pending_len: usize = 0,
    /// The octets of the held piece that the call has not copied into its input.
    piece_start: usize = 0,
    piece_len: usize = 0,
};

/// Keeps `bytes` of the message being read, which the connection gave from the tunnel's input.
pub fn keep(call: anytype, bytes: []const u8) void {
    const inbox = &call.inbox;
    const space = inbox.space();
    if (bytes.len <= space.len) {
        // The connection inflates a compressed message's octets in their place.
        if (bytes.ptr != space.ptr) @memcpy(space[0..bytes.len], bytes);
        inbox.message_len += bytes.len;
        return;
    }
    // Connect protocol, "Compression and Size Limits": a message larger than the client reads is
    // one that no read of the program makes space for.
    if (!inbox.holds(bytes.len)) return receive_file.refuse_too_large(call);
    // The octets stay in the input, where `read_frames` keeps them.
    call.tunnel.hold.waiting = true;
    call.tunnel.hold.pending_len = bytes.len;
}

/// Whether a compressed message stops for space: the connection inflates its octets into the
/// space, and waits while the space is empty. It waits for the program's read, or fails the call
/// when the message fills the whole buffer.
pub fn inflater_waits(call: anytype) bool {
    const inbox = &call.inbox;
    if (inbox.message_type == null or !inbox.message_compressed or inbox.space().len > 0) return false;
    // Connect protocol, "Compression and Size Limits": a message larger than the client reads is
    // one that no read of the program makes space for.
    if (!inbox.holds(1)) {
        receive_file.refuse_too_large(call);
        return true;
    }
    // No octet of the input waits: the connection takes the frame's octets once it has space.
    call.tunnel.hold.waiting = true;
    call.tunnel.hold.pending_len = 0;
    return true;
}

/// Reads the reported piece from `start` on, `len` octets. Returns whether the call is done with
/// the piece: a call that waits for space holds the rest.
pub fn take_rest(call: anytype, start: usize, len: usize) bool {
    const hold = &call.tunnel.hold;
    const copied = receive_file.take_piece(call, call.response.body[start..][0..len]);
    if (!hold.waiting) return true;
    hold.piece_start = start + copied;
    hold.piece_len = len - copied;
    return false;
}

/// Ends the reading of a piece: the reader gets the whole envelopes, the frames that the tunnel
/// has to send leave, and a piece that the call is done with goes back to the pool, which reads on.
pub fn finish(call: anytype, done: bool) void {
    receive_file.feed(call);
    // The Pong of a Ping leaves with what waits (RFC 6455 §5.5.2).
    send_file.pump(call) catch {};
    if (done) call.pool.release_body(call.id);
}

/// The program read the messages it wanted. A call that waits for space takes the octets that
/// wait once its buffer holds them, and then the rest of the piece. Returns whether it took them.
pub fn on_read(call: anytype) bool {
    const tunnel = &call.tunnel;
    if (!tunnel.hold.waiting) return false;
    // `cancel` gives the held piece back as it closes, and the call reads no frame while it
    // waits, so no frame closes it.
    assert(tunnel.phase == .open);
    call.inbox.compact(call.reader.reader.position);
    if (!take_pending(call)) {
        // The reader reads from the buffer's start again.
        receive_file.feed(call);
        return false;
    }
    receive_file.read_frames(call);
    finish(call, take_rest(call, tunnel.hold.piece_start, tunnel.hold.piece_len));
    return true;
}

/// Moves the octets that wait from the tunnel's input into the space that the program's reads
/// left. Returns false while the space is shorter than they are, or empty: a compressed message
/// waits for one octet of space, with no octet in the input.
fn take_pending(call: anytype) bool {
    const tunnel = &call.tunnel;
    const pending = tunnel.input[0..tunnel.hold.pending_len];
    const space = call.inbox.space();
    if (space.len == 0 or pending.len > space.len) return false;
    @memcpy(space[0..pending.len], pending);
    call.inbox.message_len += pending.len;
    const left = tunnel.input_len - pending.len;
    @memmove(tunnel.input[0..left], tunnel.input[pending.len..tunnel.input_len]);
    tunnel.input_len = left;
    tunnel.hold.waiting = false;
    tunnel.hold.pending_len = 0;
    return true;
}

/// Gives the held piece back, for a call that closes while it waits. It reads no frame more.
pub fn release_held(call: anytype) void {
    if (!call.tunnel.hold.waiting) return;
    call.tunnel.hold = .{};
    call.pool.release_body(call.id);
}
