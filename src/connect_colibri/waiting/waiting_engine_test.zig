//! What a handler that waits reads of its request's context over colibri's own engine: the address of
//! the client, the instant of each event, and the request's span. The fixture of the other tests has
//! none of the three.
const std = @import("std");
const testing = std.testing;
const connect = @import("connect");
const server = @import("colibri").server;
const trace = @import("stdx").trace;
const rpc = @import("../connect_colibri.zig");
const support = @import("../pull_test_support.zig");
const Note = support.Note;

const Engine = server.Engine(.{ .tcp_connections = 1, .quic_connections = 0 });
const call_bytes = 65_536;
const ring_bytes = 16_384;
/// Any octet: the tracer makes its IDs from a run of it.
const random_octet = 7;
/// Events that one input or one wake brings at most.
const events_max = 8;
const request_ns = 1_000;
const wake_ns = 2_000;
/// 192.0.2.1, of the block that RFC 5737 §3 keeps for examples.
const client_octets = "\xc0\x00\x02\x01";
const client_port = 50_001;
const client: server.Address = .init(client_octets, client_port);
/// The program's number for the connection (colibri decision 209).
const connection_number = 5;

const request_text = "POST /test.Asks/Ask HTTP/1.1\r\nHost: a.example\r\nContent-Type: application/proto\r\nContent-Length: 0\r\n\r\n";

const App = struct {
    cpu_features: @FieldType(support.App, "cpu_features") = support.cpu_features,
    codings: rpc.Codings = .{},
    waiting: rpc.WaitingCalls(.{ .calls = 1, .call_bytes = call_bytes }) = .{},
    tracer: trace.Tracer = undefined,
    is_answered: bool = false,
    is_cleaned: bool = false,
    token: u64 = 0,
    /// What the handler read at its last step.
    seen: ?Seen = null,

    fn trace_of(app: *App) ?server.Trace {
        return .{ .tracer = &app.tracer, .now_ns = request_ns };
    }
};

const Seen = struct { client: ?server.Address, number: ?u64, now_ns: u64, has_span: bool };

/// It waits for the test. Stopped, it cleans up until the test says that it is done.
const Ask = struct {
    app: *App,
    ctx: *rpc.Context,
    is_stopped: bool = false,

    pub const WaitResult = anyerror!void;

    pub fn wait_poll(frame: *Ask) ?WaitResult {
        const app = frame.app;
        const request_context = frame.ctx.call.context;
        app.token = frame.ctx.wait_token();
        app.seen = .{ .client = request_context.client_address(), .number = request_context.connection_user_data(), .now_ns = request_context.now_ns(), .has_span = request_context.trace_context() != null };
        if (frame.is_stopped) return if (app.is_cleaned) error.Stopped else null;
        return if (app.is_answered) {} else null;
    }

    pub fn wait_stop(frame: *Ask) void {
        frame.is_stopped = true;
    }
};

fn ask(app: *App, ctx: *rpc.Context, _: *const rpc.Request(Note), _: *rpc.Response(Note)) Ask {
    return .{ .app = app, .ctx = ctx };
}

fn on_error(_: *App, _: *server.RequestContext, _: *const server.Request, _: anyerror, response: *server.Response) void {
    response.status = .internal_server_error;
}

const method: connect.Method = .{ .service = "test.Asks", .name = "Ask", .Request = Note, .Response = Note, .stream_type = .unary, .idempotency = .unknown };
const Router = server.Router(App, .{
    .error_handler = on_error,
    .trace = App.trace_of,
    .routes = .{rpc.post(App, method, ask, .{ .message_bytes = support.note_len })},
}, .{ .requests = 1, .response_buffer_bytes = support.response_bytes, .request_body_bytes = support.response_bytes, .request_header_bytes = 0 });

/// It is too large for a test's stack.
const Fixture = struct {
    app: App,
    router: Router,
    engine: Engine,
    ring: [ring_bytes]u8 align(trace.constants.record_align),
    config: server.Config,
    connection: server.ConnectionHandle,
    received: server.ReceiveResult,
    /// colibri reads a socket's octets in place, and may write there.
    request: [request_text.len]u8,

    fn start(self: *Fixture) !void {
        self.app = .{};
        self.app.tracer.init(&self.ring, &@splat(random_octet), &.{});
        self.router = .{};
        self.config = .{ .cpu_features = support.cpu_features };
        try self.engine.init(&self.config, .{ .unix_seconds = 0, .monotonic_ns = request_ns });
        self.connection = self.engine.accept(.{ .tls = false, .client_address = client, .user_data = connection_number }, request_ns).?;
        self.request = request_text.*;
        try self.receive(&self.request, request_ns);
    }

    /// Passes `bytes` and what follows from them to the routes.
    fn receive(self: *Fixture, bytes: []u8, now_ns: u64) !void {
        var rest = bytes;
        for (0..events_max) |_| {
            self.engine.receive(.{ .stream = .{ .connection = self.connection, .bytes = rest } }, now_ns, &self.received);
            rest = rest[self.received.consumed..];
            if (self.received.event) |*event| _ = self.router.handle(&self.app, &self.engine, event);
            if (self.received.event == null and self.received.consumed == 0) return;
        }
        return error.TooManyEvents;
    }

    /// `WaitingCalls.wake` calls it.
    pub fn wake(self: *Fixture, handle: server.RequestHandle) bool {
        return self.router.wake(&self.engine, handle);
    }

    fn wake_call(self: *Fixture) !void {
        try testing.expect(self.app.waiting.wake(&self.app, self, self.app.token, wake_ns));
    }
};
threadlocal var fixture: Fixture align(@alignOf(Fixture)) = undefined;

test "a handler that waits reads its client's address and number, the event's instant, and its span" {
    try fixture.start();
    try testing.expectEqualDeep(Seen{ .client = client, .number = connection_number, .now_ns = request_ns, .has_span = true }, fixture.app.seen.?);
    fixture.app.is_answered = true;
    try fixture.wake_call();
    try fixture.receive(&.{}, wake_ns);
    try testing.expectEqualDeep(Seen{ .client = client, .number = connection_number, .now_ns = wake_ns, .has_span = true }, fixture.app.seen.?);
}

test "a handler that cleans up after its client left has no address, number, or span" {
    try fixture.start();
    fixture.engine.transport_closed(fixture.connection);
    try fixture.receive(&.{}, wake_ns);
    // colibri gives the entry of the finished request, which holds the span, to the next one.
    fixture.app.is_cleaned = true;
    try fixture.wake_call();
    try testing.expectEqual(null, fixture.app.seen.?.client);
    try testing.expectEqual(null, fixture.app.seen.?.number);
    try testing.expect(!fixture.app.seen.?.has_span);
}
