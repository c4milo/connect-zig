//! Connect over WebSocket: the messages of one call on one WebSocket connection (Connect
//! protocol, "WebSocket Streaming RPCs"). A browser's `fetch` writes no request stream, so a
//! client-streaming or a bidirectional call from a browser runs over a WebSocket connection
//! (RFC 6455). Each connection carries one call.
//!
//! This file reads and orders whole WebSocket messages. The caller's WebSocket layer joins the
//! frames of a message, inflates it, and checks that a text message is UTF-8, before it passes
//! the message here (Connect protocol, "WebSocket-Message": a receiver validates UTF-8 before it
//! reads the marker). `websocket_handshake.zig` holds the rules of the handshake, and
//! `websocket_metadata.zig` the Metadata-JSON of an `M` message.
const std = @import("std");
const assert = std.debug.assert;
const platform = @import("stdx").platform;
const constants = @import("constants.zig");
const Code = @import("code.zig").Code;
const Codec = @import("protocol.zig").Codec;
const StreamType = @import("method.zig").StreamType;
const Header = @import("rpc_error.zig").Header;
const end_stream = @import("end_stream.zig");
const websocket_metadata = @import("websocket_metadata.zig");

const marker_len = constants.protocol.websocket.marker_len;

/// The first byte of each WebSocket message (Connect protocol, "WebSocket-Message").
pub const Marker = enum(u8) {
    /// Leading-Metadata: a JSON array of metadata entries, from either peer.
    metadata = 'M',
    /// Body: one message in the negotiated codec, from either peer.
    body = 'B',
    /// Client-End-Stream: no payload, from the client alone.
    client_end = 'C',
    /// Server-End-Stream: an EndStreamResponse JSON object, from the server alone.
    server_end = 'S',

    /// The marker a first byte names, or null (Connect protocol, "WebSocket-Message": these four
    /// are the only markers of `connectrpc.1`).
    pub fn of(octet: u8) ?Marker {
        return switch (octet) {
            'M' => .metadata,
            'B' => .body,
            'C' => .client_end,
            'S' => .server_end,
            else => null,
        };
    }
};

/// The type of a WebSocket data message (RFC 6455 §5.6).
pub const FrameType = enum { text, binary };

/// One side of a call.
pub const Peer = enum { client, server };

/// The frame type of a message with `marker` (Connect protocol, "WebSocket-Message"). M, S and
/// C are text. B is binary if and only if the codec is binary.
pub fn frame_type(marker: Marker, codec: Codec) FrameType {
    return switch (marker) {
        .metadata, .client_end, .server_end => .text,
        .body => switch (codec) {
            .proto => .binary,
            .json => .text,
        },
    };
}

/// One WebSocket message, with the payload after its marker.
pub const Message = union(Marker) {
    /// The Metadata-JSON, which `metadata.decode` reads.
    metadata: []const u8,
    /// One message in the negotiated codec. It may be empty: the codec judges it.
    body: []const u8,
    client_end,
    /// The End-Stream-JSON, which `end_stream.decode` reads.
    server_end: []const u8,
};

/// A message that is a protocol error by its marker, its sender, its frame type or its length
/// (Connect protocol, "WebSocket-Message").
pub const ReadError = error{
    /// A message of no bytes has no marker.
    EmptyMessage,
    /// The first byte is none of M, B, C and S.
    UnknownMarker,
    /// S from a client, or C from a server.
    WrongDirection,
    /// A binary message whose marker and codec take a text frame.
    TextFrameExpected,
    /// A text message whose marker and codec take a binary frame.
    BinaryFrameExpected,
    /// C with a payload.
    PayloadForbidden,
    /// M or S with no payload.
    PayloadMissing,
};

