//! What the route property of `route_fuzz_test.zig` shares. A route table serves a method of each
//! stream type, through a function handler and through a type handler. An interceptor records
//! each call's outcome, and an engine records each octet of the response. Test-only.
const std = @import("std");
const connect = @import("connect");
const platform = @import("stdx").platform;
const server = @import("colibri").server;
const http = @import("colibri").http;
const rpc = @import("connect_colibri.zig");
const support = @import("pull_test_support.zig");
const Note = support.Note;

fn method(comptime name: []const u8, comptime stream_type: connect.StreamType) connect.Method {
    const idempotency: connect.Idempotency = if (stream_type == .unary) .no_side_effects else .unknown;
    return .{ .service = "test.Svc", .name = name, .Request = Note, .Response = Note, .stream_type = stream_type, .idempotency = idempotency };
}

pub const say = method("Say", .unary);
pub const count = method("Count", .server_stream);
pub const gather = method("Gather", .client_stream);
pub const chat = method("Chat", .bidi_stream);
pub const count_pull = method("CountPull", .server_stream);
pub const chat_pull = method("ChatPull", .bidi_stream);
pub const gather_pull = method("GatherPull", .client_stream);

/// The notes a stream sends at most, and the turns a chat answers at most.
pub const notes_max = 3;
const turns_max = 4;
/// The messages a function's server stream sends for its request.
const count_sends = 2;
/// Octets of the longest message a route reads or writes, and of a JSON token.
const message_bytes = 128;
const token_bytes = 64;
/// The router's response memory and request body memory.
const response_buffer_bytes = 1024;
const request_body_bytes = 512;
/// Octets of the longest response the engine records: more than any route writes.
pub const response_len_max = 8192;
/// The lines of a response's head or trailers the engine records at most, and their octets.
const lines_max = 24;
const section_bytes = 2048;

/// What the interceptor saw of the one call a test makes, and what the router's error handler did.
pub const App = struct {
    cpu_features: platform.CpuFeatures = support.cpu_features,
    codings: rpc.Codings = .{},
    calls: u32 = 0,
    finishes: u32 = 0,
    /// The code the call ended with, or null for a success.
    outcome: ?connect.Code = null,
    /// The messages the call counted as sent when it finished.
    sent: u64 = 0,
    /// The calls whose route failed, which the router's error handler answered.
    errors: u32 = 0,
};

pub const Watch = struct {
    pub fn on_call(app: *App, _: *rpc.Context, _: *const rpc.AnyRequest, _: *rpc.AnyResponse) ?connect.RpcError {
        app.calls += 1;
        return null;
    }

    pub fn on_finish(app: *App, ctx: *rpc.Context, _: *rpc.AnyResponse, failure: ?connect.RpcError) ?connect.RpcError {
        app.finishes += 1;
        app.sent = ctx.sent();
        app.outcome = if (failure) |rpc_failure| rpc_failure.code else null;
        return failure;
    }
};

fn on_say(_: *App, _: *rpc.Context, request: *const rpc.Request(Note), response: *rpc.Response(Note)) ?connect.RpcError {
    response.message.text = request.message.text;
    return null;
}

fn on_count(_: *App, _: *rpc.Context, request: *const rpc.Request(Note), response: *rpc.ResponseStream(Note)) ?connect.RpcError {
    for (0..count_sends) |_| response.send(&request.message) catch return .{ .code = .resource_exhausted };
    return null;
}

fn on_gather(_: *App, _: *rpc.Context, request: *rpc.RequestStream(Note), response: *rpc.Response(Note)) ?connect.RpcError {
    for (0..turns_max) |_| response.message = request.next() orelse break;
    return null;
}

fn on_chat(_: *App, _: *rpc.Context, request: *rpc.RequestStream(Note), response: *rpc.ResponseStream(Note)) ?connect.RpcError {
    for (0..turns_max) |_| {
        const note = request.next() orelse break;
        response.send(&note) catch return .{ .code = .resource_exhausted };
    }
    response.add_trailer("x-chat", "done") catch {};
    return null;
}

