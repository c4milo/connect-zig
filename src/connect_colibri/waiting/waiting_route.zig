//! The callbacks of a route whose handler or interceptors wait (decision 63), over a call of the
//! program's pool. The entry of colibri's router keeps the call's place there alone.
const std = @import("std");
const assert = std.debug.assert;
const server = @import("colibri").server;
const constants = @import("../constants.zig");
const request_end = @import("../request_end.zig");
const route = @import("../route.zig");
const waiting_call = @import("waiting_call.zig");
const waiting_calls = @import("waiting_calls.zig");
const Entry = waiting_calls.Entry;

/// What the entry of colibri's router keeps.
pub const State = struct {
    entry: ?*Entry = null,
    /// `route.refuse` marks a request that takes no call.
    done: bool = false,
    pub const pulls = false;
};

/// The struct route of one method.
pub fn Route(comptime App: type, comptime spec: route.RouteSpec, comptime handler: anytype) type {
    return struct {
        pub const State = @import("waiting_route.zig").State;

        pub fn on_request(app: *App, ctx: *server.RequestContext, held: *@This().State, request: *const server.Request, response: *server.Response) !void {
            const state = try open(route.CallState(spec, handler), app, ctx, held, response) orelse return;
            try route.begin(spec, handler, app, ctx, state, request, response);
            settle_head(spec, handler, app, ctx, state, held.entry.?);
        }

        pub fn on_data(app: *App, ctx: *server.RequestContext, held: *@This().State, body: *server.RequestBodyStream, response: *server.Response) !void {
            const entry = held.entry orelse return route.drain(body);
            return data(spec, handler, app, ctx, entry, body, response);
        }

        pub fn next(app: *App, ctx: *server.RequestContext, held: *@This().State, response: *server.Response) !void {
            const entry = held.entry orelse return;
            return go_on(spec, handler, app, ctx, entry, response);
        }

        pub fn on_timer(app: *App, ctx: *server.RequestContext, held: *@This().State, response: *server.Response) !void {
            return pass_timer(spec, handler, app, ctx, held.entry.?, response);
        }

        pub fn on_finished(app: *App, _: *server.RequestContext, held: *@This().State, result: server.Result) void {
            const entry = held.entry orelse return;
            finish(spec, handler, app, entry, result);
        }
    };
}

/// Takes a call of the pool and returns its state, or answers 503 and returns null.
pub fn open(comptime CallState: type, app: anytype, ctx: *server.RequestContext, held: *State, response: *server.Response) !?*CallState {
    if (comptime !@hasField(@TypeOf(app.*), "waiting")) @compileError("connect_colibri: a handler waits, so the context needs a field `waiting`, a `WaitingCalls` (decision 63)");
    const entry = app.waiting.open(ctx.handle(), ctx.now_ns()) orelse {
        try route.answer_status(held, response, constants.status_unavailable);
        return null;
    };
    held.entry = entry;
    const state: *CallState = @ptrCast(app.waiting.memory_of(entry));
    reset(CallState, state);
    return state;
}

/// Writes the fields of a call that start with a value. Each other field is a buffer, or is
/// written before it is read, and a store there would cost each call its whole memory.
fn reset(comptime CallState: type, state: *CallState) void {
    state.done = false;
    state.started = false;
    state.kept = 0;
    comptime for (@typeInfo(CallState).@"struct".fields) |field| {
        const known = .{ "done", "started", "limit", "call", "kept", "request_message", "request_work", "tokens", "storage", "reply_message", "reply_work", "memory", "headers", "query", "handler_state", "outgoing", "transcoded" };
        for (known) |name| {
            if (std.mem.eql(u8, field.name, name)) break;
        } else @compileError("waiting_route: no rule for the field " ++ field.name);
    };
}

/// Gives the call its context, or marks one whose head the route refused as ended.
pub fn settle_head(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, ctx: *server.RequestContext, state: *waiting_call.Memory(spec, handler).State, entry: *Entry) void {
    const Memory = waiting_call.Memory(spec, handler);
    const App = @TypeOf(app.*);
    comptime {
        if (Memory.bytes > @FieldType(App, "waiting").call_bytes) @compileError(std.fmt.comptimePrint("connect_colibri: a call of {s} takes {d} octets, more than `call_bytes` of the context's `waiting`", .{ spec.method.path(), Memory.bytes }));
    }
    if (state.done) {
        entry.is_ended = true;
        return;
    }
    const Typed = struct {
        fn clean_up(untyped: *anyopaque, cleaned: *Entry) void {
            const typed: *App = @ptrCast(@alignCast(untyped));
            const memory = Memory.state_of(typed.waiting.memory_of(cleaned));
            waiting_call.clean_up(spec, handler, memory);
            close_if_done(spec, handler, typed, cleaned);
        }
    };
    entry.clean_up = Typed.clean_up;
    waiting_call.enter(spec, handler, state, ctx, entry);
}

/// Gives the call back once its request finished and nothing of it runs.
fn close_if_done(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, entry: *Entry) void {
    if (entry.is_request_open) return;
    if (entry.is_ended and waiting_call.is_running(spec, handler, state_of(spec, handler, app, entry))) return;
    app.waiting.close(entry);
}

fn state_of(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, entry: *Entry) *waiting_call.Memory(spec, handler).State {
    return waiting_call.Memory(spec, handler).state_of(app.waiting.memory_of(entry));
}

pub fn data(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, ctx: *server.RequestContext, entry: *Entry, body: *server.RequestBodyStream, response: *server.Response) !void {
    const state = state_of(spec, handler, app, entry);
    if (state.done) return route.drain(body);
    entry.now_ns = ctx.now_ns();
    state.call.response = response;
    // A body that the route refuses ends the call before it started.
    defer if (state.done and !state.started) {
        entry.is_ended = true;
    };
    return route.serve_gathered(spec, handler, app, state, body);
}

/// colibri calls it after each `wake`, and while the response memory has space.
pub fn go_on(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, ctx: *server.RequestContext, entry: *Entry, response: *server.Response) !void {
    const state = state_of(spec, handler, app, entry);
    // The body has not arrived whole, or the route refused it.
    if (!state.started) return;
    entry.now_ns = ctx.now_ns();
    state.call.response = response;
    return waiting_call.go_on(spec, handler, app, state);
}

pub fn pass_timer(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, ctx: *server.RequestContext, entry: *Entry, response: *server.Response) !void {
    const state = state_of(spec, handler, app, entry);
    assert(state.started);
    entry.now_ns = ctx.now_ns();
    state.call.response = response;
    return waiting_call.pass_deadline(spec, handler, app, state);
}

pub fn finish(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, entry: *Entry, result: server.Result) void {
    const state = state_of(spec, handler, app, entry);
    entry.is_request_open = false;
    if (state.started) waiting_call.lose_request(spec, handler, app, state, request_end.unended_failure(result));
    waiting_call.forget_span(spec, handler, state);
    entry.is_ended = true;
    close_if_done(spec, handler, app, entry);
}
