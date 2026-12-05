//! Writes a message in proto3 JSON through stdx's `json.TextWriter` (proto3 JSON mapping).
//!
//! Members are named by `json_name`. A field that the binary encoding leaves off at its default is
//! left off here too ("JSON Mapping": "fields with default values are omitted"). A repeated field
//! is an array, a map an object, and a well-known type takes its own form.
//!
//! Each call of stdx's `TextWriter` is inlined with `@call(.always_inline, ...)`: on x86 the
//! calls themselves took 6% to 24% of an encode's instructions. `write` is called plainly,
//! since `@call` cannot type its token literal, and only a FieldMask takes it.
const std = @import("std");
const assert = std.debug.assert;
const json = @import("stdx").encoding.json;
const descriptor = @import("descriptor.zig");
const scalar = @import("scalar.zig");
const repeated = @import("repeated.zig");
const json_scalar = @import("json_scalar.zig");
const wkt = @import("wkt.zig");
const time_text = @import("time_text.zig");
const decode = @import("decode.zig");
const any = @import("any.zig");
const constants = @import("constants.zig");
const json_map = @import("json_map.zig");
const Field = descriptor.Field;

pub const Error = json_scalar.EncodeError;

/// The longest Timestamp or Duration text, which `time_text` pins: under one cache line.
const time_text_len = 32;

comptime {
    std.debug.assert(time_text_len == time_text.text_len_max);
}

pub fn write_message(comptime T: type, message: *const T, text: *json.TextWriter, comptime registry: []const type) Error!void {
    comptime descriptor.check(T);
    switch (comptime wkt.form(T)) {
        .message => {},
        .timestamp => return write_time(message.*, time_text.format_timestamp, text),
        .duration => return write_time(message.*, time_text.format_duration, text),
        .field_mask => return write_field_mask(message, text),
        .wrapper => return write_value(T.protobuf.fields[0], @FieldType(T, "value"), message.value, text, registry),
        .struct_object => return write_struct(message, text, constants.limits.json_depth_max),
        .value => return write_json_value(message, text, constants.limits.json_depth_max),
        .list_value => return write_list(message, text, constants.limits.json_depth_max),
        .any => return write_any(message, text, registry),
    }
    // A message with no member to write is `{}`, which stdx writes in one call where its braces
    // take two (stdx decision 82).
    if (writes_none(T, message)) return @call(.always_inline, json.TextWriter.empty_object, .{text});
    try @call(.always_inline, json.TextWriter.begin_object, .{text});
    try write_fields(T, message, text, registry);
    try @call(.always_inline, json.TextWriter.end_object, .{text});
}

/// Whether `write_fields` writes no member: each field holds its default or is absent ("JSON
/// Mapping": "fields with default values are omitted").
fn writes_none(comptime T: type, message: *const T) bool {
    @setEvalBranchQuota(comptime descriptor.branches_of(T));
    inline for (T.protobuf.fields) |field| {
        if (writes_member(T, field, message)) return false;
    }
    return true;
}

/// Whether `field` writes a member, as its writer below tests it.
inline fn writes_member(comptime T: type, comptime field: Field, message: *const T) bool {
    // A oneof's member writes whenever it is set, at its default too.
    if (field.oneof) |oneof| return @field(message, oneof) != null;
    const F = @FieldType(T, field.name);
    const item = &@field(message, field.name);
    if (comptime repeated.is_repeated(F)) return !item.is_empty();
    if (comptime repeated.is_lazy(F)) return item.present();
    if (comptime @typeInfo(F) == .optional) return item.* != null;
    return !scalar.is_default(F, item.*);
}

/// Writes a message's fields as members of an object already open. A repeated or lazy field is
/// read in place, through a pointer, so a recursive message is not copied at each level.
fn write_fields(comptime T: type, message: *const T, text: *json.TextWriter, comptime registry: []const type) Error!void {
    @setEvalBranchQuota(comptime descriptor.branches_of(T));
    inline for (T.protobuf.fields) |field| {
        if (field.oneof) |oneof| {
            try write_member(T, field, oneof, message, text, registry);
            continue;
        }
        const F = @FieldType(T, field.name);
        if (comptime repeated.is_repeated(F)) {
            try write_repeated(field, F, &@field(message, field.name), text, registry);
        } else if (comptime repeated.is_lazy(F)) {
            try write_lazy(field, F, &@field(message, field.name), text, registry);
        } else {
            try write_field(field, @field(message, field.name), text, registry);
        }
    }
}

