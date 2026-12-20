//! The tests of a POST route's end of a call whose request ends before the route ends the call
//! (decision 60 as amended on 2026-12-20): the client goes away, resets its stream, or a timeout
//! of colibri ends the request. The interceptors' `on_finish` sees `canceled` once for each call
//! that their `on_call` let in, through colibri's router and the engine of
//! `pull_test_support.zig`.
const std = @import("std");
const testing = std.testing;
const connect = @import("connect");
const server = @import("colibri").server;
const rpc = @import("connect_colibri.zig");
const support = @import("pull_test_support.zig");

const App = support.App;
const Note = support.Note;

const gather: connect.Method = .{ .service = "test.Svc", .name = "Gather", .Request = Note, .Response = Note, .stream_type = .client_stream, .idempotency = .unknown };
const echo: connect.Method = .{ .service = "test.Svc", .name = "Echo", .Request = Note, .Response = Note, .stream_type = .bidi_stream, .idempotency = .unknown };

/// A client stream that answers with the last note once its client ends the request.
const Gatherer = struct {
    pub const State = struct { notes: u32 = 0 };

    pub fn on_message(_: *App, _: *rpc.Context, state: *State, _: *const rpc.Request(Note)) ?connect.RpcError {
        state.notes += 1;
        return null;
    }

    pub fn on_end(_: *App, _: *rpc.Context, _: *State, _: *const rpc.AnyRequest, _: *rpc.Response(Note)) ?connect.RpcError {
        return null;
    }
};

/// A bidirectional stream with no `next`, which echoes each note at once.
const Echoer = struct {
    pub const State = struct {};

    pub fn on_message(_: *App, _: *rpc.Context, _: *State, request: *const rpc.Request(Note), response: *rpc.ResponseStream(Note)) ?connect.RpcError {
        response.send(&request.message) catch return .{ .code = .resource_exhausted };
        return null;
    }

    pub fn on_end(_: *App, _: *rpc.Context, _: *State, _: *const rpc.AnyRequest, _: *rpc.ResponseStream(Note)) ?connect.RpcError {
        return null;
    }
};

fn on_error(_: *App, _: *server.RequestContext, _: *const server.Request, _: anyerror, response: *server.Response) void {
    response.status = .internal_server_error;
}

/// A route of each stream type a type handler serves, and a server stream's function handler.
const Router = server.Router(App, .{
    .error_handler = on_error,
    .routes = .{
        rpc.post(App, gather, Gatherer, support.options),
        rpc.post(App, echo, Echoer, support.options),
        rpc.post(App, support.count, support.Counter, support.options),
        rpc.post(App, support.chat, support.Chatter, support.options),
        rpc.post(App, .{ .service = "test.Fn", .name = "Count", .Request = Note, .Response = Note, .stream_type = .server_stream, .idempotency = .unknown }, support.on_count, support.options),
    },
}, .{ .requests = 1, .response_buffer_bytes = support.response_bytes, .request_body_bytes = support.response_bytes, .request_header_bytes = 0 });

const Fixture = support.Fixture;

/// The router of this file's routes, which a test's fixture passes its events to. It lasts as
/// long as the fixture that names it.
threadlocal var test_pool: Router align(@alignOf(Router)) = undefined;

/// A fixture whose events go to `test_pool`, which starts empty.
fn fixture_of(app: App) Fixture {
    test_pool = .{};
    return .{ .app = app, .engine = .{}, .routed = .init(Router, &test_pool) };
}

/// The notes a server stream gives: more than the response memory holds.
const notes_long = 200;

/// The content type of each protocol a POST speaks.
const content_types = [_][]const u8{ "application/connect+proto", "application/grpc+proto", "application/grpc-web+proto" };

/// A route's path, and whether its call starts only once its request ended: a server stream's
/// interceptors run with its one request.
const Shape = struct { path: []const u8, whole_request: bool };

const shapes = [_]Shape{
    .{ .path = "/test.Svc/Gather", .whole_request = false },
    .{ .path = "/test.Svc/Echo", .whole_request = false },
    .{ .path = "/test.Svc/Count", .whole_request = true },
    .{ .path = "/test.Svc/Chat", .whole_request = false },
};

/// Each way a request ends with no reply that its route wrote.
const cancels = [_]server.Result{
    .{ .cancelled = .peer_reset },
    .{ .cancelled = .closed },
    .{ .cancelled = .{ .timeout = .idle } },
    .{ .cancelled = .program },
};

test "decision 60: a POST stream's interceptors see canceled once when its request ends first" {
    for (shapes) |shape| for (content_types) |content_type| for (cancels) |result| {
        var fixture = fixture_of(.{});
        // The engine takes no octet, so a stream of `notes_long` notes waits for room.
        fixture.call(shape.path, content_type, notes_long, shape.whole_request);
        try testing.expectEqual(@as(usize, 1), fixture.app.calls);
        try testing.expectEqual(@as(usize, 0), fixture.app.finishes);
        fixture.finish(result);
        try testing.expectEqual(@as(usize, 1), fixture.app.finishes);
        try testing.expectEqual(@as(?connect.Code, .canceled), fixture.app.outcome);
    };
}

test "decision 60: a POST stream that its route ended runs no second on_finish" {
    for (shapes) |shape| for (content_types) |content_type| {
        var fixture = fixture_of(.{});
        fixture.call(shape.path, content_type, 1, true);
        try fixture.drain(support.response_bytes);
        try testing.expectEqual(@as(usize, 1), fixture.app.finishes);
        try testing.expectEqual(@as(?connect.Code, null), fixture.app.outcome);
        fixture.finish(.sent);
        try testing.expectEqual(@as(usize, 1), fixture.app.finishes);
        try testing.expectEqual(@as(?connect.Code, null), fixture.app.outcome);
    };
}

test "decision 60: a POST stream that on_call refused runs no second on_finish" {
    for (shapes) |shape| for (content_types) |content_type| {
        var fixture = fixture_of(.{ .refuse_call = true });
        fixture.call(shape.path, content_type, 1, shape.whole_request);
        if (fixture.engine.owed) try fixture.drain(support.response_bytes);
        try testing.expectEqual(@as(usize, 1), fixture.app.finishes);
        try testing.expectEqual(@as(?connect.Code, .permission_denied), fixture.app.outcome);
        fixture.finish(.{ .cancelled = .peer_reset });
        try testing.expectEqual(@as(usize, 1), fixture.app.finishes);
        try testing.expectEqual(@as(?connect.Code, .permission_denied), fixture.app.outcome);
    };
}

test "decision 60: a request that ends before on_call runs reaches no interceptor" {
    // A server stream's interceptors run once its request ended, and a function handler's with
    // its whole request.
    for ([_][]const u8{ "/test.Svc/Count", "/test.Fn/Count" }) |path| for (content_types) |content_type| {
        var fixture = fixture_of(.{});
        fixture.call(path, content_type, 1, false);
        fixture.finish(.{ .cancelled = .peer_reset });
        try testing.expectEqual(@as(usize, 0), fixture.app.calls);
        try testing.expectEqual(@as(usize, 0), fixture.app.finishes);
    };
    // A request that the route refused at its head: a content type it does not serve.
    var fixture = fixture_of(.{});
    fixture.call("/test.Svc/Chat", "text/plain", 1, false);
    fixture.finish(.sent);
    try testing.expectEqual(@as(usize, 0), fixture.app.calls);
    try testing.expectEqual(@as(usize, 0), fixture.app.finishes);
}
