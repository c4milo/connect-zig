//! The tests of a raw body (decision 57 as amended on 2026-12-08; design §8 step 66): a
//! `google.api.HttpBody` that is a transcoded request's message, or one field of it, and a
//! reply's body. The types are written by hand, as the plugin writes httpbody.proto's.
const std = @import("std");
const testing = std.testing;
const proto = @import("../protobuf.zig");
const support = @import("../test_support.zig");
const transcoding_raw = @import("transcoding_raw.zig");
const transcoding_test = @import("transcoding_decode_test.zig");
const Buffers = transcoding_test.Buffers;
const FieldText = proto.FieldText;

/// `google.api.HttpBody`, as the plugin writes it (`docs/specs/google/api/httpbody.proto`).
pub const HttpBody = struct {
    content_type: []const u8 = "",
    data: []const u8 = "",
    extensions: proto.Repeated(proto.wkt.Any, .message) = .{},
    pub const FieldNumber = enum(u29) { content_type = 1, data = 2, extensions = 3 };
    pub const protobuf: proto.Descriptor = .{ .full_name = "google.api.HttpBody", .fields = &.{
        proto.field_of(FieldNumber.content_type, .string, .{ .json_name = "contentType" }),
        proto.field_of(FieldNumber.data, .bytes, .{}),
        proto.field_of(FieldNumber.extensions, .message, .{}),
    } };
};

/// A request and a reply whose field `cover` holds an `HttpBody`, beside a field of its own.
pub const Cover = struct {
    name: []const u8 = "",
    cover: ?HttpBody = null,
    pub const FieldNumber = enum(u29) { name = 1, cover = 2 };
    pub const protobuf: proto.Descriptor = .{ .full_name = "test.Cover", .fields = &.{
        proto.field_of(FieldNumber.name, .string, .{}),
        proto.field_of(FieldNumber.cover, .message, .{}),
    } };
};

/// The octets of a body that is no JSON and no UTF-8: a PNG's signature, a NUL and 0xff.
const octets = "\x89PNG\r\n\x1a\n\x00\xff";

fn decode(comptime T: type, text: []const u8, body: []const u8, content_type: []const u8, fields: []const FieldText, buffers: *Buffers) proto.JsonDecodeError!T {
    return support.decoder.decode(T, text, .{ .format = .http, .http = .{ .binary = &buffers.binary, .tokens = &buffers.tokens, .body = body, .content_type = content_type, .fields = fields }, .storage = null, .storage_usage = null, .any_types = &.{} });
}

fn encode(comptime T: type, message: *const T, response_body: []const u8, output: []u8) proto.HttpEncodeError![]const u8 {
    return support.encoder.encode(T, message, output, .{ .format = .http, .http = .{ .response_body = response_body }, .any_types = &.{} });
}

test "the body `*` of an HttpBody is its data, raw, under the request's content type" {
    var buffers: Buffers = .{};
    const body = try decode(HttpBody, octets, "*", "image/png", &.{}, &buffers);
    try testing.expectEqualStrings("image/png", body.content_type);
    try testing.expectEqualStrings(octets, body.data);
    // A request with no body and no Content-Type, as vanguard-go v0.6.0 reads it.
    const empty = try decode(HttpBody, "", "*", "", &.{}, &buffers);
    try testing.expectEqualStrings("", empty.content_type);
    try testing.expectEqualStrings("", empty.data);
    // A body of JSON's content type is raw too.
    const json = try decode(HttpBody, "{\"data\":1}", "*", "application/json", &.{}, &buffers);
    try testing.expectEqualStrings("{\"data\":1}", json.data);
}

test "a body that names a field of an HttpBody fills that field raw, and the path fills the rest" {
    var buffers: Buffers = .{};
    const fields = [_]FieldText{.{ .path = "name", .text = "shelves/1/books/dune" }};
    const cover = try decode(Cover, octets, "cover", "image/png", &fields, &buffers);
    try testing.expectEqualStrings("shelves/1/books/dune", cover.name);
    try testing.expectEqualStrings("image/png", cover.cover.?.content_type);
    try testing.expectEqualStrings(octets, cover.cover.?.data);
    // An empty body still sets the field: the message holds a cover with no octets.
    const empty = try decode(Cover, "", "cover", "", &fields, &buffers);
    try testing.expect(empty.cover != null);
    try testing.expectEqualStrings("", empty.cover.?.data);
}

