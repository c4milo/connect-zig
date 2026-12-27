//! How a WebSocket route closes its tunnel (decision 60; Connect protocol, "Connection Closure"): it
//! writes what waits, reads until the client's Close frame, and ends the response.
const assert = @import("std").debug.assert;
const constants = @import("constants.zig");
const websocket_tunnel = @import("websocket_tunnel.zig");

/// Writes each frame the tunnel has to send, and ends the response once the tunnel closed: both Close
/// frames passed, or the route read `websocket_drain_bytes_max` octets after its own.
pub fn settle(state: anytype) !void {
    const tunnel = &state.tunnel;
    // colibri calls a route no more once its response ended (colibri decisions 163 and 192).
    assert(tunnel.phase != .ended);
    websocket_tunnel.write_pending(&state.call, tunnel);
    if (tunnel.phase != .closing) return;
    time_close(state);
    // A frame that found no space leaves first, at colibri's next call. `write_pending` leaves a
    // frame there whenever a message or a frame waits behind it.
    if (tunnel.frame_len != 0) return;
    if (waits_for_close(tunnel)) return;
    tunnel.phase = .ended;
    return state.call.response.end();
}

/// Sets the request's timer once, when the tunnel closes: the time limit of the wait for the
/// client's Close frame (Connect protocol, "Connection Closure"). It replaces the call's timer.
pub fn time_close(state: anytype) void {
    const tunnel = &state.tunnel;
    assert(tunnel.phase == .closing);
    if (tunnel.timing.close_timed) return;
    tunnel.timing.close_timed = true;
    state.call.response.set_timer(tunnel.timing.close_wait_ns);
}

/// Whether a tunnel whose own Close frame left still reads. Connect protocol, "Connection
/// Closure": after its Close frame a server reads and discards until the client's Close frame or
/// a byte limit, and then closes the TCP connection first (RFC 6455 §7.1.1).
fn waits_for_close(tunnel: *const websocket_tunnel.Tunnel) bool {
    // RFC 6455 §7.1.7: an endpoint that failed the connection processes no more of the peer's
    // data, a Close frame included, so it closes at once.
    if (tunnel.connection.failure != null) return false;
    if (tunnel.connection.closed()) return false;
    return tunnel.drained <= constants.websocket_drain_bytes_max;
}
