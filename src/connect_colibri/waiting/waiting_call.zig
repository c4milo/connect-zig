//! One call of a route that waits (decision 63): its interceptors' `on_call`, its handler, and
//! its end. An interceptor or a handler waits when it returns a frame: a struct with
//!
//! - `WaitResult`, an error union of `void`;
//! - `wait_poll(*Frame) ?WaitResult`, which runs it until it waits, and returns null then;
//! - `wait_stop(*Frame) void`, which tells it to end. Polls go on until it has ended.
//!
//! The generator oruga writes such a function from one that reads from top to bottom. This module
//! names no generator, and a program may write a frame by hand.
//!
//! The steps of a call are each interceptor's `on_call` in order, then the handler. The call ends
//! once, with the handler's result, the first error, its deadline or the end of its request.
//! What still runs then is stopped, and it cleans up with no request.
const std = @import("std");
const assert = std.debug.assert;
const connect = @import("connect");
const server = @import("colibri").server;
const constants = @import("../constants.zig");
const call_file = @import("../call.zig");
const context_file = @import("../context.zig");
const dispatch = @import("../dispatch.zig");
const pull = @import("../pull.zig");
const route = @import("../route.zig");
const route_app = @import("../route_app.zig");
const waiting_calls = @import("waiting_calls.zig");
const waiting_send = @import("waiting_send.zig");
const Entry = waiting_calls.Entry;

/// What a call that waits keeps in the program's pool: the route's state, then what follows.
pub fn Memory(comptime spec: route.RouteSpec, comptime handler: anytype) type {
    return struct {
        pub const State = route.CallState(spec, handler);
        const machine_at = std.mem.alignForward(usize, @sizeOf(State), waiting_calls.memory_alignment);
        /// The octets that the call takes in the pool.
        pub const bytes = machine_at + @sizeOf(Machine(spec, handler));

        /// The state is first, so a route reads the head before it knows the method (`transcoding`).
        pub fn state_of(memory: [*]align(waiting_calls.memory_alignment) u8) *State {
            return @ptrCast(@alignCast(memory));
        }

        fn machine_of(state: *State) *Machine(spec, handler) {
            const memory: [*]u8 = @ptrCast(state);
            return @ptrCast(@alignCast(memory + machine_at));
        }
    };
}

fn Machine(comptime spec: route.RouteSpec, comptime handler: anytype) type {
    const Values = spec.options.Values;
    const list = spec.options.interceptors;
    const Res = spec.method.Response;
    const is_stream = spec.method.stream_type == .server_stream;
    return struct {
        /// The program's values, which the call keeps past its request, and the context that
        /// lends them.
        values: Values,
        request_context: server.RequestContext,
        context: context_file.Context,
        /// The body, which colibri holds during one callback alone. The message points into it.
        body: [body_bytes]u8,
        /// What `Context.reserve` gives the handler.
        storage: [spec.options.wait_storage_bytes orelse spec.options.message_bytes]u8,
        request: context_file.Request(spec.method.Request),
        /// Why the request holds no message. The interceptors run first.
        read_failure: ?connect.RpcError,
        response: Response,
        /// The step that runs, and whether `frame` holds its frame.
        step: usize,
        is_running: bool,
        frame: [frame_bytes]u8 align(waiting_calls.memory_alignment),
        outgoing: pull.Outgoing,
        /// The error of a call that passes its deadline.
        late: connect.RpcError,

        pub const body_bytes = spec.options.message_bytes + connect.constants.protocol.envelope_prefix_len;
        const Response = if (!is_stream) context_file.Response(Res) else if (dispatch.waits(handler)) waiting_send.WaitingResponseStream(Res) else context_file.ResponseStream(Res);
        const frame_bytes = largest: {
            var bytes: usize = 0;
            for (0..steps) |step| bytes = @max(bytes, @sizeOf(Frame(step)));
            break :largest bytes;
        };
        /// The handler's step is the last.
        const steps = list.len + 1;

        /// The frame of a step, or `void` for one that does not wait.
        fn Frame(comptime step: usize) type {
            if (step == list.len) return dispatch.FrameOf(handler) orelse void;
            if (!@hasDecl(list[step], "on_call")) return void;
            return dispatch.FrameOf(list[step].on_call) orelse void;
        }

        fn frame_of(machine: *@This(), comptime step: usize) *Frame(step) {
            comptime assert(@alignOf(Frame(step)) <= waiting_calls.memory_alignment);
            return @ptrCast(@alignCast(&machine.frame));
        }
    };
}

