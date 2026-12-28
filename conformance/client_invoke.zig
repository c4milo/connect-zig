//! One call of the conformance client, as docs/testing_clients.md in the conformance suite lays
//! out each stream type's steps ("Stream types"). A unary or server-stream call sends its one
//! message in one body. A unary call reads its response whole once it finished, and each stream
//! reads each answer as its piece arrives (decision 18 as amended). A client or bidirectional
//! stream writes each message with its `Sender`; a full-duplex one reads an answer before it sends
//! the next message.
//!
//! The steps run in order, and each wait turns the transport until what it waits for happened.
//! The client keeps its own deadline: when the call's timeout passes first, it cancels the call
//! and reports `deadline_exceeded` (Connect protocol, "Timeouts"; PROTOCOL-HTTP2.md,
//! "Timeout": the deadline binds the client too).
//!
//! `Invocation(method)` holds a call's state; the steps are functions of it, in this file and in
//! `client_reading.zig`. The client holds one `Invocation` of each method in its `State`
//! (decision 42), since colibri reads and writes a call until it finished.
const std = @import("std");
const assert = std.debug.assert;
const connect = @import("connect");
const client = @import("colibri").client;
const rpc = @import("connect_colibri");
const constants = @import("constants.zig");
const client_transport = @import("client_transport.zig");
const Transport = client_transport.Transport;
const Plan = @import("client_plan.zig").Plan;
const Result = @import("client_result.zig").Result;
const Buffers = @import("client_buffers.zig").Buffers;
const reading = @import("client_reading.zig");

/// What a call reports when the client stops it.
pub const canceled: connect.RpcError = .{ .code = .canceled, .message = "the client canceled the call" };
const past_deadline: connect.RpcError = .{ .code = .deadline_exceeded, .message = "the call's deadline passed" };
const given_up: connect.RpcError = .{ .code = .unknown, .message = "the client gave up waiting for the call" };

/// What stops a call before it starts.
pub const StartError = connect.client.RequestError || connect.websocket.metadata.EncodeError || client.RequestError || error{WrongMessageCount};

/// What carries a call: an HTTP exchange, or one WebSocket connection (decision 61).
pub const Carrier = enum { http, websocket };

/// No wait ends early.
const forever = std.math.maxInt(u64);

/// The call of `method` a case runs, over `carrier`.
pub fn Invocation(comptime method: connect.Method, comptime carrier: Carrier) type {
    const call_options: rpc.ClientCallOptions = .{ .pool = client_transport.Pool };
    return struct {
        const Self = @This();
        pub const rpc_method = method;
        pub const websocket = carrier == .websocket;
        /// The response arrives in pieces.
        pub const streamed = method.stream_type != .unary;
        const sends_stream = method.stream_type == .client_stream or method.stream_type == .bidi_stream;
        /// docs/testing_clients.md, "Interacting with the test runner": a unary or client-stream
        /// call that fails has no payload, so its response is read once it ended.
        pub const single_response = method.stream_type == .unary or method.stream_type == .client_stream;

        call: if (websocket) rpc.ClientWebSocketCall(method, call_options) else rpc.ClientCall(method, call_options),
        transport: *Transport,
        /// The memory of the call's request and response, and of the reading of it.
        buffers: *Buffers,
        plan: *const Plan,
        result: *Result,
        messages: []const method.Request,
        storage: connect.client.Storage,
        /// The client's deadline, and the instant it gives the call up past it.
        deadline_ns: ?u64,
        give_up_ns: u64,
        /// The exchange finished, or the client stopped it: either way no event follows.
        finished: bool = false,
        stopped: bool = false,
        headers_seen: bool = false,
        /// The answers a full-duplex stream waits to have read before it sends on.
        payloads_wanted: u32 = 0,
        /// What the streamed response's end-stream message or trailers frame carried.
        metadata: []const connect.Header = &.{},

        /// Runs the call of `messages` over `transport` as `plan` says, and records its outcome in
        /// `result`.
        pub fn run(self: *Self, transport: *Transport, buffers: *Buffers, plan: *const Plan, messages: []const method.Request, result: *Result) StartError!void {
            const now = transport.now_ns();
            self.* = .{
                .call = undefined,
                .transport = transport,
                .buffers = buffers,
                .plan = plan,
                .result = result,
                .messages = messages,
                .storage = buffers.storage(plan.receive_limit),
                .deadline_ns = if (plan.timeout_ns) |timeout_ns| now + timeout_ns else null,
                .give_up_ns = now + (plan.timeout_ns orelse 0) + constants.client_call_ns_max,
            };
            if (websocket) try run_websocket(self) else if (sends_stream) try run_stream(self) else try run_whole(self);
            reading.record_metadata(self);
        }

        fn on_event(context: *anyopaque, event: client.Event) void {
            const self: *Self = @ptrCast(@alignCast(context));
            pass_event(self, event);
        }
    };
}

