//! The tests of the transcoded routes over colibri's router (decision 57; design §8 step 46): each
//! kind of path template, a verb after a variable, two rules on one pattern, a path no rule
//! takes, and what a request with a bad head or a bad body gets.
const std = @import("std");
const testing = std.testing;
const connect = @import("connect");
const server = @import("colibri").server;
const constants = @import("../constants.zig");
const support = @import("transcoding_test_support.zig");
const Call = support.Call;
const Fixture = support.Fixture;

const json = "application/json";

/// Sends `call` and requires a reply of JSON with `body`.
fn expect_reply(fixture: *Fixture, call: Call, body: []const u8) !void {
    fixture.send(call);
    try testing.expectEqual(@as(?server.Status, .ok), fixture.engine.status);
    try testing.expectEqualStrings(json, fixture.engine.content_type());
    try testing.expectEqualStrings(body, fixture.engine.text());
}

/// Sends `call` and requires `status` with no body, from colibri's table or from a route.
fn expect_status(fixture: *Fixture, call: Call, status: server.Status) !void {
    fixture.send(call);
    try testing.expectEqual(@as(?server.Status, status), fixture.engine.status);
    try testing.expectEqualStrings("", fixture.engine.text());
}

/// Sends `call` and requires a 405 with no body, whose `Allow` header is `allow`.
fn expect_not_allowed(fixture: *Fixture, call: Call, allow: []const u8) !void {
    try expect_status(fixture, call, .method_not_allowed);
    try testing.expectEqualStrings(allow, fixture.engine.allow());
}

/// Sends `call` and requires a `google.rpc.Status` in JSON under `status`.
fn expect_error(fixture: *Fixture, call: Call, status: server.Status, body: []const u8) !void {
    fixture.send(call);
    try testing.expectEqual(@as(?server.Status, status), fixture.engine.status);
    try testing.expectEqualStrings(json, fixture.engine.content_type());
    try testing.expectEqualStrings(body, fixture.engine.text());
}

test "a GET fills a variable of several segments, and the call's context names .http" {
    var fixture: Fixture = .{};
    try expect_reply(&fixture, .{ .path = "/v1/shelves/1/books/2" }, "{\"name\":\"shelves/1/books/2\",\"title\":\"GetBook\"}");
    try testing.expectEqual(@as(usize, 1), fixture.app.calls);
    try testing.expectEqual(@as(usize, 1), fixture.app.finishes);
    try testing.expectEqual(@as(?connect.Protocol, .http), fixture.app.protocol);
    // An interceptor reads the method's name, whatever path the request named.
    try testing.expectEqualStrings("/test.Books/GetBook", fixture.app.path);
    try testing.expectEqual(@as(?connect.Code, null), fixture.app.outcome);
    // The handler adds a trailer, and a transcoded reply holds none.
    try testing.expectEqual(@as(usize, 0), fixture.engine.trailer_count);
    // RFC 3986 §2.1: a segment's escapes are decoded, each segment by itself.
    try expect_reply(&fixture, .{ .path = "/v1/shelves/a%20b/books/c%3Ad" }, "{\"name\":\"shelves/a b/books/c:d\",\"title\":\"GetBook\"}");
    // A ":" with no rule's verb after it is a part of the last segment's value.
    try expect_reply(&fixture, .{ .path = "/v1/shelves/1/books/my:id" }, "{\"name\":\"shelves/1/books/my:id\",\"title\":\"GetBook\"}");
}

test "a verb after a variable names one of the rules that share a pattern" {
    var fixture: Fixture = .{};
    const book = "/v1/shelves/1/books/2";
    try expect_reply(&fixture, .{ .method = "POST", .path = book ++ ":archive", .content_type = json, .body = "{}" }, "{\"name\":\"shelves/1/books/2\",\"title\":\"ArchiveBook\"}");
    try testing.expectEqualStrings("/test.Books/ArchiveBook", fixture.app.path);
    // The rule of `:rename` reads its body as the field `book`.
    try expect_reply(&fixture, .{ .method = "POST", .path = book ++ ":rename", .content_type = json, .body = "{\"title\":\"New\"}" }, "{\"name\":\"shelves/1/books/2\",\"title\":\"New\"}");
    try testing.expectEqualStrings("/test.Books/RenameBook", fixture.app.path);
    try expect_reply(&fixture, .{ .method = "DELETE", .path = book ++ ":drop" }, "{\"name\":\"shelves/1/books/2\",\"title\":\"DropBook\"}");
}

