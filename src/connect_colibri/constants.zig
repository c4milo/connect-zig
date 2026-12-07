//! The connect_colibri module's named sizes.

const http = @import("colibri").http;

/// The longest message a route reads or writes by default: 64 KiB.
pub const message_bytes_default = 64 * 1024;
/// The storage a route decodes a binary request's repeated fields into by default, in multiples
/// of `message_bytes`: a decoded field takes more room than its octets, an OTLP trace export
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
/// The pieces of a body one `on_data` reads, at most. Each holds one new octet at least. With no
/// middleware's `wrap_body`, colibri gives an event's octets in one piece.
pub const pieces_per_data_max = 65_536;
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