fn listen(self: anytype) void {
    const Self = @TypeOf(self.*);
    self.transport.listen(.{ .context = self, .on_event = Self.on_event });
}

/// Hands the call one event of its exchange.
fn pass_event(self: anytype, event: client.Event) void {
    switch (event) {
        .headers => {
            self.headers_seen = true;
            self.call.on_headers(self.storage);
        },
        .body => |piece| {
            self.call.on_body(piece.len);
            reading.read_arrived(self);
        },
        // A piece the pool could not take ends the call, which `finished` reports.
        .body_taken => self.call.on_body_taken() catch {},
        .finished => self.finished = true,
        else => unreachable,
    }
}

pub fn ended(self: anytype) bool {
    return self.finished or self.stopped;
}

/// Cancels the exchange, and the call ends with `failure`. The pool reports nothing more of it.
/// A call over WebSocket sends its Close frame first, which `wait_closed` waits for (Connect
/// protocol, "Connection Closure": a client that cancels, or whose deadline expires, closes
/// with 1000).
pub fn stop(self: anytype, failure: connect.RpcError) void {
    const Self = @TypeOf(self.*);
    assert(!ended(self));
    if (Self.websocket) self.call.cancel(failure) else self.transport.pool_of().cancel(self.call.id, self.transport.now_ns());
    self.stopped = true;
    self.result.failure = failure;
}

/// Turns the transport until colibri closed the connection of a stopped call over WebSocket,
/// whose Close frame ends its request body. Past the close wait, the client cancels the
/// exchange.
fn wait_closed(self: anytype) void {
    assert(self.stopped);
    const until_ns = self.transport.now_ns() + constants.client_close_wait_ns;
    for (0..constants.client_turns_max) |_| {
        if (self.finished) return;
        if (self.transport.now_ns() >= until_ns) break;
        self.transport.turn(until_ns);
    }
    self.transport.pool_of().cancel(self.call.id, self.transport.now_ns());
}

/// What a wait waits for.
const Until = enum { end, headers, piece_taken, payloads };

fn done(self: anytype, until: Until) bool {
    return switch (until) {
        .end => false,
        .headers => self.headers_seen,
        .piece_taken => !self.call.outgoing.holding,
        // The answer waited for arrived, or none more will.
        .payloads => self.result.payloads >= self.payloads_wanted or (self.headers_seen and self.call.reader.done),
    };
}

/// Turns the transport until `until` holds, the call ends, or `until_ns` passes. The client's
/// deadline stops the call where it passes.
fn wait(self: anytype, until_ns: u64, until: Until) void {
    for (0..constants.client_turns_max) |_| {
        if (ended(self) or done(self, until)) return;
        const now = self.transport.now_ns();
        const deadline_ns = self.deadline_ns orelse forever;
        if (now >= deadline_ns) return stop(self, past_deadline);
        if (now >= self.give_up_ns) return stop(self, given_up);
        if (now >= until_ns) return;
        self.transport.turn(@min(until_ns, deadline_ns, self.give_up_ns));
    }
    stop(self, given_up);
}

/// Reads the response of a call that finished, and its outcome at `now_ns` against the client's
/// deadline.
fn read_end(self: anytype, now_ns: u64) void {
    assert(self.finished);
    assert(!self.stopped);
    var response = self.call.read(self.storage);
    reading.read_http(self, &response);
    self.result.failure = outcome_at(self.result.failure, self.deadline_ns, now_ns);
}

