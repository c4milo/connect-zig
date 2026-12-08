//! The body of a `google.api.HttpBody`, which a transcoded request and reply hold raw
//! (`docs/specs/google/api/httpbody.proto`; decision 57 as amended on 2026-12-08). Its `data` is
//! the HTTP body's octets, and its `content_type` the body's Content-Type. Any other body is JSON.
//!
//! The build finds the type by its full name, as `wkt.form` finds a well-known type. So a message
//! that holds no `HttpBody` holds no code of this file. A field in a oneof, or a repeated field,
//! holds no raw body: http.proto's body and `response_body` name one top-level field.
const std = @import("std");
const assert = std.debug.assert;
const descriptor = @import("../descriptor.zig");
const json_decode = @import("../json_decode.zig");
const wire = @import("../wire.zig");
const Field = descriptor.Field;

/// The full name of the message whose body is raw.
const http_body_name = "google.api.HttpBody";

/// What a rule's body names raw (http.proto, HttpRule.body): the message, which is an
/// `HttpBody`, or the field at `index` of the message's fields, which holds one.
pub const Raw = union(enum) { message, field: u32 };

/// Whether `T` is `google.api.HttpBody`.
pub fn is_http_body(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct" or !@hasDecl(T, "protobuf")) return false;
    return std.mem.eql(u8, T.protobuf.full_name, http_body_name);
}

/// Whether the field `field` of `T` holds one `HttpBody`, outside a oneof. A generated message
/// holds such a field as an optional: an `HttpBody` is in no cycle, which a `Lazy` breaks. A
/// repeated field is a `Repeated`, which is no optional.
fn holds_http_body(comptime T: type, comptime field: Field) bool {
    // A member of a oneof is no field of `T`'s struct, but a tag of its union.
    if (field.oneof != null) return false;
    const F = @FieldType(T, field.name);
    return @typeInfo(F) == .optional and is_http_body(@typeInfo(F).optional.child);
}

/// What `body`, a rule's `HttpRule.body`, names raw in a `T`, or null when the body is JSON.
/// Inline: for a `T` that holds no `HttpBody`, the null is known at compile time. So the build
/// leaves out the raw branch, and in a JSON transcode `read_names` and `naming` keep one caller,
/// which the compiler inlines.
pub inline fn raw_of(comptime T: type, body: []const u8) ?Raw {
    comptime descriptor.check(T);
    // httpbody.proto: an HttpBody can be the whole request, which the body "*" makes the
    // message (http.proto, HttpRule.body).
    if (comptime is_http_body(T)) return if (std.mem.eql(u8, body, "*")) .message else null;
    // httpbody.proto: "It can be used as a top-level request field".
    inline for (T.protobuf.fields, 0..) |field, index| {
        if (comptime holds_http_body(T, field)) {
            if (std.mem.eql(u8, body, field.proto_name)) return .{ .field = index };
        }
    }
    return null;
}

/// Writes a request's raw body into `writer` as the binary encoding of the `HttpBody` that
/// `raw` names in a `T`: `content_type` and `data` (httpbody.proto). A field takes one record.
pub fn write_request(comptime T: type, raw: Raw, content_type: []const u8, data: []const u8, writer: *wire.Writer) wire.Writer.WriteError!void {
    switch (raw) {
        .message => if (comptime is_http_body(T)) return write_http_body(T, content_type, data, writer),
        .field => |index| inline for (T.protobuf.fields, 0..) |field, each| {
            if (comptime holds_http_body(T, field)) {
                if (each == index) {
                    try writer.tag(field.number, .len);
                    const at = try writer.padded_varint();
                    try write_http_body(@typeInfo(@FieldType(T, field.name)).optional.child, content_type, data, writer);
                    json_decode.patch(writer, at);
                    return;
                }
            }
        },
    }
    // `raw_of` names a field that holds an HttpBody.
    unreachable;
}

/// Writes the fields of an `H`, an `HttpBody`: its content type and its octets. A field that
/// holds its default is left out, as a binary encode leaves it out.
fn write_http_body(comptime H: type, content_type: []const u8, data: []const u8, writer: *wire.Writer) wire.Writer.WriteError!void {
    comptime assert(is_http_body(H));
    try write_octets(number_of(H, "content_type"), content_type, writer);
    try write_octets(number_of(H, "data"), data, writer);
}

fn write_octets(number: u32, octets: []const u8, writer: *wire.Writer) wire.Writer.WriteError!void {
    if (octets.len == 0) return;
    try writer.tag(number, .len);
    try writer.varint(octets.len);
    try writer.bytes(octets);
}

/// The number of the field `name` of `H`.
fn number_of(comptime H: type, comptime name: []const u8) u32 {
    inline for (H.protobuf.fields) |field| {
        if (comptime std.mem.eql(u8, field.name, name)) return field.number;
    }
    @compileError("protobuf: " ++ H.protobuf.full_name ++ " has no field " ++ name);
}

/// The raw body of a reply (http.proto, HttpRule.response_body): the `data` of the `HttpBody`
/// that `message` is, or of its field that `response_body` names. Null when the body is JSON.
/// Inline, as `raw_of` is: a `T` that holds no `HttpBody` gets a null known at compile time.
pub inline fn data_of(comptime T: type, message: *const T, response_body: []const u8) ?[]const u8 {
    comptime descriptor.check(T);
    // httpbody.proto: an HttpBody can be the response, which an empty `response_body` makes the
    // body.
    if (comptime is_http_body(T)) return if (response_body.len == 0) message.data else null;
    inline for (T.protobuf.fields) |field| {
        if (comptime holds_http_body(T, field)) {
            if (std.mem.eql(u8, response_body, field.proto_name)) {
                const body = @field(message, field.name) orelse return "";
                return body.data;
            }
        }
    }
    return null;
}