test "a field of the path or the query under a raw body is refused, as vanguard-go refuses it" {
    var buffers: Buffers = .{};
    // The body "*" of an HttpBody sets each field of the message.
    for ([_][]const u8{ "content_type", "contentType", "data", "nope" }) |path| {
        try testing.expectError(error.UnexpectedToken, decode(HttpBody, "x", "*", "", &.{.{ .path = path, .text = "y" }}, &buffers));
    }
    // A field that holds the body sets each field under it.
    for ([_][]const u8{ "cover", "cover.content_type", "cover.data" }) |path| {
        const fields = [_]FieldText{ .{ .path = "name", .text = "n" }, .{ .path = path, .text = "y" } };
        try testing.expectError(error.UnexpectedToken, decode(Cover, "x", "cover", "", &fields, &buffers));
    }
}

test "a body that is no raw HttpBody stays JSON" {
    var buffers: Buffers = .{};
    // The body "*" of a message that holds an HttpBody is the message, in JSON.
    const whole = try decode(Cover, "{\"name\":\"n\",\"cover\":{\"contentType\":\"a/b\",\"data\":\"aGk=\"}}", "*", "image/png", &.{}, &buffers);
    try testing.expectEqualStrings("a/b", whole.cover.?.content_type);
    try testing.expectEqualStrings("hi", whole.cover.?.data);
    // A body that names a field of an HttpBody is that field's JSON value.
    const data = try decode(HttpBody, "\"aGk=\"", "data", "image/png", &.{}, &buffers);
    try testing.expectEqualStrings("hi", data.data);
    try testing.expectEqualStrings("", data.content_type);
}

test "a raw content type that is no UTF-8 is refused, as each string of a message is" {
    var buffers: Buffers = .{};
    try testing.expectError(error.InvalidUtf8, decode(HttpBody, "x", "*", "text/plain; x=\xe9", &.{}, &buffers));
}

/// The octets before a long `data` in the binary encoding: a tag of one octet, and a length of two
/// varint octets.
const data_head_len = 3;

test "a raw body fills the transcoder's buffer, and one octet more is refused" {
    var buffers: Buffers = .{};
    // An empty content type takes no record, as a binary encode writes none.
    const full: [buffers.binary.len - data_head_len]u8 = @splat('x');
    const body = try decode(HttpBody, &full, "*", "", &.{}, &buffers);
    try testing.expectEqual(full.len, body.data.len);
    const long: [full.len + 1]u8 = @splat('x');
    try testing.expectError(error.NoSpaceLeft, decode(HttpBody, &long, "*", "", &.{}, &buffers));
}

test "a reply that is an HttpBody, or whose response_body names one, is its data, raw" {
    var output: [64]u8 = undefined;
    var body: HttpBody = .{ .content_type = "image/png", .data = octets };
    try testing.expectEqualStrings(octets, try encode(HttpBody, &body, "", &output));
    // The extensions are no part of the body: vanguard-go v0.6.0 writes none.
    const extension: [1]proto.wkt.Any = .{.{ .type_url = "type.googleapis.com/google.protobuf.Empty" }};
    body.extensions = .of(&extension);
    try testing.expectEqualStrings(octets, try encode(HttpBody, &body, "", &output));
    const cover: Cover = .{ .name = "n", .cover = .{ .data = "hi" } };
    try testing.expectEqualStrings("hi", try encode(Cover, &cover, "cover", &output));
    // A reply with no cover is a body of no octets.
    try testing.expectEqualStrings("", try encode(Cover, &.{ .name = "n" }, "cover", &output));
    // The whole message is JSON.
    try testing.expectEqualStrings("{\"name\":\"n\",\"cover\":{\"data\":\"aGk=\"}}", try encode(Cover, &cover, "", &output));
    // A response_body that names a field of an HttpBody is that field's JSON value.
    try testing.expectEqualStrings("\"image/png\"", try encode(HttpBody, &.{ .content_type = "image/png" }, "content_type", &output));
}

test "a raw reply longer than the output is refused" {
    var output: [octets.len - 1]u8 = undefined;
    try testing.expectError(error.NoSpaceLeft, encode(HttpBody, &.{ .data = octets }, "", &output));
}

test "the build finds an HttpBody by its full name alone" {
    try testing.expect(transcoding_raw.is_http_body(HttpBody));
    try testing.expect(!transcoding_raw.is_http_body(Cover));
    try testing.expect(transcoding_raw.raw_of(Cover, "cover").?.field == 1);
    try testing.expect(transcoding_raw.raw_of(Cover, "name") == null);
    try testing.expect(transcoding_raw.raw_of(HttpBody, "*").? == .message);
    try testing.expect(transcoding_raw.raw_of(Cover, "*") == null);
}