/// "JSON Mapping", Struct: an object of its fields' values. A depth bound stops a cycle a
/// program built from `Lazy.of` pointers.
fn write_struct(object: *const wkt.Struct, text: *json.TextWriter, depth_left: u32) Error!void {
    if (depth_left == 0) return error.DepthExceeded;
    try @call(.always_inline, json.TextWriter.begin_object, .{text});
    var entries = object.fields.iterator();
    for (0..constants.limits.elements_max) |_| {
        const entry = try entries.next() orelse break;
        try @call(.always_inline, json.TextWriter.name, .{ text, entry.key });
        const value = try entry.value.get() orelse wkt.Value{ .kind = .{ .null_value = .null_value } };
        try write_json_value(&value, text, depth_left - 1);
    }
    try @call(.always_inline, json.TextWriter.end_object, .{text});
}

/// "JSON Mapping", Value: the JSON value its kind holds.
fn write_json_value(value: *const wkt.Value, text: *json.TextWriter, depth_left: u32) Error!void {
    if (depth_left == 0) return error.DepthExceeded;
    const kind = value.kind orelse return error.InvalidValue;
    switch (kind) {
        .null_value => try @call(.always_inline, json.TextWriter.null_literal, .{text}),
        .number_value => |number| {
            // JSON has no NaN or infinity, and Value spells numbers as JSON numbers.
            if (!std.math.isFinite(number)) return error.InvalidValue;
            try json_scalar.write(.double, f64, number, text);
        },
        .string_value => |string| try @call(.always_inline, json.TextWriter.string, .{ text, string }),
        .bool_value => |flag| try @call(.always_inline, json.TextWriter.boolean, .{ text, flag }),
        .struct_value => |lazy| try write_struct(&((try lazy.get()) orelse wkt.Struct{}), text, depth_left - 1),
        .list_value => |lazy| try write_list(&((try lazy.get()) orelse wkt.ListValue{}), text, depth_left - 1),
    }
}

/// "JSON Mapping", ListValue: an array of its values.
fn write_list(list: *const wkt.ListValue, text: *json.TextWriter, depth_left: u32) Error!void {
    if (depth_left == 0) return error.DepthExceeded;
    try @call(.always_inline, json.TextWriter.begin_array, .{text});
    var values = list.values.iterator();
    for (0..constants.limits.elements_max) |_| {
        const value = try values.next() orelse break;
        try write_json_value(value, text, depth_left - 1);
    }
    try @call(.always_inline, json.TextWriter.end_array, .{text});
}

/// "JSON Mapping", Any: an object of "@type" and the message's JSON, under "value" for a
/// well-known type and beside "@type" otherwise. An empty Any is an empty object.
fn write_any(message: *const wkt.Any, text: *json.TextWriter, comptime registry: []const type) Error!void {
    if (message.type_url.len == 0 and message.value.len == 0) {
        return @call(.always_inline, json.TextWriter.empty_object, .{text});
    }
    const name = any.full_name_of(message.type_url);
    inline for (registry) |A| {
        if (std.mem.eql(u8, name, A.protobuf.full_name)) return write_any_as(A, message, text, registry);
    }
    return error.UnknownAnyType;
}

fn write_any_as(comptime A: type, message: *const wkt.Any, text: *json.TextWriter, comptime registry: []const type) Error!void {
    // The writer checks each string it writes (RFC 8259 §8.1), so the decode checks none.
    const inner = try decode.decode_depth(A, message.value, constants.limits.depth_max, .checked, null);
    try @call(.always_inline, json.TextWriter.begin_object, .{text});
    try @call(.always_inline, json.TextWriter.name, .{ text, "@type" });
    try @call(.always_inline, json.TextWriter.string, .{ text, message.type_url });
    if (comptime any.nests_value(A)) {
        try @call(.always_inline, json.TextWriter.name, .{ text, "value" });
        try write_message(A, &inner, text, registry);
    } else {
        try write_fields(A, &inner, text, registry);
    }
    try @call(.always_inline, json.TextWriter.end_object, .{text});
}

fn write_time(message: anytype, comptime format: anytype, text: *json.TextWriter) Error!void {
    var buffer: [time_text_len]u8 = undefined;
    const written = format(.{ .seconds = message.seconds, .nanos = message.nanos }, &buffer) catch |failure| switch (failure) {
        error.NoSpaceLeft => unreachable,
        else => |refusal| return refusal,
    };
    try @call(.always_inline, json.TextWriter.string, .{ text, written });
}