test "a path that a rule of another method takes gets 405 with Allow, and 404 when none takes it" {
    var fixture: Fixture = .{};
    const book = "/v1/shelves/1/books/2";
    // No POST rule of the pattern has this verb, or none. The GET rule and the PATCH rule take
    // each path, and the DELETE rule needs its verb (RFC 9110 §15.5.6).
    try expect_not_allowed(&fixture, .{ .method = "POST", .path = book ++ ":other", .content_type = json, .body = "{}" }, "GET, HEAD, PATCH");
    try expect_not_allowed(&fixture, .{ .method = "POST", .path = book, .content_type = json, .body = "{}" }, "GET, HEAD, PATCH");
    try expect_not_allowed(&fixture, .{ .method = "POST", .path = book ++ ":drop", .content_type = json, .body = "{}" }, "GET, HEAD, DELETE, PATCH");
    // The DELETE rule has another verb, and a POST rule has this one.
    try expect_not_allowed(&fixture, .{ .method = "DELETE", .path = book ++ ":archive" }, "GET, HEAD, POST, PATCH");
    try expect_not_allowed(&fixture, .{ .method = "DELETE", .path = book }, "GET, HEAD, PATCH");
    // colibri's router answers for a method with no route of the pattern. It reads no verb, so
    // its `Allow` names POST and DELETE too, whose rules do not take this path.
    try expect_not_allowed(&fixture, .{ .method = "PUT", .path = book }, "GET, HEAD, POST, DELETE, PATCH");
    // An empty verb names no rule of a method, so no method takes the path (RFC 9110 §15.5.5).
    try expect_status(&fixture, .{ .method = "POST", .path = book ++ ":archive:", .content_type = json, .body = "{}" }, .not_found);
    try testing.expectEqualStrings("", fixture.engine.allow());
    try expect_status(&fixture, .{ .path = book ++ ":" }, .not_found);
    // No handler and no interceptor saw a request.
    try testing.expectEqual(@as(usize, 0), fixture.app.calls);
    try testing.expectEqual(@as(usize, 0), fixture.app.finishes);
}

test "a verb after a literal is a part of the pattern, and a query fills a field" {
    var fixture: Fixture = .{};
    try expect_reply(&fixture, .{ .path = "/v1/books:search", .query = "pageSize=5&name=a%20b" }, "{\"name\":\"a b\",\"title\":\"SearchBooks\",\"pages\":5}");
    // colibri's table answers a path no rule takes, and a method no rule of the path takes.
    try expect_status(&fixture, .{ .path = "/v1/books" }, .not_found);
    try expect_status(&fixture, .{ .path = "/v1/books:find" }, .not_found);
    try expect_status(&fixture, .{ .method = "DELETE", .path = "/v1/books:search" }, .method_not_allowed);
    // A stream's rule gets no route (decision 57).
    try expect_status(&fixture, .{ .path = "/v1/books:watch" }, .not_found);
    try testing.expectEqual(@as(usize, 1), fixture.app.calls);
}

test "the transcoded routes join a Connect route in one table, as a generated Routes joins them" {
    var fixture: Fixture = .{};
    // The method has no rule, so its Connect route alone answers it.
    try expect_reply(&fixture, .{ .method = "POST", .path = "/test.Books/Plain", .content_type = json, .body = "{}" }, "{\"title\":\"Plain\"}");
    try testing.expectEqual(connect.Protocol.connect, fixture.app.protocol);
    try expect_reply(&fixture, .{ .path = "/v1/shelves/1/books/2" }, "{\"name\":\"shelves/1/books/2\",\"title\":\"GetBook\"}");
    try testing.expectEqual(connect.Protocol.http, fixture.app.protocol);
}

