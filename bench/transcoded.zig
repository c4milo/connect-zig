//! The transcoded calls: the get, list and create calls of the transcoding benchmark
//! (`tools/transcoding_bench/transcoding_bench_calls.py`), in memory, through the routes of its
//! server, `tools/transcoding_bench/zig/library.zig` (design §8 step 65). The program hands
//! colibri's `server.Router` the events an engine reports, as bench/call.zig does: the request's
//! head, its body with its end if it has one, and the request's end. So a count holds the router,
//! the transcoded route, the JSON codec and the handler, and no framing, TLS or socket.
//!
//! Each call sends the load's request: its method, its path and query, and its JSON body.
//! `prepare` checks the status and the body of each call's reply once, before any run.
const std = @import("std");
const assert = std.debug.assert;
const server = @import("colibri").server;
const http = @import("colibri").http;
const service = @import("transcoding_library");
const routed_call = @import("call.zig");
const constants = @import("constants.zig");

/// The calls of the transcoding benchmark's load.
pub const Operation = enum {
    get,
    list,
    create,

    /// The name the table prints, beside the message's.
    pub fn label(operation: Operation) []const u8 {
        return switch (operation) {
            .get => "transcoded get",
            .list => "transcoded list",
            .create => "transcoded create",
        };
    }
};

const operation_count = std.enums.values(Operation).len;

/// One call as the load sends it, and the reply connect-zig writes to it.
const Request = struct {
    method: []const u8,
    /// The path and the query, as h2's `:path` holds them.
    target: []const u8,
    /// The octets of `target` before its `?`.
    path_len: usize,
    body: ?[]const u8,
    reply: []const u8,
};

/// The calls' requests and replies. `tools/transcoding_bench/transcoding_bench_calls.py` holds
/// the same calls, and its probe asks each server for the same answers.
const requests = std.enums.EnumArray(Operation, Request).init(.{
    // The variable `name` takes four segments of the path: {name=shelves/*/books/*}.
    .get = of("GET", "/v1/shelves/1/books/dune", null,
        \\{"name":"shelves/1/books/dune","title":"Dune","author":"Frank Herbert","pages":412,"genre":"GENRE_FICTION"}
    ),
    // The query fills `page_size` and `genre`, and `response_body` makes the reply the list alone.
    .list = of("GET", "/v1/shelves/1/books?pageSize=5&genre=GENRE_SCIENCE", null,
        \\[{"name":"shelves/1/books/cosmos","title":"Cosmos","author":"Carl Sagan","pages":365,"genre":"GENRE_SCIENCE"}]
    ),
    // The path fills `parent`, the query `book_id`, and the body the field `book`.
    .create = of("POST", "/v1/shelves/2/books?bookId=emma",
        \\{"title":"Emma","author":"Jane Austen","pages":474,"genre":"GENRE_FICTION"}
    ,
        \\{"name":"shelves/2/books/emma","title":"Emma","author":"Jane Austen","pages":474,"genre":"GENRE_FICTION"}
    ),
});

fn of(comptime method: []const u8, comptime target: []const u8, comptime body: ?[]const u8, comptime reply: []const u8) Request {
    const path_len = comptime std.mem.indexOfScalar(u8, target, '?') orelse target.len;
    return .{ .method = method, .target = target, .path_len = path_len, .body = body, .reply = reply };
}

fn on_error(_: *service.App, _: *server.RequestContext, _: *const server.Request, _: anyerror, response: *server.Response) void {
    response.status = .internal_server_error;
}

