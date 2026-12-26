//! The fuzz property of a transcoded request's two forms of one message (decision 54; decision 57;
//! design §8 step 50). A message's values are drawn, then written as a JSON body, and as the
//! texts of a query with the field `inner` as the body or not. The requests decode into one
//! message, or each is refused with the same error. Step 44's property holds the rest: a request
//! of any octets decodes or is refused, and the binary the transcoder writes is whole.
const std = @import("std");
const testing = std.testing;
const fuzz_input = @import("stdx").testing.fuzz_input;
const proto = @import("../protobuf.zig");
const support = @import("../test_support.zig");
const All = @import("../protobuf_test.zig").All;
const FieldText = proto.FieldText;

/// How a field's value is drawn and written.
const Value = enum { int32, int64, uint32, uint64, float, double, boolean, string, bytes, color };

/// A field of `All` that a drawn message may set: its path, as a query names it, and its JSON
/// name where the field has one of its own. A repeated field takes a list.
const Slot = struct { path: []const u8, json_name: ?[]const u8 = null, value: Value, repeated: bool = false };

/// The fields a drawn message sets, each at most once. The fields under one message field are
/// adjacent, so their entries are too.
const slots = [_]Slot{
    .{ .path = "int32_field", .json_name = "int32Field", .value = .int32 },
    .{ .path = "uint64_field", .json_name = "uint64Field", .value = .uint64 },
    .{ .path = "sint32_field", .json_name = "sint32Field", .value = .int32 },
    .{ .path = "fixed64_field", .json_name = "fixed64Field", .value = .uint64 },
    .{ .path = "sfixed32_field", .json_name = "sfixed32Field", .value = .int32 },
    .{ .path = "float_field", .json_name = "floatField", .value = .float },
    .{ .path = "double_field", .json_name = "doubleField", .value = .double },
    .{ .path = "bool_field", .json_name = "boolField", .value = .boolean },
    .{ .path = "string_field", .json_name = "stringField", .value = .string },
    .{ .path = "bytes_field", .json_name = "bytesField", .value = .bytes },
    .{ .path = "color", .value = .color },
    .{ .path = "optional_int", .json_name = "optionalInt", .value = .int32 },
    .{ .path = "inner.a", .value = .int32 },
    .{ .path = "inner.tags", .value = .string, .repeated = true },
    .{ .path = "numbers", .value = .int32, .repeated = true },
    .{ .path = "unpacked", .value = .uint32, .repeated = true },
    .{ .path = "node.value", .value = .int64 },
};

/// The members of the oneof `choice`. A drawn message sets one of them at most.
const members = [_]Slot{
    .{ .path = "name", .value = .string },
    .{ .path = "number", .value = .int32 },
    .{ .path = "sub.a", .value = .int32 },
};

/// The texts a drawn string joins: plain text, each mark JSON escapes, a control character, the
/// marks a query escapes, and UTF-8 of two, three, and four octets.
const pieces = [_][]const u8{ "a", "Z", "0", " ", "\"", "\\", "/", "\n", "\x01", "%", "&", "=", "+", "é", "世", "😀" };
const color_names = [_][]const u8{ "COLOR_UNSPECIFIED", "COLOR_RED", "COLOR_GREEN" };

/// The elements a drawn repeated field holds at most.
const elements_max = 3;
/// The pieces a drawn string joins at most.
const pieces_max = 6;
/// The octets a drawn bytes value holds at most.
const bytes_len_max = 8;
/// The entries a drawn message writes at most: one for each field, or one for each element.
const entries_max = slots.len * elements_max + 1;
/// Memory for the texts and the JSON values of a drawn message.
const octets_len_max = 4096;
/// Memory for a request's JSON body, and for its binary and its JSON once it is decoded.
const json_len_max = 2048;
/// Memory for a JSON token: a drawn string or bytes value holds fewer octets.
const tokens_len_max = 256;
/// The last control character, which a JSON string holds only as an escape (RFC 8259 §7).
const control_max = 0x1f;

/// One value of a field: the field's path, the value's JSON, and its text in a query.
const Entry = struct { path: []const u8, json: []const u8, text: []const u8, repeated: bool };
/// A value's two forms.
const Forms = struct { json: []const u8, text: []const u8 };

