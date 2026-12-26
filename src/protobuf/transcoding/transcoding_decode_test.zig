//! The tests of an HTTP decode (decision 57; design §8 step 44): the fields that a path and a
//! query name, the body as the message, as one field and absent, what each refuses, and the
//! binary the transcoder writes, which `decode` accepts whole.
const std = @import("std");
const testing = std.testing;
const fuzz_input = @import("stdx").testing.fuzz_input;
const proto = @import("../protobuf.zig");
const support = @import("../test_support.zig");
const transcoding_decode = @import("transcoding_decode.zig");
const any = @import("../any.zig");
const constants = @import("../constants.zig");
const binary_test = @import("../protobuf_test.zig");
const All = binary_test.All;
const Inner = binary_test.Inner;
const Node = binary_test.Node;
const FieldText = proto.FieldText;
const wkt = proto.wkt;

/// A request whose message field has a JSON name of its own, with each well-known type that a
/// text fills, and one that no text fills.
pub const Shelf = struct {
    book_info: ?Inner = null,
    stamp: ?wkt.Timestamp = null,
    span: ?wkt.Duration = null,
    mask: ?wkt.FieldMask = null,
    count: ?wkt.Int32Value = null,
    label: ?wkt.StringValue = null,
    open: ?wkt.BoolValue = null,
    extra: ?wkt.Struct = null,
    any_value: ?wkt.Value = null,
    pub const FieldNumber = enum(u29) { book_info = 1, stamp = 2, span = 3, mask = 4, count = 5, label = 6, open = 7, extra = 8, any_value = 9 };
    pub const protobuf: proto.Descriptor = .{ .full_name = "test.Shelf", .fields = &.{
        proto.field_of(FieldNumber.book_info, .message, .{ .json_name = "bookInfo" }),
        proto.field_of(FieldNumber.stamp, .message, .{}),
        proto.field_of(FieldNumber.span, .message, .{}),
        proto.field_of(FieldNumber.mask, .message, .{}),
        proto.field_of(FieldNumber.count, .message, .{}),
        proto.field_of(FieldNumber.label, .message, .{}),
        proto.field_of(FieldNumber.open, .message, .{}),
        proto.field_of(FieldNumber.extra, .message, .{}),
        proto.field_of(FieldNumber.any_value, .message, .{}),
    } };
};

/// A list whose elements hold a `Lazy` field, which a decode into storage reads and a decode
/// of one level leaves.
const Tree = struct {
    children: proto.Repeated(Node, .message) = .{},
    pub const FieldNumber = enum(u29) { children = 1 };
    pub const protobuf: proto.Descriptor = .{ .full_name = "test.Tree", .fields = &.{
        proto.field_of(FieldNumber.children, .message, .{}),
    } };
};

const buffer_len = 1024;
const tokens_len = 256;

pub const Buffers = struct {
    text: [buffer_len]u8 = undefined,
    binary: [buffer_len]u8 = undefined,
    tokens: [tokens_len]u8 = undefined,
};

pub fn decode(comptime T: type, text: []const u8, body: []const u8, fields: []const FieldText, buffers: *Buffers) proto.JsonDecodeError!T {
    return support.decoder.decode(T, text, .{ .format = .http, .http = .{ .binary = &buffers.binary, .tokens = &buffers.tokens, .body = body, .content_type = "", .fields = fields }, .storage = null, .storage_usage = null, .any_types = &.{} });
}

/// The elements of a repeated field of strings, joined by ",".
fn joined(field: anytype, buffer: []u8) ![]const u8 {
    var elements = field.iterator();
    var len: usize = 0;
    for (0..buffer.len) |_| {
        const element = try elements.next() orelse break;
        if (len != 0) {
            buffer[len] = ',';
            len += 1;
        }
        @memcpy(buffer[len..][0..element.len], element);
        len += element.len;
    }
    return buffer[0..len];
}

