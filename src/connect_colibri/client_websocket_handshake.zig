//! What a client call reads of the handshake's response (decision 61; Connect protocol,
//! "WebSocket-Response"): the 101 that opens its tunnel, with the subprotocol it selected and
//! the extension it accepted, or another status, which refused the handshake.
//! `client_websocket_receive.zig` reads the tunnel's frames after it.
const std = @import("std");
const assert = std.debug.assert;
const connect = @import("connect");
const websocket = @import("colibri").websocket;
const receive_file = @import("client_websocket_receive.zig");
const send_file = @import("client_websocket_send.zig");
const timer_file = @import("client_websocket_timer.zig");
const constants = @import("constants.zig");

const marker_len = connect.constants.protocol.websocket.marker_len;

/// What a 101 breaks of the handshake that the client sent.
const Refusal = enum {
    accept,
    subprotocol,
    /// An extension, where the call offered none.
    extension,
    /// An extension other than the permessage-deflate that the call offered.
    other_extension,
    /// permessage-deflate with parameters that the call does not take.
    compression,

    /// statuscodes.md, INTERNAL: the 101 does not answer the handshake.
    fn failure(refusal: Refusal) connect.RpcError {
        return .{ .code = .internal, .message = switch (refusal) {
            .accept => "the server's Sec-WebSocket-Accept does not answer the handshake",
            .subprotocol => "the server selected no subprotocol that the client offered",
            .extension, .other_extension => "the server accepted a websocket extension that the client did not offer",
            .compression => "the server accepted permessage-deflate with parameters that the client did not ask for",
        } };
    }

    /// The reason of the Close frame of a 101 whose extensions the call does not take, or null
    /// for a 101 that the call ends with no Close frame.
    fn close_reason(refusal: Refusal) ?[]const u8 {
        return switch (refusal) {
            .accept, .subprotocol => null,
            .extension => "the client offered no websocket extension",
            .other_extension => "the client offered permessage-deflate alone",
            .compression => "permessage-deflate needs client_no_context_takeover and server_no_context_takeover",
        };
    }
};

/// The octets of the longest Close frame that the call writes: a client's frame header with its
/// masking key, the status code, and the longest reason of a refusal (RFC 6455 §5.2, §5.5.1).
/// The request buffer holds it, since a control frame leaves whole.
pub const close_frame_len_max = close_frame_len: {
    var reason_len_max: usize = 0;
    for (std.enums.values(Refusal)) |refusal| {
        if (refusal.close_reason()) |reason| reason_len_max = @max(reason_len_max, reason.len);
    }
    // RFC 6455 §5.5: a control frame's payload is 125 octets at most.
    const payload_len = @sizeOf(u16) + reason_len_max;
    assert(payload_len <= websocket.constants.protocol.control_payload_len_max);
    break :close_frame_len websocket.frame.header_len(payload_len, true) + payload_len;
};

/// The context takeover parameter that colibri's `read_response` does not require of a 101
/// (RFC 7692 §7.1.1.2).
const client_no_context_takeover = "client_no_context_takeover";
/// The space and the tab around a parameter (RFC 9110 §5.6.1).
const padding = " \t";

/// Reads the head of the handshake's response. A 101 that answers the handshake opens the
/// tunnel, and the M message leaves at once (Connect protocol, "Message Ordering and
/// Cardinality": a client MUST send M immediately after the socket opens).
pub fn on_headers(call: anytype) void {
    const tunnel = &call.tunnel;
    assert(tunnel.phase == .handshake and tunnel.headers_seen);
    // Connect protocol, "Handshake Failures and In-Band Rejections": a client that is no browser
    // fails the RPC at any response other than 101. `read` reads its status and its body.
    if (call.response.status != constants.status_switching_protocols) {
        tunnel.phase = .refused;
        return;
    }
    var agreed: ?websocket.deflate.Agreed = null;
    const refusal = handshake_refusal(call, &agreed);
    const deflate = call.tunnel_options.deflate;
    // Connect protocol, "Compression and Size Limits": the marker byte MUST NOT count toward the
    // limit of a message's size, which for a compressed message is its size once inflated.
    const message_len_max = call.reader.storage.scratch.message.len + marker_len;
    call.connection.init(.{
        .role = .client,
        .message_len_max = message_len_max,
        .deflate = agreed,
        .decoders = if (agreed != null) deflate.?.decoders else null,
        .cpu_features = call.client.cpu_features,
    });
    tunnel.encoder = if (agreed != null) deflate.?.encoder else null;
    tunnel.phase = .open;
    if (refusal) |found| return refuse_upgrade(call, found);
    // The program canceled the call before the 101.
    if (tunnel.canceled) return send_file.close(call, .normal, "");
    timer_file.start(call);
    // A piece that the pool refuses ends the exchange, which its `finished` event reports.
    send_file.pump(call) catch {};
}

