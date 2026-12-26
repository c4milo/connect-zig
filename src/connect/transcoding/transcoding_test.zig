//! The tests of HTTP transcoding in the protocol core (decision 57; design §8 step 45): the head a
//! route accepts or refuses, the one message of a request, the reply with and without
//! `response_body`, and an error as a `google.rpc.Status`.
const std = @import("std");
const testing = std.testing;
const proto = @import("protobuf");
const platform = @import("stdx").platform;
const protocol = @import("../protocol.zig");
const compression = @import("../compression.zig");
const message_codec = @import("../message_codec.zig");
const server_head = @import("../server_head.zig");
const server_request = @import("../server_request.zig");
const server_reply = @import("../server_reply.zig");
const transcoding_query = @import("transcoding_query.zig");
const rpc_error = @import("../rpc_error.zig");
const support = @import("../codec_test_support.zig");
const Code = @import("../code.zig").Code;
const HttpRule = @import("../method.zig").HttpRule;
const Header = rpc_error.Header;
const Coding = compression.Coding;
const Messages = server_request.Messages;
const Reply = server_reply.Reply;
const HttpRequest = server_head.HttpRequest;
const cpu_features = support.cpu_features;

const Book = struct {
    name: []const u8 = "",
    title: []const u8 = "",
    pages: i32 = 0,
    tags: proto.Repeated([]const u8, .string) = .{},
    pub const FieldNumber = enum(u29) { name = 1, title = 2, pages = 3, tags = 4 };
    pub const protobuf: proto.Descriptor = .{ .full_name = "test.Book", .fields = &.{
        proto.field_of(FieldNumber.name, .string, .{}),
        proto.field_of(FieldNumber.title, .string, .{}),
        proto.field_of(FieldNumber.pages, .int32, .{}),
        proto.field_of(FieldNumber.tags, .string, .{}),
    } };
};

const BookRequest = struct {
    parent: []const u8 = "",
    book: ?Book = null,
    page_size: i32 = 0,
    pub const FieldNumber = enum(u29) { parent = 1, book = 2, page_size = 3 };
    pub const protobuf: proto.Descriptor = .{ .full_name = "test.BookRequest", .fields = &.{
        proto.field_of(FieldNumber.parent, .string, .{}),
        proto.field_of(FieldNumber.book, .message, .{}),
        proto.field_of(FieldNumber.page_size, .int32, .{ .json_name = "pageSize" }),
    } };
};

const rule_create: HttpRule = .{ .method = "POST", .path = "/v1/{parent=shelves/*}/books", .body = "book" };
const rule_update: HttpRule = .{ .method = "PATCH", .path = "/v1/{book.name=shelves/*/books/*}", .body = "*" };
const rule_get: HttpRule = .{ .method = "GET", .path = "/v1/{name=shelves/*/books/*}" };
const rule_title: HttpRule = .{ .method = "GET", .path = "/v1/{name=shelves/*/books/*}/title", .response_body = "title" };

const Headers = struct {
    entries: []const Header = &.{},

    fn find(context: *const anyopaque, name: []const u8) ?[]const u8 {
        const self: *const Headers = @ptrCast(@alignCast(context));
        return rpc_error.find_header(self.entries, name);
    }

    fn lookup(self: *const Headers) server_head.Lookup {
        return .{ .context = self, .find_fn = find };
    }
};

const json_type: Headers = .{ .entries = &.{.{ .name = "Content-Type", .value = "application/json" }} };
const unary: server_head.Options = .{ .stream_type = .unary, .cpu_features = cpu_features };

const buffer_len = 2048;
const Buffers = struct {
    message: [buffer_len]u8 = undefined,
    work: [buffer_len]u8 = undefined,
    tokens: [buffer_len]u8 = undefined,

    fn scratch(buffers: *Buffers) message_codec.Scratch {
        return .{ .message = &buffers.message, .work = &buffers.work, .tokens = &buffers.tokens };
    }
};

fn accepted_for(rule: *const HttpRule) server_head.Accepted {
    return server_head.accept_http(json_type.lookup(), &.{ .rule = rule }, &unary).accepted;
}