/// The sum of a repeated field of numbers, and its count.
fn sum(field: anytype) !struct { total: i64, count: usize } {
    var elements = field.iterator();
    var total: i64 = 0;
    var count: usize = 0;
    for (0..constants.limits.http_fields_max + 1) |_| {
        const element = try elements.next() orelse break;
        total += element;
        count += 1;
    }
    return .{ .total = total, .count = count };
}

test "a text of the path or the query fills a field of each scalar kind" {
    var buffers: Buffers = .{};
    const all = try decode(All, "", "", &.{
        .{ .path = "int32_field", .text = "-3" },
        .{ .path = "uint64_field", .text = "18446744073709551615" },
        .{ .path = "sint32_field", .text = "-7" },
        .{ .path = "fixed64_field", .text = "9" },
        .{ .path = "sfixed32_field", .text = "-9" },
        .{ .path = "float_field", .text = "1.5" },
        .{ .path = "double_field", .text = "-Infinity" },
        .{ .path = "bool_field", .text = "true" },
        .{ .path = "string_field", .text = "a b/c" },
        .{ .path = "bytes_field", .text = "AP8=" },
        .{ .path = "color", .text = "COLOR_GREEN" },
        .{ .path = "optional_int", .text = "0" },
        .{ .path = "name", .text = "n" },
    }, &buffers);
    try testing.expectEqual(@as(i32, -3), all.int32_field);
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), all.uint64_field);
    try testing.expectEqual(@as(i32, -7), all.sint32_field);
    try testing.expectEqual(@as(u64, 9), all.fixed64_field);
    try testing.expectEqual(@as(i32, -9), all.sfixed32_field);
    try testing.expectEqual(@as(f32, 1.5), all.float_field);
    try testing.expect(std.math.isNegativeInf(all.double_field));
    try testing.expect(all.bool_field);
    try testing.expectEqualStrings("a b/c", all.string_field);
    try testing.expectEqualSlices(u8, &.{ 0, 255 }, all.bytes_field);
    try testing.expectEqual(binary_test.Color.green, all.color);
    try testing.expectEqual(@as(?i32, 0), all.optional_int);
    try testing.expectEqualStrings("n", all.choice.?.name);
    // "JSON Mapping": an enum is its value's name or its number, and a bool "true" or "false".
    const numbered = try decode(All, "", "", &.{ .{ .path = "color", .text = "1" }, .{ .path = "bool_field", .text = "false" } }, &buffers);
    try testing.expectEqual(binary_test.Color.red, numbered.color);
    try testing.expect(!numbered.bool_field);
}

test "a field is named by its .proto name or by its JSON name" {
    var buffers: Buffers = .{};
    try testing.expectEqual(@as(i32, 4), (try decode(All, "", "", &.{.{ .path = "int32Field", .text = "4" }}, &buffers)).int32_field);
    try testing.expectEqual(@as(i32, 5), (try decode(All, "", "", &.{.{ .path = "int32_field", .text = "5" }}, &buffers)).int32_field);
    const shelf = try decode(Shelf, "", "", &.{.{ .path = "bookInfo.a", .text = "6" }}, &buffers);
    try testing.expectEqual(@as(i32, 6), shelf.book_info.?.a);
}

test "a repeated field takes one element from each text that names it" {
    var buffers: Buffers = .{};
    var names: [tokens_len]u8 = undefined;
    const all = try decode(All, "", "", &.{
        .{ .path = "numbers", .text = "1" },
        .{ .path = "unpacked", .text = "10" },
        .{ .path = "inner.tags", .text = "x" },
        .{ .path = "numbers", .text = "2" },
        .{ .path = "unpacked", .text = "20" },
        .{ .path = "inner.tags", .text = "y" },
        .{ .path = "numbers", .text = "4" },
    }, &buffers);
    const numbers = try sum(&all.numbers);
    try testing.expectEqual(@as(usize, 3), numbers.count);
    try testing.expectEqual(@as(i64, 7), numbers.total);
    const unpacked = try sum(&all.unpacked);
    try testing.expectEqual(@as(usize, 2), unpacked.count);
    try testing.expectEqual(@as(i64, 30), unpacked.total);
    try testing.expectEqualStrings("x,y", try joined(&all.inner.?.tags, &names));
}

