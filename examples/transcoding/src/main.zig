//! Example: transcoded calls, which a service answers from the `google.api.http` rules of its
//! schema.
//!
//! Each method of the library service holds a rule, so the generated `Routes` serves the method
//! through HTTP transcoding too (decision 57). The check sends plain HTTP requests, as curl does,
//! and compares each reply's status and JSON body:
//!
//! - a GET whose path names a book, by each of the method's two rules;
//! - a GET whose query selects the books of a shelf, and whose reply is the list alone;
//! - a POST and a PATCH whose body is one field of the request;
//! - a POST with a verb, whose body is the whole request;
//! - a DELETE, an error as a `google.rpc.Status`, and a path no rule takes.
//!
//! A Connect call then reads a book through the same handler. One round runs over h2, and one
//! over h3.
//!
//! Run it with `zig build run`.
const std = @import("std");
const connect = @import("connect_zig").connect;
const client = @import("connect_zig").colibri.client;
const harness = @import("harness");
const library = @import("library");
const constants = @import("constants.zig");
const app_file = @import("app.zig");
const App = app_file.App;
const Router = app_file.Router;

pub const Error = error{CallWrong};

const dune =
    \\{"name":"shelves/1/books/dune","title":"Dune","author":"Frank Herbert","pages":412,"genre":"GENRE_FICTION"}
;
const cosmos =
    \\{"name":"shelves/1/books/cosmos","title":"Cosmos","author":"Carl Sagan","pages":365,"genre":"GENRE_SCIENCE"}
;

/// A transcoded request, and the status and the body that its reply must hold.
const Expected = struct {
    method: []const u8,
    path: []const u8,
    body: []const u8 = "",
    status: client.Status = .ok,
    reply: []const u8,
};

/// The calls of one round. Each reads or changes a shelf of its own, so the server may answer
/// them in any order.
const expected_calls = [_]Expected{
    // The variable `name` takes four segments of the path.
    .{ .method = "GET", .path = "/v1/shelves/1/books/dune", .reply = dune },
    // The method's second rule: `name` takes each segment after /v1/books/.
    .{ .method = "GET", .path = "/v1/books/shelves/1/books/dune", .reply = dune },
    // The query holds `page_size` and `genre`. `response_body` names the list, so the reply's
    // body is a JSON array.
    .{ .method = "GET", .path = "/v1/shelves/1/books?pageSize=5&genre=GENRE_SCIENCE", .reply = "[" ++ cosmos ++ "]" },
    // The path holds `parent`, the query `book_id`, and the body the field `book`.
    .{
        .method = "POST",
        .path = "/v1/shelves/2/books?bookId=emma",
        .body =
        \\{"title":"Emma","author":"Jane Austen","pages":474,"genre":"GENRE_FICTION"}
        ,
        .reply =
        \\{"name":"shelves/2/books/emma","title":"Emma","author":"Jane Austen","pages":474,"genre":"GENRE_FICTION"}
        ,
    },
    // The path holds `book.name`, a field of the message that the body holds.
    .{
        .method = "PATCH",
        .path = "/v1/shelves/3/books/ulysses",
        .body =
        \\{"title":"Ulysses","author":"James Joyce","pages":732}
        ,
        .reply =
        \\{"name":"shelves/3/books/ulysses","title":"Ulysses","author":"James Joyce","pages":732}
        ,
    },
    // The verb `lend` follows the variable. The body is the whole request, but for `name`.
    .{
        .method = "POST",
        .path = "/v1/shelves/4/books/solaris:lend",
        .body =
        \\{"reader":"ana"}
        ,
        .reply =
        \\{"name":"shelves/4/books/solaris","title":"Solaris","author":"Stanislaw Lem","pages":204,"genre":"GENRE_FICTION","reader":"ana"}
        ,
    },
    .{ .method = "DELETE", .path = "/v1/shelves/5/books/walden", .reply = "{}" },
    // An error is a google.rpc.Status in JSON, under the HTTP status of its code.
    .{
        .method = "GET",
        .path = "/v1/shelves/9/books/none",
        .status = .not_found,
        .reply =
        \\{"code":5,"message":"the library holds no book of this name"}
        ,
    },
    // A body that is no JSON of the field `book`.
    .{
        .method = "POST",
        .path = "/v1/shelves/2/books?bookId=persuasion",
        .body =
        \\{"pages":"many"}
        ,
        .status = .bad_request,
        .reply =
        \\{"code":3,"message":"malformed message"}
        ,
    },
    // No rule takes the path, so colibri's router answers, with no body.
    .{ .method = "GET", .path = "/v1/shelves", .status = .not_found, .reply = "" },
};