/// Takes the request's values and gives the call its own context, once the head was read.
pub fn enter(comptime spec: route.RouteSpec, comptime handler: anytype, state: *Memory(spec, handler).State, ctx: *server.RequestContext, entry: *Entry) void {
    const machine = Memory(spec, handler).machine_of(state);
    const Values = spec.options.Values;
    if (comptime Values == void) {
        // Reads of the values halt from the first call on, and not only once a request ended.
        machine.request_context = kept_context(ctx, .{});
    } else {
        machine.values = ctx.values(Values).*;
        machine.request_context = kept_context(ctx, .init(Values, &machine.values));
    }
    state.call.context = &machine.request_context;
    machine.context = .{ .call = &state.call, .entry = entry };
    machine.step = 0;
    machine.is_running = false;
    machine.outgoing = .{};
    machine.late = deadline_passed;
    entry.storage = &machine.storage;
    const longest_ns = spec.options.wait_ns_max orelse switch (spec.method.stream_type) {
        .server_stream => constants.wait_stream_ns_max_default,
        else => constants.wait_unary_ns_max_default,
    };
    entry.deadline_ns = entry.now_ns +| @min(state.call.timeout_ns() orelse longest_ns, longest_ns);
}

/// A copy of colibri's context that lends `values`. What names the request and its client stays, so
/// the call reads the client's address and the instant of each event. colibri lends the path, the
/// query and the form during this callback alone. `forget_span` takes the span back.
fn kept_context(ctx: *const server.RequestContext, values: @FieldType(server.RequestContext, "values_held")) server.RequestContext {
    var kept = ctx.*;
    kept.values_held = values;
    kept.path_held = .{};
    kept.query_held = .{};
    kept.form_held = .{};
    return kept;
}

/// The request finished. Its span lies in colibri's entry, which the next request takes, and what
/// still cleans up has no span then.
pub fn forget_span(comptime spec: route.RouteSpec, comptime handler: anytype, state: *Memory(spec, handler).State) void {
    Memory(spec, handler).machine_of(state).request_context.trace_held = .{};
}

/// Starts the call with its whole body. It runs until something of it waits.
pub fn start(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, state: *Memory(spec, handler).State, body: []const u8) !void {
    const machine = Memory(spec, handler).machine_of(state);
    const call = &state.call;
    assert(!state.started);
    state.started = true;
    machine.request = .{ .message = .{}, .any = .{ .call = call } };
    machine.read_failure = read(spec, handler, app, state, machine, body);
    // The interceptors' `on_call` runs before the message counts, as in a call that never waits.
    call.received = 0;
    const any: context_file.AnyResponse = .{ .call = call };
    machine.response = if (comptime @hasField(@TypeOf(machine.response), "entry")) .{ .any = any, .entry = machine.context.entry.? } else .{ .any = any };
    call.stage = .calling;
    // colibri cancels a response that waits with no timer (colibri decision 127).
    call.response.set_timer(left_ns(machine.context.entry.?));
    return go_on(spec, handler, app, state);
}

