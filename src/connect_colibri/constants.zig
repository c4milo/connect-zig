//! The connect_colibri module's named sizes.

const std = @import("std");
const assert = std.debug.assert;
const connect = @import("connect");
const http = @import("colibri").http;

/// The longest message a route reads or writes by default: 64 KiB.
pub const message_bytes_default = 64 * 1024;
/// The storage a route decodes a binary request's repeated fields into by default, in multiples
/// of `message_bytes`: a decoded field takes more space than its octets, an OTLP trace export
/// about 3.6 times, and a field that does not fit is parsed again by each read (decision 37).
pub const storage_per_message = 4;
/// The longest JSON token a route reads by default.
pub const token_bytes_default = 16 * 1024;
/// The octets of a route's status trailers: grpc-status, grpc-message and the details, twice
/// over for gRPC-Web's frame, and an end-stream message. Details in base64 take most of it: an
/// error that echoes a request's headers as a detail needs a few KiB.
pub const trailer_bytes = 16 * 1024;
/// The headers and trailers connect_colibri copies into colibri's field lists at once, at most.
pub const fields_max = 8;
/// The octets of a request's headers a route copies at its head, names and values together.
pub const request_header_bytes = 4096;
/// The octets of the request header names a client call writes in lowercase: those a program or
/// its interceptors gave with an uppercase letter. A name already in lowercase takes none.
pub const client_header_name_bytes = 1024;
/// The spans into which a WebSocket client call cuts its idle timeout (decision 61 as amended on
/// 2026-12-20). The call reads no clock, so it counts the server's idle time in whole spans of
/// its timer: a span in which an octet of the server's arrived counts none. The call so fails at
/// most one span, the timeout over this count rounded up, after the timeout has passed, and
/// never before. More spans make that bound tighter and wake the program more often.
pub const websocket_idle_spans = 4;
/// The request headers a route copies at its head, at most.
pub const request_headers_max = 32;
/// The octets of a GET's query a route copies at its head: the request-line length RFC 9110 §4.1
/// recommends that a server support, at least.
pub const request_query_bytes = 8192;
/// The octets of the path variables of one transcoded request, joined: each field's text, as a
/// route keeps it for the request's decode (decision 57). A path with longer values gets 414.
pub const http_path_bytes = 2048;
/// The branches the compiler may take for each method whose `google.api.http` rules it compiles
/// into patterns (`transcoding/transcoding_pattern.zig`). A rule's template, its fields and the
/// patterns before it take a few thousand, and Zig allows 1,000 for a whole evaluation by default.
pub const http_eval_branches_per_method = 50_000;
/// The messages one read of a streaming body passes on, at most. Each takes at least an
/// envelope's 5-octet prefix, and a router entry holds far fewer octets than this many prefixes.
pub const messages_per_read_max = 65_536;
/// The passes one `next` of a route with `next` makes, at most: a message, or a part of the
/// stream's end, each. colibri calls `next` again while the engine takes what it is given, and
/// the response memory or the engine fills long before this many envelopes.
pub const messages_per_writable_max = 65_536;
/// The longest that a call of one response message waits by default (decision 63).
pub const wait_unary_ns_max_default: u64 = 60_000_000_000;
/// The longest that a server stream whose handler waits runs by default (decision 63).
pub const wait_stream_ns_max_default: u64 = 3_600_000_000_000;
/// The pieces of a body one `on_data` reads, at most. Each holds one new octet at least. With no
/// middleware's `wrap_body`, colibri gives an event's octets in one piece.
pub const pieces_per_data_max = 65_536;
/// The octets of a WebSocket tunnel that a route holds until they make a whole frame header or a
/// whole control frame (RFC 6455 §5.2, §5.5): 14 and 125 octets at most. A larger buffer reads a
/// data frame's payload in fewer passes.
pub const websocket_input_bytes = 4096;
/// The octets of the frame that a WebSocket route writes at a time (RFC 6455 §5.2). colibri's
/// connection writes each frame here, and the route copies it into the response memory whole.
/// So the router's response memory holds this many octets after the 101's header lines at
/// least, and a message longer than a frame's payload leaves as fragments (§5.4).
pub const websocket_frame_bytes = 4096;
/// The frames a route moves into the response memory in one callback, at most. The messages
/// that wait for the rest leave at colibri's next callback.
pub const websocket_frames_per_callback_max = 65_536;
/// The Sec-WebSocket-Protocol lines of a handshake that a route reads. A browser sends one.
pub const websocket_protocol_lines_max = 8;
/// The events one piece of a tunnel's octets makes, at most: a frame of no payload takes two
/// octets, and a message's start and end are events of no octet.
pub const websocket_events_per_piece_max = 65_536;
/// The octets a route reads and drops after its Close frame, while it waits for the client's
/// (Connect protocol, "Connection Closure": a byte limit). Past it the route closes the
/// connection.
pub const websocket_drain_bytes_max = 64 * 1024;
/// The smallest B message a route or a client call compresses, where the handshake agreed
/// permessage-deflate: below it, DEFLATE's blocks outweigh what compression saves, as for an
/// envelope.
pub const websocket_compress_len_min = 1024;
/// The octets of the message of an error that names a metadata key (Connect protocol, "Request
/// Metadata and Allow List").
pub const websocket_refusal_message_bytes = 128;
/// The longest a WebSocket call runs by default, in nanoseconds: one hour (Connect protocol,
/// "Deadlines and Keepalive": a server imposes a maximum deadline of its own, generously
/// defaulted, so a peer that upgrades and never sends its M message holds no connection with no
/// end). The owner ruled it on 2026-12-20 (decision 60).
pub const websocket_deadline_ns_default: u64 = connect.constants.protocol.nanos_per_hour;
/// How long a route reads after its own Close frame for the client's by default, in
/// nanoseconds: five seconds (Connect protocol, "Connection Closure": a time limit). Past it
/// the route closes the connection. The owner ruled it on 2026-12-20 (decision 60).
pub const websocket_close_wait_ns_default: u64 = 5 * connect.constants.protocol.nanos_per_second;
/// The interval of the Ping frames that a route sends while its call runs by default, in
/// nanoseconds: 30 seconds (Connect protocol, "Deadlines and Keepalive": a server sends them at
/// an interval, so that intermediaries do not close an idle connection). The owner ruled it on
/// 2026-12-20 (decision 60).
pub const websocket_ping_interval_ns_default: u64 = 30 * connect.constants.protocol.nanos_per_second;
/// A WebSocket call's idle timeout by default, in nanoseconds: 90 seconds, three Ping intervals
/// (Connect protocol, "Deadlines and Keepalive": a peer MAY configure one). The owner ruled it on
/// 2026-12-20 (decision 60 as amended that day). A client that lives answers each Ping in time,
/// so it stays open. A dead or half-open connection sends nothing, and the route closes it after
/// 90 to 113 seconds, and not at the deadline an hour after its 101.
pub const websocket_idle_ns_default: u64 = 90 * connect.constants.protocol.nanos_per_second;
comptime {
    // A client that answers each Ping by default sends an octet in each idle timeout.
    assert(websocket_idle_ns_default > websocket_ping_interval_ns_default);
}
/// The checks of a WebSocket call's idle timeout within one timeout. A route reads no clock, so
/// it sees whether an octet of the client's arrived while a timer ran, and not when. It sets its
/// timer to a quarter of the timeout at most, so it closes a silent call after the timeout at
/// least, and at most a quarter of the timeout past it, rounded up to a nanosecond (decision 60
/// as amended on 2026-12-20).
pub const websocket_idle_checks = 4;
/// RFC 9110 §15.5.1: Bad Request.
pub const status_bad_request: http.Status = .bad_request;
/// RFC 9110 §15.2.2: Switching Protocols.
pub const status_switching_protocols: http.Status = .switching_protocols;
/// RFC 9110 §15.6.4: Service Unavailable, which the Connect protocol ("HTTP to Error Code") and
/// gRPC's http-grpc-status-mapping.md both read as `unavailable`.
pub const status_unavailable: http.Status = .service_unavailable;
/// RFC 9110 §15.5.5: Not Found.
pub const status_not_found: http.Status = .not_found;
/// RFC 9110 §15.5.6: Method Not Allowed.
pub const status_method_not_allowed: http.Status = .method_not_allowed;
/// RFC 9110 §15.5.15: URI Too Long.
pub const status_uri_too_long: http.Status = .uri_too_long;
/// RFC 6585 §5: Request Header Fields Too Large.
/// colibri's `http.Status` names no 431, so the value goes through its open end.
pub const status_headers_too_large: http.Status = @enumFromInt(431);
/// RFC 9113 §7: CANCEL, the sender needs the stream no longer.
pub const h2_error_cancel = 0x8;
/// RFC 9113 §7: ENHANCE_YOUR_CALM, the peer makes too much load.
pub const h2_error_enhance_your_calm = 0xb;
/// RFC 9113 §7: INADEQUATE_SECURITY, the transport is less secure than the sender needs.
pub const h2_error_inadequate_security = 0xc;
/// RFC 9114 §8.1: H3_EXCESSIVE_LOAD, the peer makes too much load.
pub const h3_error_excessive_load = 0x107;
/// RFC 9114 §8.1: H3_REQUEST_CANCELLED, the sender needs the request or its response no longer.
pub const h3_error_request_cancelled = 0x10c;
