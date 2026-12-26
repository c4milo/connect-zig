//! What the tests of the calls that wait share: handlers and an interceptor with frames written
//! by hand, the work that they wait for, and their routes. Test-only.
const std = @import("std");
const connect = @import("connect");
const server = @import("colibri").server;
const rpc = @import("../connect_colibri.zig");
const support = @import("../pull_test_support.zig");

const App = support.App;
const Note = support.Note;

/// What a test tells the handlers, and what they did. The one row stands for a query's answer.
pub const Work = struct {
    /// The row, once it arrived.
    row: ?[]const u8 = null,
    /// What a handler does with its row.
    ending: enum { answer, fail, break_off } = .answer,
    /// The rollback of a stopped handler ended.
    is_rolled_back: bool = false,
    /// The interceptor's session, once it arrived.
    session: enum { none, good, bad } = .none,
    begun: u32 = 0,
    rollbacks: u32 = 0,
    ended: u32 = 0,
    sessions: u32 = 0,
    token: u64 = 0,
    deadline_ns: u64 = 0,
    /// The text of the request that the handler read after its last wait.
    asked: [support.note_len]u8 = undefined,
    asked_len: usize = 0,
    messages: u32 = 0,
};

const gone: connect.RpcError = .{ .code = .not_found, .message = "no such row" };

/// A unary handler: it waits for a row and answers with it. Stopped, it waits for a rollback.
const Lookup = struct {
    app: *App,
    ctx: *rpc.Context,
    request: *const rpc.Request(Note),
    response: *rpc.Response(Note),
    phase: enum { start, row, rollback } = .start,
    is_stopped: bool = false,

    pub const WaitResult = anyerror!void;

    pub fn wait_poll(frame: *Lookup) ?WaitResult {
        const work = &frame.app.work;
        if (frame.phase == .start) {
            work.begun += 1;
            work.token = frame.ctx.wait_token();
            work.deadline_ns = frame.ctx.deadline_ns();
            frame.phase = .row;
        }
        if (frame.phase == .row and frame.is_stopped) {
            work.rollbacks += 1;
            frame.phase = .rollback;
        }
        if (frame.phase == .rollback) {
            if (!work.is_rolled_back) return null;
            frame.keep_asked();
            work.ended += 1;
            return error.Stopped;
        }
        const row = work.row orelse return null;
        work.ended += 1;
        return frame.answer(row);
    }

    fn answer(frame: *Lookup, row: []const u8) WaitResult {
        frame.keep_asked();
        switch (frame.app.work.ending) {
            .answer => frame.response.message.text = try frame.ctx.copy(row),
            .fail => return frame.ctx.fail(gone),
            .break_off => return error.OutOfRows,
        }
    }

    fn keep_asked(frame: *Lookup) void {
        const text = frame.request.message.text;
        @memcpy(frame.app.work.asked[0..text.len], text);
        frame.app.work.asked_len = text.len;
    }

    pub fn wait_stop(frame: *Lookup) void {
        frame.is_stopped = true;
    }
};

pub fn look_up(app: *App, ctx: *rpc.Context, request: *const rpc.Request(Note), response: *rpc.Response(Note)) Lookup {
    return .{ .app = app, .ctx = ctx, .request = request, .response = response };
}

const decimal = 10;

/// A server stream: it sends as many notes as its request names, and waits for space for each.
const Watch = struct {
    app: *App,
    request: *const rpc.Request(Note),
    stream: *rpc.WaitingResponseStream(Note),
    note: Note = .{},
    text: [support.note_len]u8 = undefined,
    given: u32 = 0,
    sending: ?rpc.WaitingResponseStream(Note).Send = null,

    pub const WaitResult = anyerror!void;

    pub fn wait_poll(frame: *Watch) ?WaitResult {
        const total = std.fmt.parseInt(u32, frame.request.message.text, decimal) catch unreachable;
        // Bounded: each pass sends a note, or returns.
        for (0..total + 1) |_| {
            if (frame.sending) |*sending| {
                const result = sending.wait_poll() orelse return null;
                frame.sending = null;
                result catch |failure| {
                    frame.app.work.ended += 1;
                    return failure;
                };
                frame.app.work.messages += 1;
            }
            if (frame.given == total) break;
            frame.note.text = support.note_text(frame.given, &frame.text);
            frame.given += 1;
            frame.sending = frame.stream.send(&frame.note);
        }
        frame.app.work.ended += 1;
        return {};
    }

    pub fn wait_stop(frame: *Watch) void {
        if (frame.sending) |*sending| sending.wait_stop();
    }
};