/// A request with a body states its type (RFC 9110 §8.3).
const json_headers = [_]client.Header{.{ .name = "content-type", .value = "application/json" }};

/// A transcoded call, as any HTTP client sends it: connect-zig holds no client for HTTP transcoding
/// (decision 57).
const TranscodedCall = struct {
    request: client.Request,
    response: client.Response,
    headers: [constants.reply_header_bytes]u8,
    body: [constants.reply_body_bytes]u8,

    fn init(call: *TranscodedCall, expected: *const Expected) void {
        call.request = .{
            .method = expected.method,
            .path = expected.path,
            .headers = if (expected.body.len == 0) &.{} else &json_headers,
            .body = expected.body,
        };
        call.response = .{ .headers = .{ .buffer = &call.headers }, .body = &call.body };
    }

    fn expect(call: *const TranscodedCall, expected: *const Expected) Error!void {
        const response = &call.response;
        if (response.result == .response and response.status == expected.status and
            std.mem.eql(u8, response.body_received(), expected.reply)) return;
        std.debug.print("transcoding: {s} {s} answered wrongly\n", .{ expected.method, expected.path });
        return error.CallWrong;
    }
};

const GetBookCall = harness.Call(library.LibraryService.get_book, .{});

/// All the program holds, which `main` allocates once (decision 42). colibri reads and writes
/// each call until its round ends, so the calls live here.
const State = struct {
    app: App,
    /// What the program's Connect calls share: the CPU features it detected (decision 51).
    client: connect.Client,
    rounds: harness.Rounds(App, Router),
    calls: [expected_calls.len]TranscodedCall,
    get_book: GetBookCall,
};

pub fn main(init: std.process.Init) !void {
    // Not `create`, which fills all of State with the undefined pattern and so makes
    // each of its pages resident at the start (decision 48).
    const state_memory = init.arena.allocator().rawAlloc(@sizeOf(State), .of(State), @returnAddress()) orelse
        return error.OutOfMemory;
    const state: *State = @ptrCast(@alignCast(state_memory));
    // The program detects the CPU's features once, as it starts.
    state.app = .{ .cpu_features = .detect() };
    state.client = .{ .cpu_features = state.app.cpu_features };
    try state.rounds.init(&state.app);
    defer state.rounds.deinit();
    try round(state, .{ .h11 = false, .h3 = false }, .h2);
    try round(state, .{ .h11 = false, .h2 = false }, .h3);
    std.debug.print("transcoding: every call answered as expected over h2 and h3\n", .{});
}

fn round(state: *State, protocols: client.Protocols, expected: client.Protocol) !void {
    const rounds = &state.rounds;
    // Each round starts from the same books.
    state.app.library.init();
    try rounds.begin(protocols);
    for (&state.calls, &expected_calls) |*call, *expected_call| {
        call.init(expected_call);
        try rounds.request(&call.request, &call.response);
    }
    // The same method over Connect, in JSON: one handler answers both.
    try state.get_book.init(&state.client, {}, &.{ .codec = .json }, &.{.{ .name = "shelves/1/books/cosmos" }});
    try rounds.request(&state.get_book.call.request, &state.get_book.call.response);
    try rounds.finish(expected);

    for (&state.calls, &expected_calls) |*call, *expected_call| try call.expect(expected_call);
    var response = state.get_book.call.read(rounds.storage());
    const book = try response.next(library.Book) orelse return error.CallWrong;
    if (!std.mem.eql(u8, book.title, "Cosmos")) return error.CallWrong;
    try harness.expect_end(&response, library.Book);
    std.debug.print("transcoding: over {s}, {d} transcoded calls and 1 Connect call answered as expected\n", .{ @tagName(expected), expected_calls.len });
}