/// "JSON Mapping", FieldMask: the paths in lowerCamelCase, joined by commas, as one string.
fn write_field_mask(message: *const wkt.FieldMask, text: *json.TextWriter) Error!void {
    var paths = message.paths.iterator();
    var first = true;
    for (0..constants.limits.elements_max) |_| {
        const path = try paths.next() orelse break;
        if (!first) try text.write(.{ .string = .more }, ",");
        first = false;
        try write_camel_path(path, text);
    }
    try text.write(.{ .string = .last }, "");
}

fn write_camel_path(path: []const u8, text: *json.TextWriter) Error!void {
    var upper_next = false;
    for (path) |octet| {
        // A path is lowercase snake case, so a camel round trip is exact.
        if (octet >= 'A' and octet <= 'Z') return error.InvalidFieldMask;
        if (octet == '_') {
            if (upper_next) return error.InvalidFieldMask;
            upper_next = true;
            continue;
        }
        try text.write(.{ .string = .more }, &.{try camel_octet(octet, upper_next)});
        upper_next = false;
    }
    if (upper_next) return error.InvalidFieldMask;
}

/// A path's octet in lowerCamelCase: uppercase after an underscore. An underscore before
/// anything but a lowercase letter leaves no trace: "foo_3" would read back as "foo3" (the
/// conformance suite's "FieldMaskNumbersDontRoundTrip").
fn camel_octet(octet: u8, after_underscore: bool) Error!u8 {
    if (!after_underscore) return octet;
    if (!std.ascii.isLower(octet)) return error.InvalidFieldMask;
    return std.ascii.toUpper(octet);
}

/// A repeated field: an array, or an object for a map, and nothing when it holds no element.
fn write_repeated(comptime field: Field, comptime F: type, item: *const F, text: *json.TextWriter, comptime registry: []const type) Error!void {
    if (item.is_empty()) return;
    try @call(.always_inline, json.TextWriter.name, .{ text, field.json_name });
    return if (comptime F.kind == .message and F.Element.protobuf.map_entry)
        write_map(F, item, text, registry)
    else
        write_array(field, F, item, text, registry);
}

/// A singular message field, and nothing when it is absent.
fn write_lazy(comptime field: Field, comptime F: type, item: *const F, text: *json.TextWriter, comptime registry: []const type) Error!void {
    // A `Lazy` field holds a message that holds its own type, and no well-known type with a JSON
    // form of its own does, so the child is always an object of fields.
    comptime assert(wkt.form(F.Message) == .message);
    // `write_message` checks a message's descriptor; this path skips it, so it checks too.
    comptime descriptor.check(F.Message);
    const child = try item.get() orelse return;
    // The member's name opens its object in one stdx call (stdx decision 78): deep's JSON encode
    // took 8.65% fewer instructions. A scalar member through `member_*` took small's and
    // varints' 5% to 10% more, so scalars keep `name` and `write`.
    try @call(.always_inline, json.TextWriter.member_begin_object, .{ text, field.json_name });
    try write_fields(F.Message, &child, text, registry);
    return @call(.always_inline, json.TextWriter.end_object, .{text});
}

/// A scalar or optional field, and nothing when it holds its default or is absent.
fn write_field(comptime field: Field, item: anytype, text: *json.TextWriter, comptime registry: []const type) Error!void {
    const F = @TypeOf(item);
    comptime assert(!repeated.is_repeated(F) and !repeated.is_lazy(F));
    switch (@typeInfo(F)) {
        .optional => |optional| {
            const set = item orelse return;
            try @call(.always_inline, json.TextWriter.name, .{ text, field.json_name });
            try write_value(field, optional.child, set, text, registry);
        },
        else => {
            if (scalar.is_default(F, item)) return;
            try @call(.always_inline, json.TextWriter.name, .{ text, field.json_name });
            try write_value(field, F, item, text, registry);
        },
    }
}

pub fn write_value(comptime field: Field, comptime V: type, item: V, text: *json.TextWriter, comptime registry: []const type) Error!void {
    if (comptime field.kind.holds_message()) return write_message(V, &item, text, registry);
    try json_scalar.write(field.kind, V, item, text);
}

fn write_member(comptime T: type, comptime field: Field, comptime oneof: []const u8, message: *const T, text: *json.TextWriter, comptime registry: []const type) Error!void {
    const U = @typeInfo(@FieldType(T, oneof)).optional.child;
    const active = @field(message, oneof) orelse return;
    if (active != @field(std.meta.Tag(U), field.name)) return;
    const V = @FieldType(U, field.name);
    const item = @field(active, field.name);
    try @call(.always_inline, json.TextWriter.name, .{ text, field.json_name });
    if (comptime repeated.is_lazy(V)) {
        const child = (try item.get()).?;
        return write_message(V.Message, &child, text, registry);
    }
    try write_value(field, V, item, text, registry);
}

