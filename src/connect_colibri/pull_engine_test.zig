//! A stream that sends before its client does, over colibri's own engine (decision 33 as amended on
//! 2026-12-27). The fixture of the other tests reports each event itself, so it cannot show which
//! ones colibri reports.
const std = @import("std");
const testing = std.testing;
const connect = @import("connect");
const server = @import("colibri").server;
const rpc = @import("connect_colibri.zig");
const support = @import("pull_test_support.zig");
const Note = support.Note;

const Engine = server.Engine(.{ .tcp_connections = 1, .quic_connections = 0 });
const output_bytes = 1_024;
/// Events that one input or one wake brings at most.
const events_max = 8;
const start_ns = 1_000;
/// The client's timeout, as `request_text` names it, and when its request ends before that.
const timeout_ns = 9_000_000_000;
const request_end_ns = 4_000_000_000;

/// The head of a request whose client sends no message yet. h11 marks its body as open.
const request_text = "POST /test.Svc/Chat HTTP/1.1\r\nHost: a.example\r\nContent-Type: application/grpc-web+proto\r\nGrpc-Timeout: 9S\r\nTransfer-Encoding: chunked\r\n\r\n";

const App = struct {
    cpu_features: @FieldType(support.App, "cpu_features") = support.cpu_features,
    codings: rpc.Codings = .{},
    /// The text of the one note, once the program has it.
    text: []const u8 = "",
    handle: server.RequestHandle = .none,
};

const Feed = struct {
    pub const State = struct { is_sent: bool = false };

    pub fn on_message(_: *App, _: *rpc.Context, _: *State, _: *const rpc.Request(Note), _: *rpc.ResponseStream(Note)) ?connect.RpcError {
        return null;
    }

    pub fn on_end(_: *App, _: *rpc.Context, _: *State, _: *const rpc.AnyRequest, _: *rpc.ResponseStream(Note)) ?connect.RpcError {
        return null;
    }

    pub fn next(app: *App, ctx: *rpc.Context, state: *State, response: *rpc.Response(Note)) rpc.Next {
        app.handle = ctx.handle();
        if (state.is_sent or app.text.len == 0) return .wait;
        state.is_sent = true;
        response.message.text = app.text;
        return .message;
    }
};

fn on_error(_: *App, _: *server.RequestContext, _: *const server.Request, _: anyerror, response: *server.Response) void {
    response.status = .internal_server_error;
}

const Router = server.Router(App, .{
    .error_handler = on_error,
    .routes = .{rpc.post(App, support.chat, Feed, .{ .message_bytes = support.note_len })},
}, .{ .requests = 1, .response_buffer_bytes = support.response_bytes, .request_body_bytes = support.response_bytes, .request_header_bytes = 0 });

/// The end of a chunked body (RFC 9112 §7.1).
const request_end_text = "0\r\n\r\n";

/// It is too large for a test's stack.
const Fixture = struct {
    app: App,
    router: Router,
    engine: Engine,
    config: server.Config,
    connection: server.ConnectionHandle,
    received: server.ReceiveResult,
    now_ns: u64,
    /// colibri reads a socket's octets in place, and may write there.
    request: [request_text.len]u8,
    output: [output_bytes]u8,

    fn receive(self: *Fixture, bytes: []u8) !void {
        var rest = bytes;
        for (0..events_max) |_| {
            self.engine.receive(.{ .stream = .{ .connection = self.connection, .bytes = rest } }, self.now_ns, &self.received);
            rest = rest[self.received.consumed..];
            if (self.received.event) |*event| _ = self.router.handle(&self.app, &self.engine, event);
            if (self.received.event == null and self.received.consumed == 0) return;
        }
        return error.TooManyEvents;
    }

    /// Starts the server, and sends the head of a request.
    fn open(self: *Fixture) !void {
        self.app = .{};
        self.router = .{};
        self.now_ns = start_ns;
        self.config = .{ .cpu_features = support.cpu_features };
        try self.engine.init(&self.config, .{ .unix_seconds = 0, .monotonic_ns = start_ns });
        self.connection = self.engine.accept(.{ .tls = false }, start_ns).?;
        self.request = request_text.*;
        try self.receive(&self.request);
        try testing.expectEqual(0, self.sent().len);
    }

    /// What the server has to send to the client's socket.
    fn sent(self: *Fixture) []const u8 {
        return self.output[0..self.engine.send_stream(self.connection, &self.output, self.now_ns)];
    }
};
threadlocal var fixture: Fixture align(@alignOf(Fixture)) = undefined;

test "a server sends its first message to a client that sent only its head" {
    try fixture.open();
    fixture.app.text = "the first word";
    try testing.expect(fixture.router.wake(&fixture.engine, fixture.app.handle));
    try fixture.receive(&.{});
    try testing.expect(std.mem.indexOf(u8, fixture.sent(), fixture.app.text) != null);
}

test "a client's timeout counts from the start of its call, and not from the end of its request" {
    try fixture.open();
    fixture.now_ns = start_ns + request_end_ns;
    var end = request_end_text.*;
    try fixture.receive(&end);
    fixture.now_ns = start_ns + timeout_ns - 1;
    try fixture.receive(&.{});
    try testing.expectEqual(0, fixture.sent().len);
    fixture.now_ns += 1;
    try fixture.receive(&.{});
    // statuscodes.md: DEADLINE_EXCEEDED is 4.
    try testing.expect(std.mem.indexOf(u8, fixture.sent(), "grpc-status: 4") != null);
}