fn read(comptime T: type, rule: *const HttpRule, body: []const u8, fields: []const proto.FieldText, buffers: *Buffers) server_request.Error!T {
    const transcoded: HttpRequest = .{ .rule = rule, .fields = fields };
    var messages = Messages.init(&accepted_for(rule), body, &buffers.scratch(), &.{});
    const message = (try messages.next_http(T, &transcoded)).?;
    // A transcoded request holds one message.
    std.debug.assert(try messages.next_http(T, &transcoded) == null);
    return message;
}

test "a transcoded head is accepted with its codings and no timeout, and holds nothing of its rule" {
    const headers: Headers = .{ .entries = &.{
        .{ .name = "Content-Type", .value = "Application/JSON; charset=utf-8" },
        .{ .name = "Content-Encoding", .value = "gzip" },
        .{ .name = "Accept-Encoding", .value = "gzip" },
        .{ .name = "Connect-Timeout-Ms", .value = "250" },
        .{ .name = "Grpc-Timeout", .value = "1S" },
    } };
    const program_features: platform.CpuFeatures = .{ .ssse3 = true, .bmi2 = true };
    const fields = [_]proto.FieldText{.{ .path = "parent", .text = "shelves/1" }};
    const options: server_head.Options = .{ .stream_type = .unary, .decoders = support.decoders(), .encoders = .{ .gzip = &support.gzip_encoder }, .cpu_features = program_features };
    const accepted = server_head.accept_http(headers.lookup(), &.{ .rule = &rule_create, .fields = &fields }, &options).accepted;
    try testing.expectEqual(protocol.http, accepted.wire_format);
    try testing.expectEqual(protocol.Protocol.http, accepted.wire_format.protocol);
    // The route keeps the rule and the fields. A call of another protocol carries the same
    // `Accepted`, so it has no member for them (design §8 step 49).
    try testing.expect(!@hasField(server_head.Accepted, "http"));
    try testing.expectEqual(Coding.gzip, accepted.request_coding);
    try testing.expectEqual(Coding.gzip, accepted.response_coding);
    // A transcoded request names no timeout, whatever another protocol's header says.
    try testing.expectEqual(@as(?u64, null), accepted.timeout_ns);
    try testing.expectEqual(program_features, accepted.cpu_features);
    // With no codings named, the body and the reply are plain.
    const plain = accepted_for(&rule_create);
    try testing.expectEqual(Coding.identity, plain.request_coding);
    try testing.expectEqual(Coding.identity, plain.response_coding);
}

test "a rule with a body requires JSON's content type, and a rule with none requires no type" {
    const refused_types = [_][]const u8{ "text/plain", "application/proto", "application/connect+json", "application/grpc+json", "application/x-www-form-urlencoded" };
    for (refused_types) |content_type| {
        const headers: Headers = .{ .entries = &.{.{ .name = "content-type", .value = content_type }} };
        const refused = server_head.accept_http(headers.lookup(), &.{ .rule = &rule_update }, &unary).refused;
        try testing.expectEqual(@as(u16, 415), refused.http_status);
        // The refusal of a media type has no body.
        try testing.expectEqual(@as(?rpc_error.RpcError, null), refused.failure);
    }
    const none: Headers = .{};
    try testing.expectEqual(@as(u16, 415), server_head.accept_http(none.lookup(), &.{ .rule = &rule_create }, &unary).refused.http_status);
    // http.proto, HttpRule.body: a rule with no body takes a request with none.
    try testing.expectEqual(protocol.http, server_head.accept_http(none.lookup(), &.{ .rule = &rule_get }, &unary).accepted.wire_format);
    const other: Headers = .{ .entries = &.{.{ .name = "content-type", .value = "text/plain" }} };
    try testing.expectEqual(protocol.http, server_head.accept_http(other.lookup(), &.{ .rule = &rule_get }, &unary).accepted.wire_format);
}

