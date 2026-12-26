//! What a program gives a `ClientWebSocketCall` (decision 61): its random source, its memory,
//! and the options of its tunnel.
const connect = @import("connect");
const constants = @import("constants.zig");
const route_app = @import("route_app.zig");

/// The source of a call's random octets: the nonce of its handshake (RFC 6455 §4.1) and the
/// masking key of each frame it writes (§5.3). The program gives a cryptographically secure
/// one, since §10.3 asks for keys that the peer's data cannot predict. The module reads no
/// random source itself (CLAUDE.md, non-negotiable 4).
pub const Random = struct {
    context: *anyopaque,
    fill_fn: *const fn (context: *anyopaque, octets: []u8) void,

    /// Writes random octets over `octets`.
    pub fn fill(random: Random, octets: []u8) void {
        random.fill_fn(random.context, octets);
    }
};

pub const Buffers = struct {
    /// What the call writes. `body` holds the frames that wait for the pool: 90 octets at least,
    /// the call's longest Close frame, which leaves whole. A message longer than it leaves as
    /// fragments. `scratch.message` holds the message being written: the M message, then each B
    /// message. `values` holds the handshake's target.
    request: connect.client.Buffers,
    /// The header section of the handshake's response, each line's name and value and four
    /// octets (colibri decision 152).
    headers: []u8,
    /// The response's messages that the program has not read, each in an envelope, and the body
    /// of a response that refused the handshake. It holds the longest message the call reads
    /// and an envelope's prefix. A message that arrives while the program's unread messages
    /// leave it too little space waits until the program read. A compressed message inflates
    /// into it, and needs one octet of space past its end.
    body: []u8,
    /// Where colibri writes each piece of the tunnel, which the call reads and gives back at
    /// once, but for a piece that waits for space in `body`.
    piece: []u8,
    /// The names and the values of the response's headers, from the server's M message.
    metadata: []u8,
    /// One entry for each value of the response's headers.
    metadata_entries: []connect.Header,
};

/// The options of a call's tunnel, beside the codec, the timeout, and the headers that
/// `connect.client.Options` names (decision 61 as amended on 2026-12-20). The Ping interval and
/// the idle timeout take a route's defaults, which the owner ruled for a client on 2026-12-20.
/// Compression is off by default, since it takes memory that the program places.
pub const Options = struct {
    /// The interval of the Ping frames that the call writes, which keep the connection open
    /// through intermediaries that close idle ones (Connect protocol, "Deadlines and
    /// Keepalive": either peer MAY send PING frames). 30 seconds by default, as a route's, or
    /// null for none.
    ping_interval_ns: ?u64 = constants.websocket_ping_interval_ns_default,
    /// How long the server may send nothing before the call fails with `unavailable` and closes
    /// with 3102 (Connect protocol, "Deadlines and Keepalive"), or null for no limit. The call
    /// reads no clock: it counts the server's idle time in whole spans of its timer, each at most
    /// this time over `constants.websocket_idle_spans`, rounded up. So it fails at most one such
    /// span late, beside the program's own lateness in calling `on_timer`, and never early.
    /// 90 seconds by default, as a route's: a server that answers each Ping in time stays open.
    idle_ns: ?u64 = constants.websocket_idle_ns_default,
    /// permessage-deflate (RFC 7692), with the program's pool of decoders and its encoder, or
    /// null to offer no compression (Connect protocol, "Compression and Size Limits"). The
    /// handshake then offers the extension with no context takeover either way. Once the 101
    /// accepts it, the call inflates each compressed message of the server's, and compresses
    /// each B message of `constants.websocket_compress_len_min` octets or more while no other
    /// message holds the encoder. A 101 that accepts it without both context takeover
    /// parameters fails the call with `internal`.
    deflate: ?route_app.WebSocket.Deflate = null,
};
