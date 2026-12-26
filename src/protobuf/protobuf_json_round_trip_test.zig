//! A JSON round trip of a message of every kind and every well-known type, on any text ("JSON
//! Mapping"). A text that decodes writes JSON that decodes and writes the same text again. The
//! message it decodes to, written as binary and read back, writes that text too. The fuzz
//! property takes any text, and a test takes a message of every kind cut at each length.
const std = @import("std");
const testing = std.testing;
const fuzz_input = @import("stdx").testing.fuzz_input;
const proto = @import("protobuf.zig");
const support = @import("test_support.zig");
const All = @import("protobuf_test.zig").All;
const wkt = proto.wkt;

/// The longest text a check decodes.
const text_len_max = 1024;
/// Memory for what a check writes: an escape writes up to six octets for one.
const written_len_max = 8192;
const tokens_len_max = 1024;

/// An `All`, and a field of each well-known type.
const Every = struct {
    all: ?All = null,
    stamp: ?wkt.Timestamp = null,
    span: ?wkt.Duration = null,
    mask: ?wkt.FieldMask = null,
    empty: ?wkt.Empty = null,
    body: ?wkt.Struct = null,
    value: ?wkt.Value = null,
    list: ?wkt.ListValue = null,
    any: ?wkt.Any = null,
    double_value: ?wkt.DoubleValue = null,
    float_value: ?wkt.FloatValue = null,
    int64_value: ?wkt.Int64Value = null,
    uint64_value: ?wkt.UInt64Value = null,
    int32_value: ?wkt.Int32Value = null,
    uint32_value: ?wkt.UInt32Value = null,
    bool_value: ?wkt.BoolValue = null,
    string_value: ?wkt.StringValue = null,
    bytes_value: ?wkt.BytesValue = null,
    pub const FieldNumber = enum(u29) { all = 1, stamp = 2, span = 3, mask = 4, empty = 5, body = 6, value = 7, list = 8, any = 9, double_value = 10, float_value = 11, int64_value = 12, uint64_value = 13, int32_value = 14, uint32_value = 15, bool_value = 16, string_value = 17, bytes_value = 18 };
    pub const protobuf: proto.Descriptor = .{ .full_name = "test.JsonEvery", .fields = &.{
        proto.field_of(FieldNumber.all, .message, .{}),
        proto.field_of(FieldNumber.stamp, .message, .{}),
        proto.field_of(FieldNumber.span, .message, .{}),
        proto.field_of(FieldNumber.mask, .message, .{}),
        proto.field_of(FieldNumber.empty, .message, .{}),
        proto.field_of(FieldNumber.body, .message, .{}),
        proto.field_of(FieldNumber.value, .message, .{}),
        proto.field_of(FieldNumber.list, .message, .{}),
        proto.field_of(FieldNumber.any, .message, .{}),
        proto.field_of(FieldNumber.double_value, .message, .{ .json_name = "doubleValue" }),
        proto.field_of(FieldNumber.float_value, .message, .{ .json_name = "floatValue" }),
        proto.field_of(FieldNumber.int64_value, .message, .{ .json_name = "int64Value" }),
        proto.field_of(FieldNumber.uint64_value, .message, .{ .json_name = "uint64Value" }),
        proto.field_of(FieldNumber.int32_value, .message, .{ .json_name = "int32Value" }),
        proto.field_of(FieldNumber.uint32_value, .message, .{ .json_name = "uint32Value" }),
        proto.field_of(FieldNumber.bool_value, .message, .{ .json_name = "boolValue" }),
        proto.field_of(FieldNumber.string_value, .message, .{ .json_name = "stringValue" }),
        proto.field_of(FieldNumber.bytes_value, .message, .{ .json_name = "bytesValue" }),
    } };
};

/// The types an Any in the message may name besides the well-known types.
const any_types: []const type = &.{ All, Every };

