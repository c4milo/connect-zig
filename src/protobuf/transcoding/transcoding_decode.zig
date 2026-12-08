//! Reads a transcoded request as `google.api.http` maps it onto a message (http.proto, "Rules for
//! HTTP mapping"; decision 57): a JSON body, which is the message or one field of it, and the
//! fields that the path and the query name, each a path of field names and the value's text. The
//! transcoder of decision 9 writes all of it as one binary encoding, which `decode` reads once.
//!
//! The fields that go through one message field go into one record of it. So a message that a
//! field path names occurs once, and no repeated field of it arrives in two records, which a
//! merge cannot join (decision 6). The body's message field holds the fields under it in its own
//! record, for the same reason. The fields are written after the body, so a field of the path or
//! the query wins over the body's ("Last One Wins").
const std = @import("std");
const assert = std.debug.assert;
const json = @import("stdx").encoding.json;
const platform = @import("stdx").platform;
const utf8 = @import("stdx").unicode.utf8;
const descriptor = @import("../descriptor.zig");
const repeated = @import("../repeated.zig");
const json_decode = @import("../json_decode.zig");
const wkt = @import("../wkt.zig");
const constants = @import("../constants.zig");
const transcoding_raw = @import("transcoding_raw.zig");
const Field = descriptor.Field;
const Kind = descriptor.Kind;
const Transcoder = json_decode.Transcoder;
const Item = json.TextReader.Item;

pub const Error = json_decode.Error;

/// One field of a message that a transcoded request names outside its body: a variable of the path
/// or a parameter of the query (http.proto, "Rules for HTTP mapping").
pub const FieldText = struct {
    /// The field's path from the message, its names joined by ".": "book.name". A name is the
    /// field's name in its .proto file, or its JSON name.
    path: []const u8,
    /// The value as the path or the query holds it, percent-decoded: a number in decimal, "true"
    /// or "false", an enum value's name or its number, a string as it is, bytes in base64, and a
    /// Timestamp, a Duration, a FieldMask, or a wrapper as JSON writes it, without the quotes.
    text: []const u8,
};

/// The `HttpRule.body` that makes the HTTP body the message itself, with each field that the
/// path does not name (http.proto, HttpRule.body).
pub const body_wildcard = "*";

/// A set of a request's fields: bit `index` stands for `fields[index]`.
const Mask = std.meta.Int(.unsigned, constants.limits.http_fields_max);

/// One name of a field path, and whether it is the path's last.
const Name = struct { text: []const u8, last: bool };

/// The field that each path names at one level: its index in the level's message, or
/// `unknown_index`, and whether the name is its path's last. `read_names` reads each path once a
/// level, and `naming` compares what it read (design §8 step 65).
const Names = struct {
    index: [constants.limits.http_fields_max]u32,
    last: Mask,
};

/// The index of a name that is no field of its message.
const unknown_index = std.math.maxInt(u32);

/// Writes the binary encoding of a `T` that a transcoded request holds into `binary`: the JSON
/// `text` of its body, then each of `fields`, at most `limits.http_fields_max` of them. `body` says
/// what the text is, as `HttpRule.body` does: "*" for the message, a field's .proto name for
/// that field's value, and "" for a request that has no body. `tokens` is the reader's storage
/// for one token's octets.
///
/// A body that is a `google.api.HttpBody` is no JSON: `text` is its `data`, raw, and
/// `content_type` its `content_type` (`transcoding_raw.zig`). A field of `fields` under it is
/// refused, since the body sets it.
///
/// A field that is not repeated takes one of `fields`, and a second one that names it is
/// refused: a request states each value once.
pub fn transcode(comptime T: type, text: []const u8, body: []const u8, content_type: []const u8, fields: []const FieldText, binary: []u8, tokens: []u8, cpu_features: platform.CpuFeatures, comptime registry: []const type) Error![]const u8 {
    comptime descriptor.check(T);
    assert(fields.len <= constants.limits.http_fields_max);
    var transcoder: Transcoder = .{
        .reader = json.TextReader.init(text, tokens, .text, cpu_features),
        .writer = .{ .buffer = binary },
        .cpu_features = cpu_features,
    };
    var left = first(fields.len);
    if (body.len == 0) {
        // http.proto, HttpRule.body: omitted for not having any HTTP request body.
        if (text.len != 0) return error.UnexpectedToken;
    } else if (transcoding_raw.raw_of(T, body)) |raw| {
        try refuse_under(T, raw, fields);
        // Language guide, "Scalar Value Types": a string must always contain UTF-8, and the
        // content type is the HttpBody's string `content_type`.
        if (!utf8.is_valid(content_type, cpu_features)) return error.InvalidUtf8;
        try transcoding_raw.write_request(T, raw, content_type, text, &transcoder.writer);
    } else {
        if (!transcoder.reader.next_text()) return error.UnexpectedToken;
        left &= ~try write_body(T, &transcoder, body, fields, registry);
        // RFC 8259 §2: a text is one value. The reader refuses an octet after it, and reads
        // the text's end here. A token it gave after the value would be refused too.
        if (try transcoder.reader.next() != null) return error.UnexpectedToken;
    }
    try write_level(T, &transcoder, fields, left, 0, constants.limits.json_depth_max, registry);
    return transcoder.writer.written();
}