fn watch(app: *App, _: *rpc.Context, request: *const rpc.Request(Note), stream: *rpc.WaitingResponseStream(Note)) Watch {
    return .{ .app = app, .request = request, .stream = stream };
}

/// An interceptor that waits for the caller's session.
pub const Session = struct {
    app: *App,
    ctx: *rpc.Context,

    pub const WaitResult = anyerror!void;

    pub fn on_call(app: *App, ctx: *rpc.Context, _: *const rpc.AnyRequest, _: *rpc.AnyResponse) Session {
        if (app.time_limit_ns) |span_ns| ctx.end_after(span_ns, support.time_is_up);
        return .{ .app = app, .ctx = ctx };
    }

    pub fn wait_poll(frame: *Session) ?WaitResult {
        frame.app.work.token = frame.ctx.wait_token();
        switch (frame.app.work.session) {
            .none => return null,
            .good => frame.app.work.sessions += 1,
            .bad => return frame.ctx.fail(.{ .code = .unauthenticated, .message = "no session" }),
        }
    }

    pub fn wait_stop(frame: *Session) void {
        frame.app.work.session = .bad;
    }
};

/// A handler that never waits, behind an interceptor that does.
fn echo(_: *App, _: *rpc.Context, request: *const rpc.Request(Note), response: *rpc.Response(Note)) ?connect.RpcError {
    response.message.text = request.message.text;
    return null;
}

fn method_of(comptime name: []const u8, comptime stream_type: connect.StreamType) connect.Method {
    return .{ .service = "test.Waits", .name = name, .Request = Note, .Response = Note, .stream_type = stream_type, .idempotency = .unknown };
}

pub const guarded: rpc.RouteOptions = options: {
    var options = support.options;
    options.interceptors = &.{ support.Watch, Session };
    break :options options;
};

fn on_error(_: *App, _: *server.RequestContext, _: *const server.Request, _: anyerror, response: *server.Response) void {
    response.status = .internal_server_error;
}

pub const Router = server.Router(App, .{
    .error_handler = on_error,
    .routes = .{
        rpc.post(App, method_of("LookUp", .unary), look_up, support.options),
        rpc.post(App, method_of("Watch", .server_stream), watch, support.options),
        rpc.post(App, method_of("Guarded", .unary), echo, guarded),
        rpc.post(App, method_of("GuardedLookUp", .unary), look_up, guarded),
    },
}, .{ .requests = 1, .response_buffer_bytes = support.response_bytes, .request_body_bytes = support.response_bytes, .request_header_bytes = 0 });

threadlocal var test_router: Router align(@alignOf(Router)) = undefined;

/// A fixture whose events go to `Router`, over an engine that takes each octet.
pub fn start(fixture: *support.Fixture) void {
    test_router = .{};
    fixture.* = .{ .app = .{}, .engine = .{ .window = support.stream_len_max }, .routed = .init(Router, &test_router) };
}

/// What serves the routes, as `WaitingCalls.wake` takes it.
pub const Host = struct {
    engine: *support.Engine,

    pub fn wake(host: Host, handle: server.RequestHandle) bool {
        return test_router.wake(host.engine, handle);
    }
};

/// Wakes the call whose handler kept its token, as a program's loop does with an answer.
pub fn wake(fixture: *support.Fixture) bool {
    return wake_token(fixture, fixture.app.work.token);
}

pub fn wake_token(fixture: *support.Fixture, token: u64) bool {
    return fixture.app.waiting.wake(&fixture.app, Host{ .engine = &fixture.engine }, token, 0);
}
