//! The options of `Decoder.decode` and `Encoder.encode` (decision 53). A caller writes each option
//! of its format at the call site, in a struct literal. An option that is known at compile time,
//! a format, a `null` or a list of types, is a comptime field of the literal's type. So each call
//! compiles to the code its options name and no other: a decode with `.storage = null` holds no
//! code of storage, and no call tests an option as it runs.
//!
//! The options of a decode:
//!
//! - `.format`: `.binary` or `.json`, known at compile time.
//! - `.json`, of a JSON decode alone: `.{ .binary = buffer, .tokens = buffer }`. The transcoder
//!   writes the text's binary encoding into `binary`, which the message's strings point into, and
//!   reads one token at a time into `tokens` (decision 9).
//! - `.storage`: `null`, or the buffer each repeated field's elements are read into, and a binary
//!   decode's `Lazy` messages too (decision 37). With `null`, they stay views of the input.
//! - `.storage_usage`: `null`, or a `*StorageUsage` that the decode writes what it took of `.storage` into.
//! - `.any_types`, of a JSON decode alone: `&.{}`, or the types an Any may name besides the
//!   well-known types (decision 21), known at compile time.
//!
//! The options of an encode: `.format`, and `.any_types` of a JSON encode alone.
const std = @import("std");

/// The encoding a call reads or writes: the binary encoding or the proto3 JSON mapping.
pub const Format = enum { binary, json };

/// What a decode's options ask for, decided at compile time.
pub const DecodePlan = struct {
    format: Format,
    stores: bool,
    reports: bool,
    any_types: []const type,
};

/// What an encode's options ask for, decided at compile time.
pub const EncodePlan = struct {
    format: Format,
    any_types: []const type,
};

const decode_call = "Decoder.decode";
const encode_call = "Encoder.encode";

/// The options each format of a decode takes, all of them, in the order the docs give them.
fn decode_options(comptime format: Format) []const []const u8 {
    return switch (format) {
        .binary => &.{ "format", "storage", "storage_usage" },
        .json => &.{ "format", "json", "storage", "storage_usage", "any_types" },
    };
}

fn encode_options(comptime format: Format) []const []const u8 {
    return switch (format) {
        .binary => &.{"format"},
        .json => &.{ "format", "any_types" },
    };
}

/// The plan of a decode whose options have the type `O`, or a compile error that names what is
/// wrong with them.
pub fn decode_plan(comptime O: type) DecodePlan {
    const format = format_of(O, decode_call);
    expect_options(O, decode_call, format, decode_options(format));
    if (format == .json) expect_json_buffers(O);
    const stores = !is_null(O, "storage");
    const reports = !is_null(O, "storage_usage");
    if (reports and !stores) {
        @compileError("protobuf: " ++ decode_call ++ ": `.storage_usage` reports what `.storage` took, so `.storage = null` takes `.storage_usage = null`");
    }
    return .{
        .format = format,
        .stores = stores,
        .reports = reports,
        .any_types = if (format == .json) any_types_of(O, decode_call) else &.{},
    };
}

/// The plan of an encode whose options have the type `O`, or a compile error that names what is
/// wrong with them.
pub fn encode_plan(comptime O: type) EncodePlan {
    const format = format_of(O, encode_call);
    expect_options(O, encode_call, format, encode_options(format));
    return .{
        .format = format,
        .any_types = if (format == .json) any_types_of(O, encode_call) else &.{},
    };
}

/// The format the options name, which they must know at compile time.
fn format_of(comptime O: type, comptime call: []const u8) Format {
    if (@typeInfo(O) != .@"struct") {
        @compileError("protobuf: " ++ call ++ ": the options are a struct literal, such as `.{ .format = .binary, ... }`");
    }
    if (!@hasField(O, "format")) {
        @compileError("protobuf: " ++ call ++ ": the options lack `.format`: write each option at the call site");
    }
    const field = field_of(O, "format");
    if (!field.is_comptime) {
        @compileError("protobuf: " ++ call ++ ": `.format` is known at compile time: write `.binary` or `.json`");
    }
    const value = field.defaultValue().?;
    if (@TypeOf(value) == Format) return value;
    if (@TypeOf(value) == @TypeOf(.enum_literal) and @hasField(Format, @tagName(value))) {
        return @field(Format, @tagName(value));
    }
    @compileError("protobuf: " ++ call ++ ": `.format` is `.binary` or `.json`");
}