test "a last `**` takes the rest of the path, and an additional binding is a route of its own" {
    var fixture: Fixture = .{};
    try expect_reply(&fixture, .{ .path = "/v1/files/a/b.txt:download" }, "{\"name\":\"a/b.txt\",\"title\":\"ReadFile\"}");
    try expect_reply(&fixture, .{ .path = "/v1/files/one:download" }, "{\"name\":\"one\",\"title\":\"ReadFile\"}");
    // The rule has a verb, so a path without it names no rule. No other method has the pattern.
    try expect_status(&fixture, .{ .path = "/v1/files/a/b.txt" }, .not_found);
    try testing.expectEqualStrings("", fixture.engine.allow());
    // http.proto, HttpRule.additional_bindings: a second path of the same method.
    try expect_reply(&fixture, .{ .path = "/v1/home/files/notes" }, "{\"name\":\"notes\",\"title\":\"home\"}");
    try testing.expectEqualStrings("/test.Books/ReadFile", fixture.app.path);
}

test "a body fills its field, and a field of the path wins over the body's" {
    var fixture: Fixture = .{};
    try expect_reply(&fixture, .{ .method = "POST", .path = "/v1/shelves/7/books", .query = "page_size=2", .content_type = json, .body = "{\"title\":\"Dune\",\"pages\":3}" }, "{\"name\":\"shelves/7\",\"title\":\"Dune\",\"pages\":5}");
    // PATCH is no method of RFC 9110's eight, so its route names it by its token.
    try expect_reply(&fixture, .{ .method = "PATCH", .path = "/v1/shelves/1/books/2", .content_type = json, .body = "{\"name\":\"other\",\"title\":\"T\"}" }, "{\"name\":\"shelves/1/books/2\",\"title\":\"T\"}");
}

test "a PUT rule takes PUT, and a query beside a body `*` fills its field" {
    var fixture: Fixture = .{};
    // http.proto, HttpRule.put.
    try expect_reply(&fixture, .{ .method = "PUT", .path = "/v1/covers/a", .content_type = json, .body = "{\"title\":\"T\"}" }, "{\"name\":\"a\",\"title\":\"T\"}");
    // http.proto, "Rules for HTTP mapping": a rule whose body is "*" has no query parameter.
    // A route takes one anyway, as vanguard-go does. Its value wins over the body's (decision 57).
    try expect_reply(&fixture, .{ .method = "POST", .path = "/v1/shelves/1/books/2:archive", .query = "pageSize=3", .content_type = json, .body = "{\"pageSize\":1,\"book\":{\"pages\":4}}" }, "{\"name\":\"shelves/1/books/2\",\"title\":\"ArchiveBook\",\"pages\":7}");
}

test "response_body names the one field the reply holds" {
    var fixture: Fixture = .{};
    try expect_reply(&fixture, .{ .path = "/v1/shelves/1/books/2/title" }, "\"TitleOf\"");
}

/// The gzip coders of the routes; they are too large for a test's stack.
threadlocal var gzip_encoder: connect.GzipEncoder align(@alignOf(connect.GzipEncoder)) = undefined;
threadlocal var gzip_decoder: connect.GzipDecoder align(@alignOf(connect.GzipDecoder)) = undefined;

test "a body in gzip is inflated with the program's decoder, then fills its field" {
    var fixture: Fixture = .{};
    fixture.app.codings = .{ .decoders = .{ .gzip = &gzip_decoder } };
    gzip_decoder.init(fixture.app.cpu_features);
    var packed_octets: [support.options.message_bytes]u8 = undefined;
    const body = try connect.compression.compress(.gzip, &.{ .gzip = &gzip_encoder }, "{\"title\":\"Dune\"}", &packed_octets, fixture.app.cpu_features);
    try expect_reply(&fixture, .{ .method = "POST", .path = "/v1/shelves/7/books", .content_type = json, .content_encoding = "gzip", .body = body }, "{\"name\":\"shelves/7\",\"title\":\"Dune\"}");
}