/// A drawn message: its entries, and the octets they point into.
const Drawn = struct {
    octets: [octets_len_max]u8 = @splat(0),
    len: usize = 0,
    entries: [entries_max]Entry = undefined,
    count: usize = 0,
    /// Whether the request of fields carries the field `inner` as its body.
    inner_in_body: bool = false,

    fn put(drawn: *Drawn, comptime format: []const u8, args: anytype) []const u8 {
        const written = std.fmt.bufPrint(drawn.octets[drawn.len..], format, args) catch unreachable;
        drawn.len += written.len;
        return written;
    }

    fn add(drawn: *Drawn, path: []const u8, forms: Forms, repeated: bool) void {
        drawn.entries[drawn.count] = .{ .path = path, .json = forms.json, .text = forms.text, .repeated = repeated };
        drawn.count += 1;
    }
};

fn draw_message(smith: *testing.Smith, drawn: *Drawn) void {
    drawn.inner_in_body = smith.value(bool);
    for (slots) |slot| draw_slot(smith, drawn, slot);
    const member = smith.index(members.len + 1);
    if (member < members.len) drawn.add(members[member].path, draw_value(smith, drawn, members[member].value), false);
}

/// Draws whether the message sets `slot`, under which name, and its value or its list.
fn draw_slot(smith: *testing.Smith, drawn: *Drawn, slot: Slot) void {
    if (slot.repeated) {
        const count = smith.index(elements_max + 1);
        for (0..count) |_| drawn.add(slot.path, draw_value(smith, drawn, slot.value), true);
        return;
    }
    if (!smith.value(bool)) return;
    // proto3 JSON mapping, "JSON Mapping": a parser takes a field's JSON name or its .proto name.
    const path = if (slot.json_name) |json_name| (if (smith.value(bool)) json_name else slot.path) else slot.path;
    drawn.add(path, draw_value(smith, drawn, slot.value), false);
}

fn draw_value(smith: *testing.Smith, drawn: *Drawn, value: Value) Forms {
    return switch (value) {
        .int32 => integer(drawn, smith.value(i32), false),
        .uint32 => integer(drawn, smith.value(u32), false),
        .int64 => wide(smith, drawn, i64),
        .uint64 => wide(smith, drawn, u64),
        .float => float(drawn, smith.value(f32)),
        .double => float(drawn, smith.value(f64)),
        .boolean => if (smith.value(bool)) .{ .json = "true", .text = "true" } else .{ .json = "false", .text = "false" },
        .string => string(smith, drawn),
        .bytes => bytes(smith, drawn),
        .color => color(smith, drawn),
    };
}

/// An integer's forms, its JSON a number or a string, which a parser reads both of ("JSON
/// Mapping").
fn integer(drawn: *Drawn, number: anytype, quoted: bool) Forms {
    const text = drawn.put("{d}", .{number});
    return .{ .json = if (quoted) drawn.put("\"{s}\"", .{text}) else text, .text = text };
}

/// A 64-bit integer's forms. proto3 JSON writes one as a string ("JSON Mapping").
fn wide(smith: *testing.Smith, drawn: *Drawn, comptime T: type) Forms {
    const number = smith.value(T);
    return integer(drawn, number, smith.value(bool));
}

/// A float's forms: the shortest text that reads back as it, or the string that JSON writes
/// for a value that is not finite ("JSON Mapping").
fn float(drawn: *Drawn, number: anytype) Forms {
    if (std.math.isNan(number)) return .{ .json = "\"NaN\"", .text = "NaN" };
    if (std.math.isInf(number)) {
        if (number > 0) return .{ .json = "\"Infinity\"", .text = "Infinity" };
        return .{ .json = "\"-Infinity\"", .text = "-Infinity" };
    }
    const text = drawn.put("{e}", .{number});
    return .{ .json = text, .text = text };
}

/// A string's forms: its pieces joined, and that text in quotes, with each mark JSON escapes
/// (RFC 8259 §7).
fn string(smith: *testing.Smith, drawn: *Drawn) Forms {
    const start = drawn.len;
    const count = smith.index(pieces_max + 1);
    for (0..count) |_| _ = drawn.put("{s}", .{pieces[smith.index(pieces.len)]});
    const text = drawn.octets[start..drawn.len];
    const json_start = drawn.len;
    _ = drawn.put("\"", .{});
    for (text) |octet| _ = switch (octet) {
        '"', '\\' => drawn.put("\\{c}", .{octet}),
        0...control_max => drawn.put("\\u{x:0>4}", .{octet}),
        else => drawn.put("{c}", .{octet}),
    };
    _ = drawn.put("\"", .{});
    return .{ .json = drawn.octets[json_start..drawn.len], .text = text };
}