test "the fields that go through one message field are written as one record of it" {
    var buffers: Buffers = .{};
    var names: [tokens_len]u8 = undefined;
    var encoded: [buffer_len]u8 = undefined;
    // Two records of `inner`, each with a tag, would not merge (decision 6): the decode passes
    // because there is one. The fields are in the order of their numbers, so the binary is the
    // encoder's.
    const fields = [_]FieldText{
        .{ .path = "int32_field", .text = "1" },
        .{ .path = "inner.a", .text = "7" },
        .{ .path = "inner.tags", .text = "x" },
        .{ .path = "unpacked", .text = "3" },
        .{ .path = "inner.tags", .text = "y" },
    };
    const bytes = try transcoding_decode.transcode(All, "", "", "", &fields, &buffers.binary, &buffers.tokens, support.cpu_features, any.types);
    const all = try support.decoder.decode(All, bytes, .{ .format = .binary, .storage = null, .storage_usage = null });
    try testing.expectEqual(@as(i32, 7), all.inner.?.a);
    try testing.expectEqualStrings("x,y", try joined(&all.inner.?.tags, &names));
    const tags = [_][]const u8{ "x", "y" };
    const same: All = .{ .int32_field = 1, .inner = .{ .a = 7, .tags = .of(&tags) }, .unpacked = .of(&.{3}) };
    try testing.expectEqualSlices(u8, try support.encoder.encode(All, &same, &encoded, .{ .format = .binary }), bytes);
    // Either name of the message field leads to the one record.
    const shelf = try decode(Shelf, "", "", &.{
        .{ .path = "book_info.tags", .text = "x" },
        .{ .path = "bookInfo.a", .text = "2" },
        .{ .path = "bookInfo.tags", .text = "y" },
    }, &buffers);
    try testing.expectEqual(@as(i32, 2), shelf.book_info.?.a);
    try testing.expectEqualStrings("x,y", try joined(&shelf.book_info.?.tags, &names));
}

test "a path of several names opens each message on its way once" {
    var buffers: Buffers = .{};
    // A second record of a `Lazy` field does not merge (decision 6), so each occurs once.
    const node = try decode(Node, "", "", &.{
        .{ .path = "next.value", .text = "5" },
        .{ .path = "value", .text = "4" },
        .{ .path = "next.next.value", .text = "6" },
        .{ .path = "next.next.next.value", .text = "7" },
    }, &buffers);
    try testing.expectEqual(@as(i64, 4), node.value);
    const second = (try node.next.get()).?;
    try testing.expectEqual(@as(i64, 5), second.value);
    const third = (try second.next.get()).?;
    try testing.expectEqual(@as(i64, 6), third.value);
    try testing.expectEqual(@as(i64, 7), (try third.next.get()).?.value);
}

test "the body is the message, and a field of the path or the query wins over the body's" {
    var buffers: Buffers = .{};
    const all = try decode(All, "{\"stringField\":\"a\",\"inner\":{\"a\":1},\"int32Field\":1}", "*", &.{
        .{ .path = "int32_field", .text = "5" },
        .{ .path = "uint64_field", .text = "2" },
    }, &buffers);
    try testing.expectEqualStrings("a", all.string_field);
    try testing.expectEqual(@as(i32, 1), all.inner.?.a);
    try testing.expectEqual(@as(i32, 5), all.int32_field);
    try testing.expectEqual(@as(u64, 2), all.uint64_field);
    // A field under a message that the body set is a second record of it, which merges.
    const merged = try decode(All, "{\"inner\":{\"tags\":[\"x\"]}}", "*", &.{.{ .path = "inner.a", .text = "3" }}, &buffers);
    try testing.expectEqual(@as(i32, 3), merged.inner.?.a);
    try testing.expectEqual(@as(usize, 1), try merged.inner.?.tags.count());
    // RFC 8259 §2: a JSON text is one value, so a body of none, or of two, is refused.
    try testing.expectError(error.Truncated, decode(All, "", "*", &.{}, &buffers));
    try testing.expectError(error.UnexpectedToken, decode(All, "[]", "*", &.{}, &buffers));
    try testing.expect(std.meta.isError(decode(All, "{} {}", "*", &.{}, &buffers)));
}