/// Copies the body, which outlives its callback here, and reads its one message.
fn read(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, state: anytype, machine: anytype, body: []const u8) ?connect.RpcError {
    if (body.len > machine.body.len) return route.too_large;
    const kept = machine.body[0..body.len];
    @memcpy(kept, body);
    var messages = connect.server.Messages.init(&state.call.reply.accepted, kept, &route.scratch_of(spec, handler, app, state, .request), &route_app.codings_of(app).decoders);
    const transcoded = if (comptime spec.transcoded) &state.transcoded.request else {};
    return switch (call_file.read_one(spec.method.Request, &state.call, &messages, transcoded, &machine.request.message)) {
        .failure => |failure| failure,
        .message => null,
    };
}

/// Runs a call that still answers its client, until it waits or ends. `state.call.response` is
/// the response of colibri's callback.
pub fn go_on(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, state: *Memory(spec, handler).State) !void {
    const machine = Memory(spec, handler).machine_of(state);
    if (machine.context.entry.?.is_ended) {
        if (comptime spec.method.stream_type == .server_stream) return pull.write_rest(&state.call, &machine.outgoing);
        return;
    }
    const outcome = advance(spec, handler, app, state, machine) orelse return;
    return end(spec, handler, app, state, outcome.failure);
}

const Outcome = struct { failure: ?connect.RpcError };

/// Runs the steps in order, and returns how the call ends, or null when a step waits.
fn advance(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, state: anytype, machine: anytype) ?Outcome {
    const list = spec.options.interceptors;
    inline for (list, 0..) |Interceptor, step| {
        if (machine.step == step) {
            if (comptime @hasDecl(Interceptor, "on_call")) {
                const arguments = .{ app, &machine.context, &machine.request.any, &machine.response.any };
                const outcome = run(step, Interceptor.on_call, machine, arguments) orelse return null;
                if (outcome.failure != null) return outcome;
            }
            machine.step += 1;
        }
    }
    assert(machine.step == list.len);
    if (state.call.stage == .calling) {
        if (let_in(spec, app, &state.call, machine)) |failure| return .{ .failure = failure };
    }
    return run(list.len, handler, machine, .{ app, &machine.context, &machine.request, &machine.response });
}

/// Passes the message to the interceptors' `on_message` once each `on_call` let the call in, and
/// returns why the handler does not run.
fn let_in(comptime spec: route.RouteSpec, app: anytype, call: *call_file.Call, machine: anytype) ?connect.RpcError {
    call.stage = .running;
    apply_time_limit(call, machine);
    if (machine.read_failure) |failure| return failure;
    call.received = 1;
    return dispatch.Interceptors(spec.options.interceptors).on_message(app, call, spec.method.Request, &machine.request.message);
}

/// Runs one step, and returns its end, or null when it waits.
fn run(comptime step: usize, comptime function: anytype, machine: anytype, arguments: anytype) ?Outcome {
    if (comptime !dispatch.waits(function)) return .{ .failure = @call(.auto, function, arguments) };
    const frame = machine.frame_of(step);
    if (!machine.is_running) {
        frame.* = @call(.auto, function, arguments);
        machine.is_running = true;
    }
    const result = frame.wait_poll() orelse return null;
    machine.is_running = false;
    return .{ .failure = failure_of(machine.context.entry.?, result) };
}

/// The error that the client reads for a handler's result. The name of an error that no
/// `Context.fail` made stays in the server, since it may tell what the program is made of.
fn failure_of(entry: *const Entry, result: anyerror!void) ?connect.RpcError {
    if (result) |_| return null else |failure| {
        if (failure == error.Failed) if (entry.failure) |kept| return kept;
        return handler_failed;
    }
}

/// Shortens the call's deadline to the time that an interceptor left it (`Context.end_after`),
/// from the instant of the event in which the last `on_call` ended.
fn apply_time_limit(call: *call_file.Call, machine: anytype) void {
    const limit = call.time_limit orelse return;
    const entry = machine.context.entry.?;
    const at_ns = entry.now_ns +| limit.span_ns;
    if (at_ns >= entry.deadline_ns) return;
    entry.deadline_ns = at_ns;
    machine.late = limit.failure;
    call.response.set_timer(left_ns(entry));
}