test "a rule whose body is a raw HttpBody takes each content type, and none" {
    // The route sets `raw_content_type` for such a rule (httpbody.proto; decision 57 as amended
    // on 2026-12-08).
    for ([_][]const u8{ "image/png", "text/plain", "application/proto" }) |content_type| {
        const headers: Headers = .{ .entries = &.{.{ .name = "content-type", .value = content_type }} };
        const accepted = server_head.accept_http(headers.lookup(), &.{ .rule = &rule_update, .raw_content_type = content_type }, &unary).accepted;
        try testing.expectEqual(protocol.http, accepted.wire_format);
    }
    const none: Headers = .{};
    try testing.expectEqual(protocol.http, server_head.accept_http(none.lookup(), &.{ .rule = &rule_update, .raw_content_type = "" }, &unary).accepted.wire_format);
}

test "a coding the server does not read is unimplemented, as a transcoded error with its status" {
    const unknown: Headers = .{ .entries = &.{.{ .name = "content-encoding", .value = "snappy" }} };
    const program_features: platform.CpuFeatures = .{ .ssse3 = true, .bmi2 = true };
    const options: server_head.Options = .{ .stream_type = .unary, .cpu_features = program_features };
    const refused = server_head.accept_http(unknown.lookup(), &.{ .rule = &rule_get }, &options).refused;
    try testing.expectEqual(@as(u16, 501), refused.http_status);
    try testing.expectEqual(Code.unimplemented, refused.failure.?.code);
    try testing.expectEqual(protocol.http, refused.wire_format.?);
    try testing.expectEqual(program_features, refused.cpu_features);
    // gzip, with no decoder placed.
    const gzipped: Headers = .{ .entries = &.{.{ .name = "content-encoding", .value = "gzip" }} };
    const unplaced = server_head.accept_http(gzipped.lookup(), &.{ .rule = &rule_get }, &unary).refused;
    try testing.expectEqual(Code.unimplemented, unplaced.failure.?.code);
    // The refusal's reply writes the error as a google.rpc.Status, under the code's status.
    var buffers: Buffers = .{};
    const reply = server_reply.refusal_reply(&refused, &buffers.scratch()).?;
    try testing.expect(reply.error_only());
    var storage: [64]u8 = undefined;
    const head = try reply.error_head(&refused.failure.?, &storage);
    try testing.expectEqual(@as(u16, 501), head.status);
    try testing.expectEqualStrings("application/json", head.headers()[0].value);
    var out: [128]u8 = undefined;
    var body: std.Io.Writer = .fixed(&out);
    try reply.write_error_body(refused.failure.?, &body);
    try testing.expectEqualStrings("{\"code\":12,\"message\":\"unknown request compression\"}", body.buffered());
}

test "a transcoded message is the body's field, with the fields of the path and the query" {
    var buffers: Buffers = .{};
    var octets: [64]u8 = undefined;
    var fields: [4]proto.FieldText = undefined;
    const query = try transcoding_query.read_query("pageSize=10", &octets, fields[1..]);
    fields[0] = .{ .path = "parent", .text = "shelves/1" };
    const request = try read(BookRequest, &rule_create, "{\"title\":\"Dune\",\"pages\":412}", fields[0 .. 1 + query.len], &buffers);
    try testing.expectEqualStrings("shelves/1", request.parent);
    try testing.expectEqualStrings("Dune", request.book.?.title);
    try testing.expectEqual(@as(i32, 412), request.book.?.pages);
    try testing.expectEqual(@as(i32, 10), request.page_size);
}

test "a transcoded message is the whole body, and a field of the path wins over the body's" {
    var buffers: Buffers = .{};
    const fields = [_]proto.FieldText{.{ .path = "book.name", .text = "shelves/1/books/2" }};
    const text = "{\"parent\":\"shelves/1\",\"book\":{\"name\":\"other\",\"title\":\"Emma\"}}";
    const request = try read(BookRequest, &rule_update, text, &fields, &buffers);
    try testing.expectEqualStrings("shelves/1", request.parent);
    try testing.expectEqualStrings("shelves/1/books/2", request.book.?.name);
    try testing.expectEqualStrings("Emma", request.book.?.title);
}