test "a reply to a client that takes gzip holds the field response_body names, and no trailer" {
    // The head names the body's coding, so the route prepares the reply before its head goes
    // out, and does not write it direct (design §8 step 49). A reply this short stays as it is.
    var fixture: Fixture = .{};
    fixture.app.codings = .{ .encoders = .{ .gzip = &gzip_encoder } };
    try expect_reply(&fixture, .{ .path = "/v1/shelves/1/books/2/title", .accept_encoding = "gzip" }, "\"TitleOf\"");
    try testing.expectEqual(@as(usize, 0), fixture.engine.trailer_count);
}

/// Requires a reply of 200 whose head names gzip, and whose body inflates to `text`.
fn expect_gzip(fixture: *support.LongFixture, text: []const u8) !void {
    try testing.expectEqual(@as(?server.Status, .ok), fixture.engine.status);
    // RFC 9110 §8.4: the head names the coding of the whole body.
    try testing.expectEqualStrings("gzip", fixture.engine.content_encoding());
    var inflated: [support.long_message_bytes]u8 = undefined;
    const got = try connect.compression.decompress(.gzip, .{ .gzip = &gzip_decoder }, fixture.engine.text(), &inflated, fixture.app.cpu_features);
    try testing.expectEqualStrings(text, got);
}

test "a long reply to a client that takes gzip goes out in gzip, from a transcoded and a Connect route" {
    var fixture: support.LongFixture = .{};
    fixture.app.codings = .{ .decoders = .{ .gzip = &gzip_decoder }, .encoders = .{ .gzip = &gzip_encoder } };
    gzip_decoder.init(fixture.app.cpu_features);
    const root = "r" ** support.compressed_reply_len_min;
    fixture.send(.{ .path = "/v1/shelves/1/books/2/title", .query = "root=" ++ root, .accept_encoding = "gzip" });
    try expect_gzip(&fixture, "\"" ++ root ++ "\"");
    // The Connect protocol, "Unary-Response": a unary reply names its coding the same way. The
    // request goes in gzip too, since the router's body space is less than the message.
    var packed_octets: [support.long_message_bytes]u8 = undefined;
    const body = try connect.compression.compress(.gzip, &.{ .gzip = &gzip_encoder }, "{\"root\":\"" ++ root ++ "\"}", &packed_octets, fixture.app.cpu_features);
    fixture.send(.{ .method = "POST", .path = "/test.Books/Plain", .content_type = json, .content_encoding = "gzip", .accept_encoding = "gzip", .body = body });
    try expect_gzip(&fixture, "{\"title\":\"" ++ root ++ "\"}");
}

test "a custom rule of kind `*` takes each HTTP method, and another kind takes its own" {
    var fixture: Fixture = .{};
    for ([_][]const u8{ "GET", "PUT", "POST", "DELETE", "PATCH" }) |method| {
        try expect_reply(&fixture, .{ .method = method, .path = "/v1/any/x" }, "{\"name\":\"x\",\"title\":\"AnyBook\"}");
    }
    try testing.expectEqual(@as(usize, 5), fixture.app.calls);
    fixture.send(.{ .method = "HEAD", .path = "/v1/heads/x" });
    try testing.expectEqual(@as(?server.Status, .ok), fixture.engine.status);
    try testing.expectEqualStrings("/test.Books/HeadBook", fixture.app.path);
}

test "a handler's error is a google.rpc.Status in JSON, under the code's HTTP status" {
    var fixture: Fixture = .{};
    try expect_error(&fixture, .{ .path = "/v1/" ++ support.missing_name }, .not_found, "{\"code\":5,\"message\":\"no such book\"}");
    try testing.expectEqual(@as(?connect.Code, .not_found), fixture.app.outcome);
    try testing.expectEqual(@as(usize, 0), fixture.engine.trailer_count);
}