/// Refuses a field of `fields` that the raw body `raw` sets: each field for a body that is the
/// message, and each under the field that holds the body. vanguard-go v0.6.0 refuses them too
/// (decision 57 as amended on 2026-12-08). A path that ends at the field that holds the body gives
/// a message a text, which `write_text` refuses as for each message field.
fn refuse_under(comptime T: type, raw: transcoding_raw.Raw, fields: []const FieldText) Error!void {
    const index = switch (raw) {
        .message => return if (fields.len == 0) {} else error.UnexpectedToken,
        .field => |index| index,
    };
    const all = first(fields.len);
    var names: Names = undefined;
    read_names(T, fields, all, 0, &names);
    if (naming(&names, all, index, false) != 0) return error.UnexpectedToken;
}

/// The set of the first `count` fields.
fn first(count: usize) Mask {
    assert(count <= constants.limits.http_fields_max);
    if (count == constants.limits.http_fields_max) return std.math.maxInt(Mask);
    return (@as(Mask, 1) << @intCast(count)) - 1;
}

fn bit(index: usize) Mask {
    assert(index < constants.limits.http_fields_max);
    return @as(Mask, 1) << @intCast(index);
}

/// Writes the body's value, and returns the fields it wrote with it: those under the message
/// field that the body is.
fn write_body(comptime T: type, transcoder: *Transcoder, body: []const u8, fields: []const FieldText, comptime registry: []const type) Error!Mask {
    const value = try transcoder.next();
    if (std.mem.eql(u8, body, body_wildcard)) {
        try json_decode.message_body(T, transcoder, value, constants.limits.json_depth_max, registry);
        return 0;
    }
    // http.proto, HttpRule.body: the name of the request field whose value is the body, which
    // is at the top level of the message.
    @setEvalBranchQuota(comptime descriptor.branches_of(T));
    inline for (T.protobuf.fields, 0..) |field, index| {
        if (std.mem.eql(u8, body, field.proto_name)) return write_body_field(T, field, index, transcoder, value, fields, registry);
    }
    return error.UnknownField;
}

fn write_body_field(comptime T: type, comptime field: Field, index: usize, transcoder: *Transcoder, value: Item, fields: []const FieldText, comptime registry: []const type) Error!Mask {
    const depth = constants.limits.json_depth_max;
    const F = FieldType(T, field);
    if (comptime field.kind != .message or repeated.is_repeated(F)) {
        try json_decode.read_field(T, field, transcoder, value, depth, registry);
        return 0;
    }
    const all = first(fields.len);
    var names: Names = undefined;
    read_names(T, fields, all, 0, &names);
    const under = naming(&names, all, @intCast(index), false);
    const writer = &transcoder.writer;
    try writer.tag(field.number, .len);
    const at = try writer.padded_varint();
    const V = comptime json_decode.value_type(F);
    try json_decode.message_body(V, transcoder, value, depth - 1, registry);
    try write_level(V, transcoder, fields, under, 1, depth - 1, registry);
    json_decode.patch(writer, at);
    return under;
}

/// The type of a field's value in `T`, or in the union of its oneof.
fn FieldType(comptime T: type, comptime field: Field) type {
    return if (field.oneof) |oneof| @FieldType(@typeInfo(@FieldType(T, oneof)).optional.child, field.name) else @FieldType(T, field.name);
}

