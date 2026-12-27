//! What the tests of `pull_test.zig` share: a route table with a server stream and a
//! bidirectional stream whose handlers declare `next`, an engine that takes as many octets as a
//! test lets it, and a reader of the notes the engine took. Test-only.
const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const connect = @import("connect");
const proto = @import("protobuf");
const platform = @import("stdx").platform;
/// The CPU features the tests' contexts and clients state: the build target's, which a test may
/// name where a program names the features it detected.
pub const cpu_features = platform.CpuFeatures.target();
/// A client with no codec and the tests' CPU features, as a test's calls share one.
pub const client: connect.Client = .{ .cpu_features = cpu_features };
const protobuf_decoder: proto.Decoder = .init(cpu_features);
pub const protobuf_encoder: proto.Encoder = .init(cpu_features);
const server = @import("colibri").server;
const http = @import("colibri").http;
const rpc = @import("connect_colibri.zig");

pub const Note = struct {
    text: []const u8 = "",
    pub const FieldNumber = enum(u29) { text = 1 };
    pub const protobuf: proto.Descriptor = .{ .full_name = "test.Note", .fields = &.{
        proto.field_of(FieldNumber.text, .string, .{}),
    } };
};

pub const count: connect.Method = .{ .service = "test.Svc", .name = "Count", .Request = Note, .Response = Note, .stream_type = .server_stream, .idempotency = .unknown };
pub const chat: connect.Method = .{ .service = "test.Svc", .name = "Chat", .Request = Note, .Response = Note, .stream_type = .bidi_stream, .idempotency = .unknown };

/// Octets of the router's response memory, and of the longest message a route encodes.
pub const response_bytes = 256;
const message_bytes = 64;
const token_bytes = 64;
/// Octets of a note's text, and of the text of a note that fits neither the response memory nor
/// `message_bytes`.
pub const note_len = 40;
const note_len_long = response_bytes + note_len;
/// Octets of the text of a note that takes `message_bytes` once encoded: a tag and a length
/// come before the text (the protobuf encoding guide, "Length-Delimited Records").
pub const note_len_exact = message_bytes - note_prefix_len;
const note_prefix_len = 2;
/// Octets of every response a test reads back, at most.
pub const stream_len_max = 16384;
/// The runs an engine that holds them keeps at most, as an h3 response does.
const runs_max = 16;
/// The base of the count a request's note names.
const decimal = 10;
/// Octets of a status or a message an engine reads from the trailers.
const field_len_max = 64;
/// An error message as long as a trailer value the engine reads: with its name and the status,
/// it is longer than the octets four notes leave free in the response memory.
pub const message_long = "the stream gave up: " ++ "no more notes follow this one, and none came";

/// What a test asks of the handlers, and what they did.
pub const App = struct {
    cpu_features: platform.CpuFeatures = cpu_features,
    codings: rpc.Codings = .{},
    next_calls: usize = 0,
    /// `on_request` refuses the call.
    refuse_request: bool = false,
    /// After this many notes, `next` fails, waits, or gives a note too long to encode.
    fail_after: ?u32 = null,
    /// The message of the error `next` fails with.
    fail_message: []const u8 = "gave up",
    wait_after: ?u32 = null,
    long_after: ?u32 = null,
    /// Octets of each note's text.
    note_len: usize = note_len,
    /// The bidirectional stream gives its notes while its client still sends.
    early: bool = false,
    /// The bidirectional stream drops an echo its response stream could not send, and counts
    /// it, rather than end the stream.
    drop_unsent: bool = false,
    unsent: usize = 0,
    /// The interceptor refuses each call, with `permission_denied`.
    refuse_call: bool = false,
    /// The time that the interceptor leaves each call (`Context.end_after`).
    time_limit_ns: ?u64 = null,
    /// What the interceptor saw: the calls it let in, and each call's outcome.
    calls: usize = 0,
    finishes: usize = 0,
    outcome: ?connect.Code = null,
    /// The messages the call counted as sent when it finished.
    sent: u64 = 0,
    /// What `on_call` adds to the count of sent messages, so a test starts it at a u32's largest
    /// value.
    count_start: u64 = 0,
    /// What the streams of `pull_wake_test.zig` send, and the handle of the last one that waited.
    published: u32 = 0,
    messages: usize = 0,
    /// The error that ends the stream in place of success.
    failure: ?connect.RpcError = null,
    is_closed: bool = false,
    handle: server.RequestHandle = .none,
    /// The calls that wait, for the routes of `waiting/waiting_test_support.zig`.
    waiting: rpc.WaitingCalls(.{ .calls = waiting_calls_max, .call_bytes = waiting_call_bytes }) = .{},
    /// What those routes' handlers wait for, and what they did.
    work: @import("waiting/waiting_test_support.zig").Work = .{},
};