/// A server stream that sends as many notes as its request's text has octets, up to `notes_max`.
const Counter = struct {
    pub const State = struct { total: usize = 0, given: usize = 0 };

    pub fn on_request(_: *App, _: *rpc.Context, state: *State, request: *const rpc.Request(Note)) ?connect.RpcError {
        state.total = @min(request.message.text.len, notes_max);
        return null;
    }

    pub fn next(_: *App, _: *rpc.Context, state: *State, response: *rpc.Response(Note)) rpc.Next {
        if (state.given == state.total) return .end;
        state.given += 1;
        response.message.text = "note";
        return .message;
    }
};

/// A bidirectional stream that echoes each note at once, and once its client ended the request
/// sends one note for each it read, up to `notes_max`.
const Chatter = struct {
    pub const State = struct { read: usize = 0, given: usize = 0, ended: bool = false };

    pub fn on_message(_: *App, _: *rpc.Context, state: *State, request: *const rpc.Request(Note), response: *rpc.ResponseStream(Note)) ?connect.RpcError {
        state.read = @min(state.read + 1, notes_max);
        response.send(&request.message) catch return .{ .code = .resource_exhausted };
        return null;
    }

    pub fn on_end(_: *App, _: *rpc.Context, state: *State, _: *const rpc.AnyRequest, _: *rpc.ResponseStream(Note)) ?connect.RpcError {
        state.ended = true;
        return null;
    }

    pub fn next(_: *App, _: *rpc.Context, state: *State, response: *rpc.Response(Note)) rpc.Next {
        if (!state.ended) return .wait;
        if (state.given == state.read) return .end;
        state.given += 1;
        response.message.text = "again";
        return .message;
    }
};

/// A client stream that answers how many notes it read, once its client ended the request.
const Gatherer = struct {
    pub const State = struct { read: usize = 0 };

    pub fn on_message(_: *App, _: *rpc.Context, state: *State, _: *const rpc.Request(Note)) ?connect.RpcError {
        state.read += 1;
        return null;
    }

    pub fn on_end(_: *App, _: *rpc.Context, state: *State, _: *const rpc.AnyRequest, response: *rpc.Response(Note)) ?connect.RpcError {
        response.message.text = if (state.read == 0) "none" else "some";
        return null;
    }
};

fn on_error(app: *App, _: *server.RequestContext, _: *const server.Request, _: anyerror, response: *server.Response) void {
    app.errors += 1;
    response.status = .internal_server_error;
}

const options: rpc.RouteOptions = .{ .message_bytes = message_bytes, .token_bytes = token_bytes, .interceptors = &.{Watch} };

pub const Router = server.Router(App, .{
    .error_handler = on_error,
    .routes = .{
        rpc.post(App, say, on_say, options),
        rpc.get(App, say, on_say, options),
        rpc.post(App, count, on_count, options),
        rpc.post(App, gather, on_gather, options),
        rpc.post(App, chat, on_chat, options),
        rpc.post(App, count_pull, Counter, options),
        rpc.post(App, chat_pull, Chatter, options),
        rpc.post(App, gather_pull, Gatherer, options),
    },
}, .{ .requests = 1, .response_buffer_bytes = response_buffer_bytes, .request_body_bytes = request_body_bytes, .request_header_bytes = 0 });

