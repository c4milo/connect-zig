//! Writes the body of a transcoded response (http.proto, HttpRule.response_body; decision 57): the
//! message in proto3 JSON, or the JSON value of the one field of it that the rule names.
//!
//! A field that is the whole body is written when it holds its default too, where a member of
//! a message is left out: a body is one JSON value, so a field with no value has none to give.
const std = @import("std");
const json = @import("stdx").encoding.json;
const descriptor = @import("../descriptor.zig");
const repeated = @import("../repeated.zig");
const json_scalar = @import("../json_scalar.zig");
const json_encode = @import("../json_encode.zig");
const Field = descriptor.Field;

/// What an HTTP encode fails with: what a JSON encode fails with, and a `response_body` that
/// names no field of the message.
pub const Error = json_scalar.EncodeError || error{UnknownField};

/// Writes `message` as a response's body. `response_body` says what the body is, as
/// `HttpRule.response_body` does: "" for the message, and a field's .proto name for that
/// field's value.
pub fn write(comptime T: type, message: *const T, response_body: []const u8, text: *json.TextWriter, comptime registry: []const type) Error!void {
    comptime descriptor.check(T);
    // http.proto, HttpRule.response_body: when omitted, the entire response message is the body.
    if (response_body.len == 0) return json_encode.write_message(T, message, text, registry);
    @setEvalBranchQuota(comptime descriptor.branches_of(T));
    inline for (T.protobuf.fields) |field| {
        if (std.mem.eql(u8, response_body, field.proto_name)) return write_field(T, field, message, text, registry);
    }
    return error.UnknownField;
}

fn write_field(comptime T: type, comptime field: Field, message: *const T, text: *json.TextWriter, comptime registry: []const type) Error!void {
    if (field.oneof) |oneof| return write_member(T, field, oneof, message, text, registry);
    const F = @FieldType(T, field.name);
    const item = &@field(message, field.name);
    if (comptime repeated.is_repeated(F)) {
        // "JSON Mapping": a map is an object, and any other repeated field an array.
        if (comptime F.kind == .message and F.Element.protobuf.map_entry) return json_encode.write_map(F, item, text, registry);
        return json_encode.write_array(field, F, item, text, registry);
    }
    return write_singular(field, F, item.*, text, registry);
}

/// The member `field` of a oneof: its value when the oneof holds it, and its default otherwise.
fn write_member(comptime T: type, comptime field: Field, comptime oneof: []const u8, message: *const T, text: *json.TextWriter, comptime registry: []const type) Error!void {
    const U = @typeInfo(@FieldType(T, oneof)).optional.child;
    const V = @FieldType(U, field.name);
    const active = @field(message, oneof) orelse return write_singular(field, V, default_of(V), text, registry);
    if (active != @field(std.meta.Tag(U), field.name)) return write_singular(field, V, default_of(V), text, registry);
    return write_singular(field, V, @field(active, field.name), text, registry);
}

/// A field that is not repeated: its value, and its default when it is absent.
fn write_singular(comptime field: Field, comptime F: type, item: F, text: *json.TextWriter, comptime registry: []const type) Error!void {
    if (comptime repeated.is_lazy(F)) {
        const child = try item.get() orelse F.Message{};
        return json_encode.write_message(F.Message, &child, text, registry);
    }
    switch (@typeInfo(F)) {
        .optional => |optional| try json_encode.write_value(field, optional.child, item orelse default_of(optional.child), text, registry),
        else => try json_encode.write_value(field, F, item, text, registry),
    }
}

/// The value a field holds when nothing set it (language guide, "Default Field Values").
fn default_of(comptime V: type) V {
    return switch (@typeInfo(V)) {
        .@"struct" => .{},
        .pointer => "",
        .@"enum" => @enumFromInt(0),
        .bool => false,
        else => 0,
    };
}