/// Ends a tunnel whose 101 does not answer the handshake.
fn refuse_upgrade(call: anytype, refusal: Refusal) void {
    receive_file.fail(call, refusal.failure());
    // Connect protocol, "Compression and Size Limits": a client closes with 3102 at
    // compression parameters it does not accept, and names them in the close reason.
    if (refusal.close_reason()) |reason| return send_file.close(call, .client_error, reason);
    // Connect protocol, "WebSocket-Response": any non-browser client MUST fail the connection
    // without a Close frame.
    send_file.hang_up(call);
}

/// What a 101 breaks of the handshake that the client sent, or null. `agreed` gets the
/// permessage-deflate that a 101 the call takes accepted.
fn handshake_refusal(call: anytype, agreed: *?websocket.deflate.Agreed) ?Refusal {
    const lines = &call.response.headers;
    const codec = call.call.wire_format.codec;
    // RFC 6455 §4.1: a 101 whose Sec-WebSocket-Accept does not answer the key fails the
    // connection.
    websocket.handshake.check_accept(lines, &call.key) catch return .accept;
    const echoed = websocket.handshake.response_protocol(lines, connect.websocket.token(codec)) catch return .subprotocol;
    // Connect protocol, "WebSocket-Response": if the server echoes an unoffered token or echoes
    // no token, the handshake has failed.
    if (connect.websocket.selected(echoed, &.{codec}) == null) return .subprotocol;
    return extension_refusal(lines, call.tunnel_options.deflate != null, agreed);
}

/// What the extensions that a 101 accepted break of the call's offer, or null.
fn extension_refusal(lines: anytype, offered: bool, agreed: *?websocket.deflate.Agreed) ?Refusal {
    // RFC 6455 §9.1: a 101 that accepts an extension the client did not offer fails the
    // connection. RFC 7692 §5 and §7: so does one that accepts permessage-deflate twice, or
    // with a parameter that is not defined, or with no `server_no_context_takeover`.
    const accepted = websocket.deflate.read_response(lines, offered) catch |failure| return switch (failure) {
        error.ExtensionUnoffered => if (offered) .other_extension else .extension,
        else => .compression,
    };
    const found = accepted orelse return null;
    // Connect protocol, "Compression and Size Limits": a client fails a 101 that negotiates
    // permessage-deflate without both `client_no_context_takeover` and
    // `server_no_context_takeover`.
    if (!names_client_no_context_takeover(lines)) return .compression;
    agreed.* = found;
    return null;
}

/// Whether the permessage-deflate that a 101 accepted names `client_no_context_takeover`.
/// `read_response` took the lines, so they hold that one element, whose parameters are each
/// defined and each there once.
fn names_client_no_context_takeover(lines: anytype) bool {
    // colibri's reader of a list's members, which it names for Sec-WebSocket-Protocol.
    var members: websocket.handshake.Protocols(@TypeOf(lines)) = .{ .lines = lines.iterator(), .name = websocket.handshake.names.extensions };
    const element = members.next().?;
    // The first part is the extension's name, which names no parameter.
    var parts = std.mem.splitScalar(u8, element, ';');
    // Bounded: an element holds its name and `extension_parameters_max` parameters at most.
    for (0..websocket.constants.limits.extension_parameters_max + 1) |_| {
        const part = parts.next() orelse return false;
        if (std.mem.eql(u8, std.mem.trim(u8, part, padding), client_no_context_takeover)) return true;
    }
    return false;
}

/// The length of the longest Close frame that `Buffers.request` states.
const stated_close_frame_len = 90;

test "the longest Close frame names the compression parameters, in the octets that Buffers states" {
    try std.testing.expectEqual(@as(usize, stated_close_frame_len), close_frame_len_max);
}
