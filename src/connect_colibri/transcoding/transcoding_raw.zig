//! The `google.api.HttpBody` of a transcoded call, whose body is raw
//! (`docs/specs/google/api/httpbody.proto`; decision 57 as amended on 2026-12-08). A route marks a
//! rule whose request body is one, so the request takes each content type. A reply that is one,
//! or whose `response_body` names one, goes out under its `content_type`. `protobuf` reads and
//! writes the octets.
//!
//! The build finds the type by its full name, as `protobuf` does. So a method that names no
//! `HttpBody` holds no code of this file: each function that a route calls is inline, and gives
//! that method a null known at compile time. A field in a oneof, or a repeated field, holds no
//! raw body, as in `protobuf`.
const std = @import("std");
const connect = @import("connect");

/// The full name of the message whose body is raw.
const http_body_name = "google.api.HttpBody";

/// The Content-Type of a raw reply whose `content_type` is empty. httpbody.proto names none, and
/// vanguard-go v0.6.0 answers this one (decision 57 as amended on 2026-12-08).
pub const content_type_default = "application/octet-stream";

fn is_http_body(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct" or !@hasDecl(T, "protobuf")) return false;
    return std.mem.eql(u8, T.protobuf.full_name, http_body_name);
}

/// Whether the field `field` of `T` holds one `HttpBody`, outside a oneof. A generated message
/// holds it as an optional.
fn holds_http_body(comptime T: type, comptime field: anytype) bool {
    if (field.oneof != null) return false;
    const F = @FieldType(T, field.name);
    return @typeInfo(F) == .optional and is_http_body(@typeInfo(F).optional.child);
}

/// Whether `body`, a rule's `HttpRule.body`, makes a request of `T` raw: the body "*" of an
/// `HttpBody`, or a top-level field that holds one (httpbody.proto).
pub fn body_is_raw(comptime T: type, comptime body: []const u8) bool {
    if (is_http_body(T)) return std.mem.eql(u8, body, "*");
    for (T.protobuf.fields) |field| {
        if (std.mem.eql(u8, field.proto_name, body)) return holds_http_body(T, field);
    }
    return false;
}

/// The value of `rule`'s `raw_content_type` for a request of `T` (`connect.server.HttpRequest`):
/// the request's Content-Type, or "" when it has none, for a raw body, and null otherwise.
pub inline fn request_content_type(comptime T: type, comptime rule: *const connect.HttpRule, headers: anytype) ?[]const u8 {
    if (comptime !body_is_raw(T, rule.body)) return null;
    return headers.find("content-type") orelse "";
}

/// The Content-Type of a reply `message` whose body `response_body` names
/// (http.proto, HttpRule.response_body): the `content_type` of the `HttpBody` that the body is,
/// or null when the body is JSON.
pub inline fn reply_content_type(comptime T: type, message: *const T, response_body: []const u8) ?[]const u8 {
    if (comptime is_http_body(T)) return if (response_body.len == 0) or_default(message.content_type) else null;
    inline for (T.protobuf.fields) |field| {
        if (comptime holds_http_body(T, field)) {
            if (std.mem.eql(u8, response_body, field.proto_name)) {
                const body = @field(message, field.name) orelse return content_type_default;
                return or_default(body.content_type);
            }
        }
    }
    return null;
}

fn or_default(content_type: []const u8) []const u8 {
    return if (content_type.len == 0) content_type_default else content_type;
}

/// The error of a raw reply whose `content_type` is no field value: it holds CR, LF or NUL
/// (RFC 9110 §5.5). The program set it, so the call fails `internal`, before its head goes out.
pub fn refusal_of(content_type: []const u8) ?connect.RpcError {
    // RFC 9110 §5.5: a field value holds no CR, LF or NUL.
    if (connect.trailers.valid_field(.{ .name = "content-type", .value = content_type })) return null;
    return .{ .code = .internal, .message = "the reply's content_type is no field value" };
}