test "the body is one field of the message, with the fields under it in its record" {
    var buffers: Buffers = .{};
    var names: [tokens_len]u8 = undefined;
    const all = try decode(All, "{\"a\":1,\"tags\":[\"x\"]}", "inner", &.{
        .{ .path = "inner.tags", .text = "y" },
        .{ .path = "int32_field", .text = "2" },
        .{ .path = "inner.a", .text = "3" },
    }, &buffers);
    try testing.expectEqual(@as(i32, 3), all.inner.?.a);
    try testing.expectEqualStrings("x,y", try joined(&all.inner.?.tags, &names));
    try testing.expectEqual(@as(i32, 2), all.int32_field);
    // Either name of the body's field names what lies under it.
    const shelf = try decode(Shelf, "{\"tags\":[\"x\"]}", "book_info", &.{.{ .path = "bookInfo.tags", .text = "y" }}, &buffers);
    try testing.expectEqualStrings("x,y", try joined(&shelf.book_info.?.tags, &names));
    // A field that is no message: its JSON value, with the array of a repeated one.
    const listed = try decode(All, "[1,2]", "numbers", &.{.{ .path = "numbers", .text = "4" }}, &buffers);
    try testing.expectEqual(@as(i64, 7), (try sum(&listed.numbers)).total);
    try testing.expectEqualStrings("x", (try decode(All, "\"x\"", "string_field", &.{}, &buffers)).string_field);
    // A oneof's member is a field as any other.
    const chosen = try decode(All, "{\"tags\":[\"s\"]}", "sub", &.{.{ .path = "sub.a", .text = "8" }}, &buffers);
    try testing.expectEqual(@as(i32, 8), chosen.choice.?.sub.a);
    try testing.expectEqualStrings("s", try joined(&chosen.choice.?.sub.tags, &names));
}

test "a body field's null, a body where the rule has none, and a name of no field" {
    var buffers: Buffers = .{};
    // "JSON Mapping": null is a scalar field's default, and no message.
    try testing.expectEqualStrings("", (try decode(All, "null", "string_field", &.{}, &buffers)).string_field);
    try testing.expectError(error.UnexpectedToken, decode(All, "null", "inner", &.{}, &buffers));
    // http.proto, HttpRule.body: omitted for not having any HTTP request body.
    try testing.expectEqual(@as(i32, 1), (try decode(All, "", "", &.{.{ .path = "int32_field", .text = "1" }}, &buffers)).int32_field);
    try testing.expectError(error.UnexpectedToken, decode(All, "{}", "", &.{}, &buffers));
    try testing.expectError(error.UnexpectedToken, decode(All, " ", "", &.{}, &buffers));
    // http.proto, HttpRule.body: the name of the request field, as its .proto file names it.
    try testing.expectError(error.UnknownField, decode(All, "1", "nope", &.{}, &buffers));
    try testing.expectError(error.UnknownField, decode(All, "1", "int32Field", &.{}, &buffers));
    try testing.expectError(error.UnknownField, decode(All, "{}", "inner.a", &.{}, &buffers));
}

