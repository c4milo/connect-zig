//! A unary handler that waits (decision 63) answers over each protocol and codec, a GET, and the
//! rules of HTTP transcoding, with what it read before it waited.
const std = @import("std");
const testing = std.testing;
const connect = @import("connect");
const rpc = @import("../connect_colibri.zig");
const support = @import("../transcoding/transcoding_test_support.zig");

const App = support.App;
const Book = support.Book;
const BookRequest = support.BookRequest;

/// It waits for one wake. Then it answers with the first name that its request holds, and the
/// title and the page count.
const Answer = struct {
    app: *App,
    ctx: *rpc.Context,
    request: *const rpc.Request(BookRequest),
    response: *rpc.Response(Book),
    is_woken: bool = false,

    pub const WaitResult = anyerror!void;

    pub fn wait_poll(frame: *Answer) ?WaitResult {
        if (!frame.is_woken) {
            frame.is_woken = true;
            frame.app.token = frame.ctx.wait_token();
            return null;
        }
        const message = &frame.request.message;
        if (std.mem.eql(u8, message.name, support.missing_name)) return frame.ctx.fail(.{ .code = .not_found, .message = "no such book" });
        const book: Book = message.book orelse .{};
        frame.response.message = .{ .name = if (message.name.len > 0) message.name else message.parent, .title = book.title, .pages = message.page_size };
        return {};
    }

    pub fn wait_stop(_: *Answer) void {}
};

fn answer(app: *App, ctx: *rpc.Context, request: *const rpc.Request(BookRequest), response: *rpc.Response(Book)) Answer {
    return .{ .app = app, .ctx = ctx, .request = request, .response = response };
}

const read_book: connect.Method = .{ .service = "test.Books", .name = "ReadBook", .Request = BookRequest, .Response = Book, .stream_type = .unary, .idempotency = .no_side_effects };
const methods = .{
    .{ support.get_book, answer },
    .{ support.archive_book, answer },
    .{ support.rename_book, answer },
    .{ support.create_book, answer },
    .{ support.title_of, answer },
};
const Fixture = support.FixtureOf(support.RouterOf(.{
    rpc.post(App, read_book, answer, support.options),
    rpc.get(App, read_book, answer, support.options),
} ++ rpc.http(App, methods, support.options)));

/// It is too large for a test's stack.
threadlocal var fixture: Fixture align(@alignOf(Fixture)) = undefined;

const path = "/test.Books/ReadBook";
/// `{"name":"n","pageSize":3}` in the binary format of protobuf, and the book of that name.
const request_octets = "\x0a\x01n\x30\x03";
const book_octets = "\x0a\x01n\x18\x03";
const envelope = "\x00\x00\x00\x00\x05";

fn expect(call: support.Call, status: u10, body: []const u8) !void {
    fixture = .{};
    fixture.send(call);
    try testing.expectEqualStrings(body, fixture.engine.text());
    try testing.expectEqual(status, @intFromEnum(fixture.engine.status.?));
    try testing.expectEqual(1, fixture.app.calls);
    try testing.expectEqual(1, fixture.app.finishes);
    try testing.expectEqual(0, fixture.app.waiting.count());
}

const ok = 200;
const not_found = 404;

test "a Connect call waits, in each codec and as a GET" {
    try expect(.{ .method = "POST", .path = path, .content_type = "application/json", .body = "{\"name\":\"n\",\"pageSize\":3}" }, ok, "{\"name\":\"n\",\"pages\":3}");
    try expect(.{ .method = "POST", .path = path, .content_type = "application/proto", .body = request_octets }, ok, book_octets);
    try expect(.{ .path = path, .query = "connect=v1&encoding=json&message=%7B%22name%22%3A%22n%22%7D" }, ok, "{\"name\":\"n\"}");
    try expect(.{ .method = "POST", .path = path, .content_type = "application/json", .body = "{\"name\":\"" ++ support.missing_name ++ "\"}" }, not_found, "{\"code\":\"not_found\",\"message\":\"no such book\"}");
}

test "a gRPC and a gRPC-Web call wait" {
    try expect(.{ .method = "POST", .path = path, .content_type = "application/grpc", .body = envelope ++ request_octets }, ok, envelope ++ book_octets);
    fixture = .{};
    fixture.send(.{ .method = "POST", .path = path, .content_type = "application/grpc-web", .body = envelope ++ request_octets });
    try testing.expect(std.mem.startsWith(u8, fixture.engine.text(), envelope ++ book_octets ++ "\x80"));
}

test "a transcoded call waits, and keeps the fields of its path, its query and its body" {
    try expect(.{ .path = "/v1/shelves/1/books/2", .query = "pageSize=3" }, ok, "{\"name\":\"shelves/1/books/2\",\"pages\":3}");
    try expect(.{ .method = "POST", .path = "/v1/shelves/1/books/2:archive", .content_type = "application/json", .body = "{}" }, ok, "{\"name\":\"shelves/1/books/2\"}");
    try expect(.{ .method = "POST", .path = "/v1/shelves/1/books/2:rename", .content_type = "application/json", .body = "{\"title\":\"t\"}" }, ok, "{\"name\":\"shelves/1/books/2\",\"title\":\"t\"}");
    try expect(.{ .method = "POST", .path = "/v1/shelves/9/books", .content_type = "application/json", .body = "{\"title\":\"t\"}" }, ok, "{\"name\":\"shelves/9\",\"title\":\"t\"}");
    try expect(.{ .path = "/v1/shelves/1/books/2/title" }, ok, "\"\"");
}

test "a transcoded call that no rule takes, and one that its rule refuses, give their calls back" {
    fixture = .{};
    fixture.send(.{ .method = "POST", .path = "/v1/shelves/1/books/2:other", .content_type = "application/json", .body = "{}" });
    try testing.expectEqual(0, fixture.app.calls);
    try testing.expectEqual(0, fixture.app.waiting.count());
    fixture.send(.{ .path = "/v1/shelves/1/books/2", .query = "pageSize=%zz" });
    try testing.expectEqual(0, fixture.app.calls);
    try testing.expectEqual(0, fixture.app.waiting.count());
}