/// Reads one whole WebSocket message that `sender` sent in a frame of the type `frame`.
pub fn read(sender: Peer, codec: Codec, frame: FrameType, message: []const u8) ReadError!Message {
    // Connect protocol, "WebSocket-Message": an empty message (no marker) is a protocol error.
    if (message.len == 0) return error.EmptyMessage;
    // Connect protocol, "WebSocket-Message": receivers MUST NOT skip or guess at an unknown marker.
    const marker = Marker.of(message[0]) orelse return error.UnknownMarker;
    // Connect protocol, "WebSocket-Message": a marker sent in the wrong direction is an error.
    if (marker == wrong_marker(sender)) return error.WrongDirection;
    // Connect protocol, "WebSocket-Message": a message in the wrong frame type for its marker
    // and codec is a protocol error, and the error names the expected type.
    if (frame_type(marker, codec) != frame) return if (frame == .binary) error.TextFrameExpected else error.BinaryFrameExpected;
    return with_payload(marker, message[marker_len..]);
}

/// The message of `marker` with `payload`, or the error of a payload its marker refuses.
fn with_payload(marker: Marker, payload: []const u8) ReadError!Message {
    switch (marker) {
        // Connect protocol, "WebSocket-Message": M without a payload is a protocol error.
        .metadata => if (payload.len == 0) return error.PayloadMissing,
        .body => {},
        // Connect protocol, "WebSocket-Message": any payload on C is a protocol error.
        .client_end => if (payload.len != 0) return error.PayloadForbidden,
        // Connect protocol, "WebSocket-Message": S without a payload is a protocol error.
        .server_end => if (payload.len == 0) return error.PayloadMissing,
    }
    return switch (marker) {
        .metadata => .{ .metadata = payload },
        .body => .{ .body = payload },
        .client_end => .client_end,
        .server_end => .{ .server_end = payload },
    };
}

/// The marker that `sender` never sends.
fn wrong_marker(sender: Peer) Marker {
    return switch (sender) {
        .client => .server_end,
        .server => .client_end,
    };
}

/// What `failure` violated, for the message of the error (Connect protocol, "Protocol Errors":
/// the message describes the violation).
pub fn describe(failure: ReadError) []const u8 {
    return switch (failure) {
        error.EmptyMessage => "websocket message has no marker",
        error.UnknownMarker => "websocket message has an unknown marker",
        error.WrongDirection => "websocket message has a marker of the other direction",
        error.TextFrameExpected => "websocket message must be a text frame",
        error.BinaryFrameExpected => "websocket message must be a binary frame",
        error.PayloadForbidden => "client end-of-stream carries a payload",
        error.PayloadMissing => "websocket message has no payload after its marker",
    };
}

/// What a receiver does with a message whose marker `read` took (Connect protocol, "Message
/// Ordering and Cardinality").
pub const Order = enum {
    /// The message is the next one of the stream.
    accept,
    /// The stream ended with S, and the receiver drops the message.
    discard,
    /// The message is a protocol error.
    refuse,
};

/// Where a server stands in its client's messages.
pub const ServerState = enum {
    awaiting_metadata,
    open,
    /// C arrived.
    closed,
    /// The server sent S.
    done,

    /// Takes a client's message, by the table of "Message Ordering and Cardinality".
    pub fn receive(state: *ServerState, marker: Marker) Order {
        const next: ?ServerState = switch (state.*) {
            .awaiting_metadata => if (marker == .metadata) .open else null,
            .open => switch (marker) {
                .body => .open,
                .client_end => .closed,
                else => null,
            },
            // Connect protocol, "End of Stream and Cancellation": a message after C is an error.
            .closed => null,
            // Connect protocol, "Message Ordering and Cardinality": after S, the server
            // discards the client's messages that were in flight.
            .done => return .discard,
        };
        state.* = next orelse return .refuse;
        return .accept;
    }

    /// The server sent S.
    pub fn end(state: *ServerState) void {
        state.* = .done;
    }
};