/// A bytes value's forms: its octets in base64, in the standard alphabet or the URL's, which a
/// parser reads both of ("JSON Mapping").
fn bytes(smith: *testing.Smith, drawn: *Drawn) Forms {
    var octets: [bytes_len_max]u8 = @splat(0);
    const len = smith.slice(&octets);
    const encoder = if (smith.value(bool)) std.base64.url_safe.Encoder else std.base64.standard.Encoder;
    const text = encoder.encode(drawn.octets[drawn.len..][0..encoder.calcSize(len)], octets[0..len]);
    drawn.len += text.len;
    return .{ .json = drawn.put("\"{s}\"", .{text}), .text = text };
}

/// An enum value's forms: its name, or its number, which a parser reads both of ("JSON
/// Mapping"). `Color` is open, so a number it does not name is a value of it too.
fn color(smith: *testing.Smith, drawn: *Drawn) Forms {
    if (!smith.value(bool)) return integer(drawn, smith.value(i32), false);
    const name = color_names[smith.index(color_names.len)];
    return .{ .json = drawn.put("\"{s}\"", .{name}), .text = name };
}

/// The name of a path's part that starts at `skip`: up to the next ".", or to its end.
fn name_at(path: []const u8, skip: usize) []const u8 {
    const rest = path[skip..];
    return rest[0 .. std.mem.indexOfScalar(u8, rest, '.') orelse rest.len];
}

/// The end of the run of entries from `start` whose paths have the same name at `skip`.
fn run_end(entries: []const Entry, start: usize, skip: usize) usize {
    const name = name_at(entries[start].path, skip);
    for (start + 1..entries.len) |index| {
        if (!std.mem.eql(u8, name_at(entries[index].path, skip), name)) return index;
    }
    return entries.len;
}

/// Writes the entries as the members of one JSON object, a run of one name as one member. With
/// `nested`, a name that a path's part follows is a message field, and the run its object.
fn write_members(out: *std.Io.Writer, entries: []const Entry, skip: usize, comptime nested: bool) std.Io.Writer.Error!void {
    var start: usize = 0;
    for (0..entries.len) |_| {
        if (start == entries.len) break;
        const end = run_end(entries, start, skip);
        const name = name_at(entries[start].path, skip);
        if (start != 0) try out.writeByte(',');
        try out.print("\"{s}\":", .{name});
        if (nested and skip + name.len < entries[start].path.len) {
            try out.writeByte('{');
            try write_members(out, entries[start..end], skip + name.len + ".".len, false);
            try out.writeByte('}');
        } else try write_value(out, entries[start..end]);
        start = end;
    }
}

/// Writes a run of one field's entries: its one value, or its list.
fn write_value(out: *std.Io.Writer, run: []const Entry) std.Io.Writer.Error!void {
    if (!run[0].repeated) return out.writeAll(run[0].json);
    try out.writeByte('[');
    for (run, 0..) |entry, index| {
        if (index != 0) try out.writeByte(',');
        try out.writeAll(entry.json);
    }
    try out.writeByte(']');
}

/// The two requests of a drawn message: its JSON body alone, and its fields, with the field
/// `inner` as the body when the draw says so.
const Request = struct { json: []const u8, body: []const u8, body_json: []const u8, fields: []const FieldText };

const Memory = struct {
    whole: [json_len_max]u8 = @splat(0),
    part: [json_len_max]u8 = @splat(0),
    fields: [entries_max]FieldText = undefined,
};

const inner_name = "inner";

fn request_of(drawn: *const Drawn, memory: *Memory) std.Io.Writer.Error!Request {
    const entries = drawn.entries[0..drawn.count];
    var whole: std.Io.Writer = .fixed(&memory.whole);
    try whole.writeByte('{');
    try write_members(&whole, entries, 0, true);
    try whole.writeByte('}');
    // The run of the field `inner`, which is empty when the message sets no field under it.
    var inner_start: usize = entries.len;
    for (entries, 0..) |entry, index| {
        if (std.mem.eql(u8, name_at(entry.path, 0), inner_name)) inner_start = @min(inner_start, index);
    }
    const inner_end = if (inner_start == entries.len) entries.len else run_end(entries, inner_start, 0);
    const in_body = drawn.inner_in_body and inner_start != entries.len;
    var part: std.Io.Writer = .fixed(&memory.part);
    if (in_body) {
        try part.writeByte('{');
        try write_members(&part, entries[inner_start..inner_end], inner_name.len + ".".len, false);
        try part.writeByte('}');
    }
    var count: usize = 0;
    for (entries, 0..) |entry, index| {
        if (in_body and index >= inner_start and index < inner_end) continue;
        memory.fields[count] = .{ .path = entry.path, .text = entry.text };
        count += 1;
    }
    return .{ .json = whole.buffered(), .body = if (in_body) inner_name else "", .body_json = part.buffered(), .fields = memory.fields[0..count] };
}