/// Where one decode and its writes live.
const Memory = struct {
    binary: [written_len_max]u8 = @splat(0),
    tokens: [tokens_len_max]u8 = @splat(0),
    written: [written_len_max]u8 = @splat(0),
};

fn decode_json(text: []const u8, memory: *Memory) proto.JsonDecodeError!Every {
    return support.decoder.decode(Every, text, .{ .format = .json, .json = .{ .binary = &memory.binary, .tokens = &memory.tokens }, .storage = null, .storage_usage = null, .any_types = any_types });
}

fn encode_json(message: *const Every, memory: *Memory) proto.JsonEncodeError![]const u8 {
    return support.encoder.encode(Every, message, &memory.written, .{ .format = .json, .any_types = any_types });
}

/// Requires a decode of `text` to round-trip, as the file's header says.
fn check(text: []const u8) !void {
    var first: Memory = .{};
    const message = decode_json(text, &first) catch return;
    const written = try encode_json(&message, &first);
    var second: Memory = .{};
    try testing.expectEqualStrings(written, try encode_json(&try decode_json(written, &second), &second));
    var binary: [written_len_max]u8 = @splat(0);
    const encoded = try support.encoder.encode(Every, &message, &binary, .{ .format = .binary });
    const from_binary = try support.decoder.decode(Every, encoded, .{ .format = .binary, .storage = null, .storage_usage = null });
    var third: Memory = .{};
    try testing.expectEqualStrings(written, try encode_json(&from_binary, &third));
}

const every_text =
    \\{"all":{"int32Field":-5,"uint64Field":"18446744073709551615","sint32Field":-300,
    \\"fixed64Field":"72623859790382856","sfixed32Field":-2,"floatField":1.5,"doubleField":"-Infinity",
    \\"boolField":true,"stringField":"h\u00e9llo \ud83d\ude00","bytesField":"AP8=","color":"COLOR_GREEN",
    \\"optionalInt":0,"inner":{"a":7,"tags":["x","y"]},"numbers":[1,-1,300],"unpacked":[4,5],
    \\"inners":[{"a":1},{}],"counts":{"k":1,"j":9},"sub":{"a":3},"node":{"value":"2","next":{}}},
    \\"stamp":"1972-01-01T10:00:20.021Z","span":"-1.500s","mask":"a.bC,d","empty":{},
    \\"body":{"a":[1,"x",true,null,{"b":{}},[]],"c":-2.5},"value":null,"list":[{},[[]],0,false],
    \\"any":{"@type":"type.googleapis.com/google.protobuf.Duration","value":"1.500s"},
    \\"doubleValue":"NaN","floatValue":0.25,"int64Value":"-9","uint64Value":"9","int32Value":-1,
    \\"uint32Value":4294967295,"boolValue":false,"stringValue":"","bytesValue":"-_8"}
;

test "a message of every kind and every well-known type round-trips, whole and cut at each length" {
    var whole: Memory = .{};
    _ = try decode_json(every_text, &whole);
    for (0..every_text.len + 1) |len| try check(every_text[0..len]);
}

fn fuzz_one(_: void, smith: *testing.Smith) anyerror!void {
    var input: [text_len_max]u8 = @splat(0);
    try check(input[0..smith.slice(&input)]);
}

test "fuzz: a JSON text that decodes writes JSON that writes the same text, and so does its binary" {
    try testing.fuzz({}, fuzz_one, .{ .corpus = fuzz_input.slices(&.{
        every_text,
        "{\"any\":{\"@type\":\"type.googleapis.com/test.JsonEvery\",\"span\":\"1s\",\"any\":{\"@type\":\"type.googleapis.com/google.protobuf.Empty\",\"value\":{}}}}",
        "{\"value\":{\"a\":[null,{\"b\":1e10}]},\"list\":[]}",
        "{\"all\":{\"doubleField\":1e-320,\"floatField\":3.4028235e38}}",
    }) });
}