test "a text that names no field, or a field that no text fills, is refused" {
    var buffers: Buffers = .{};
    const unknown = [_][]const u8{ "nope", "", "inner.", ".a", "inner..a", "inner.nope" };
    for (unknown) |path| try testing.expectError(error.UnknownField, decode(All, "", "", &.{.{ .path = path, .text = "1" }}, &buffers));
    // http.proto, "Rules for HTTP mapping": each name before a path's last is a message field.
    // "Special notes": a repeated message field has no parameter.
    const through = [_][]const u8{ "int32_field.a", "inners.a", "counts.key", "numbers.a" };
    for (through) |path| try testing.expectError(error.UnknownField, decode(All, "", "", &.{.{ .path = path, .text = "1" }}, &buffers));
    // A message, a list of messages and a map have no text.
    const no_text = [_][]const u8{ "inner", "inners", "counts", "node", "sub" };
    for (no_text) |path| try testing.expectError(error.UnexpectedToken, decode(All, "", "", &.{.{ .path = path, .text = "{}" }}, &buffers));
    try testing.expectError(error.UnexpectedToken, decode(Shelf, "", "", &.{.{ .path = "extra", .text = "{}" }}, &buffers));
    // A Value is any JSON value, a string too, and no text fills it.
    try testing.expectError(error.UnexpectedToken, decode(Shelf, "", "", &.{.{ .path = "any_value", .text = "x" }}, &buffers));
    // The body's own field as a text is a message with a text, beside the body or without it.
    try testing.expectError(error.UnexpectedToken, decode(All, "{}", "inner", &.{.{ .path = "inner", .text = "x" }}, &buffers));
}

test "a text that is not its field's value is refused" {
    var buffers: Buffers = .{};
    const Case = struct { path: []const u8, text: []const u8, failure: anyerror };
    const cases = [_]Case{
        .{ .path = "bool_field", .text = "1", .failure = error.UnexpectedToken },
        .{ .path = "bool_field", .text = "TRUE", .failure = error.UnexpectedToken },
        .{ .path = "bool_field", .text = "", .failure = error.UnexpectedToken },
        .{ .path = "int32_field", .text = "x", .failure = error.InvalidNumber },
        .{ .path = "int32_field", .text = "", .failure = error.InvalidNumber },
        .{ .path = "int32_field", .text = "2147483648", .failure = error.NumberOutOfRange },
        .{ .path = "uint64_field", .text = "-1", .failure = error.NumberOutOfRange },
        .{ .path = "color", .text = "COLOR_PURPLE", .failure = error.InvalidEnum },
        .{ .path = "color", .text = "", .failure = error.InvalidEnum },
        .{ .path = "color", .text = "-x", .failure = error.InvalidNumber },
        .{ .path = "bytes_field", .text = "!", .failure = error.InvalidBase64 },
        // Language guide, "Scalar Value Types": a string must always contain UTF-8.
        .{ .path = "string_field", .text = "\xff", .failure = error.InvalidUtf8 },
        .{ .path = "name", .text = "a\xc3", .failure = error.InvalidUtf8 },
        .{ .path = "inner.tags", .text = "\x80", .failure = error.InvalidUtf8 },
    };
    for (cases) |case| try testing.expectError(case.failure, decode(All, "", "", &.{.{ .path = case.path, .text = case.text }}, &buffers));
    try testing.expectError(error.InvalidUtf8, decode(Shelf, "", "", &.{.{ .path = "label", .text = "\xff" }}, &buffers));
    // Bytes are any octets, so their text is base64 alone.
    try testing.expectEqualSlices(u8, &.{0xff}, (try decode(All, "", "", &.{.{ .path = "bytes_field", .text = "/w==" }}, &buffers)).bytes_field);
}

test "a field that is not repeated takes one text, under either of its names" {
    var buffers: Buffers = .{};
    const twice = [_][2][]const u8{
        .{ "int32_field", "int32_field" },
        .{ "int32_field", "int32Field" },
        .{ "inner.a", "inner.a" },
        .{ "name", "name" },
    };
    for (twice) |paths| {
        const fields = [_]FieldText{ .{ .path = paths[0], .text = "1" }, .{ .path = "uint64_field", .text = "2" }, .{ .path = paths[1], .text = "1" } };
        try testing.expectError(error.UnexpectedToken, decode(All, "", "", &fields, &buffers));
        // Each alone is taken.
        _ = try decode(All, "", "", fields[0..2], &buffers);
        _ = try decode(All, "", "", fields[1..], &buffers);
    }
    try testing.expectError(error.UnexpectedToken, decode(Shelf, "", "", &.{ .{ .path = "book_info.a", .text = "1" }, .{ .path = "bookInfo.a", .text = "1" } }, &buffers));
    // The same name under two messages names two fields.
    const node = try decode(Node, "", "", &.{ .{ .path = "value", .text = "1" }, .{ .path = "next.value", .text = "2" } }, &buffers);
    try testing.expectEqual(@as(i64, 2), (try node.next.get()).?.value);
}

