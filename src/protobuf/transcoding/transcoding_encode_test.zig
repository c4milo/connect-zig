//! The tests of an HTTP encode (decision 57; design §8 step 44): a response's body as the
//! message, and as the JSON value of the one field that `HttpRule.response_body` names.
const std = @import("std");
const testing = std.testing;
const proto = @import("../protobuf.zig");
const support = @import("../test_support.zig");
const binary_test = @import("../protobuf_test.zig");
const transcoding_test = @import("transcoding_decode_test.zig");
const All = binary_test.All;
const Inner = binary_test.Inner;
const Node = binary_test.Node;
const Shelf = transcoding_test.Shelf;
const Buffers = transcoding_test.Buffers;

/// Each kind of scalar with explicit presence, which holds no value until one is set.
const Flags = struct {
    enabled: ?bool = null,
    shade: ?binary_test.Color = null,
    ratio: ?f64 = null,
    note: ?[]const u8 = null,
    pub const FieldNumber = enum(u29) { enabled = 1, shade = 2, ratio = 3, note = 4 };
    pub const protobuf: proto.Descriptor = .{ .full_name = "test.Flags", .fields = &.{
        proto.field_of(FieldNumber.enabled, .bool, .{}),
        proto.field_of(FieldNumber.shade, .@"enum", .{}),
        proto.field_of(FieldNumber.ratio, .double, .{}),
        proto.field_of(FieldNumber.note, .string, .{}),
    } };
};

fn encode(comptime T: type, message: *const T, response_body: []const u8, buffers: *Buffers) proto.HttpEncodeError![]const u8 {
    return support.encoder.encode(T, message, &buffers.text, .{ .format = .http, .http = .{ .response_body = response_body }, .any_types = &.{} });
}

fn expect_body(comptime T: type, message: *const T, response_body: []const u8, expected: []const u8) !void {
    var buffers: Buffers = .{};
    try testing.expectEqualStrings(expected, try encode(T, message, response_body, &buffers));
}

test "a response with no response_body is the message in JSON" {
    const tags = [_][]const u8{ "x", "y" };
    try expect_body(Inner, &.{ .a = 7, .tags = .of(&tags) }, "", "{\"a\":7,\"tags\":[\"x\",\"y\"]}");
    try expect_body(Inner, &.{}, "", "{}");
    try expect_body(Shelf, &.{ .stamp = .{ .seconds = 1 } }, "", "{\"stamp\":\"1970-01-01T00:00:01Z\"}");
}

test "a response_body names a scalar field, which is written at its default too" {
    const all: All = .{ .int32_field = -5, .uint64_field = 7, .string_field = "a\"b", .bool_field = true, .color = .green, .bytes_field = &.{ 0, 255 }, .optional_int = 3 };
    try expect_body(All, &all, "int32_field", "-5");
    try expect_body(All, &all, "uint64_field", "\"7\"");
    try expect_body(All, &all, "string_field", "\"a\\\"b\"");
    try expect_body(All, &all, "bool_field", "true");
    try expect_body(All, &all, "color", "\"COLOR_GREEN\"");
    try expect_body(All, &all, "bytes_field", "\"AP8=\"");
    try expect_body(All, &all, "optional_int", "3");
    // A body is one JSON value, so a field with nothing set gives its default.
    const none: All = .{};
    try expect_body(All, &none, "int32_field", "0");
    try expect_body(All, &none, "uint64_field", "\"0\"");
    try expect_body(All, &none, "string_field", "\"\"");
    try expect_body(All, &none, "bool_field", "false");
    try expect_body(All, &none, "color", "\"COLOR_UNSPECIFIED\"");
    try expect_body(All, &none, "bytes_field", "\"\"");
    try expect_body(All, &none, "optional_int", "0");
    try expect_body(All, &none, "double_field", "0");
    // Language guide, "Default Field Values": false, the enum's value 0, zero and the empty string.
    try expect_body(Flags, &.{}, "enabled", "false");
    try expect_body(Flags, &.{}, "shade", "\"COLOR_UNSPECIFIED\"");
    try expect_body(Flags, &.{}, "ratio", "0");
    try expect_body(Flags, &.{}, "note", "\"\"");
    try expect_body(Flags, &.{ .enabled = true, .shade = .red, .ratio = 1.5, .note = "n" }, "enabled", "true");
    try expect_body(Flags, &.{ .enabled = true, .shade = .red, .ratio = 1.5, .note = "n" }, "shade", "\"COLOR_RED\"");
}