/// The span to the call's deadline. colibri takes no timer of 0.
fn left_ns(entry: *const Entry) u64 {
    return @max(entry.deadline_ns -| entry.now_ns, 1);
}

/// Ends the call for its client. The handler has ended, or `stop` follows.
fn end(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, state: *Memory(spec, handler).State, failure: ?connect.RpcError) !void {
    const machine = Memory(spec, handler).machine_of(state);
    const I = dispatch.Interceptors(spec.options.interceptors);
    const call = &state.call;
    assert(!machine.context.entry.?.is_ended);
    machine.context.entry.?.is_ended = true;
    if (call.stage == .calling) call.stage = .running;
    if (comptime spec.method.stream_type == .server_stream) return pull.end(I, app, call, &machine.outgoing, failure);
    const transcoded = if (comptime spec.transcoded) &state.transcoded.request else {};
    return dispatch.respond_one(spec.method.Response, I, app, call, failure, &machine.response.message, transcoded);
}

/// The call's timer passed: the client reads the error now, and the handler cleans up after it.
pub fn pass_deadline(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, state: *Memory(spec, handler).State) !void {
    const machine = Memory(spec, handler).machine_of(state);
    if (machine.context.entry.?.is_ended) return;
    // The handler stops even when the end cannot be written.
    defer stop(spec, handler, state);
    return end(spec, handler, app, state, machine.late);
}

/// The request finished. A call that did not end runs its interceptors' `on_finish`, with
/// `failure`, and its handler stops.
pub fn lose_request(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, state: *Memory(spec, handler).State, failure: connect.RpcError) void {
    const machine = Memory(spec, handler).machine_of(state);
    assert(state.started);
    const entry = machine.context.entry.?;
    if (entry.is_ended) return;
    entry.is_ended = true;
    if (state.call.stage == .calling) state.call.stage = .running;
    _ = dispatch.Interceptors(spec.options.interceptors).on_finish(app, &state.call, failure);
    stop(spec, handler, state);
}

/// Tells the step that runs to end, and runs it as far as it goes now.
fn stop(comptime spec: route.RouteSpec, comptime handler: anytype, state: *Memory(spec, handler).State) void {
    const machine = Memory(spec, handler).machine_of(state);
    assert(machine.context.entry.?.is_ended);
    if (!machine.is_running) return;
    inline for (0..spec.options.interceptors.len + 1) |step| {
        if (comptime @TypeOf(machine.frame_of(step)) != *void) {
            if (machine.step == step) machine.frame_of(step).wait_stop();
        }
    }
    clean_up(spec, handler, state);
}

/// Runs the step of a call that ended, which cleans up. Its result goes nowhere.
pub fn clean_up(comptime spec: route.RouteSpec, comptime handler: anytype, state: *Memory(spec, handler).State) void {
    const machine = Memory(spec, handler).machine_of(state);
    assert(machine.context.entry.?.is_ended);
    if (!machine.is_running) return;
    inline for (0..spec.options.interceptors.len + 1) |step| {
        if (comptime @TypeOf(machine.frame_of(step)) != *void) {
            if (machine.step == step) machine.is_running = machine.frame_of(step).wait_poll() == null;
        }
    }
}

pub fn is_running(comptime spec: route.RouteSpec, comptime handler: anytype, state: *Memory(spec, handler).State) bool {
    return state.started and Memory(spec, handler).machine_of(state).is_running;
}

/// statuscodes.md, DEADLINE_EXCEEDED: the deadline expired before the call completed.
const deadline_passed: connect.RpcError = .{ .code = .deadline_exceeded, .message = "the call passed its deadline" };
/// statuscodes.md, INTERNAL: the handler returned an error with no code.
const handler_failed: connect.RpcError = .{ .code = .internal, .message = "the handler failed" };