/// Writes each field of `members` into a `T`, the message that the first `level` names of each
/// one's path lead to. A field whose path ends here is a value. The fields that go on through
/// one message field are written together, in one record, at the first of them.
fn write_level(comptime T: type, transcoder: *Transcoder, fields: []const FieldText, members: Mask, level: u32, depth_left: u32, comptime registry: []const type) Error!void {
    comptime descriptor.check(T);
    if (depth_left == 0) return error.DepthExceeded;
    var names: Names = undefined;
    read_names(T, fields, members, level, &names);
    var left = members;
    for (fields, 0..) |field_text, each| {
        if (left & bit(each) == 0) continue;
        const index = names.index[each];
        if (index == unknown_index) return error.UnknownField;
        const last = names.last & bit(each) != 0;
        const same = naming(&names, left, index, last);
        assert(same & bit(each) != 0);
        if (last) {
            try write_leaf(T, transcoder, index, field_text.text, same == bit(each), depth_left, registry);
            continue;
        }
        left &= ~same;
        try write_child(T, transcoder, index, fields, same, level + 1, depth_left, registry);
    }
}

/// The name at `level` of a path that holds more than `level` names.
fn name_at(path: []const u8, level: u32) Name {
    var names = std.mem.splitScalar(u8, path, '.');
    for (0..level) |_| _ = names.next().?;
    const text = names.next().?;
    return .{ .text = text, .last = names.peek() == null };
}

/// Writes into `names` the field that the name at `level` of each path of `members` names in a
/// `T`, by its .proto name or its JSON name. In place: a copy of `Names` costs a call more than
/// its reads save.
fn read_names(comptime T: type, fields: []const FieldText, members: Mask, level: u32, names: *Names) void {
    names.last = 0;
    for (fields, 0..) |field_text, each| {
        if (members & bit(each) == 0) continue;
        const name = name_at(field_text.path, level);
        const index = json_decode.field_index(T, name.text) orelse unknown_index;
        names.index[each] = @intCast(index);
        if (name.last) names.last |= bit(each);
    }
}

/// The fields of `members` whose name in `names` is the field `index`, and is its path's last
/// name as `last` says. It visits the members' bits alone: `names` holds nothing for another
/// field.
fn naming(names: *const Names, members: Mask, index: u32, last: bool) Mask {
    assert(index != unknown_index);
    var same: Mask = 0;
    var rest = members;
    for (0..@popCount(members)) |_| {
        const each = @ctz(rest);
        rest &= rest - 1;
        if (names.index[each] == index and (names.last & bit(each) != 0) == last) same |= bit(each);
    }
    assert(rest == 0);
    return same;
}

/// Writes one record of the message field `index`, with each field of `under` in it.
fn write_child(comptime T: type, transcoder: *Transcoder, index: u32, fields: []const FieldText, under: Mask, level: u32, depth_left: u32, comptime registry: []const type) Error!void {
    inline for (T.protobuf.fields, 0..) |field, each| {
        if (each == index) return open_child(T, field, transcoder, fields, under, level, depth_left, registry);
    }
    unreachable;
}

fn open_child(comptime T: type, comptime field: Field, transcoder: *Transcoder, fields: []const FieldText, under: Mask, level: u32, depth_left: u32, comptime registry: []const type) Error!void {
    const F = FieldType(T, field);
    // http.proto, "Rules for HTTP mapping": a parameter's name is a field path, so each name
    // before its last is a message. "Special notes": a repeated message field has no parameter.
    if (comptime field.kind != .message or repeated.is_repeated(F)) return error.UnknownField;
    const writer = &transcoder.writer;
    try writer.tag(field.number, .len);
    const at = try writer.padded_varint();
    try write_level(json_decode.value_type(F), transcoder, fields, under, level, depth_left - 1, registry);
    json_decode.patch(writer, at);
}

/// Writes the field `index` of a `T` from its text. `alone` says that no other field names it.
fn write_leaf(comptime T: type, transcoder: *Transcoder, index: u32, text: []const u8, alone: bool, depth_left: u32, comptime registry: []const type) Error!void {
    inline for (T.protobuf.fields, 0..) |field, each| {
        if (each == index) return write_text(T, field, transcoder, text, alone, depth_left, registry);
    }
    unreachable;
}

