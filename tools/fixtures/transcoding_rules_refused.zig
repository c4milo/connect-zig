//! The fixture of `zig build transcoding-check` (decision 57, `build/transcoding_check.zig`). The
//! build option `case` names two methods with their `google.api.http` rules, and the fixture
//! compiles their transcoded routes alone. Each case but `accepted` holds a rule that no route
//! serves, and its compile must fail with the case's message. `accepted` holds two rules that share
//! a pattern, and its compile must succeed.
const std = @import("std");
const connect = @import("connect");
const proto = @import("protobuf");
const rpc = @import("connect_colibri");
const case = @import("transcoding_case").case;

const Book = struct {
    name: []const u8 = "",
    title: []const u8 = "",
    pub const FieldNumber = enum(u29) { name = 1, title = 2 };
    pub const protobuf: proto.Descriptor = .{ .full_name = "test.Book", .fields = &.{
        proto.field_of(FieldNumber.name, .string, .{}),
        proto.field_of(FieldNumber.title, .string, .{ .json_name = "heading" }),
    } };
};

const BookRequest = struct {
    name: []const u8 = "",
    book: ?Book = null,
    tags: proto.Repeated([]const u8, .string) = .{},
    pub const FieldNumber = enum(u29) { name = 1, book = 2, tags = 3 };
    pub const protobuf: proto.Descriptor = .{ .full_name = "test.BookRequest", .fields = &.{
        proto.field_of(FieldNumber.name, .string, .{}),
        proto.field_of(FieldNumber.book, .message, .{ .json_name = "volume" }),
        proto.field_of(FieldNumber.tags, .string, .{}),
    } };
};

const App = struct {};

fn serve(_: *App, _: *rpc.Context, _: *const rpc.Request(BookRequest), _: *rpc.Response(Book)) ?connect.RpcError {
    return null;
}

/// A type handler, which a unary method does not take.
const Streamed = struct {};

// A rule names a body's field and a response's field as the .proto file does (http.proto,
// HttpRule.body), so `book` and `title` have JSON names of their own here.

/// One case: the rule of the method `First`, and the rule of `Second`.
const Case = struct {
    name: []const u8,
    first: connect.HttpRule,
    second: connect.HttpRule = .{ .method = "GET", .path = "/v1/other/{name}" },
};

const book_path = "/v1/{name=shelves/*/books/*}";
/// One segment more than `connect.constants.limits.template_segments_max`.
const long_path = "/a" ** (connect.constants.limits.template_segments_max + 1);

const cases = [_]Case{
    .{ .name = "accepted", .first = .{ .method = "POST", .path = book_path ++ ":archive", .body = "book", .response_body = "title" }, .second = .{ .method = "POST", .path = book_path ++ ":rename", .body = "*" } },
    .{ .name = "template_malformed", .first = .{ .method = "GET", .path = "/v1/{name" } },
    .{ .name = "field_twice", .first = .{ .method = "GET", .path = "/v1/{name}/{name}" } },
    .{ .name = "template_too_long", .first = .{ .method = "GET", .path = long_path } },
    .{ .name = "literal_escaped", .first = .{ .method = "GET", .path = "/v1/a%20b/{name}" } },
    .{ .name = "verb_escaped", .first = .{ .method = "GET", .path = "/v1/{name}:a%20b" } },
    .{ .name = "rules_same", .first = .{ .method = "GET", .path = "/v1/other/{name}" } },
    .{ .name = "verbs_same", .first = .{ .method = "POST", .path = "/v1/{name}:archive" }, .second = .{ .method = "POST", .path = "/v1/{name}:archive" } },
    .{ .name = "variable_unknown", .first = .{ .method = "GET", .path = "/v1/{missing}" } },
    .{ .name = "variable_not_message", .first = .{ .method = "GET", .path = "/v1/{name.first}" } },
    .{ .name = "variable_repeated", .first = .{ .method = "GET", .path = "/v1/{tags}" } },
    .{ .name = "variable_no_text", .first = .{ .method = "GET", .path = "/v1/{book}" } },
    .{ .name = "body_unknown", .first = .{ .method = "POST", .path = "/v1/{name}", .body = "missing" } },
    .{ .name = "body_json_name", .first = .{ .method = "POST", .path = "/v1/{name}", .body = "volume" } },
    .{ .name = "body_field_path", .first = .{ .method = "POST", .path = "/v1/{name}", .body = "book.title" } },
    .{ .name = "response_body_unknown", .first = .{ .method = "GET", .path = "/v1/{name}", .response_body = "missing" } },
    .{ .name = "response_body_json_name", .first = .{ .method = "GET", .path = "/v1/{name}", .response_body = "heading" } },
    .{ .name = "handler_type", .first = .{ .method = "GET", .path = "/v1/{name}" } },
};

fn chosen() Case {
    for (cases) |each| {
        if (std.mem.eql(u8, each.name, case)) return each;
    }
    @compileError("transcoding-check names no case " ++ case);
}

fn method(comptime name: []const u8, comptime rule: connect.HttpRule) connect.Method {
    return .{ .service = "test.Books", .name = name, .Request = BookRequest, .Response = Book, .stream_type = .unary, .http = &.{rule} };
}

export fn transcoding_case() callconv(.c) void {
    comptime {
        const rules = chosen();
        const first = if (std.mem.eql(u8, case, "handler_type")) Streamed else serve;
        const entries = rpc.http(App, .{ .{ method("First", rules.first), first }, .{ method("Second", rules.second), serve } }, .{});
        // A route's state is the first thing colibri's router reads of it.
        for (entries) |entry| _ = entry[2].State;
    }
}