/// The calls that wait at once in a test, and the octets of each.
pub const waiting_calls_max = 2;
const waiting_call_bytes = 65_536;

/// The error of a call that ends at the time that the interceptor left it.
pub const time_is_up: connect.RpcError = .{ .code = .unauthenticated, .message = "time is up" };

/// An interceptor that counts the calls and records how each ended. It sets the time limit
/// before it may refuse, so a test sees that a refused call keeps none.
pub const Watch = struct {
    pub fn on_call(app: *App, ctx: *rpc.Context, _: *const rpc.AnyRequest, _: *rpc.AnyResponse) ?connect.RpcError {
        app.calls += 1;
        if (app.time_limit_ns) |span_ns| ctx.end_after(span_ns, time_is_up);
        if (app.refuse_call) return .{ .code = .permission_denied, .message = "refused" };
        ctx.call.sent += app.count_start;
        return null;
    }

    pub fn on_finish(app: *App, ctx: *rpc.Context, _: *rpc.AnyResponse, failure: ?connect.RpcError) ?connect.RpcError {
        app.finishes += 1;
        app.sent = ctx.sent();
        app.outcome = if (failure) |rpc_failure| rpc_failure.code else null;
        return failure;
    }
};

/// The text of the note at `index`: its number, then a letter that differs from its neighbours'.
pub fn note_text(index: u32, buffer: []u8) []const u8 {
    const letters = 'z' - 'a' + 1;
    @memset(buffer, 'a' + @as(u8, @intCast(index % letters)));
    _ = std.fmt.bufPrint(buffer, "{d}:", .{index}) catch unreachable;
    return buffer;
}

/// A server stream that sends as many notes as its request names.
pub const Counter = struct {
    pub const State = struct {
        total: u32 = 0,
        given: u32 = 0,
        text: [note_len_long]u8 = undefined,
    };

    pub fn on_request(app: *App, _: *rpc.Context, state: *State, request: *const rpc.Request(Note)) ?connect.RpcError {
        if (app.refuse_request) return .{ .code = .permission_denied };
        state.total = std.fmt.parseInt(u32, request.message.text, decimal) catch return .{ .code = .invalid_argument };
        return null;
    }

    pub fn next(app: *App, _: *rpc.Context, state: *State, response: *rpc.Response(Note)) rpc.Next {
        app.next_calls += 1;
        if (app.fail_after == state.given) return .{ .failure = .{ .code = .aborted, .message = app.fail_message } };
        if (app.wait_after == state.given) return .wait;
        if (state.given == state.total) return .end;
        const len: usize = if (app.long_after == state.given) note_len_long else app.note_len;
        response.message.text = note_text(state.given, state.text[0..len]);
        state.given += 1;
        return .message;
    }
};

/// The same stream as a function, which writes through a `ResponseStream` in one call.
pub fn on_count(_: *App, _: *rpc.Context, request: *const rpc.Request(Note), response: *rpc.ResponseStream(Note)) ?connect.RpcError {
    response.send(&request.message) catch return .{ .code = .resource_exhausted };
    return null;
}