/// Where a client stands in its server's messages.
pub const ClientState = enum {
    awaiting_metadata,
    open,
    /// S arrived.
    done,

    /// Takes a server's message, by the table of "Message Ordering and Cardinality".
    pub fn receive(state: *ClientState, marker: Marker) Order {
        const next: ?ClientState = switch (state.*) {
            .awaiting_metadata => if (marker == .metadata) .open else null,
            .open => switch (marker) {
                .body => .open,
                .server_end => .done,
                else => null,
            },
            // Connect protocol, "Message Ordering and Cardinality": a client discards a message
            // that arrives after S.
            .done => return .discard,
        };
        state.* = next orelse return .refuse;
        return .accept;
    }
};

/// The close codes Connect over WebSocket names (Connect protocol, "Connection Closure"; RFC
/// 6455 §7.4.1). 3102 is IANA's code for a Connect client's errors.
pub const CloseCode = enum(u16) {
    normal = 1000,
    going_away = 1001,
    protocol_error = 1002,
    invalid_payload = 1007,
    message_too_big = 1009,
    internal_error = 1011,
    client_error = 3102,
    _,
};

/// The close code of a peer that found a protocol error (Connect protocol, "Protocol Errors"):
/// a server closes with 1002 after its S, and a client with 3102.
pub fn close_of_protocol_error(finder: Peer) CloseCode {
    return switch (finder) {
        .server => .protocol_error,
        .client => .client_error,
    };
}

/// The code of a call whose connection closed before S arrived, with the close code the server
/// sent, or null with none (Connect protocol, "Connection Closure").
pub fn code_without_end(close: ?CloseCode) Code {
    return switch (close orelse return .unavailable) {
        // Connect protocol, "Connection Closure": the server closed with 1007.
        .invalid_payload => .internal,
        // Connect protocol, "Connection Closure": the server closed with 1009.
        .message_too_big => .resource_exhausted,
        // Connect protocol, "Connection Closure": a client never infers success from 1000.
        else => .unavailable,
    };
}

/// Whether a call of `stream_type` runs over WebSocket (Connect protocol, "WebSocket Streaming
/// RPCs": client-streaming and bidirectional calls alone).
pub fn carries(stream_type: StreamType) bool {
    return switch (stream_type) {
        .client_stream, .bidi_stream => true,
        .unary, .server_stream => false,
    };
}

/// A client-streaming response that holds the wrong count of messages (Connect protocol,
/// "Message Ordering and Cardinality"). The client fails the call with `unimplemented`.
pub const CardinalityError = error{
    /// A second B. The client also closes with 3102.
    TooManyResponses,
    /// S without an error after no B.
    NoResponse,
};

/// Checks a B that arrives after `bodies` earlier ones.
pub fn check_response_body(stream_type: StreamType, bodies: u64) CardinalityError!void {
    // Connect protocol, "Message Ordering and Cardinality": on a client-streaming call the
    // server MUST send at most one B.
    if (stream_type == .client_stream and bodies != 0) return error.TooManyResponses;
}

/// Checks an S that arrives after `bodies` messages, with an error or with none.
pub fn check_response_end(stream_type: StreamType, bodies: u64, failed: bool) CardinalityError!void {
    // Connect protocol, "Message Ordering and Cardinality": exactly one B before an S
    // without an error.
    if (stream_type == .client_stream and !failed and bodies == 0) return error.NoResponse;
}

/// The whole message of a client's end of stream.
pub const client_end_message = "C";

/// Writes an M message for `headers` into `buffer`: the marker, then the Metadata-JSON.
pub fn write_metadata(sender: Peer, headers: []const Header, buffer: []u8, cpu_features: platform.CpuFeatures) websocket_metadata.EncodeError![]const u8 {
    if (buffer.len < marker_len) return error.NoSpaceLeft;
    buffer[0] = @intFromEnum(Marker.metadata);
    const json_text = try websocket_metadata.encode(sender, headers, buffer[marker_len..], cpu_features);
    return buffer[0 .. marker_len + json_text.len];
}