/// The outcome of a finished call, read at `now_ns`. A server may end a call at its deadline
/// with a reset whose code is CANCEL, which reads `canceled` (PROTOCOL-HTTP2.md, "Errors"), and
/// the reset may arrive before the client's own timer runs. The deadline binds the client too
/// (PROTOCOL-HTTP2.md, "Timeout"): past it, a call the server canceled is `deadline_exceeded`,
/// as grpc-go's and grpc-java's clients report it.
fn outcome_at(failure: ?connect.RpcError, deadline_ns: ?u64, now_ns: u64) ?connect.RpcError {
    const seen = failure orelse return null;
    const at_ns = deadline_ns orelse return failure;
    if (seen.code != .canceled) return failure;
    return if (now_ns >= at_ns) past_deadline else failure;
}

/// The steps of a unary or server-stream call (docs/testing_clients.md, "Unary" and "Server
/// stream").
fn run_whole(self: anytype) StartError!void {
    const Self = @TypeOf(self.*);
    if (self.messages.len != 1) return error.WrongMessageCount;
    const buffers = self.buffers.call(Self.streamed);
    if (Self.streamed) {
        try self.call.init_server_stream(&self.plan.client, {}, &self.plan.options, &self.messages[0], &buffers);
    } else {
        try self.call.init(&self.plan.client, {}, &self.plan.options, self.messages, &buffers);
    }
    try self.call.start(self.transport.pool_of());
    listen(self);
    cancel_after_close(self);
    wait(self, forever, .end);
    if (!self.stopped) read_end(self, self.transport.now_ns());
}

/// A cancel after the send side closed waits its delay, then cancels a call still running.
fn cancel_after_close(self: anytype) void {
    const delay_ms = switch (self.plan.cancel) {
        .after_close_send_ms => |delay_ms| delay_ms,
        else => return,
    };
    wait(self, self.transport.now_ns() + @as(u64, delay_ms) * constants.nanos_per_milli, .end);
    if (!ended(self)) stop(self, canceled);
}

/// The steps of a client or bidirectional stream (docs/testing_clients.md, "Client stream",
/// "Half-Duplex Bidi Stream" and "Full-Duplex Bidi Stream").
fn run_stream(self: anytype) StartError!void {
    try self.call.init_stream(&self.plan.client, {}, &self.plan.options, &self.buffers.call(true));
    try self.call.start(self.transport.pool_of());
    listen(self);
    send_all(self);
    if (!ended(self)) close_or_cancel(self);
    wait(self, forever, .end);
    if (!self.stopped) read_end(self, self.transport.now_ns());
}

/// The steps of a client or bidirectional stream over one WebSocket connection (decision 61):
/// the steps of `run_stream`, once the handshake's response arrived.
fn run_websocket(self: anytype) StartError!void {
    const random: rpc.ClientWebSocketRandom = .{ .context = self.transport, .fill_fn = fill_random };
    try self.call.init(&self.plan.client, {}, &self.plan.options, &.{ .deflate = self.buffers.websocket_deflate() }, random, &self.buffers.websocket_call());
    try self.call.start(self.transport.pool_of());
    listen(self);
    // Colibri decision 191: the tunnel takes no message before the handshake's response.
    wait(self, forever, .headers);
    send_all(self);
    if (!ended(self)) close_or_cancel(self);
    wait(self, forever, .end);
    if (self.stopped) return wait_closed(self);
    read_end(self, self.transport.now_ns());
}

/// The source of a WebSocket call's nonce and masking keys: the transport's generator, which
/// the system seeded (RFC 6455 §10.3).
fn fill_random(context: *anyopaque, octets: []u8) void {
    const transport: *Transport = @ptrCast(@alignCast(context));
    transport.csprng.random().bytes(octets);
}

/// Cancels in place of closing the send side, or closes it, as the plan says.
fn close_or_cancel(self: anytype) void {
    if (self.plan.cancel == .before_close_send) return stop(self, canceled);
    var sender = self.call.sender();
    // A close the pool cannot take ends the call, which `finished` reports.
    sender.close_send() catch {};
    cancel_after_close(self);
}

/// Sends each message after its delay. A message the call ended before counts as unsent, with
/// each after it. A full-duplex stream waits for an answer after each message, or for the
/// answers' end.
fn send_all(self: anytype) void {
    for (self.messages, 0..) |*message, index| {
        if (self.plan.delay_ns > 0) wait(self, self.transport.now_ns() + self.plan.delay_ns, .end);
        if (ended(self) or !send(self, message)) {
            self.result.unsent = @intCast(self.messages.len - index);
            return;
        }
        if (!self.plan.full_duplex) continue;
        self.payloads_wanted = self.result.payloads + 1;
        wait(self, forever, .payloads);
    }
}