/// A bidirectional stream that echoes each note at once, and sends as many notes as the last
/// one names once its client ended the request, or at once when `App.early` is set.
pub const Chatter = struct {
    pub const State = struct {
        total: u32 = 0,
        given: u32 = 0,
        ended: bool = false,
        text: [note_len]u8 = undefined,
    };

    pub fn on_message(app: *App, _: *rpc.Context, state: *State, request: *const rpc.Request(Note), response: *rpc.ResponseStream(Note)) ?connect.RpcError {
        state.total = std.fmt.parseInt(u32, request.message.text, decimal) catch return .{ .code = .invalid_argument };
        response.send(&request.message) catch {
            if (!app.drop_unsent) return .{ .code = .resource_exhausted };
            app.unsent += 1;
        };
        return null;
    }

    pub fn on_end(_: *App, _: *rpc.Context, state: *State, _: *const rpc.AnyRequest, _: *rpc.ResponseStream(Note)) ?connect.RpcError {
        state.ended = true;
        return null;
    }

    pub fn next(app: *App, _: *rpc.Context, state: *State, response: *rpc.Response(Note)) rpc.Next {
        app.next_calls += 1;
        if (!state.ended and !app.early) return .wait;
        if (state.given == state.total) return if (state.ended) .end else .wait;
        response.message.text = note_text(state.given, &state.text);
        state.given += 1;
        return .message;
    }
};

fn on_error(_: *App, _: *server.RequestContext, _: *const server.Request, _: anyerror, response: *server.Response) void {
    response.status = .internal_server_error;
}

pub const options: rpc.RouteOptions = .{ .message_bytes = message_bytes, .token_bytes = token_bytes, .interceptors = &.{Watch} };

pub const Router = server.Router(App, .{
    .error_handler = on_error,
    .routes = .{
        rpc.post(App, count, Counter, options),
        rpc.post(App, chat, Chatter, options),
    },
}, .{ .requests = 1, .response_buffer_bytes = response_bytes, .request_body_bytes = response_bytes, .request_header_bytes = 0 });