test "a transcoded message with no body is its fields alone" {
    var buffers: Buffers = .{};
    var octets: [64]u8 = undefined;
    var fields: [4]proto.FieldText = undefined;
    const query = try transcoding_query.read_query("tags=a&tags=b%20c&pages=7", &octets, fields[1..]);
    fields[0] = .{ .path = "name", .text = "shelves/1/books/2" };
    const book = try read(Book, &rule_get, "", fields[0 .. 1 + query.len], &buffers);
    try testing.expectEqualStrings("shelves/1/books/2", book.name);
    try testing.expectEqual(@as(i32, 7), book.pages);
    var tags = book.tags.iterator();
    try testing.expectEqualStrings("a", (try tags.next()).?);
    try testing.expectEqualStrings("b c", (try tags.next()).?);
    try testing.expectEqual(@as(?[]const u8, null), try tags.next());
}

test "a gzip transcoded body is inflated, then read with its fields" {
    var buffers: Buffers = .{};
    var packed_body: [256]u8 = undefined;
    const body = try compression.compress(.gzip, &.{ .gzip = &support.gzip_encoder }, "{\"title\":\"Dune\"}", &packed_body, cpu_features);
    const headers: Headers = .{ .entries = &.{
        .{ .name = "content-type", .value = "application/json" },
        .{ .name = "content-encoding", .value = "gzip" },
    } };
    const fields = [_]proto.FieldText{.{ .path = "parent", .text = "shelves/9" }};
    const options: server_head.Options = .{ .stream_type = .unary, .decoders = support.decoders(), .cpu_features = cpu_features };
    const transcoded: HttpRequest = .{ .rule = &rule_create, .fields = &fields };
    const accepted = server_head.accept_http(headers.lookup(), &transcoded, &options).accepted;
    var messages = Messages.init(&accepted, body, &buffers.scratch(), &support.decoders());
    const request = (try messages.next_http(BookRequest, &transcoded)).?;
    try testing.expectEqualStrings("Dune", request.book.?.title);
    try testing.expectEqualStrings("shelves/9", request.parent);
}

/// The code a server answers a transcoded request that its message cannot hold.
fn refusal_code(comptime T: type, rule: *const HttpRule, body: []const u8, fields: []const proto.FieldText) !Code {
    var buffers: Buffers = .{};
    if (read(T, rule, body, fields, &buffers)) |_| return error.TestExpectedError else |failure| {
        return server_request.failure_of(failure).code;
    }
}

test "a transcoded request its message cannot hold is invalid_argument" {
    // A field of the query that the message has not, and a text that is no number.
    try testing.expectEqual(Code.invalid_argument, try refusal_code(Book, &rule_get, "", &.{.{ .path = "nope", .text = "1" }}));
    try testing.expectEqual(Code.invalid_argument, try refusal_code(Book, &rule_get, "", &.{.{ .path = "pages", .text = "many" }}));
    // http.proto, HttpRule.body: a rule with no body takes a request with none.
    try testing.expectEqual(Code.invalid_argument, try refusal_code(Book, &rule_get, "{}", &.{}));
    // A rule with a body, and a request with none or with a body that is no JSON.
    try testing.expectEqual(Code.invalid_argument, try refusal_code(BookRequest, &rule_create, "", &.{}));
    try testing.expectEqual(Code.invalid_argument, try refusal_code(BookRequest, &rule_create, "{\"title\":", &.{}));
    // Two texts for one field that is not repeated.
    const twice = [_]proto.FieldText{ .{ .path = "pages", .text = "1" }, .{ .path = "pages", .text = "2" } };
    try testing.expectEqual(Code.invalid_argument, try refusal_code(Book, &rule_get, "", &twice));
}

test "a transcoded request larger than the server's buffers is resource_exhausted" {
    var buffers: Buffers = .{};
    var tokens: [4]u8 = undefined;
    const scratch: message_codec.Scratch = .{ .message = &buffers.message, .work = &buffers.work, .tokens = &tokens };
    var messages = Messages.init(&accepted_for(&rule_create), "{\"title\":\"a long title\"}", &scratch, &.{});
    if (messages.next_http(BookRequest, &.{ .rule = &rule_create })) |_| return error.TestExpectedError else |failure| {
        try testing.expectEqual(Code.resource_exhausted, server_request.failure_of(failure).code);
    }
}