/// Writes one message, waiting for the pool to take the piece before it when it must.
fn send(self: anytype, message: anytype) bool {
    var sender = self.call.sender();
    for (0..constants.client_turns_max) |_| {
        sender.send(message) catch |failure| switch (failure) {
            error.PieceHeld => {
                wait(self, forever, .piece_taken);
                if (ended(self)) return false;
                continue;
            },
            else => return false,
        };
        return true;
    }
    return false;
}

test "a call the server canceled past the client's deadline is deadline_exceeded" {
    const testing = std.testing;
    const deadline_ns = 2 * constants.nanos_per_milli;
    const server_canceled: connect.RpcError = .{ .code = .canceled, .message = "the server canceled the stream" };
    const refused: connect.RpcError = .{ .code = .unavailable, .message = "the server refused the stream" };
    try testing.expectEqual(connect.Code.deadline_exceeded, outcome_at(server_canceled, deadline_ns, deadline_ns).?.code);
    try testing.expectEqual(connect.Code.deadline_exceeded, outcome_at(server_canceled, deadline_ns, deadline_ns + 1).?.code);
    // Before the deadline, and with no deadline, the cancel stays the server's.
    try testing.expectEqual(connect.Code.canceled, outcome_at(server_canceled, deadline_ns, deadline_ns - 1).?.code);
    try testing.expectEqual(connect.Code.canceled, outcome_at(server_canceled, null, deadline_ns).?.code);
    // Another failure, and no failure, stay as they are past the deadline.
    try testing.expectEqual(connect.Code.unavailable, outcome_at(refused, deadline_ns, deadline_ns + 1).?.code);
    try testing.expectEqual(@as(?connect.RpcError, null), outcome_at(null, deadline_ns, deadline_ns + 1));
}

/// A finished call for the test of `read_end`: its response is the one the test gives it.
const Finished = struct {
    pub const rpc_method = @import("connectrpc_conformance_v1_service").ConformanceService.unary;
    pub const single_response = true;
    pub const websocket = false;

    call: struct {
        response: connect.client.Response,

        fn read(call: *const @This(), _: connect.client.Storage) connect.client.Response {
            return call.response;
        }
    },
    storage: connect.client.Storage,
    plan: *const struct { cancel: @FieldType(Plan, "cancel") },
    result: *Result,
    metadata: []const connect.Header = &.{},
    deadline_ns: ?u64,
    finished: bool = true,
    stopped: bool = false,

    fn find(_: *const anyopaque, _: []const u8) ?[]const u8 {
        return null;
    }
};

test "a finished call reads its outcome against the client's deadline" {
    const testing = std.testing;
    const deadline_ns = 2 * constants.nanos_per_milli;
    var space: [4][64]u8 = undefined;
    const storage: connect.client.Storage = .{
        .scratch = .{ .message = &space[0], .work = &space[1], .tokens = &space[2] },
        .octets = &space[3],
        .details = &.{},
        .metadata = &.{},
    };
    const wire_format: connect.WireFormat = .{ .protocol = .grpc, .codec = .proto, .enveloped = true };
    const lookup: connect.Lookup = .{ .context = &space, .find_fn = Finished.find };
    const shared: connect.Client = .{ .cpu_features = .target() };
    var response = shared.response(wire_format, &.{ .status = connect.constants.protocol.status.ok, .headers = lookup, .body = "" }, &storage);
    response.done = true;
    response.failure = .{ .code = .canceled, .message = "the server canceled the stream" };
    const lists = try testing.allocator.create(@import("client_result.zig").Lists);
    defer testing.allocator.destroy(lists);
    var result: Result = .{ .bytes = &space[3], .lists = lists };
    var finished: Finished = .{ .call = .{ .response = response }, .storage = storage, .plan = &.{ .cancel = .none }, .result = &result, .deadline_ns = deadline_ns };
    read_end(&finished, deadline_ns - 1);
    try testing.expectEqual(connect.Code.canceled, result.failure.?.code);
    read_end(&finished, deadline_ns);
    try testing.expectEqual(connect.Code.deadline_exceeded, result.failure.?.code);
}
