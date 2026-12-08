//! The tests of a raw body over colibri's router (decision 57 as amended on 2026-12-08; design §8
//! step 66): a request whose body is a `google.api.HttpBody`, or one field of it, takes each
//! content type, and a reply whose body is one goes out under its `content_type`. The types are
//! written by hand, as the plugin writes httpbody.proto's.
const std = @import("std");
const testing = std.testing;
const connect = @import("connect");
const proto = @import("protobuf");
const server = @import("colibri").server;
const rpc = @import("../connect_colibri.zig");
const support = @import("transcoding_test_support.zig");
const transcoding_raw = @import("transcoding_raw.zig");
const App = support.App;
const Call = support.Call;

/// `google.api.HttpBody`, as the plugin writes it (`docs/specs/google/api/httpbody.proto`).
const HttpBody = struct {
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

/// A book's cover: the request of GetCover and UpdateCover, and the reply of UpdateCover.
const Cover = struct {
    name: []const u8 = "",
    cover: ?HttpBody = null,
    pub const FieldNumber = enum(u29) { name = 1, cover = 2 };
    pub const protobuf: proto.Descriptor = .{ .full_name = "test.Cover", .fields = &.{
        proto.field_of(FieldNumber.name, .string, .{}),
        proto.field_of(FieldNumber.cover, .message, .{}),
    } };
};

/// What CheckCover read, in a reply of JSON.
const CoverCheck = struct {
    content_type: []const u8 = "",
    data: []const u8 = "",
    pub const FieldNumber = enum(u29) { content_type = 1, data = 2 };
    pub const protobuf: proto.Descriptor = .{ .full_name = "test.CoverCheck", .fields = &.{
        proto.field_of(FieldNumber.content_type, .string, .{ .json_name = "contentType" }),
        proto.field_of(FieldNumber.data, .bytes, .{}),
    } };
};

const cover_path = "/v1/{name=books/*}/cover";

const get_cover: connect.Method = .{ .service = "test.Covers", .name = "GetCover", .Request = Cover, .Response = HttpBody, .stream_type = .unary, .http = &.{
    .{ .method = "GET", .path = cover_path },
} };
const update_cover: connect.Method = .{ .service = "test.Covers", .name = "UpdateCover", .Request = Cover, .Response = Cover, .stream_type = .unary, .http = &.{
    .{ .method = "PUT", .path = cover_path, .body = "cover", .response_body = "cover" },
} };
const check_cover: connect.Method = .{ .service = "test.Covers", .name = "CheckCover", .Request = HttpBody, .Response = CoverCheck, .stream_type = .unary, .http = &.{
    .{ .method = "POST", .path = "/v1/covers:check", .body = "*" },
} };

/// The octets of a body that is no JSON and no UTF-8: a PNG's signature, a NUL and 0xff.
const octets = "\x89PNG\r\n\x1a\n\x00\xff";
/// A content type that is no field value (RFC 9110 §5.5).
const content_type_split = "text/plain\r\nx-shelf: 1";

/// The cover of each book GetCover knows: a PNG, a cover with no content type, and a cover whose
/// content type is no field value.
fn cover_of(name: []const u8) ?HttpBody {
    if (std.mem.eql(u8, name, "books/png")) return .{ .content_type = "image/png", .data = octets };
    if (std.mem.eql(u8, name, "books/blank")) return .{ .data = "hi" };
    if (std.mem.eql(u8, name, "books/split")) return .{ .content_type = content_type_split, .data = "hi" };
    return null;
}

fn answer_get(_: *App, _: *rpc.Context, request: *const rpc.Request(Cover), response: *rpc.Response(HttpBody)) ?connect.RpcError {
    response.message = cover_of(request.message.name) orelse return .{ .code = .not_found, .message = "no such cover" };
    return null;
}

/// Answers the cover it read, except for "books/bare", a book that keeps no cover.
fn answer_update(_: *App, _: *rpc.Context, request: *const rpc.Request(Cover), response: *rpc.Response(Cover)) ?connect.RpcError {
    const kept = if (std.mem.eql(u8, request.message.name, "books/bare")) null else request.message.cover;
    response.message = .{ .name = request.message.name, .cover = kept };
    return null;
}

fn answer_check(_: *App, _: *rpc.Context, request: *const rpc.Request(HttpBody), response: *rpc.Response(CoverCheck)) ?connect.RpcError {
    response.message = .{ .content_type = request.message.content_type, .data = request.message.data };
    return null;
}

const methods = .{
    .{ get_cover, answer_get },
    .{ update_cover, answer_update },
    .{ check_cover, answer_check },
};

const Fixture = support.FixtureOf(support.RouterOf(rpc.http(App, methods, support.options)));

/// An interceptor that clears each error a call ends with.
const Clear = struct {
    pub fn on_call(_: *App, _: *rpc.Context, _: *const rpc.AnyRequest, _: *rpc.AnyResponse) ?connect.RpcError {
        return null;
    }

    pub fn on_finish(_: *App, _: *rpc.Context, _: *rpc.AnyResponse, _: ?connect.RpcError) ?connect.RpcError {
        return null;
    }
};

const clear_options: rpc.RouteOptions = .{ .message_bytes = support.options.message_bytes, .token_bytes = support.options.token_bytes, .interceptors = &.{Clear} };
const ClearFixture = support.FixtureOf(support.RouterOf(rpc.http(App, methods, clear_options)));

const json = "application/json";

/// Sends `call` and requires a 200 whose Content-Type is `content_type` and whose body is `body`.
fn expect_reply(fixture: *Fixture, call: Call, content_type: []const u8, body: []const u8) !void {
    fixture.send(call);
    try testing.expectEqual(@as(?server.Status, .ok), fixture.engine.status);
    try testing.expectEqualStrings(content_type, fixture.engine.content_type());
    try testing.expectEqualStrings(body, fixture.engine.text());
}

/// Sends `call` and requires a `google.rpc.Status` in JSON under `status`.
fn expect_error(fixture: *Fixture, call: Call, status: server.Status, body: []const u8) !void {
    fixture.send(call);
    try testing.expectEqual(@as(?server.Status, status), fixture.engine.status);
    try testing.expectEqualStrings(json, fixture.engine.content_type());
    try testing.expectEqualStrings(body, fixture.engine.text());
}

test "the body `*` of an HttpBody takes each content type, and none, and fills it raw" {
    var fixture: Fixture = .{};
    const check: Call = .{ .method = "POST", .path = "/v1/covers:check", .content_type = "image/png", .body = octets };
    try expect_reply(&fixture, check, json, "{\"contentType\":\"image/png\",\"data\":\"iVBORw0KGgoA/w==\"}");
    // JSON's content type is raw too, and a content type's parameters stay as they are.
    var json_check = check;
    json_check.content_type = "application/json; charset=utf-8";
    json_check.body = "{\"data\":1}";
    try expect_reply(&fixture, json_check, json, "{\"contentType\":\"application/json; charset=utf-8\",\"data\":\"eyJkYXRhIjoxfQ==\"}");
    // A request with no body and no Content-Type, as vanguard-go v0.6.0 reads it.
    try expect_reply(&fixture, .{ .method = "POST", .path = "/v1/covers:check" }, json, "{}");
    try testing.expectEqual(@as(usize, 3), fixture.app.calls);
}

test "a body that names an HttpBody fills it raw, and response_body sends it raw" {
    var fixture: Fixture = .{};
    try expect_reply(&fixture, .{ .method = "PUT", .path = "/v1/books/dune/cover", .content_type = "image/png", .body = octets }, "image/png", octets);
    // A cover with no content type goes out under vanguard-go v0.6.0's default.
    try expect_reply(&fixture, .{ .method = "PUT", .path = "/v1/books/dune/cover" }, transcoding_raw.content_type_default, "");
    // A reply with no cover is a body of no octets, under the same default.
    try expect_reply(&fixture, .{ .method = "PUT", .path = "/v1/books/bare/cover", .content_type = "image/png", .body = octets }, transcoding_raw.content_type_default, "");
    try testing.expectEqual(@as(usize, 0), fixture.engine.trailer_count);
}

test "a reply that is an HttpBody goes out raw under its content type, or the default" {
    var fixture: Fixture = .{};
    try expect_reply(&fixture, .{ .path = "/v1/books/png/cover" }, "image/png", octets);
    try expect_reply(&fixture, .{ .path = "/v1/books/blank/cover" }, transcoding_raw.content_type_default, "hi");
    // An error is still a google.rpc.Status in JSON.
    try expect_error(&fixture, .{ .path = "/v1/books/none/cover" }, .not_found, "{\"code\":5,\"message\":\"no such cover\"}");
}

test "a reply whose content type is no field value fails internal, and the interceptor sees it" {
    var fixture: Fixture = .{};
    try expect_error(&fixture, .{ .path = "/v1/books/split/cover" }, .internal_server_error, "{\"code\":13,\"message\":\"the reply's content_type is no field value\"}");
    try testing.expectEqual(@as(?connect.Code, .internal), fixture.app.outcome);
    try testing.expectEqual(@as(usize, 1), fixture.app.finishes);
}

test "an interceptor that clears that error does not send the content type" {
    var fixture: ClearFixture = .{};
    fixture.send(.{ .path = "/v1/books/split/cover" });
    try testing.expectEqual(@as(?server.Status, .internal_server_error), fixture.engine.status);
    try testing.expectEqualStrings(json, fixture.engine.content_type());
}

test "a query that names a field under a raw body gets invalid_argument, as vanguard-go answers" {
    var fixture: Fixture = .{};
    const bad = "{\"code\":3,\"message\":\"malformed message\"}";
    try expect_error(&fixture, .{ .method = "POST", .path = "/v1/covers:check", .query = "data=eA", .body = "x" }, .bad_request, bad);
    try expect_error(&fixture, .{ .method = "POST", .path = "/v1/covers:check", .query = "contentType=a", .body = "x" }, .bad_request, bad);
    try expect_error(&fixture, .{ .method = "PUT", .path = "/v1/books/dune/cover", .query = "cover.content_type=a", .body = "x" }, .bad_request, bad);
    try testing.expectEqual(@as(?connect.Code, .invalid_argument), fixture.app.outcome);
}
