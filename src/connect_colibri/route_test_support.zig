//! What the tests of a POST route's streams share: a route of each stream type that a type
//! handler serves, and a server stream's function handler, over the engine of
//! `pull_test_support.zig`. Test-only.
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
pub const Router = server.Router(App, .{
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
pub fn fixture_of(app: App) Fixture {
    test_pool = .{};
    return .{ .app = app, .engine = .{}, .routed = .init(Router, &test_pool) };
}

/// The notes a server stream gives: more than the response memory holds.
pub const notes_long = 200;

/// The content type of each protocol a POST speaks.
pub const content_types = [_][]const u8{ "application/connect+proto", "application/grpc+proto", "application/grpc-web+proto" };

/// A route's path, and whether its call starts only once its request ended: a server stream's
/// interceptors run with its one request.
pub const Shape = struct { path: []const u8, whole_request: bool };

pub const shapes = [_]Shape{
    .{ .path = "/test.Svc/Gather", .whole_request = false },
    .{ .path = "/test.Svc/Echo", .whole_request = false },
    .{ .path = "/test.Svc/Count", .whole_request = true },
    .{ .path = "/test.Svc/Chat", .whole_request = false },
};