fn write_text(comptime T: type, comptime field: Field, transcoder: *Transcoder, text: []const u8, alone: bool, depth_left: u32, comptime registry: []const type) Error!void {
    const F = FieldType(T, field);
    const many = comptime repeated.is_repeated(F);
    // http.proto, "Rules for HTTP mapping": a repeated field's parameter occurs once for each
    // element. Any other field has one value, so a second text for it is refused.
    if (!many and !alone) return error.UnexpectedToken;
    const V = comptime if (many) F.Element else json_decode.value_type(F);
    if (comptime text_kind(field, F, V)) |kind| {
        // Language guide, "Scalar Value Types": a string must always contain UTF-8. The JSON
        // reader checks each string of a body, and no reader checked a path's or a query's.
        if (comptime kind == .string) {
            if (!utf8.is_valid(text, transcoder.cpu_features)) return error.InvalidUtf8;
        }
        return json_decode.write_single(field, V, transcoder, try item_of(kind, text), depth_left, registry);
    }
    return error.UnexpectedToken;
}

/// The kind of the scalar a field's text holds, or null for a field no text fills: a message
/// or a group that JSON writes as an object or an array, a Value, a list of messages, and a map
/// (http.proto, "Special notes").
fn text_kind(comptime field: Field, comptime F: type, comptime V: type) ?Kind {
    if (!field.kind.holds_message()) return field.kind;
    if (repeated.is_repeated(F)) return null;
    return switch (wkt.form(V)) {
        // "JSON Mapping": each of these is one JSON string.
        .timestamp, .duration, .field_mask => .string,
        // "JSON Mapping", wrappers: the JSON of the wrapped value.
        .wrapper => V.protobuf.fields[0].kind,
        .message, .struct_object, .value, .list_value, .any => null,
    };
}

/// Why no text fills the field that a path names (`field_text_refusal`).
pub const FieldTextRefusal = enum {
    /// A name of the path is no field of its message.
    unknown,
    /// A name before the path's last names a field that is no message, or a list of messages.
    not_message,
    /// The path's last name is a repeated field or a map.
    repeated,
    /// The path's last name is a message that JSON writes as an object or an array.
    no_text,
};

/// Why one text cannot fill the field that `path` names in a `T`, or null when it can. `path`
/// names each field as the .proto file does (http.proto, "Path template syntax": FieldPath =
/// IDENT { "." IDENT }). A route checks each variable of a path template with it, at compile
/// time, so a template that no request fills stops the build.
pub fn field_text_refusal(comptime T: type, comptime path: []const u8) ?FieldTextRefusal {
    comptime descriptor.check(T);
    const dot = std.mem.indexOfScalar(u8, path, '.');
    const name = path[0 .. dot orelse path.len];
    const field = for (T.protobuf.fields) |field| {
        if (std.mem.eql(u8, field.proto_name, name)) break field;
    } else return .unknown;
    const F = FieldType(T, field);
    if (dot) |at| {
        // "Rules for HTTP mapping": each name before a path's last is a message.
        if (field.kind != .message or repeated.is_repeated(F)) return .not_message;
        return field_text_refusal(json_decode.value_type(F), path[at + 1 ..]);
    }
    // http.proto, "Special notes": a path variable must not refer to a repeated field or a map.
    if (repeated.is_repeated(F)) return .repeated;
    return if (text_kind(field, F, json_decode.value_type(F)) == null) .no_text else null;
}

/// The JSON token a field's text stands for, which `write_single` reads as it reads a body's.
/// A number in quotes is a number ("JSON Mapping": a parser accepts both), so each text goes as
/// a string, but a bool's and an enum's number.
fn item_of(comptime kind: Kind, text: []const u8) Error!Item {
    return switch (kind) {
        .bool => if (std.mem.eql(u8, text, "true")) .true else if (std.mem.eql(u8, text, "false")) .false else error.UnexpectedToken,
        // "JSON Mapping": an enum is its value's name, or its number.
        .@"enum" => if (starts_number(text)) .{ .number = text } else .{ .string = text },
        else => .{ .string = text },
    };
}

fn starts_number(text: []const u8) bool {
    if (text.len == 0) return false;
    return text[0] == '-' or std.ascii.isDigit(text[0]);
}