test "a transcoded message's lists go into storage, and a short storage is counted" {
    var buffers: Buffers = .{};
    var storage: [256]u8 align(@alignOf(u64)) = undefined;
    var short: u64 = 0;
    var scratch = buffers.scratch();
    scratch.storage = &storage;
    scratch.storage_short = &short;
    const fields = [_]proto.FieldText{ .{ .path = "tags", .text = "a" }, .{ .path = "tags", .text = "b" } };
    const transcoded: HttpRequest = .{ .rule = &rule_get, .fields = &fields };
    var messages = Messages.init(&accepted_for(&rule_get), "", &scratch, &.{});
    const book = (try messages.next_http(Book, &transcoded)).?;
    var tags = book.tags.iterator();
    try testing.expectEqualStrings("a", (try tags.next()).?);
    try testing.expectEqualStrings("b", (try tags.next()).?);
    try testing.expectEqual(@as(u64, 0), short);
    // Storage with no space for the list keeps it in the message, and counts the message.
    scratch.storage = storage[0..1];
    var again = Messages.init(&accepted_for(&rule_get), "", &scratch, &.{});
    const kept = (try again.next_http(Book, &transcoded)).?;
    var kept_tags = kept.tags.iterator();
    try testing.expectEqualStrings("a", (try kept_tags.next()).?);
    try testing.expectEqual(@as(u64, 1), short);
}

fn reply_for(rule: *const HttpRule, buffers: *Buffers) Reply {
    return .{ .accepted = accepted_for(rule), .scratch = buffers.scratch() };
}

test "a transcoded reply is the message's JSON, or the JSON of the field response_body names" {
    var buffers: Buffers = .{};
    const book: Book = .{ .name = "shelves/1/books/2", .title = "Dune" };
    var whole = reply_for(&rule_get, &buffers);
    var out: [128]u8 = undefined;
    var body: std.Io.Writer = .fixed(&out);
    const prepared = try whole.prepare_http(Book, &book, &rule_get);
    const head = whole.head(prepared.body());
    try testing.expectEqual(@as(u16, 200), head.status);
    try testing.expectEqual(@as(usize, 1), head.headers().len);
    try testing.expectEqualStrings("application/json", head.headers()[0].value);
    try whole.write_message(prepared, &body);
    try testing.expectEqualStrings("{\"name\":\"shelves/1/books/2\",\"title\":\"Dune\"}", body.buffered());
    // http.proto, HttpRule.response_body: the field's value is the body.
    var field = reply_for(&rule_title, &buffers);
    var field_body: std.Io.Writer = .fixed(&out);
    try field.write_message(try field.prepare_http(Book, &book, &rule_title), &field_body);
    try testing.expectEqualStrings("\"Dune\"", field_body.buffered());
    // Written straight into the body, each is the same.
    var direct_body: std.Io.Writer = .fixed(&out);
    try testing.expect(field.writes_direct());
    try testing.expect(try field.write_direct_http(Book, &book, &rule_title, &direct_body));
    try testing.expectEqualStrings("\"Dune\"", direct_body.buffered());
    var whole_body: std.Io.Writer = .fixed(&out);
    try testing.expect(try whole.write_direct_http(Book, &book, &rule_get, &whole_body));
    try testing.expectEqualStrings("{\"name\":\"shelves/1/books/2\",\"title\":\"Dune\"}", whole_body.buffered());
}

test "a response_body that names no field of the message fails the reply" {
    var buffers: Buffers = .{};
    const rule: HttpRule = .{ .method = "GET", .path = "/v1/books", .response_body = "nope" };
    var reply = reply_for(&rule, &buffers);
    try testing.expectError(error.UnknownField, reply.prepare_http(Book, &.{}, &rule));
    var out: [64]u8 = undefined;
    var body: std.Io.Writer = .fixed(&out);
    try testing.expectError(error.UnknownField, reply.write_direct_http(Book, &.{}, &rule, &body));
    try testing.expectEqual(@as(usize, 0), body.buffered().len);
}