const Buffers = struct {
    binary: [json_len_max]u8 = undefined,
    tokens: [tokens_len_max]u8 = undefined,
    json: [json_len_max]u8 = undefined,
};

fn decode(text: []const u8, body: []const u8, fields: []const FieldText, buffers: *Buffers) proto.JsonDecodeError!All {
    return support.decoder.decode(All, text, .{ .format = .http, .http = .{ .binary = &buffers.binary, .tokens = &buffers.tokens, .body = body, .content_type = "", .fields = fields }, .storage = null, .storage_usage = null, .any_types = &.{} });
}

/// The JSON of a decoded message, or the name of its decode's error.
fn outcome(result: proto.JsonDecodeError!All, buffers: *Buffers) ![]const u8 {
    const message = result catch |failure| return @errorName(failure);
    return support.encoder.encode(All, &message, &buffers.json, .{ .format = .json, .any_types = &.{} });
}

fn expect_same(request: *const Request) !void {
    var whole: Buffers = .{};
    var part: Buffers = .{};
    const from_body = try outcome(decode(request.json, "*", &.{}, &whole), &whole);
    const from_fields = try outcome(decode(request.body_json, request.body, request.fields, &part), &part);
    try testing.expectEqualStrings(from_body, from_fields);
}

fn fuzz_same_message(_: void, smith: *testing.Smith) anyerror!void {
    var drawn: Drawn = .{};
    draw_message(smith, &drawn);
    var memory: Memory = .{};
    const request = try request_of(&drawn, &memory);
    try expect_same(&request);
}

/// One draw of a seed: a number, or a slice's octets.
const Draw = union(enum) { value: u64, slice: []const u8 };
/// A seed: its draws, the JSON body they write, and the body of the request of fields.
const Seed = struct { draws: []const Draw, json: []const u8, body_json: []const u8 };

fn seed_input(comptime seed: Seed) []const u8 {
    comptime var input: []const u8 = "";
    inline for (seed.draws) |draw| input = input ++ comptime switch (draw) {
        .value => |number| fuzz_input.value(number),
        .slice => |octets| fuzz_input.slice(octets),
    };
    return input;
}

/// Draws `seed`, and requires the requests it names, each of which decodes into the message.
fn expect_seed(comptime seed: Seed) !void {
    var smith: testing.Smith = .{ .in = seed_input(seed) };
    var drawn: Drawn = .{};
    draw_message(&smith, &drawn);
    try testing.expectEqual(@as(usize, 0), smith.in.?.len);
    var memory: Memory = .{};
    const request = try request_of(&drawn, &memory);
    try testing.expectEqualStrings(seed.json, request.json);
    try testing.expectEqualStrings(seed.body_json, request.body_json);
    var buffers: Buffers = .{};
    _ = try decode(request.json, "*", &.{}, &buffers);
    try expect_same(&request);
}

/// The draws of `numbers`, for a seed.
fn values(comptime numbers: anytype) [numbers.len]Draw {
    var draws: [numbers.len]Draw = undefined;
    inline for (numbers, &draws) |number, *draw| draw.* = .{ .value = number };
    return draws;
}