/// Requires `O` to hold each option of `names`, and no other.
fn expect_options(comptime O: type, comptime call: []const u8, comptime format: Format, comptime names: []const []const u8) void {
    const kind = @tagName(format);
    for (names) |name| {
        if (!@hasField(O, name)) {
            @compileError("protobuf: " ++ call ++ ": the options of a " ++ kind ++ " call lack `." ++ name ++ "`: write each option at the call site");
        }
    }
    for (@typeInfo(O).@"struct".fields) |field| {
        if (!contains(names, field.name)) {
            @compileError("protobuf: " ++ call ++ ": `." ++ field.name ++ "` is no option of a " ++ kind ++ " call");
        }
    }
}

/// The transcoder's buffers, which a JSON decode's `.json` holds.
const json_buffers: []const []const u8 = &.{ "binary", "tokens" };

/// Requires `.json` to hold each of `json_buffers`, and no other field.
fn expect_json_buffers(comptime O: type) void {
    const J = @FieldType(O, "json");
    const holds_each = @typeInfo(J) == .@"struct" and @typeInfo(J).@"struct".fields.len == json_buffers.len and
        @hasField(J, json_buffers[0]) and @hasField(J, json_buffers[1]);
    if (!holds_each) {
        @compileError("protobuf: " ++ decode_call ++ ": `.json` is `.{ .binary = buffer, .tokens = buffer }`");
    }
}

/// The types an Any may name, from `.any_types`: `&.{}`, `&.{ A, B }` or a `[]const type`.
fn any_types_of(comptime O: type, comptime call: []const u8) []const type {
    const field = field_of(O, "any_types");
    if (!field.is_comptime) {
        @compileError("protobuf: " ++ call ++ ": `.any_types` is known at compile time: write `&.{}` or `&.{ A, B }`");
    }
    const value = field.defaultValue().?;
    if (@TypeOf(value) == []const type) return value;
    const Tuple = @typeInfo(@TypeOf(value)).pointer.child;
    const elements = @typeInfo(Tuple).@"struct".fields;
    var types: []const type = &.{};
    for (elements) |element| types = types ++ .{@field(value.*, element.name)};
    return types;
}

fn is_null(comptime O: type, comptime name: []const u8) bool {
    return @FieldType(O, name) == @TypeOf(null);
}

fn field_of(comptime O: type, comptime name: []const u8) std.builtin.Type.StructField {
    for (@typeInfo(O).@"struct".fields) |field| {
        if (std.mem.eql(u8, field.name, name)) return field;
    }
    unreachable;
}

fn contains(comptime names: []const []const u8, comptime name: []const u8) bool {
    for (names) |each| {
        if (std.mem.eql(u8, each, name)) return true;
    }
    return false;
}

const testing = std.testing;

test "each set of options gives its plan" {
    var storage: [8]u8 = @splat(0);
    var binary: [8]u8 = @splat(0);
    var tokens: [8]u8 = @splat(0);
    var usage: struct { octets: usize } = .{ .octets = 0 };
    const A = struct {};
    const views = comptime decode_plan(@TypeOf(.{ .format = .binary, .storage = null, .storage_usage = null }));
    try testing.expect(views.format == .binary and !views.stores and !views.reports);
    const stored = comptime decode_plan(@TypeOf(.{ .format = .binary, .storage = &storage, .storage_usage = &usage }));
    try testing.expect(stored.stores and stored.reports);
    const json = comptime decode_plan(@TypeOf(.{ .format = .json, .json = .{ .binary = &binary, .tokens = &tokens }, .storage = &storage, .storage_usage = null, .any_types = &.{A} }));
    try testing.expect(json.format == .json and json.stores and !json.reports);
    try testing.expectEqual(@as(usize, 1), json.any_types.len);
    try testing.expect(json.any_types[0] == A);
    const named = comptime decode_plan(@TypeOf(.{ .format = Format.json, .json = .{ .binary = &binary, .tokens = &tokens }, .storage = null, .storage_usage = null, .any_types = &.{} }));
    try testing.expectEqual(@as(usize, 0), named.any_types.len);
    try testing.expect(comptime encode_plan(@TypeOf(.{ .format = .binary })).format == .binary);
    try testing.expectEqual(@as(usize, 0), comptime encode_plan(@TypeOf(.{ .format = .json, .any_types = &.{} })).any_types.len);
}