test "a well-known type that JSON writes as one scalar takes that scalar's text" {
    var buffers: Buffers = .{};
    const shelf = try decode(Shelf, "", "", &.{
        .{ .path = "stamp", .text = "1972-01-01T10:00:20.021Z" },
        .{ .path = "span", .text = "-1.5s" },
        .{ .path = "mask", .text = "user.displayName,photo" },
        .{ .path = "count", .text = "-5" },
        .{ .path = "label", .text = "hi" },
        .{ .path = "open", .text = "true" },
    }, &buffers);
    try testing.expectEqual(@as(i32, 21_000_000), shelf.stamp.?.nanos);
    try testing.expectEqual(@as(i64, -1), shelf.span.?.seconds);
    var paths = shelf.mask.?.paths.iterator();
    try testing.expectEqualStrings("user.display_name", (try paths.next()).?);
    try testing.expectEqualStrings("photo", (try paths.next()).?);
    try testing.expectEqual(@as(i32, -5), shelf.count.?.value);
    try testing.expectEqualStrings("hi", shelf.label.?.value);
    try testing.expect(shelf.open.?.value);
    try testing.expectError(error.InvalidTimestamp, decode(Shelf, "", "", &.{.{ .path = "stamp", .text = "yesterday" }}, &buffers));
    try testing.expectError(error.UnexpectedToken, decode(Shelf, "", "", &.{.{ .path = "open", .text = "yes" }}, &buffers));
}

test "a decode takes the most fields and the deepest path the limits allow, and no more" {
    var buffers: Buffers = .{};
    var fields: [constants.limits.http_fields_max]FieldText = @splat(.{ .path = "numbers", .text = "1" });
    fields[fields.len - 1] = .{ .path = "unpacked", .text = "5" };
    const all = try decode(All, "", "", &fields, &buffers);
    try testing.expectEqual(@as(usize, fields.len - 1), (try sum(&all.numbers)).count);
    try testing.expectEqual(@as(i64, 5), (try sum(&all.unpacked)).total);
    // Each name but the last opens a message, and the root is one too.
    const deepest = "next." ** (constants.limits.json_depth_max - 1) ++ "value";
    _ = try transcoding_decode.transcode(Node, "", "", "", &.{.{ .path = deepest, .text = "1" }}, &buffers.binary, &buffers.tokens, support.cpu_features, any.types);
    try testing.expectError(error.DepthExceeded, decode(Node, "", "", &.{.{ .path = "next." ++ deepest, .text = "1" }}, &buffers));
    // A binary buffer with no space for the fields fails with no write past it.
    var small: [2]u8 = undefined;
    try testing.expectError(error.NoSpaceLeft, transcoding_decode.transcode(All, "", "", "", fields[0..2], &small, &buffers.tokens, support.cpu_features, any.types));
}