test "a request no decode reads gets invalid_argument, and its handler does not run" {
    var fixture: Fixture = .{};
    const bad = "{\"code\":3,\"message\":\"malformed message\"}";
    const book = "/v1/shelves/1/books/2";
    try expect_error(&fixture, .{ .method = "POST", .path = book ++ ":archive", .content_type = json, .body = "{\"pageSize\":\"many\"}" }, .bad_request, bad);
    // A query's name that is no field of the request, and a value that is no number.
    try expect_error(&fixture, .{ .path = book, .query = "missing=1" }, .bad_request, bad);
    try expect_error(&fixture, .{ .path = book, .query = "pageSize=many" }, .bad_request, bad);
    // The path gave the field `name` its one value, so the query cannot give it another.
    try expect_error(&fixture, .{ .path = book, .query = "name=other" }, .bad_request, bad);
    try testing.expectEqual(@as(?connect.Code, .invalid_argument), fixture.app.outcome);
    // RFC 3986 §2.1: "%" starts an escape of two hex digits. The route refuses the head.
    const finishes = fixture.app.finishes;
    try expect_error(&fixture, .{ .path = book, .query = "name=%zz" }, .bad_request, "{\"code\":3,\"message\":\"malformed query\"}");
    try testing.expectEqual(finishes, fixture.app.finishes);
    // The refusal goes out at the head, so the route drops the body that follows.
    const calls = fixture.app.calls;
    try expect_error(&fixture, .{ .method = "POST", .path = book ++ ":archive", .query = "name=%zz", .content_type = json, .body = "{}" }, .bad_request, "{\"code\":3,\"message\":\"malformed query\"}");
    try testing.expectEqual(calls, fixture.app.calls);
    try testing.expectEqual(finishes, fixture.app.finishes);
}

test "a head past the route's space gets 414, 415, 431 or resource_exhausted" {
    var fixture: Fixture = .{};
    const book = "/v1/shelves/1/books/2";
    // A rule with a body takes JSON alone (Connect protocol, "Unary-Request": 415).
    try expect_status(&fixture, .{ .method = "POST", .path = book ++ ":archive", .body = "{}" }, .unsupported_media_type);
    try expect_status(&fixture, .{ .method = "POST", .path = book ++ ":archive", .content_type = "application/proto", .body = "{}" }, .unsupported_media_type);
    const pair = "tags=a&";
    const many = pair ** @import("protobuf").constants.limits.http_fields_max;
    try expect_error(&fixture, .{ .path = book, .query = many }, @enumFromInt(connect.Code.resource_exhausted.http_status()), "{\"code\":8,\"message\":\"more query parameters than the server reads\"}");
    // RFC 9110 §15.5.15: a path's values past `http_path_bytes`, and a query past its copy.
    const long = [_]u8{'s'} ** constants.http_path_bytes;
    try expect_status(&fixture, .{ .path = "/v1/shelves/" ++ long ++ "/books/2" }, constants.status_uri_too_long);
    const query = [_]u8{'q'} ** (constants.request_query_bytes + 1);
    try expect_status(&fixture, .{ .path = book, .query = &query }, constants.status_uri_too_long);
    // RFC 6585 §5: headers past the route's copy of them.
    const header = [_]u8{'h'} ** constants.request_header_bytes;
    try expect_status(&fixture, .{ .path = book, .content_type = &header }, constants.status_headers_too_large);
    try testing.expectEqual(@as(usize, 0), fixture.app.calls);
}

test "a body past the route's message limit gets resource_exhausted" {
    var fixture: Fixture = .{};
    const title = [_]u8{'t'} ** support.options.message_bytes;
    try expect_error(&fixture, .{ .method = "POST", .path = "/v1/shelves/1/books", .content_type = json, .body = "{\"title\":\"" ++ title ++ "\"}" }, @enumFromInt(connect.Code.resource_exhausted.http_status()), "{\"code\":8,\"message\":\"message larger than the server reads\"}");
}
