//! The forms of a rule's body and of a query that the tests of step 44 did not hold (decision
//! 57; design §8 step 51): a body that names a map or a well-known type, and a query that names
//! two members of one oneof. `docs/transcoding.md` lists each form a rule can take, with its test.
const std = @import("std");
const testing = std.testing;
const proto = @import("../protobuf.zig");
const binary_test = @import("../protobuf_test.zig");
const transcoding_test = @import("transcoding_decode_test.zig");
const All = binary_test.All;
const Shelf = transcoding_test.Shelf;
const Buffers = transcoding_test.Buffers;
const decode = transcoding_test.decode;

test "a body that names a map is a JSON object, and a field of the query fills another field" {
    var buffers: Buffers = .{};
    // http.proto, HttpRule.body: the name of the request field whose value is the body.
    const all = try decode(All, "{\"k\":3,\"j\":4}", "counts", &.{.{ .path = "int32_field", .text = "2" }}, &buffers);
    try testing.expectEqual(@as(?i32, 3), try proto.map_get(@TypeOf(all.counts), &all.counts, "k"));
    try testing.expectEqual(@as(?i32, 4), try proto.map_get(@TypeOf(all.counts), &all.counts, "j"));
    try testing.expectEqual(@as(i32, 2), all.int32_field);
    // "JSON Mapping": a map is an object.
    try testing.expectError(error.UnexpectedToken, decode(All, "[]", "counts", &.{}, &buffers));
    // http.proto, "Special notes": a map has no text, so a field of the query cannot add to it.
    try testing.expectError(error.UnexpectedToken, decode(All, "{}", "counts", &.{.{ .path = "counts", .text = "x" }}, &buffers));
}

test "a body that names a well-known type is that type's JSON" {
    var buffers: Buffers = .{};
    try testing.expectEqual(@as(i64, 1), (try decode(Shelf, "\"1970-01-01T00:00:01Z\"", "stamp", &.{}, &buffers)).stamp.?.seconds);
    try testing.expectEqual(@as(i32, 5), (try decode(Shelf, "5", "count", &.{}, &buffers)).count.?.value);
    const extra = try decode(Shelf, "{\"a\":[1,\"b\"],\"c\":null}", "extra", &.{}, &buffers);
    try testing.expectEqual(@as(usize, 2), try extra.extra.?.fields.count());
    // A Value is any JSON value: a body of a string fills it, where a text does not.
    const value = try decode(Shelf, "\"x\"", "any_value", &.{}, &buffers);
    try testing.expectEqualStrings("x", value.any_value.?.kind.?.string_value);
    // "JSON Mapping": a Timestamp is a string, and a wrapper is its value.
    try testing.expectError(error.UnexpectedToken, decode(Shelf, "1", "stamp", &.{}, &buffers));
    try testing.expectError(error.UnexpectedToken, decode(Shelf, "{\"value\":5}", "count", &.{}, &buffers));
}

test "a query that names two members of one oneof keeps the last, as a JSON object does" {
    var buffers: Buffers = .{};
    // Protobuf's conformance suite, "OneofFieldDuplicate", accepts the last member or a parse
    // failure for an object that holds two members of one oneof. connect-zig's JSON reader keeps
    // the last. The texts of a query are written in their order, so the last wins here too.
    const number = try decode(All, "", "", &.{ .{ .path = "name", .text = "a" }, .{ .path = "number", .text = "1" } }, &buffers);
    try testing.expectEqual(@as(i32, 1), number.choice.?.number);
    const name = try decode(All, "", "", &.{ .{ .path = "number", .text = "1" }, .{ .path = "name", .text = "a" } }, &buffers);
    try testing.expectEqualStrings("a", name.choice.?.name);
    // A message member's record goes at its first text, in the same order.
    const sub = try decode(All, "", "", &.{ .{ .path = "number", .text = "1" }, .{ .path = "sub.a", .text = "2" } }, &buffers);
    try testing.expectEqual(@as(i32, 2), sub.choice.?.sub.a);
    const scalar = try decode(All, "", "", &.{ .{ .path = "sub.a", .text = "2" }, .{ .path = "number", .text = "1" } }, &buffers);
    try testing.expectEqual(@as(i32, 1), scalar.choice.?.number);
    // The query's member wins over the body's, as each field of the query does.
    const mixed = try decode(All, "{\"name\":\"a\"}", "*", &.{.{ .path = "number", .text = "1" }}, &buffers);
    try testing.expectEqual(@as(i32, 1), mixed.choice.?.number);
}