test "an HTTP decode reads its repeated fields into storage, and reports what it took" {
    var buffers: Buffers = .{};
    var storage: [buffer_len]u8 align(@alignOf(u64)) = undefined;
    var usage: proto.StorageUsage = .{};
    const fields = [_]FieldText{ .{ .path = "numbers", .text = "1" }, .{ .path = "numbers", .text = "2" } };
    const http = .{ .binary = &buffers.binary, .tokens = &buffers.tokens, .body = "numbers", .content_type = "", .fields = @as([]const FieldText, &fields) };
    const stored = try support.decoder.decode(All, "[7]", .{ .format = .http, .http = http, .storage = &storage, .storage_usage = null, .any_types = &.{} });
    try testing.expectEqualSlices(i32, &.{ 7, 1, 2 }, stored.numbers.items);
    const reported = try support.decoder.decode(All, "[7]", .{ .format = .http, .http = http, .storage = &storage, .storage_usage = &usage, .any_types = &.{} });
    try testing.expectEqualSlices(i32, &.{ 7, 1, 2 }, reported.numbers.items);
    try testing.expectEqual(@as(usize, 3 * @sizeOf(i32)), usage.octets);
    try testing.expect(!usage.short);
    // Storage for two of the three numbers.
    _ = try support.decoder.decode(All, "[7]", .{ .format = .http, .http = http, .storage = storage[0 .. 2 * @sizeOf(i32)], .storage_usage = &usage, .any_types = &.{} });
    try testing.expect(usage.short);
}

test "a request the stored decode refuses below its top is decoded as with no storage" {
    // A list element's `Lazy` field that the body names twice: a decode with no storage leaves it
    // for the read of the element to refuse, and one with storage gives the same message.
    const twice = "{\"children\":[{\"next\":{\"value\":\"1\"},\"next\":{\"value\":\"2\"}}]}";
    var buffers: Buffers = .{};
    var storage: [buffer_len]u8 align(@alignOf(u64)) = undefined;
    const http = .{ .binary = &buffers.binary, .tokens = &buffers.tokens, .body = "*", .content_type = "", .fields = @as([]const FieldText, &.{}) };
    _ = try decode(Tree, twice, "*", &.{}, &buffers);
    const stored = try support.decoder.decode(Tree, twice, .{ .format = .http, .http = http, .storage = &storage, .storage_usage = null, .any_types = &.{} });
    try testing.expectEqual(@as(usize, 0), stored.children.items.len);
    var usage: proto.StorageUsage = .{ .octets = 1, .short = true };
    _ = try support.decoder.decode(Tree, twice, .{ .format = .http, .http = http, .storage = &storage, .storage_usage = &usage, .any_types = &.{} });
    try testing.expectEqual(proto.StorageUsage{}, usage);
}

/// The requests the invariant below reads: each kind of field, nested messages, a body that is
/// a field, and a recursive chain.
const Request = struct { text: []const u8, body: []const u8, fields: []const FieldText };
const requests = [_]Request{
    .{ .text = "{\"stringField\":\"x\",\"inner\":{\"a\":7,\"tags\":[\"x\"]},\"counts\":{\"k\":9}}", .body = "*", .fields = &.{ .{ .path = "int32_field", .text = "1" }, .{ .path = "numbers", .text = "2" } } },
    .{ .text = "{\"a\":1,\"tags\":[\"x\"]}", .body = "inner", .fields = &.{ .{ .path = "inner.tags", .text = "y" }, .{ .path = "color", .text = "COLOR_RED" } } },
    .{ .text = "", .body = "", .fields = &.{ .{ .path = "node.next.value", .text = "3" }, .{ .path = "node.value", .text = "2" }, .{ .path = "bytes_field", .text = "AP8=" } } },
    .{ .text = "[{\"a\":1},{\"tags\":[\"z\"]}]", .body = "inners", .fields = &.{.{ .path = "sub.tags", .text = "s" }} },
};

/// Requires what the transcoder writes for a request to pass `decode` whole, nested payloads
/// checked: an HTTP decode decodes it one level, as a JSON decode does (decision 9). A request
/// it refuses writes nothing. A field under a message that the body also set is a second
/// record of it, which may not merge (decision 6).
fn check_transcoded(comptime T: type, request: Request) !void {
    var buffers: Buffers = .{};
    const bytes = transcoding_decode.transcode(T, request.text, request.body, "", request.fields, &buffers.binary, &buffers.tokens, support.cpu_features, any.types) catch return;
    _ = support.decoder.decode(T, bytes, .{ .format = .binary, .storage = null, .storage_usage = null }) catch |failure| switch (failure) {
        error.MergeUnsupported => return,
        else => return failure,
    };
}

