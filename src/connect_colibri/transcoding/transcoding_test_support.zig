//! What the tests of the transcoded routes share: a service of books whose methods hold
//! `google.api.http` rules of each kind, its router, and an engine that keeps what the router
//! answers (decision 57; design §8 step 46).
const std = @import("std");
const assert = std.debug.assert;
const connect = @import("connect");
const proto = @import("protobuf");
const platform = @import("stdx").platform;
const server = @import("colibri").server;
const http = @import("colibri").http;
const rpc = @import("../connect_colibri.zig");

pub const Book = struct {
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

/// The request of each method: the names a path fills, a field a body fills, and a field a
/// query fills.
pub const BookRequest = struct {
    name: []const u8 = "",
    parent: []const u8 = "",
    root: []const u8 = "",
    path: []const u8 = "",
    book: ?Book = null,
    page_size: i32 = 0,
    pub const FieldNumber = enum(u29) { name = 1, parent = 2, root = 3, path = 4, book = 5, page_size = 6 };
    pub const protobuf: proto.Descriptor = .{ .full_name = "test.BookRequest", .fields = &.{
        proto.field_of(FieldNumber.name, .string, .{}),
        proto.field_of(FieldNumber.parent, .string, .{}),
        proto.field_of(FieldNumber.root, .string, .{}),
        proto.field_of(FieldNumber.path, .string, .{}),
        proto.field_of(FieldNumber.book, .message, .{}),
        proto.field_of(FieldNumber.page_size, .int32, .{ .json_name = "pageSize" }),
    } };
};

fn method(comptime name: []const u8, comptime stream_type: connect.StreamType, comptime rules: []const connect.HttpRule) connect.Method {
    return .{ .service = "test.Books", .name = name, .Request = BookRequest, .Response = Book, .stream_type = stream_type, .http = rules };
}

const book_path = "/v1/{name=shelves/*/books/*}";

pub const get_book = method("GetBook", .unary, &.{.{ .method = "GET", .path = book_path }});
pub const search_books = method("SearchBooks", .unary, &.{.{ .method = "GET", .path = "/v1/books:search" }});
pub const archive_book = method("ArchiveBook", .unary, &.{.{ .method = "POST", .path = book_path ++ ":archive", .body = "*" }});
pub const rename_book = method("RenameBook", .unary, &.{.{ .method = "POST", .path = book_path ++ ":rename", .body = "book" }});
/// A rule with `**` and a verb, and an additional binding with two variables.
pub const read_file = method("ReadFile", .unary, &.{
    .{ .method = "GET", .path = "/v1/files/{path=**}:download" },
    .{ .method = "GET", .path = "/v1/{root}/files/{path}" },
});
/// A verb after `**`, with a `*` before it, and a `**` with no verb.
pub const move_file = method("MoveFile", .unary, &.{.{ .method = "POST", .path = "/v1/{root}/files/{path=**}:move" }});
pub const list_files = method("ListFiles", .unary, &.{.{ .method = "GET", .path = "/v1/lists/{path=**}" }});
pub const create_book = method("CreateBook", .unary, &.{.{ .method = "POST", .path = "/v1/{parent=shelves/*}/books", .body = "book" }});
pub const update_book = method("UpdateBook", .unary, &.{.{ .method = "PATCH", .path = "/v1/{book.name=shelves/*/books/*}", .body = "book" }});
pub const title_of = method("TitleOf", .unary, &.{.{ .method = "GET", .path = book_path ++ "/title", .response_body = "title" }});
/// A stream's rule gets no route (decision 57).
pub const watch_books = method("WatchBooks", .server_stream, &.{.{ .method = "GET", .path = "/v1/books:watch" }});
pub const plain = method("Plain", .unary, &.{});
pub const any_book = method("AnyBook", .unary, &.{.{ .method = "*", .path = "/v1/any/{name}" }});
pub const head_book = method("HeadBook", .unary, &.{.{ .method = "HEAD", .path = "/v1/heads/{name}" }});
/// A DELETE rule with a verb, and rules of a custom kind and of HEAD, on the pattern of a book.
pub const drop_book = method("DropBook", .unary, &.{.{ .method = "DELETE", .path = book_path ++ ":drop" }});
pub const lock_book = method("LockBook", .unary, &.{.{ .method = "LOCK", .path = book_path }});
pub const peek_book = method("PeekBook", .unary, &.{.{ .method = "HEAD", .path = book_path ++ ":peek" }});
/// A PUT rule, on a pattern of its own.
pub const replace_cover = method("ReplaceCover", .unary, &.{.{ .method = "PUT", .path = "/v1/covers/{name}", .body = "book" }});

pub const App = struct {
    cpu_features: platform.CpuFeatures = @import("../pull_test_support.zig").cpu_features,
    codings: rpc.Codings = .{},
    /// What the interceptor saw: the calls it let in, their protocol and method, and each end.
    calls: usize = 0,
    finishes: usize = 0,
    protocol: ?connect.Protocol = null,
    path: []const u8 = "",
    outcome: ?connect.Code = null,
    /// The calls that wait, for `waiting/waiting_protocol_test.zig`, and the token of the last.
    waiting: rpc.WaitingCalls(.{ .calls = 1, .call_bytes = waiting_call_bytes }) = .{},
    token: u64 = 0,
};

const waiting_call_bytes = 65_536;

/// An interceptor that records each call and how it ended.
pub const Watch = struct {
    pub fn on_call(app: *App, ctx: *rpc.Context, _: *const rpc.AnyRequest, _: *rpc.AnyResponse) ?connect.RpcError {
        app.calls += 1;
        app.protocol = ctx.protocol();
        app.path = ctx.path();
        return null;
    }

    pub fn on_finish(app: *App, _: *rpc.Context, _: *rpc.AnyResponse, failure: ?connect.RpcError) ?connect.RpcError {
        app.finishes += 1;
        app.outcome = if (failure) |rpc_failure| rpc_failure.code else null;
        return failure;
    }
};

/// The name of the book that each handler fails to find.
pub const missing_name = "shelves/0/books/0";

const Handler = fn (*App, *rpc.Context, *const rpc.Request(BookRequest), *rpc.Response(Book)) ?connect.RpcError;

/// A handler that answers with what it read. The name is the first one the request holds. The
/// title is the request's book's, its root, or `label`. The pages are the query's and the book's.
fn answer(comptime label: []const u8) Handler {
    return struct {
        fn call(_: *App, _: *rpc.Context, request: *const rpc.Request(BookRequest), response: *rpc.Response(Book)) ?connect.RpcError {
            const message = &request.message;
            if (std.mem.eql(u8, message.name, missing_name)) return .{ .code = .not_found, .message = "no such book" };
            const book: Book = message.book orelse .{};
            response.message = .{
                .name = first(&.{ message.name, book.name, message.parent, message.path }),
                .title = first(&.{ book.title, message.root, label }),
                .pages = message.page_size + book.pages,
            };
            // A transcoded reply has no place for a trailer, so none of it goes out (decision 57).
            response.add_trailer("x-shelf", "1") catch return .{ .code = .internal };
            return null;
        }
    }.call;
}

/// The first text of `texts` that holds an octet, or empty.
fn first(texts: []const []const u8) []const u8 {
    for (texts) |text| {
        if (text.len != 0) return text;
    }
    return "";
}

/// Each method with its handler, as a generated `Routes` lists them. The stream and the method
/// with no rule get no route, so no request calls their handlers.
pub const methods = .{
    .{ get_book, answer("GetBook") },
    .{ search_books, answer("SearchBooks") },
    .{ archive_book, answer("ArchiveBook") },
    .{ rename_book, answer("RenameBook") },
    .{ read_file, answer("ReadFile") },
    .{ create_book, answer("CreateBook") },
    .{ update_book, answer("UpdateBook") },
    .{ title_of, answer("TitleOf") },
    .{ watch_books, {} },
    .{ plain, answer("Plain") },
    .{ any_book, answer("AnyBook") },
    .{ head_book, answer("HeadBook") },
    .{ drop_book, answer("DropBook") },
    .{ replace_cover, answer("ReplaceCover") },
};

fn on_error(_: *App, _: *server.RequestContext, _: *const server.Request, _: anyerror, response: *server.Response) void {
    response.status = .internal_server_error;
}

const message_bytes = 256;
const token_bytes = 64;
/// The router's space for one response and for one request body.
const router_bytes = 1024;
pub const options: rpc.RouteOptions = .{ .message_bytes = message_bytes, .token_bytes = token_bytes, .interceptors = &.{Watch} };

/// A router of `routes` over `App`, with space for one request.
pub fn RouterOf(comptime routes: anytype) type {
    return server.Router(App, .{ .error_handler = on_error, .routes = routes }, .{ .requests = 1, .response_buffer_bytes = router_bytes, .request_body_bytes = router_bytes, .request_header_bytes = 0 });
}

// A Connect route joined to the transcoded routes with `++`, as a generated `Routes` joins them.
pub const Router = RouterOf(.{rpc.post(App, plain, answer("Plain"), options)} ++ rpc.http(App, methods, options));

/// The smallest reply a server compresses: `compress_len_min` of `connect`'s `message_codec.zig`.
pub const compressed_reply_len_min = 1024;
/// The message space of `long_options`: a reply that the server compresses, with its quotes.
pub const long_message_bytes = compressed_reply_len_min + router_bytes;
/// Routes with space for a reply that the server compresses, Connect's and a transcoded route's, and
/// for a request's string of its length. The router's response space holds the compressed reply.
const long_options: rpc.RouteOptions = .{ .message_bytes = long_message_bytes, .token_bytes = long_message_bytes };
const LongRouter = RouterOf(.{rpc.post(App, plain, answer("Plain"), long_options)} ++ rpc.http(App, methods, long_options));

const field_len_max = 64;

/// An engine that keeps the status, the content type, the `Allow` value and the body of the
/// last response.
pub const Engine = struct {
    status: ?http.Status = null,
    content_type_octets: [field_len_max]u8 = undefined,
    content_type_len: usize = 0,
    allow_octets: [field_len_max]u8 = undefined,
    allow_len: usize = 0,
    content_encoding_octets: [field_len_max]u8 = undefined,
    content_encoding_len: usize = 0,
    /// The head's lines whose name starts with "trailer-", and the trailer sections.
    trailer_count: usize = 0,
    body_octets: [router_bytes]u8 = undefined,
    body_len: usize = 0,
    ended: bool = false,
    user_data: usize = 0,
    /// The program woke the request, and the router has not run it yet (colibri decision 199).
    woken: bool = false,

    pub fn respond(engine: *Engine, _: server.RequestId, response: server.ResponseHeader) server.SendError!void {
        engine.status = response.status;
        engine.ended = response.end;
        for (response.headers) |header| {
            if (std.mem.startsWith(u8, header.name, "trailer-")) engine.trailer_count += 1;
            if (std.mem.eql(u8, header.name, "content-type")) engine.content_type_len = kept(&engine.content_type_octets, header.value);
            if (std.mem.eql(u8, header.name, "allow")) engine.allow_len = kept(&engine.allow_octets, header.value);
            if (std.mem.eql(u8, header.name, "content-encoding")) engine.content_encoding_len = kept(&engine.content_encoding_octets, header.value);
        }
    }

    /// Copies `value` into `octets`, and returns its length.
    fn kept(octets: *[field_len_max]u8, value: []const u8) usize {
        @memcpy(octets[0..value.len], value);
        return value.len;
    }

    pub fn write_body(engine: *Engine, _: server.RequestId, body: server.ResponseBody) server.SendError!usize {
        @memcpy(engine.body_octets[engine.body_len..][0..body.bytes.len], body.bytes);
        engine.body_len += body.bytes.len;
        engine.ended = engine.ended or body.end;
        return body.bytes.len;
    }

    pub fn write_trailers(engine: *Engine, _: server.RequestId, _: []const http.Field) server.SendError!void {
        engine.trailer_count += 1;
        engine.ended = true;
    }

    pub fn set_user_data(engine: *Engine, _: server.RequestId, user_data: usize) error{RequestUnknown}!void {
        engine.user_data = user_data;
    }

    pub fn wake(engine: *Engine, _: server.RequestId) error{RequestUnknown}!void {
        engine.woken = true;
    }

    pub fn set_timer(_: *Engine, _: server.RequestId, _: ?u64) error{RequestUnknown}!void {}

    pub fn cancel(_: *Engine, _: server.RequestId) void {}

    pub fn expect_body(_: *Engine, _: server.RequestId, _: u64) void {}

    pub fn held_len(_: *Engine, _: server.RequestId) usize {
        return 0;
    }

    pub fn wait_release(_: *Engine, _: server.RequestId) void {}

    pub fn content_type(engine: *const Engine) []const u8 {
        return engine.content_type_octets[0..engine.content_type_len];
    }

    pub fn allow(engine: *const Engine) []const u8 {
        return engine.allow_octets[0..engine.allow_len];
    }

    pub fn content_encoding(engine: *const Engine) []const u8 {
        return engine.content_encoding_octets[0..engine.content_encoding_len];
    }

    pub fn text(engine: *const Engine) []const u8 {
        return engine.body_octets[0..engine.body_len];
    }
};

/// One request a test sends.
pub const Call = struct {
    method: []const u8 = "GET",
    path: []const u8,
    query: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
    content_encoding: ?[]const u8 = null,
    accept_encoding: ?[]const u8 = null,
    body: []const u8 = "",
};

/// A request's header section; it is too large for a test's stack.
threadlocal var test_section: http.FieldSection align(@alignOf(http.FieldSection)) = undefined;

const h2_major = 2;
const h2_version: server.Version = .{ .major = h2_major, .minor = 0 };

/// Writes the header lines `call` names into `test_section`.
fn write_lines(call: Call) void {
    test_section.init();
    if (call.content_type) |value| test_section.append("content-type", value) catch unreachable;
    if (call.content_encoding) |value| test_section.append("content-encoding", value) catch unreachable;
    if (call.accept_encoding) |value| test_section.append("accept-encoding", value) catch unreachable;
}

pub const Fixture = FixtureOf(Router);
/// A fixture whose routes have space for a reply that the server compresses.
pub const LongFixture = FixtureOf(LongRouter);

/// What sends a test's requests to a router of type `Pool`, and keeps its answers.
pub fn FixtureOf(comptime Pool: type) type {
    return struct {
        app: App = .{},
        engine: Engine = .{},
        pool: Pool = .{},
        sent: u64 = 0,

        const Self = @This();

        /// Sends `call` whole, and reports the request over once the router answered it.
        pub fn send(fixture: *Self, call: Call) void {
            fixture.engine = .{};
            fixture.sent += 1;
            const id: server.RequestId = @bitCast(@as(u128, fixture.sent));
            write_lines(call);
            // colibri's `Headers` reads the lines through this slice while the router handles the head.
            const lines = test_section.slice();
            var head_body: std.Io.Reader = .fixed(&.{});
            const ends = call.body.len == 0;
            fixture.handle(.{ .request = .{
                .id = id,
                .method = call.method,
                .version = h2_version,
                .target = call.path,
                .scheme = "https",
                .authority = "example.com",
                .path = call.path,
                .query = call.query,
                .headers = .init(&lines),
                .body = &head_body,
                .end = ends,
            } });
            if (!ends) fixture.handle(.{ .body = .{ .id = id, .user_data = fixture.engine.user_data, .bytes = call.body, .end = true } });
            if (!fixture.engine.ended) fixture.go_on(id);
            assert(fixture.engine.ended);
            fixture.handle(.{ .finished = .{ .id = id, .user_data = fixture.engine.user_data, .result = .sent } });
        }

        /// Wakes the call that waits, over other octets where its head's lines were.
        fn go_on(fixture: *Self, id: server.RequestId) void {
            write_lines(.{ .path = "", .content_type = "text/x-another-request", .accept_encoding = "none" });
            assert(fixture.app.waiting.wake(&fixture.app, Host{ .fixture = fixture }, fixture.app.token, 0));
            assert(fixture.engine.woken);
            fixture.handle(.{ .wake = .{ .id = id, .user_data = fixture.engine.user_data } });
        }

        const Host = struct {
            fixture: *Self,

            pub fn wake(host: Host, handle_of: server.RequestHandle) bool {
                return host.fixture.pool.wake(&host.fixture.engine, handle_of);
            }
        };

        fn handle(fixture: *Self, received: server.Event) void {
            const handled = fixture.pool.handle(&fixture.app, &fixture.engine, &received);
            assert(handled == .taken);
        }
    };
}