test "a long transcoded reply is gzipped whole, and its head names the coding" {
    var buffers: Buffers = .{};
    var reply = reply_for(&rule_title, &buffers);
    reply.accepted.response_coding = .gzip;
    reply.encoders = .{ .gzip = &support.gzip_encoder };
    // The head names the body's coding, so the body is not written before the head.
    try testing.expect(!reply.writes_direct());
    const title = [_]u8{'a'} ** message_codec.compress_len_min;
    const prepared = try reply.prepare_http(Book, &.{ .title = &title }, &rule_title);
    try testing.expect(prepared.compressed);
    const head = reply.head(prepared.body());
    try testing.expectEqualStrings("content-encoding", head.headers()[1].name);
    try testing.expectEqualStrings("gzip", head.headers()[1].value);
    var inflated: [buffer_len]u8 = undefined;
    const text = try compression.decompress(.gzip, support.decoders(), prepared.octets, &inflated, cpu_features);
    try testing.expectEqualStrings("\"" ++ title ++ "\"", text);
    // A short reply goes plain, and its head names no coding.
    const short = try reply.prepare_http(Book, &.{ .title = "Dune" }, &rule_title);
    try testing.expect(!short.compressed);
    try testing.expectEqual(@as(usize, 1), reply.head(short.body()).headers().len);
}

test "each code's transcoded error has the code's HTTP status and a google.rpc.Status body" {
    var buffers: Buffers = .{};
    const reply = reply_for(&rule_get, &buffers);
    const statuses = [_]u16{ 499, 500, 400, 504, 404, 409, 403, 429, 400, 409, 400, 501, 500, 503, 500, 401 };
    for (statuses, 1..) |expected, number| {
        const failure: rpc_error.RpcError = .{ .code = Code.from_number(number) };
        var storage: [64]u8 = undefined;
        const head = try reply.error_head(&failure, &storage);
        try testing.expectEqual(expected, head.status);
        try testing.expectEqualStrings("content-type", head.headers()[0].name);
        try testing.expectEqualStrings("application/json", head.headers()[0].value);
        var out: [64]u8 = undefined;
        var body: std.Io.Writer = .fixed(&out);
        try reply.write_error_body(failure, &body);
        var expected_body: [16]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&expected_body, "{{\"code\":{d}}}", .{number}), body.buffered());
    }
}

test "a transcoded error holds its message and its details, and answers alone after a message too" {
    var buffers: Buffers = .{};
    var reply = reply_for(&rule_get, &buffers);
    try testing.expect(reply.error_only());
    var out: [256]u8 = undefined;
    var sent: std.Io.Writer = .fixed(&out);
    try reply.write_message(try reply.prepare_http(Book, &.{ .title = "Dune" }, &rule_get), &sent);
    // A transcoded reply holds no envelope and no trailers, so its error is never a stream's end.
    try testing.expect(reply.error_only());
    const details = [_]rpc_error.Detail{.{ .type_name = "google.protobuf.Duration", .value = &.{ 0x08, 3 } }};
    var body: std.Io.Writer = .fixed(&out);
    try reply.write_error_body(.{ .code = .unavailable, .message = "try later", .details = &details }, &body);
    try testing.expectEqualStrings("{\"code\":14,\"message\":\"try later\",\"details\":[" ++
        "{\"@type\":\"type.googleapis.com/google.protobuf.Duration\",\"value\":\"3s\"}]}", body.buffered());
    // An error with no space in the scratch storage fails the write, and writes nothing.
    var small: [8]u8 = undefined;
    const cramped: Reply = .{ .accepted = reply.accepted, .scratch = .{ .message = &buffers.message, .work = &small, .tokens = &buffers.tokens } };
    var none: std.Io.Writer = .fixed(&out);
    try testing.expectError(error.NoSpaceLeft, cramped.write_error_body(.{ .code = .internal, .message = "a long message" }, &none));
    try testing.expectEqual(@as(usize, 0), none.buffered().len);
}