test "fuzz: a message's JSON body and its query's texts decode into one message" {
    // An i32 is drawn as the low 32 bits of a u64, and a float as its bits.
    const minus_one_32 = std.math.maxInt(u32);
    const minus_one_64 = std.math.maxInt(u64);
    const seeds = comptime [_]Seed{
        // No field.
        .{ .draws = &(values(.{0}) ** (slots.len + 1) ++ values(.{members.len})), .json = "{}", .body_json = "" },
        // A field of each kind, two fields under `inner` in the query, and a member of the oneof.
        .{
            .draws = &(values(.{0}) ++ // `inner` goes in the query
                values(.{ 1, 1, minus_one_32 - 4 }) ++ // int32Field: -5
                values(.{ 1, 0, 7, 1 }) ++ // uint64_field: "7"
                values(.{ 0, 0, 0 }) ++ // no sint32_field, fixed64_field, or sfixed32_field
                values(.{ 1, 0, @as(u32, @bitCast(@as(f32, 1.5))) }) ++ // float_field: 1.5
                values(.{ 1, 1, @as(u64, @bitCast(std.math.nan(f64))) }) ++ // doubleField: NaN
                values(.{ 1, 0, 1 }) ++ // bool_field: true
                values(.{ 1, 0, 4, 0, 4, 13, 8 }) ++ // string_field: a, ", é, and U+0001
                values(.{ 1, 0 }) ++ [_]Draw{.{ .slice = "\xfb\xff" }} ++ values(.{0}) ++ // bytes_field: "+/8="
                values(.{ 1, 1, 1 }) ++ // color: COLOR_RED
                values(.{ 1, 0, 0 }) ++ // optional_int: 0
                values(.{ 1, 3 }) ++ // inner.a: 3
                values(.{ 2, 1, 0, 2, 14, 15 }) ++ // inner.tags: "a", "世😀"
                values(.{ 2, 1, minus_one_32 }) ++ // numbers: 1, -1
                values(.{ 1, minus_one_32 }) ++ // unpacked: 4294967295
                values(.{ 1, 9, 0 }) ++ // node.value: 9
                values(.{ 2, 6 })), // sub.a: 6
            .json = "{\"int32Field\":-5,\"uint64_field\":\"7\",\"float_field\":1.5e0,\"doubleField\":\"NaN\",\"bool_field\":true,\"string_field\":\"a\\\"é\\u0001\",\"bytes_field\":\"+/8=\",\"color\":\"COLOR_RED\",\"optional_int\":0,\"inner\":{\"a\":3,\"tags\":[\"a\",\"世😀\"]},\"numbers\":[1,-1],\"unpacked\":[4294967295],\"node\":{\"value\":9},\"sub\":{\"a\":6}}",
            .body_json = "",
        },
        // Each integer at an end of its range, values that are not finite, an empty string and
        // bytes value, a negative number that `Color` does not name, and the marks a query
        // escapes. No field is under `inner`, so the request of fields has no body.
        .{
            .draws = &(values(.{1}) ++ // `inner` goes as the body, if it holds a field
                values(.{0}) ++ // no int32_field
                values(.{ 1, 1, minus_one_64, 0 }) ++ // uint64Field: 18446744073709551615
                values(.{ 1, 0, minus_one_32 / 2 + 1 }) ++ // sint32_field: -2147483648
                values(.{ 1, 1, 0, 1 }) ++ // fixed64Field: "0"
                values(.{ 1, 0, minus_one_32 / 2 }) ++ // sfixed32_field: 2147483647
                values(.{ 1, 1, @as(u32, @bitCast(-std.math.inf(f32))) }) ++ // floatField: -Infinity
                values(.{ 1, 0, 1 }) ++ // double_field: 5e-324
                values(.{ 1, 1, 0 }) ++ // boolField: false
                values(.{ 1, 1, 0 }) ++ // stringField: ""
                values(.{ 1, 1 }) ++ [_]Draw{.{ .slice = "" }} ++ values(.{1}) ++ // bytesField: ""
                values(.{ 1, 0, minus_one_32 - 6 }) ++ // color: -7
                values(.{ 0, 0, 0, 0, 0 }) ++ // no optional_int, inner.a, inner.tags, numbers, or unpacked
                values(.{ 1, minus_one_64, 1 }) ++ // node.value: "-1"
                values(.{ 0, 4, 9, 10, 11, 12 })), // name: "%&=+"
            .json = "{\"uint64Field\":18446744073709551615,\"sint32_field\":-2147483648,\"fixed64Field\":\"0\",\"sfixed32_field\":2147483647,\"floatField\":\"-Infinity\",\"double_field\":5e-324,\"boolField\":false,\"stringField\":\"\",\"bytesField\":\"\",\"color\":-7,\"node\":{\"value\":\"-1\"},\"name\":\"%&=+\"}",
            .body_json = "",
        },
        // A body field that holds a list alone, a list with each end of its range, and the
        // oneof's number at its default.
        .{
            .draws = &(values(.{1}) ++ // `inner` goes as the body
                values(.{0}) ** 13 ++ // no field before inner.tags
                values(.{ 1, 3, 5, 6, 7 }) ++ // inner.tags: "\\/\n"
                values(.{ 3, 0, minus_one_32 / 2, minus_one_32 / 2 + 1 }) ++ // numbers: 0, 2147483647, -2147483648
                values(.{ 0, 0 }) ++ // no unpacked or node.value
                values(.{ 1, 0 })), // number: 0
            .json = "{\"inner\":{\"tags\":[\"\\\\/\\u000a\"]},\"numbers\":[0,2147483647,-2147483648],\"number\":0}",
            .body_json = "{\"tags\":[\"\\\\/\\u000a\"]}",
        },
    };
    inline for (seeds) |seed| try expect_seed(seed);
    try testing.fuzz({}, fuzz_same_message, .{ .corpus = &.{
        seed_input(seeds[0]),
        seed_input(seeds[1]),
        seed_input(seeds[2]),
        seed_input(seeds[3]),
    } });
}