/// An engine that records each octet it takes. It copies each run, as h11 and h2 do, and takes
/// `window` octets before it blocks; or, with `holds`, it keeps each run until a test
/// acknowledges it, as an uncoded h3 response does (RFC 9000 §3.1).
pub const Engine = struct {
    window: usize = 0,
    holds: bool = false,
    stream: [stream_len_max]u8 = undefined,
    taken: usize = 0,
    acknowledged: usize = 0,
    /// Where each run the engine holds ends in `stream`.
    run_ends: [runs_max]usize = undefined,
    runs_len: usize = 0,
    heads: usize = 0,
    ended: bool = false,
    cancelled: usize = 0,
    /// Whether the engine still has to report a `writable`.
    pending: bool = false,
    user_data: usize = 0,
    status_octets: [field_len_max]u8 = undefined,
    status_len: usize = 0,
    message_octets: [field_len_max]u8 = undefined,
    message_len: usize = 0,
    /// The bytes of the request's body that the router told the engine to take, or null.
    expected_body_len: ?u64 = null,
    /// The span of the request's timer, or null with none (colibri decision 192), and the
    /// timers the route set.
    timer_ns: ?u64 = null,
    timers: usize = 0,
    /// The program woke the request, and the router has not run it yet (colibri decision 199).
    woken: bool = false,

    pub fn respond(engine: *Engine, _: server.RequestId, response: server.ResponseHeader) server.SendError!void {
        engine.heads += 1;
        engine.ended = response.end;
        for (response.headers) |header| engine.read_field(header.name, header.value);
    }

    pub fn write_body(engine: *Engine, _: server.RequestId, body: server.ResponseBody) server.SendError!usize {
        if (body.bytes.len == 0) {
            engine.ended = engine.ended or body.end;
            return 0;
        }
        const len = if (engine.holds) try engine.space_held(body.bytes.len) else try engine.space_copied(body.bytes.len);
        @memcpy(engine.stream[engine.taken..][0..len], body.bytes[0..len]);
        engine.taken += len;
        engine.ended = body.end and len == body.bytes.len;
        return len;
    }

    /// RFC 9113 §6.9: a closed flow-control window takes no content.
    fn space_copied(engine: *Engine, len: usize) server.SendError!usize {
        const space = @min(engine.window, len);
        engine.pending = space < len;
        if (space == 0) return error.Blocked;
        engine.window -= space;
        return space;
    }

    /// RFC 9000 §3.1: a run leaves only once the peer acknowledged it.
    fn space_held(engine: *Engine, len: usize) server.SendError!usize {
        if (engine.runs_len == runs_max) {
            engine.pending = true;
            return error.Blocked;
        }
        engine.run_ends[engine.runs_len] = engine.taken + len;
        engine.runs_len += 1;
        return len;
    }

    pub fn write_trailers(engine: *Engine, _: server.RequestId, headers: []const http.Field) server.SendError!void {
        for (headers) |header| engine.read_field(header.name, header.value);
        engine.ended = true;
    }

    pub fn set_user_data(engine: *Engine, _: server.RequestId, user_data: usize) error{RequestUnknown}!void {
        engine.user_data = user_data;
    }

    pub fn set_timer(engine: *Engine, _: server.RequestId, after_ns: ?u64) error{RequestUnknown}!void {
        engine.timer_ns = after_ns;
        engine.timers += @intFromBool(after_ns != null);
    }

    pub fn wake(engine: *Engine, _: server.RequestId) error{RequestUnknown}!void {
        engine.woken = true;
    }

    pub fn cancel(engine: *Engine, _: server.RequestId) void {
        engine.cancelled += 1;
    }

    /// Records the bytes the router opens the stream's window to (colibri decision 179).
    pub fn expect_body(engine: *Engine, _: server.RequestId, len: u64) void {
        engine.expected_body_len = len;
    }

    pub fn held_len(engine: *Engine, _: server.RequestId) usize {
        if (!engine.holds) return 0;
        return engine.taken - engine.acknowledged;
    }

    pub fn wait_release(engine: *Engine, _: server.RequestId) void {
        engine.pending = true;
    }

    /// Acknowledges `len` more octets, and drops each run they cover whole.
    pub fn acknowledge(engine: *Engine, len: usize) void {
        assert(engine.acknowledged + len <= engine.taken);
        engine.acknowledged += len;
        var dropped: usize = 0;
        for (engine.run_ends[0..engine.runs_len]) |run_end| {
            if (run_end > engine.acknowledged) break;
            dropped += 1;
        }
        const rest = engine.runs_len - dropped;
        std.mem.copyForwards(usize, engine.run_ends[0..rest], engine.run_ends[dropped..engine.runs_len]);
        engine.runs_len = rest;
    }

    /// The octets of the oldest run the engine holds that no acknowledgment covers yet, or 0.
    pub fn oldest_len(engine: *const Engine) usize {
        if (engine.runs_len == 0) return 0;
        return engine.run_ends[0] - engine.acknowledged;
    }

    /// The value of grpc-status the engine read, in a head or in the trailers.
    pub fn status(engine: *const Engine) []const u8 {
        return engine.status_octets[0..engine.status_len];
    }

    pub fn message(engine: *const Engine) []const u8 {
        return engine.message_octets[0..engine.message_len];
    }

    fn read_field(engine: *Engine, name: []const u8, value: []const u8) void {
        if (std.mem.eql(u8, name, "grpc-status")) {
            @memcpy(engine.status_octets[0..value.len], value);
            engine.status_len = value.len;
        }
        if (std.mem.eql(u8, name, "grpc-message")) {
            @memcpy(engine.message_octets[0..value.len], value);
            engine.message_len = value.len;
        }
    }
};

/// Reads the notes of a response's body, one envelope a call.
pub const Notes = struct {
    reader: connect.EnvelopeReader,
    /// Octets of each note's text.
    note_len: usize = note_len,

    pub fn next(notes: *Notes) !?Note {
        const envelope = (try notes.reader.next()) orelse return null;
        return try protobuf_decoder.decode(Note, envelope.payload, .{ .format = .binary, .storage = null, .storage_usage = null });
    }

    /// Requires the next `total` notes to be those `note_text` names, from 0 on.
    pub fn expect_count(notes: *Notes, total: u32) !void {
        return notes.expect_range(0, total);
    }

    /// Requires the next notes to be those `note_text` names from `first` up to `end`.
    pub fn expect_range(notes: *Notes, first: u32, end: u32) !void {
        for (first..end) |index| {
            var text: [note_len_exact]u8 = undefined;
            const note = (try notes.next()) orelse return error.TestExpectedNote;
            try testing.expectEqualStrings(note_text(@intCast(index), text[0..notes.note_len]), note.text);
        }
    }

    pub fn at_end(notes: *const Notes) bool {
        return notes.reader.at_end();
    }
};

const fixture_file = @import("pull_test_fixture.zig");
pub const Fixture = fixture_file.Fixture;
pub const Routed = fixture_file.Routed;