test "the transcoder writes binary that decode accepts whole, so an HTTP decode checks it once" {
    for (requests) |request| try check_transcoded(All, request);
}

/// The fields a fuzzed request draws from: each kind, valid and not.
const drawn = [_]FieldText{
    .{ .path = "int32_field", .text = "1" },     .{ .path = "inner.tags", .text = "x" }, .{ .path = "inner.a", .text = "2" },
    .{ .path = "string_field", .text = "\xff" }, .{ .path = "numbers", .text = "3" },    .{ .path = "node.next.value", .text = "4" },
    .{ .path = "sub.tags", .text = "y" },        .{ .path = "name", .text = "n" },       .{ .path = "counts", .text = "{}" },
    .{ .path = "bytes_field", .text = "AP8" },   .{ .path = "color", .text = "2" },      .{ .path = "inner", .text = "" },
};
const bodies = [_][]const u8{ "*", "", "inner", "numbers", "inners", "string_field", "node", "nope" };

fn fuzz_transcoded(_: void, smith: *testing.Smith) anyerror!void {
    var input: [buffer_len]u8 = @splat(0);
    const len = smith.slice(&input);
    var fields: [drawn.len]FieldText = undefined;
    var count: usize = 0;
    for (drawn) |field| {
        if (!smith.value(bool)) continue;
        fields[count] = field;
        count += 1;
    }
    try check_transcoded(All, .{ .text = input[0..len], .body = bodies[smith.index(bodies.len)], .fields = fields[0..count] });
}

test "fuzz: the transcoder writes binary that decode accepts whole, on any request" {
    const texts = [_][]const u8{ requests[0].text, requests[1].text, requests[3].text, "[1,2]", "\"x\"" };
    try testing.fuzz({}, fuzz_transcoded, .{ .corpus = fuzz_input.slices(&texts) });
}

test "a path variable names a singular field that a text fills, under messages alone" {
    const Refusal = proto.FieldTextRefusal;
    const refusal_of = proto.field_text_refusal;
    try testing.expectEqual(@as(?Refusal, null), comptime refusal_of(All, "string_field"));
    try testing.expectEqual(@as(?Refusal, null), comptime refusal_of(All, "inner.a"));
    // A member of a oneof, and a well-known type that JSON writes as one string.
    try testing.expectEqual(@as(?Refusal, null), comptime refusal_of(All, "sub.a"));
    try testing.expectEqual(@as(?Refusal, null), comptime refusal_of(Shelf, "stamp"));
    try testing.expectEqual(@as(?Refusal, .unknown), comptime refusal_of(All, "missing"));
    try testing.expectEqual(@as(?Refusal, .unknown), comptime refusal_of(All, "inner.missing"));
    // A template names a field as the .proto file does, so a JSON name is no name.
    try testing.expectEqual(@as(?Refusal, .unknown), comptime refusal_of(Shelf, "bookInfo.a"));
    try testing.expectEqual(@as(?Refusal, .not_message), comptime refusal_of(All, "string_field.a"));
    try testing.expectEqual(@as(?Refusal, .not_message), comptime refusal_of(All, "inners.a"));
    // http.proto, "Special notes": no repeated field, no map, and no message but a text's.
    try testing.expectEqual(@as(?Refusal, .repeated), comptime refusal_of(All, "numbers"));
    try testing.expectEqual(@as(?Refusal, .repeated), comptime refusal_of(All, "inner.tags"));
    try testing.expectEqual(@as(?Refusal, .repeated), comptime refusal_of(All, "counts"));
    try testing.expectEqual(@as(?Refusal, .no_text), comptime refusal_of(All, "inner"));
    try testing.expectEqual(@as(?Refusal, .no_text), comptime refusal_of(Shelf, "extra"));
}