/// The field lines of a response's head or trailers, copied.
pub const Section = struct {
    octets: [section_bytes]u8 = @splat(0),
    octets_len: usize = 0,
    lines: [lines_max]connect.Header = @splat(.{ .name = "", .value = "" }),
    len: usize = 0,
    /// A line did not fit: a section longer than any the routes write.
    full: bool = false,

    fn add(section: *Section, name: []const u8, value: []const u8) void {
        if (section.len == lines_max or name.len + value.len > section_bytes - section.octets_len) {
            section.full = true;
            return;
        }
        const start = section.octets_len;
        @memcpy(section.octets[start..][0..name.len], name);
        @memcpy(section.octets[start + name.len ..][0..value.len], value);
        section.octets_len += name.len + value.len;
        section.lines[section.len] = .{ .name = section.octets[start..][0..name.len], .value = section.octets[start + name.len ..][0..value.len] };
        section.len += 1;
    }

    pub fn lookup(section: *const Section) connect.Lookup {
        return .{ .context = section, .find_fn = find };
    }

    fn find(context: *const anyopaque, name: []const u8) ?[]const u8 {
        const section: *const Section = @ptrCast(@alignCast(context));
        for (section.lines[0..section.len]) |line| {
            if (std.ascii.eqlIgnoreCase(line.name, name)) return line.value;
        }
        return null;
    }

    /// Whether two sections hold the same lines in the same order.
    pub fn same(section: *const Section, other: *const Section) bool {
        if (section.len != other.len) return false;
        for (section.lines[0..section.len], other.lines[0..other.len]) |line, other_line| {
            if (!std.mem.eql(u8, line.name, other_line.name) or !std.mem.eql(u8, line.value, other_line.value)) return false;
        }
        return true;
    }
};

/// An engine that copies each octet of the response it takes, up to `window` octets before it
/// blocks, as h11 and h2 copy a run (RFC 9113 §6.9: a closed window takes no content).
pub const Engine = struct {
    window: usize = 0,
    /// The engine still has to report a `writable`.
    pending: bool = false,
    heads: u32 = 0,
    ended: bool = false,
    cancelled: u32 = 0,
    user_data: usize = 0,
    status: u16 = 0,
    headers: Section = .{},
    trailers: Section = .{},
    body: [response_len_max]u8 = @splat(0),
    body_len: usize = 0,
    /// The engine took more octets than `body` holds.
    overflow: bool = false,

    pub fn respond(engine: *Engine, _: server.RequestId, response: server.ResponseHeader) server.SendError!void {
        engine.heads += 1;
        engine.status = @intFromEnum(response.status);
        engine.ended = response.end;
        for (response.headers) |header| engine.headers.add(header.name, header.value);
    }

    pub fn write_body(engine: *Engine, _: server.RequestId, body: server.ResponseBody) server.SendError!usize {
        const space = @min(engine.window, body.bytes.len);
        engine.pending = space < body.bytes.len;
        if (space == 0 and body.bytes.len > 0) return error.Blocked;
        engine.window -= space;
        if (space > response_len_max - engine.body_len) engine.overflow = true else {
            @memcpy(engine.body[engine.body_len..][0..space], body.bytes[0..space]);
            engine.body_len += space;
        }
        engine.ended = body.end and space == body.bytes.len;
        return space;
    }

    pub fn write_trailers(engine: *Engine, _: server.RequestId, headers: []const http.Field) server.SendError!void {
        for (headers) |header| engine.trailers.add(header.name, header.value);
        engine.ended = true;
    }

    pub fn set_user_data(engine: *Engine, _: server.RequestId, user_data: usize) error{RequestUnknown}!void {
        engine.user_data = user_data;
    }

    pub fn cancel(engine: *Engine, _: server.RequestId) void {
        engine.cancelled += 1;
    }

    pub fn expect_body(_: *Engine, _: server.RequestId, _: u64) void {}

    /// Whether two engines took the same response.
    pub fn same(engine: *const Engine, other: *const Engine) bool {
        if (engine.heads != other.heads or engine.status != other.status or engine.ended != other.ended) return false;
        if (engine.cancelled != other.cancelled or !engine.headers.same(&other.headers)) return false;
        return engine.trailers.same(&other.trailers) and std.mem.eql(u8, engine.body[0..engine.body_len], other.body[0..other.body_len]);
    }
};