test "a response_body names a repeated field or a map, which is written when it is empty too" {
    const tags = [_][]const u8{ "x", "y" };
    const inners = [_]Inner{ .{ .a = 1 }, .{ .tags = .of(&tags) } };
    const all: All = .{ .numbers = .of(&.{ 1, 2 }), .inners = .of(&inners), .counts = .of(&.{.{ .key = "k", .value = 9 }}) };
    try expect_body(All, &all, "numbers", "[1,2]");
    try expect_body(All, &all, "inners", "[{\"a\":1},{\"tags\":[\"x\",\"y\"]}]");
    try expect_body(All, &all, "counts", "{\"k\":9}");
    const none: All = .{};
    try expect_body(All, &none, "numbers", "[]");
    try expect_body(All, &none, "inners", "[]");
    try expect_body(All, &none, "counts", "{}");
    // A decoded message's repeated field is read from its octets.
    var buffers: Buffers = .{};
    const bytes = try support.encoder.encode(All, &all, &buffers.binary, .{ .format = .binary });
    const decoded = try support.decoder.decode(All, bytes, .{ .format = .binary, .storage = null, .storage_usage = null });
    try expect_body(All, &decoded, "numbers", "[1,2]");
    try expect_body(All, &decoded, "counts", "{\"k\":9}");
}

test "a response_body names a message field, which is {} when it is absent" {
    const tags = [_][]const u8{"x"};
    const next: Node = .{ .value = 2 };
    const node: Node = .{ .value = 1, .next = .of(&next) };
    const all: All = .{ .inner = .{ .a = 7, .tags = .of(&tags) }, .node = .of(&node) };
    try expect_body(All, &all, "inner", "{\"a\":7,\"tags\":[\"x\"]}");
    try expect_body(All, &all, "node", "{\"value\":\"1\",\"next\":{\"value\":\"2\"}}");
    const none: All = .{};
    try expect_body(All, &none, "inner", "{}");
    try expect_body(All, &none, "node", "{}");
    // A well-known type takes its own JSON form.
    try expect_body(Shelf, &.{ .stamp = .{ .seconds = 1 }, .count = .{ .value = 4 } }, "stamp", "\"1970-01-01T00:00:01Z\"");
    try expect_body(Shelf, &.{ .count = .{ .value = 4 } }, "count", "4");
    try expect_body(Shelf, &.{}, "count", "0");
    try expect_body(Shelf, &.{}, "stamp", "\"1970-01-01T00:00:00Z\"");
}

test "a response_body names a oneof's member: its value when set, and its default otherwise" {
    const tags = [_][]const u8{"x"};
    try expect_body(All, &.{ .choice = .{ .name = "n" } }, "name", "\"n\"");
    try expect_body(All, &.{ .choice = .{ .number = 4 } }, "number", "4");
    try expect_body(All, &.{ .choice = .{ .sub = .{ .tags = .of(&tags) } } }, "sub", "{\"tags\":[\"x\"]}");
    // Another member is set, or none.
    try expect_body(All, &.{ .choice = .{ .number = 4 } }, "name", "\"\"");
    try expect_body(All, &.{ .choice = .{ .name = "n" } }, "number", "0");
    try expect_body(All, &.{ .choice = .{ .name = "n" } }, "sub", "{}");
    try expect_body(All, &.{}, "name", "\"\"");
    try expect_body(All, &.{}, "sub", "{}");
}

test "a response_body that names no field, or a buffer with no space, fails the encode" {
    var buffers: Buffers = .{};
    const all: All = .{ .string_field = "long enough" };
    // http.proto, HttpRule.response_body: the name of the response field, as its .proto file
    // names it, at the top level of the message.
    try testing.expectError(error.UnknownField, encode(All, &all, "nope", &buffers));
    try testing.expectError(error.UnknownField, encode(All, &all, "stringField", &buffers));
    try testing.expectError(error.UnknownField, encode(All, &all, "inner.a", &buffers));
    try testing.expectError(error.UnknownField, encode(All, &all, "*", &buffers));
    var small: [4]u8 = undefined;
    try testing.expectError(error.NoSpaceLeft, support.encoder.encode(All, &all, &small, .{ .format = .http, .http = .{ .response_body = "string_field" }, .any_types = &.{} }));
}

test "a transcoded response's body reads back as the field it came from" {
    var buffers: Buffers = .{};
    var binary: [256]u8 = undefined;
    var tokens: [64]u8 = undefined;
    const tags = [_][]const u8{ "x", "y" };
    const all: All = .{ .inner = .{ .a = 7, .tags = .of(&tags) } };
    const text = try encode(All, &all, "inner", &buffers);
    const back = try support.decoder.decode(All, text, .{ .format = .http, .http = .{ .binary = &binary, .tokens = &tokens, .body = "inner", .content_type = "", .fields = &.{} }, .storage = null, .storage_usage = null, .any_types = &.{} });
    try testing.expectEqual(@as(i32, 7), back.inner.?.a);
    try testing.expectEqual(@as(usize, 2), try back.inner.?.tags.count());
}