/// Writes an S message for `end` into `buffer`: the marker, then the EndStreamResponse.
pub fn write_end(end: *const end_stream.EndStream, buffer: []u8, cpu_features: platform.CpuFeatures) end_stream.EncodeError![]const u8 {
    if (buffer.len < marker_len) return error.NoSpaceLeft;
    buffer[0] = @intFromEnum(Marker.server_end);
    const json_text = try end_stream.encode(end, buffer[marker_len..], cpu_features);
    return buffer[0 .. marker_len + json_text.len];
}

const testing = std.testing;
const test_cpu_features = @import("codec_test_support.zig").cpu_features;

test "WebSocket-Message: each marker reads with its payload, in the frame type of its codec" {
    try testing.expectEqualStrings("[]", (try read(.client, .json, .text, "M[]")).metadata);
    try testing.expectEqualStrings("{}", (try read(.server, .proto, .text, "S{}")).server_end);
    try testing.expectEqual(Message.client_end, try read(.client, .proto, .text, "C"));
    try testing.expectEqualStrings("{\"a\":1}", (try read(.client, .json, .text, "B{\"a\":1}")).body);
    try testing.expectEqualStrings("\x08\x01", (try read(.server, .proto, .binary, "B\x08\x01")).body);
    // An empty B is the codec's to judge: under Protobuf binary it is the empty message.
    try testing.expectEqualStrings("", (try read(.client, .proto, .binary, "B")).body);
    try testing.expectEqualStrings("", (try read(.client, .json, .text, "B")).body);
}

test "WebSocket-Message: no marker, an unknown one, or one of the other direction is refused" {
    try testing.expectError(error.EmptyMessage, read(.client, .json, .text, ""));
    for ([_][]const u8{ "X[]", "m[]", "\x00", "\xcd", " M[]" }) |message| {
        try testing.expectError(error.UnknownMarker, read(.client, .json, .text, message));
    }
    try testing.expectError(error.WrongDirection, read(.client, .json, .text, "S{}"));
    try testing.expectError(error.WrongDirection, read(.server, .json, .text, "C"));
}

test "WebSocket-Message: a message in the wrong frame type names the type it expects" {
    try testing.expectError(error.TextFrameExpected, read(.client, .proto, .binary, "M[]"));
    try testing.expectError(error.TextFrameExpected, read(.client, .proto, .binary, "C"));
    try testing.expectError(error.TextFrameExpected, read(.server, .proto, .binary, "S{}"));
    try testing.expectError(error.TextFrameExpected, read(.client, .json, .binary, "B{}"));
    try testing.expectError(error.BinaryFrameExpected, read(.client, .proto, .text, "B{}"));
    try testing.expect(std.mem.indexOf(u8, describe(error.TextFrameExpected), "text frame") != null);
    try testing.expect(std.mem.indexOf(u8, describe(error.BinaryFrameExpected), "binary frame") != null);
}

test "WebSocket-Message: C takes no payload, and M and S take one" {
    try testing.expectError(error.PayloadForbidden, read(.client, .json, .text, "C{}"));
    try testing.expectError(error.PayloadMissing, read(.client, .json, .text, "M"));
    try testing.expectError(error.PayloadMissing, read(.server, .json, .text, "S"));
}

test "Message Ordering and Cardinality: a server takes M, then B messages, then C" {
    var state: ServerState = .awaiting_metadata;
    for ([_]Marker{ .body, .client_end }) |early| {
        var first = state;
        try testing.expectEqual(Order.refuse, first.receive(early));
        try testing.expectEqual(ServerState.awaiting_metadata, first);
    }
    try testing.expectEqual(Order.accept, state.receive(.metadata));
    try testing.expectEqual(Order.refuse, state.receive(.metadata));
    try testing.expectEqual(Order.accept, state.receive(.body));
    try testing.expectEqual(Order.accept, state.receive(.body));
    try testing.expectEqual(ServerState.open, state);
    try testing.expectEqual(Order.accept, state.receive(.client_end));
    try testing.expectEqual(ServerState.closed, state);
    // End of Stream and Cancellation: a message after C is a protocol error.
    for ([_]Marker{ .metadata, .body, .client_end }) |late| try testing.expectEqual(Order.refuse, state.receive(late));
    try testing.expectEqual(ServerState.closed, state);
    // After the server's S, the client's messages in flight are dropped.
    state.end();
    for ([_]Marker{ .metadata, .body, .client_end }) |late| try testing.expectEqual(Order.discard, state.receive(late));
    try testing.expectEqual(ServerState.done, state);
}