pub fn write_array(comptime field: Field, comptime F: type, item: *const F, text: *json.TextWriter, comptime registry: []const type) Error!void {
    try @call(.always_inline, json.TextWriter.begin_array, .{text});
    // A program's items are a slice: one loop over it, without an iterator call per element, as
    // binary encode does.
    if (item.items.len != 0) {
        for (item.items) |*element| try write_element(field, F.Element, element, text, registry);
    } else {
        try write_array_encoded(field, F, item, text, registry);
    }
    try @call(.always_inline, json.TextWriter.end_array, .{text});
}

/// The elements of a decoded message's repeated field, which an iterator reads from its octets.
/// It stays out of line, so the frame of a program's recursive message holds no iterator.
noinline fn write_array_encoded(comptime field: Field, comptime F: type, item: *const F, text: *json.TextWriter, comptime registry: []const type) Error!void {
    var elements = item.iterator();
    for (0..constants.limits.elements_max) |_| {
        const element = try elements.next() orelse return;
        // A message comes from the iterator in place, as a pointer.
        const at = if (comptime F.kind.holds_message()) element else &element;
        try write_element(field, F.Element, at, text, registry);
    }
}

pub fn write_map(comptime F: type, item: *const F, text: *json.TextWriter, comptime registry: []const type) Error!void {
    const Entry = F.Element;
    const key_field = Entry.protobuf.fields[0];
    const value_field = Entry.protobuf.fields[1];
    comptime assert(key_field.number == 1 and value_field.number == 2);
    // An entry whose key a later entry holds again is left out: the last one wins ("Maps",
    // language guide), and a JSON object names each key once (RFC 8259 §4).
    const skip = try json_map.skipped(F, item);
    try @call(.always_inline, json.TextWriter.begin_object, .{text});
    if (item.items.len != 0) {
        try write_map_items(F, item, skip, text, registry);
    } else {
        try write_map_encoded(F, item, skip, text, registry);
    }
    try @call(.always_inline, json.TextWriter.end_object, .{text});
}

/// The entries of a program's map. A map with no entry left out keeps one loop with no check.
fn write_map_items(comptime F: type, item: *const F, skip: ?json_map.Skipped, text: *json.TextWriter, comptime registry: []const type) Error!void {
    const Entry = F.Element;
    const key_field = Entry.protobuf.fields[0];
    const value_field = Entry.protobuf.fields[1];
    const left_out = skip orelse {
        for (item.items) |*entry| try write_entry(Entry, key_field, value_field, entry, text, registry);
        return;
    };
    for (item.items, 0..) |*entry, index| {
        if (left_out.isSet(index)) continue;
        try write_entry(Entry, key_field, value_field, entry, text, registry);
    }
}

/// The entries of a decoded message's map, which an iterator reads from its octets, out of line
/// as `write_array_encoded` is.
noinline fn write_map_encoded(comptime F: type, item: *const F, skip: ?json_map.Skipped, text: *json.TextWriter, comptime registry: []const type) Error!void {
    const Entry = F.Element;
    var entries = item.iterator();
    for (0..constants.limits.elements_max) |index| {
        const entry = try entries.next() orelse return;
        // A map with entries left out holds at most `json_map_entries_checked_max` of them.
        if (skip) |left_out| if (left_out.isSet(index)) continue;
        try write_entry(Entry, Entry.protobuf.fields[0], Entry.protobuf.fields[1], entry, text, registry);
    }
}

fn write_entry(comptime Entry: type, comptime key_field: Field, comptime value_field: Field, entry: *const Entry, text: *json.TextWriter, comptime registry: []const type) Error!void {
    try json_scalar.write_key(key_field.kind, @FieldType(Entry, "key"), entry.key, text);
    const V = @FieldType(Entry, "value");
    switch (@typeInfo(V)) {
        .optional => |optional| try write_value(value_field, optional.child, entry.value orelse .{}, text, registry),
        else => try write_value(value_field, V, entry.value, text, registry),
    }
}

/// One element of a program's items, read in place: a message is not copied to be written.
fn write_element(comptime field: Field, comptime V: type, element: *const V, text: *json.TextWriter, comptime registry: []const type) Error!void {
    if (comptime field.kind.holds_message()) return write_message(V, element, text, registry);
    try json_scalar.write(field.kind, V, element.*, text);
}