/// The transcoded calls, with the router of the benchmark's server. `main` holds them in its
/// `State` (decision 42).
pub const Calls = struct {
    const Router = server.Router(service.App, .{
        .error_handler = on_error,
        .routes = service.table,
    }, .{ .requests = constants.call_requests, .response_buffer_bytes = constants.call_response_bytes, .request_body_bytes = constants.call_body_bytes, .request_header_bytes = 0 });

    app: service.App,
    router: Router,
    engine: routed_call.Engine,
    sections: [operation_count]http.FieldSection,
    /// Each section's lines, which colibri's `Headers` reads through a pointer.
    lines: [operation_count]http.FieldSection.Slice,
    /// The reader of a head's body: the route reads a body through `on_data`.
    head_body: std.Io.Reader,
    reply: [constants.call_body_len]u8,

    /// Writes each call's head, and checks one call of each.
    pub fn prepare(calls: *Calls) !void {
        // The build target's features, as bench/call.zig takes them, so that
        // `tools/perf_check.sh` counts the same paths on every machine of an architecture.
        calls.app = .{ .cpu_features = .target() };
        calls.router.init();
        calls.engine = .{};
        calls.head_body = .fixed(&.{});
        for (std.enums.values(Operation)) |operation| {
            const index = @intFromEnum(operation);
            const section = &calls.sections[index];
            section.init();
            // The load sends a body as JSON, and names no content type without one.
            if (requests.get(operation).body != null) try section.append("content-type", "application/json");
            calls.lines[index] = section.slice();
        }
        for (std.enums.values(Operation)) |operation| _ = try calls.reply_of(operation);
    }

    /// The reply of one call of `operation`, which must equal the reply that `requests` holds.
    pub fn reply_of(calls: *Calls, operation: Operation) ![]const u8 {
        calls.engine.kept = &calls.reply;
        defer calls.engine.kept = null;
        try calls.call(operation);
        if (calls.engine.status != .ok) return error.CallFailed;
        const reply = calls.reply[0..calls.engine.body_len];
        if (!std.mem.eql(u8, reply, requests.get(operation).reply)) return error.ReplyDiffers;
        return reply;
    }

    /// The octets of a call's reply, which the table reports: a GET sends no body.
    pub fn bytes(operation: Operation) usize {
        return requests.get(operation).reply.len;
    }

    /// One call: its head, its body with its end if it has one, and its end, as an engine reports
    /// them. Out of line, as bench/call.zig's `Exchange.call` is.
    noinline fn call(calls: *Calls, operation: Operation) !void {
        const request = requests.getPtrConst(operation);
        assert(request.body != null or std.mem.eql(u8, request.method, "GET"));
        calls.engine.ended = false;
        calls.engine.body_len = 0;
        const query_start = @min(request.path_len + 1, request.target.len);
        try calls.handle(.{ .request = .{
            .id = routed_call.request_id,
            .method = request.method,
            .version = routed_call.h2_version,
            .target = request.target,
            .scheme = "http",
            .authority = "bench.example",
            .path = request.target[0..request.path_len],
            .query = if (request.path_len < request.target.len) request.target[query_start..] else null,
            .headers = .init(&calls.lines[@intFromEnum(operation)]),
            .body = &calls.head_body,
            .end = request.body == null,
        } });
        if (request.body) |body| {
            try calls.handle(.{ .body = .{ .id = routed_call.request_id, .user_data = calls.engine.user_data, .bytes = body, .end = true } });
        }
        if (!calls.engine.ended) return error.CallUnfinished;
        try calls.handle(.{ .finished = .{ .id = routed_call.request_id, .user_data = calls.engine.user_data, .result = .sent } });
    }

    fn handle(calls: *Calls, received: server.Event) !void {
        if (calls.router.handle(&calls.app, &calls.engine, &received) != .taken) return error.EventRefused;
    }

    /// What `measure` and the instruction count run: `iterations` calls of one operation.
    pub fn runner(calls: *Calls, operation: Operation) Runner {
        return .{ .calls = calls, .operation = operation };
    }
};

pub const Runner = struct {
    calls: *Calls,
    operation: Operation,

    pub fn run(runner: Runner, iterations: u64) !void {
        assert(iterations > 0);
        for (0..iterations) |_| try runner.calls.call(runner.operation);
    }
};