test "Message Ordering and Cardinality: a client takes M, then B messages, then S" {
    var state: ClientState = .awaiting_metadata;
    for ([_]Marker{ .body, .server_end }) |early| {
        var first = state;
        try testing.expectEqual(Order.refuse, first.receive(early));
    }
    try testing.expectEqual(Order.accept, state.receive(.metadata));
    try testing.expectEqual(Order.refuse, state.receive(.metadata));
    try testing.expectEqual(Order.accept, state.receive(.body));
    try testing.expectEqual(Order.accept, state.receive(.server_end));
    try testing.expectEqual(ClientState.done, state);
    for ([_]Marker{ .metadata, .body, .server_end }) |late| try testing.expectEqual(Order.discard, state.receive(late));
}

test "Connection Closure: a close without S is unavailable, but 1007 and 1009" {
    try testing.expectEqual(Code.unavailable, code_without_end(null));
    try testing.expectEqual(Code.unavailable, code_without_end(.normal));
    try testing.expectEqual(Code.unavailable, code_without_end(.going_away));
    try testing.expectEqual(Code.unavailable, code_without_end(.protocol_error));
    try testing.expectEqual(Code.unavailable, code_without_end(.internal_error));
    try testing.expectEqual(Code.internal, code_without_end(.invalid_payload));
    try testing.expectEqual(Code.resource_exhausted, code_without_end(.message_too_big));
    const unassigned: u16 = 4000;
    try testing.expectEqual(Code.unavailable, code_without_end(@enumFromInt(unassigned)));
    try testing.expectEqual(CloseCode.protocol_error, close_of_protocol_error(.server));
    try testing.expectEqual(CloseCode.client_error, close_of_protocol_error(.client));
}

test "WebSocket Streaming RPCs: client-streaming and bidirectional calls alone run over it" {
    try testing.expect(carries(.client_stream) and carries(.bidi_stream));
    try testing.expect(!carries(.unary) and !carries(.server_stream));
}

test "Message Ordering and Cardinality: a client-streaming response holds one message" {
    try check_response_body(.client_stream, 0);
    try testing.expectError(error.TooManyResponses, check_response_body(.client_stream, 1));
    try check_response_body(.bidi_stream, 1);
    try check_response_end(.client_stream, 1, false);
    try testing.expectError(error.NoResponse, check_response_end(.client_stream, 0, false));
    // An S with an error needs no message before it.
    try check_response_end(.client_stream, 0, true);
    try check_response_end(.bidi_stream, 0, false);
}

test "an M and an S message start with their marker" {
    var buffer: [128]u8 = undefined;
    try testing.expectEqualStrings("M[]", try write_metadata(.client, &.{}, &buffer, test_cpu_features));
    const headers = [_]Header{.{ .name = "acme-tenant", .value = "tenant-42" }};
    try testing.expectEqualStrings("M[[\"acme-tenant\",\"tenant-42\"]]", try write_metadata(.server, &headers, &buffer, test_cpu_features));
    try testing.expectEqualStrings("S{}", try write_end(&.{}, &buffer, test_cpu_features));
    try testing.expectError(error.NoSpaceLeft, write_metadata(.client, &.{}, buffer[0..0], test_cpu_features));
    try testing.expectError(error.NoSpaceLeft, write_end(&.{}, buffer[0..0], test_cpu_features));
    try testing.expectEqual(@as(u8, 'C'), client_end_message[0]);
}
