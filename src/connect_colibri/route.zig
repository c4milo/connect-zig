//! A `connect.Method` served as a struct route of colibri's `server.Router` (design §7). colibri
//! runs a struct route as a stream: `on_request` at the head, `on_data` at each event of the body,
//! and `next` while the response has room (colibri decision 163).
//!
//! A route that reads the request body whole keeps each piece, so colibri holds the body in the
//! router's `request_body_bytes`. At the body's end colibri gives the kept octets once more as the
//! last piece, and the route reads the whole body there, in place. It decodes the messages, calls
//! the handler, and writes the reply in the protocol the request spoke. A type handler's route of a
//! client or bidirectional stream passes on each whole message as it arrives, while the reply goes
//! out. That is how a bidirectional stream runs full-duplex over h2 (decision 18). colibri keeps
//! the octets of a cut message, and gives them again joined with the next piece.
//!
//! Every message a `ResponseStream` sends goes out at once, and what it writes in one call stays
//! bounded by the router's `response_buffer_bytes` (decision 12). A type handler with `next` has no
//! such bound: its route asks it for one message at a time, at colibri's `next` (`pull.zig`,
//! decision 33).
const std = @import("std");
const assert = std.debug.assert;
const connect = @import("connect");
const proto = @import("protobuf");
const server = @import("colibri").server;
const constants = @import("constants.zig");
const call_file = @import("call.zig");
const context_file = @import("context.zig");
const dispatch = @import("dispatch.zig");
const pull = @import("pull.zig");
const transcoding_fields = @import("transcoding/transcoding_fields.zig");
const route_app = @import("route_app.zig");

pub const Options = struct {
    /// The longest message the route reads or writes, encoded or decoded.
    message_bytes: usize = constants.message_bytes_default,
    /// The longest JSON token of a request: a string's octets.
    token_bytes: usize = constants.token_bytes_default,
    /// The storage a request's repeated fields are read into, binary or JSON, so a handler that
    /// reads them parses them once (decision 37 as amended). Null takes `constants.storage_per_message` times
    /// `message_bytes`; 0 keeps them in the message. A decoded list takes more room than its
    /// octets, and a list past the storage's end stays in the message, where each reader parses
    /// it again. A context field `messages_past_storage: u64` counts the messages that did not
    /// fit (`short_count_of`).
    storage_bytes: ?usize = null,
    /// The longest reply message the route writes, encoded or compressed. Null takes
    /// `message_bytes`. Each call holds two buffers of it, so a route whose replies are short,
    /// such as OTLP's export with its empty reply, saves memory with it. A reply past it fails
    /// the call through the router's error handler, as one past `message_bytes` does.
    reply_bytes: ?usize = null,
    /// The interceptors around the handler, outermost first (`dispatch.zig`).
    interceptors: []const type = &.{},
    /// The octets of a function handler's whole request over WebSocket: each message, and 5
    /// octets more for each (decision 60). Null takes one message of `message_bytes`. A type
    /// handler takes each message as it arrives, and needs none.
    request_bytes: ?usize = null,
};

/// What a route keeps in its request's entry of the router pool. The request and the reply each
/// have their own areas, so a response may point into its request.
pub fn CallState(comptime spec: RouteSpec, comptime handler: anytype) type {
    return StateOf(spec.options, dispatch.HandlerState(handler), dispatch.pulls(handler), if (spec.transcoded) transcoding_fields.Room else void);
}

/// A call's state. It names no method, so the rules that one transcoded route serves share one type
/// (`transcoding/transcoding.zig`).
fn StateOf(comptime options: Options, comptime Handler: type, comptime pulls_messages: bool, comptime Http: type) type {
    return struct {
        /// The route reads no more of the request. A route with no `next` has then written its
        /// whole response too.
        done: bool = false,
        started: bool = false,
        /// The longest request message the call reads (`receive_limit_of`).
        limit: usize = options.message_bytes,
        call: call_file.Call = undefined,
        /// The octets at the end of the last piece that colibri keeps for the next one: the whole
        /// body so far, for a route that reads it whole, or the start of a cut envelope.
        kept: usize = 0,
        request_message: [options.message_bytes]u8 = undefined,
        request_work: [options.message_bytes]u8 = undefined,
        tokens: [options.token_bytes]u8 = undefined,
        storage: [options.storage_bytes orelse options.message_bytes * constants.storage_per_message]u8 align(@alignOf(u64)) = undefined,
        /// A reply message of `reply_bytes`, after the octets of its envelope's prefix
        /// (`connect.server.Reply.prepare`).
        reply_message: [reply_room_bytes]u8 = undefined,
        reply_work: [reply_room_bytes]u8 = undefined,
        // colibri resets the state one top-level field at a time at each request, and a field
        // whose default is `undefined` costs no store (colibri decision 163). A default of `.{}`
        // writes each buffer the struct holds, so these default to `undefined`: `begin` writes
        // what each one reads first.
        room: call_file.Room = undefined,
        headers: call_file.RequestHeaders = undefined,
        query: call_file.RequestQuery = undefined,
        handler_state: Handler = .{},
        /// How far a route with `next` wrote its response.
        outgoing: if (pulls) pull.Outgoing else struct {} = .{},
        /// The fields a transcoded route read in the request's path and query
        /// (`transcoding/transcoding_fields.zig`).
        transcoded: Http = undefined,

        const reply_room_bytes = (options.reply_bytes orelse options.message_bytes) + connect.constants.protocol.envelope_prefix_len;
        /// Whether the route asks the handler for each message of the response.
        pub const pulls = pulls_messages;
    };
}

/// The struct route of `method`, which calls `handler`. A handler takes the call's `Context`, its
/// request and its response (`context.zig`, decision 36). A function handler's signature follows
/// the stream type, with `Req` and `Res` the method's message types:
///
/// - unary: `fn (*App, *Context, *const Request(Req), *Response(Res)) ?connect.RpcError`
/// - server stream: `fn (*App, *Context, *const Request(Req), *ResponseStream(Res)) ?connect.RpcError`
/// - client stream: `fn (*App, *Context, *RequestStream(Req), *Response(Res)) ?connect.RpcError`
/// - bidirectional stream: `fn (*App, *Context, *RequestStream(Req), *ResponseStream(Res)) ?connect.RpcError`
///
/// A type handler of a client or bidirectional stream declares an optional `State` and:
///
/// - `on_message(*App, *Context, *State, *const Request(Req), *ResponseStream(Res))` for a
///   bidirectional stream, or `on_message(*App, *Context, *State, *const Request(Req))` for a
///   client stream;
/// - `on_end(*App, *Context, *State, *const AnyRequest, *ResponseStream(Res))`, or
///   `on_end(..., *Response(Res))`: the request with no message, whose headers last to the end.
///
/// Each returns null to go on, or the error that ends the call.
///
/// A type handler of a server or bidirectional stream may also declare
/// `next(*App, *Context, *State, *Response(Res)) Next`. The route calls it for one message at a
/// time while the response memory has room, so the stream may be longer than the router's
/// `response_buffer_bytes` (decision 33). A server stream's type handler declares `next` and
/// `on_request(*App, *Context, *State, *const Request(Req))`, which takes the stream's one
/// request. The request's strings point into the request body, which lasts only until
/// `on_request` returns.
///
/// The program's `App` may hold a field `message_receive_limit`, a count of octets: a request message
/// longer than it, once decompressed, fails the call with `resource_exhausted`.
pub fn Route(comptime App: type, comptime method: connect.Method, comptime handler: anytype, comptime options: Options) type {
    comptime dispatch.check(method, handler);
    const spec: RouteSpec = .{ .method = method, .options = options };
    const Stream = struct {
        pub const State = CallState(spec, handler);

        pub fn on_request(app: *App, ctx: *server.RequestContext, state: *State, request: *const server.Request, response: *server.Response) !void {
            return begin(spec, handler, app, ctx, state, request, response);
        }

        pub fn on_data(app: *App, ctx: *server.RequestContext, state: *State, body: *server.RequestBodyStream, response: *server.Response) !void {
            // A call that reads no more drops what arrives, so colibri holds none of it.
            if (state.done) return drain(body);
            state.call.response = response;
            state.call.context = ctx;
            if (comptime dispatch.reads_pieces(method, handler)) return serve_streaming(spec, handler, app, state, body);
            return serve_gathered(spec, handler, app, state, body);
        }
    };
    if (comptime !dispatch.pulls(handler)) return Stream;
    // colibri ends the response of a route with no `next` once its body ended and `on_data` ran
    // with the last piece, so only a route with `next` declares one.
    return struct {
        pub const State = Stream.State;
        pub const on_request = Stream.on_request;
        pub const on_data = Stream.on_data;

        pub fn next(app: *App, ctx: *server.RequestContext, state: *State, response: *server.Response) !void {
            return serve_writable(spec, handler, app, ctx, state, response);
        }
    };
}

/// What a route's free functions need to know about it at compile time. `transcoded` marks a route
/// of a `google.api.http` rule (`transcoding/transcoding.zig`).
pub const RouteSpec = struct { method: connect.Method, options: Options, transcoded: bool = false };

/// Reads the head: copies the headers and the query, accepts or refuses the request, and starts
/// the call. A transcoded route's `begin` (`transcoding/transcoding.zig`) calls the same helpers.
/// Each is inline, so a routed call runs one function, as it did before HTTP transcoding: as calls,
/// the helpers cost a small routed call about 10 instructions. The codings are read first and the
/// options are a literal, as before HTTP transcoding: options from a function cost a small Connect
/// call 11 instructions more (design §8 step 49).
fn begin(comptime spec: RouteSpec, comptime handler: anytype, app: anytype, ctx: *server.RequestContext, state: *CallState(spec, handler), request: *const server.Request, response: *server.Response) !void {
    const codings = route_app.codings_of(app);
    const query = copy_head(app, state, spec.options.message_bytes, request) catch |failure| return answer_status(state, response, head_status(failure));
    const decision = connect.server.accept(request.method, query, state.headers.lookup(), &.{
        .stream_type = spec.method.stream_type,
        .idempotency = spec.method.idempotency,
        .decoders = codings.decoders,
        .encoders = codings.encoders,
        .cpu_features = route_app.cpu_features_of(app),
    });
    return start(spec, handler, app, ctx, state, response, &decision, query);
}

/// Copies the request's headers and its query into the call's state, and returns the query's
/// copy, which lasts until the call ends. An accepted GET's query points into it.
pub inline fn copy_head(app: anytype, state: anytype, comptime message_bytes: usize, request: *const server.Request) call_file.HeadError!?[]const u8 {
    state.limit = route_app.receive_limit_of(app, message_bytes);
    state.room.response_header_count = 0;
    state.room.metadata_count = 0;
    try state.headers.copy(request.headers);
    return state.query.copy(request.query);
}

/// The status that answers a head the route keeps no copy of.
pub inline fn head_status(failure: call_file.HeadError) server.Status {
    return switch (failure) {
        // RFC 6585 §5: headers larger than the server keeps get 431.
        error.HeadersTooLarge => constants.status_headers_too_large,
        // RFC 9110 §15.5.15: a target longer than the server reads gets 414.
        error.QueryTooLong => constants.status_uri_too_long,
    };
}

/// Answers a request the route refuses at its head with `status` and no body.
pub inline fn answer_status(state: anytype, response: *server.Response, status: server.Status) !void {
    refuse(state);
    response.status = status;
    return response.end();
}

/// Answers a request whose method the path does not take with 405, no body, and the methods it
/// takes in `allow`. colibri copies the value.
pub fn answer_not_allowed(state: anytype, response: *server.Response, allow: []const u8) !void {
    refuse(state);
    response.status = constants.status_method_not_allowed;
    // RFC 9110 §15.5.6: the server must generate an Allow header in a 405 response.
    try response.header("allow", allow);
    return response.end();
}

/// Starts the call of an accepted request, or answers a refused one.
pub inline fn start(comptime spec: RouteSpec, comptime handler: anytype, app: anytype, ctx: *server.RequestContext, state: *CallState(spec, handler), response: *server.Response, decision: *const connect.server.Decision, query: ?[]const u8) !void {
    const accepted = switch (decision.*) {
        .accepted => |accepted| accepted,
        .refused => |refused| {
            refuse(state);
            return call_file.answer_refusal(refused, scratch_of(spec, handler, app, state, .reply), &state.room, &state.headers, ctx, response);
        },
    };
    state.call = .{
        .reply = .{ .accepted = accepted, .scratch = scratch_of(spec, handler, app, state, .reply), .encoders = route_app.codings_of(app).encoders },
        .response = response,
        .room = &state.room,
        .headers = &state.headers,
        .context = ctx,
        .path = comptime spec.method.path(),
        .query = query orelse "",
    };
}

/// Keeps each piece of the body, so colibri holds the body in the router's `request_body_bytes`,
/// and serves the call at the body's end. colibri gives a piece only with a new octet, but for the
/// last one, which holds the kept octets alone: that piece is the whole body, read in place
/// (colibri's docs/usage.md, "Router"). A body past `request_body_bytes` gets 413 from colibri.
pub fn serve_gathered(comptime spec: RouteSpec, comptime handler: anytype, app: anytype, state: *CallState(spec, handler), body: *server.RequestBodyStream) !void {
    for (0..constants.pieces_per_data_max) |_| {
        const piece = body.next() orelse break;
        if (state.kept > 0 and piece.len == state.kept) return serve_body(spec, handler, app, state, piece);
        state.kept = piece.len;
        body.keep(state.kept);
    } else return stop_reading(dispatch.Interceptors(spec.options.interceptors), app, state, body, too_many_pieces);
    // A body with no octets has no last piece: `next` finds its end at once.
    if (!body.ended()) return;
    assert(state.kept == 0);
    return serve_body(spec, handler, app, state, "");
}

fn serve_body(comptime spec: RouteSpec, comptime handler: anytype, app: anytype, state: *CallState(spec, handler), whole: []const u8) !void {
    if (comptime dispatch.is_streaming(handler)) return serve_request(spec, handler, app, state, whole);
    return serve_whole(spec, handler, app, state, whole);
}

fn serve_whole(comptime spec: RouteSpec, comptime handler: anytype, app: anytype, state: *CallState(spec, handler), body: []const u8) !void {
    assert(!state.done);
    state.done = true;
    // A Connect unary body is the message itself, and an uncompressed one is read in place, so
    // its length is checked here; every other message is read into storage of `limit` octets.
    if (read_in_place(state.call.reply.accepted) and body.len > state.limit) {
        return stop(dispatch.Interceptors(spec.options.interceptors), app, state, too_large);
    }
    var messages = connect.server.Messages.init(&state.call.reply.accepted, body, &scratch_of(spec, handler, app, state, .request), &route_app.codings_of(app).decoders);
    // Decision 57: a transcoded route reads and writes its message as its rule says. The choice is
    // made here at compile time, so a call of another protocol runs no transcoding branch.
    const transcoded = if (comptime spec.transcoded) &state.transcoded.request else {};
    return dispatch.whole(spec.method, handler, dispatch.Interceptors(spec.options.interceptors), app, &state.call, &messages, transcoded);
}

/// Takes each whole envelope of each piece that arrived, and keeps a cut one for the next piece.
fn serve_streaming(comptime spec: RouteSpec, comptime handler: anytype, app: anytype, state: *CallState(spec, handler), body: *server.RequestBodyStream) !void {
    const I = dispatch.Interceptors(spec.options.interceptors);
    const call = &state.call;
    if (start_once(I, app, state)) |refusal| return stop_reading(I, app, state, body, refusal);
    for (0..constants.pieces_per_data_max) |_| {
        const piece = body.next() orelse break;
        const whole_len = dispatch.whole_envelopes_len(piece, state.limit) catch |failure|
            return stop_reading(I, app, state, body, connect.server.failure_of(failure));
        var messages = connect.server.Messages.init(&call.reply.accepted, piece[0..whole_len], &scratch_of(spec, handler, app, state, .request), &route_app.codings_of(app).decoders);
        if (dispatch.each_message(spec.method, handler, I, app, call, &state.handler_state, &messages)) |failure| return stop_reading(I, app, state, body, failure);
        // colibri gives the cut envelope's octets again, joined with the next piece.
        state.kept = piece.len - whole_len;
        body.keep(state.kept);
    } else return stop_reading(I, app, state, body, too_many_pieces);
    if (!body.ended()) return;
    // Connect protocol, "Streaming-Request", and gRPC's "Length-Prefixed-Message": a body ends
    // between envelopes. One that stops inside an envelope fails the call.
    if (state.kept != 0) return stop(I, app, state, .{ .code = .invalid_argument, .message = "truncated message" });
    state.done = true;
    if (comptime !dispatch.pulls(handler)) return dispatch.end_stream(spec.method, handler, I, app, call, &state.handler_state);
    // The handler's `next` ends the stream, at colibri's `next` that follows this call.
    if (dispatch.end_input(spec.method, handler, app, call, &state.handler_state)) |rpc_failure| return stop(I, app, state, rpc_failure);
}

/// Reads the one request of a server stream whose handler declares `next`, and passes it to the
/// handler's `on_request`. The router then calls `next`, which sends the stream.
fn serve_request(comptime spec: RouteSpec, comptime handler: anytype, app: anytype, state: *CallState(spec, handler), body: []const u8) !void {
    comptime assert(spec.method.stream_type == .server_stream);
    assert(!state.done);
    state.done = true;
    const I = dispatch.Interceptors(spec.options.interceptors);
    const call = &state.call;
    if (start_once(I, app, state)) |refusal| return stop(I, app, state, refusal);
    var messages = connect.server.Messages.init(&call.reply.accepted, body, &scratch_of(spec, handler, app, state, .request), &route_app.codings_of(app).decoders);
    var request: context_file.Request(spec.method.Request) = .{ .message = .{}, .any = .{ .call = call } };
    switch (call_file.read_one(spec.method.Request, call, &messages, {}, &request.message)) {
        .failure => |failure| return stop(I, app, state, failure),
        .message => {},
    }
    if (I.on_message(app, call, spec.method.Request, &request.message)) |refusal| return stop(I, app, state, refusal);
    var ctx: context_file.Context = .{ .call = call };
    if (handler.on_request(app, &ctx, &state.handler_state, &request)) |failure| return stop(I, app, state, failure);
}

/// Sends what a stream with `next` has, while the response memory takes it (`pull.zig`).
fn serve_writable(comptime spec: RouteSpec, comptime handler: anytype, app: anytype, ctx: *server.RequestContext, state: *CallState(spec, handler), response: *server.Response) !void {
    if (state.outgoing.phase == .done) return;
    const I = dispatch.Interceptors(spec.options.interceptors);
    state.call.response = response;
    state.call.context = ctx;
    // A server stream sends nothing before its request arrived whole.
    if (comptime !dispatch.reads_pieces(spec.method, handler)) {
        if (!state.started) return;
    } else if (start_once(I, app, state)) |refusal| return stop(I, app, state, refusal);
    return pull.serve(spec.method, handler, I, app, &state.call, &state.outgoing, &state.handler_state, !state.done);
}

/// Runs the interceptors' `on_call` before the handler first runs, and returns their refusal.
fn start_once(comptime I: type, app: anytype, state: anytype) ?connect.RpcError {
    if (state.started) return null;
    state.started = true;
    return I.on_call(app, &state.call);
}

/// Ends the call with `failure`. A route with `next` may hold a message, and may have no room
/// for the end, so its stream writes the end (`pull.end`).
fn stop(comptime I: type, app: anytype, state: anytype, failure: connect.RpcError) !void {
    state.done = true;
    if (comptime @TypeOf(state.*).pulls) return pull.end(I, app, &state.call, &state.outgoing, failure);
    return call_file.finish(&state.call, I.on_finish(app, &state.call, failure));
}

/// Ends the call with `failure`, and drops the rest of the body.
fn stop_reading(comptime I: type, app: anytype, state: anytype, body: *server.RequestBodyStream, failure: connect.RpcError) !void {
    drain(body);
    return stop(I, app, state, failure);
}

/// Reads and drops each piece that arrived, so colibri holds none of a body the call reads no
/// more. A piece starts with the octets kept before, so they go too.
fn drain(body: *server.RequestBodyStream) void {
    for (0..constants.pieces_per_data_max) |_| _ = body.next() orelse return;
}

/// Marks a request the route refused at its head, which no handler sees.
fn refuse(state: anytype) void {
    state.done = true;
    if (comptime @TypeOf(state.*).pulls) state.outgoing.phase = .done;
}

/// Whether the request's one message is its body as it arrived: a Connect unary POST with no
/// coding. `Messages` reads it in place, with no copy that `limit` bounds.
fn read_in_place(accepted: connect.server.Accepted) bool {
    return !accepted.speaks.enveloped and accepted.query == null and accepted.request_coding == .identity;
}

/// statuscodes.md, RESOURCE_EXHAUSTED: a message over the server's limit.
const too_large: connect.RpcError = .{ .code = .resource_exhausted, .message = "message larger than the server reads" };

/// statuscodes.md, RESOURCE_EXHAUSTED: a body in more pieces than one `on_data` reads.
const too_many_pieces: connect.RpcError = .{ .code = .resource_exhausted, .message = "request body in more pieces than the server reads" };

const Side = enum { request, reply };

fn scratch_of(comptime spec: RouteSpec, comptime handler: anytype, app: anytype, state: *CallState(spec, handler), side: Side) connect.Scratch {
    assert(state.limit <= spec.options.message_bytes);
    return switch (side) {
        .request => .{ .message = state.request_message[0..state.limit], .work = &state.request_work, .tokens = &state.tokens, .storage = &state.storage, .storage_short = route_app.short_count_of(app) },
        .reply => .{ .message = &state.reply_message, .work = &state.reply_work, .tokens = &state.tokens },
    };
}

/// The router entry that serves `method` as a POST.
pub fn post(comptime App: type, comptime method: connect.Method, comptime handler: anytype, comptime options: Options) @TypeOf(.{ .post, method.path(), Route(App, method, handler, options) }) {
    return .{ .post, comptime method.path(), Route(App, method, handler, options) };
}

/// The router entry that serves `method` as a GET, for a method with no side effects (Connect
/// protocol, "Unary-Get-Request").
pub fn get(comptime App: type, comptime method: connect.Method, comptime handler: anytype, comptime options: Options) @TypeOf(.{ .get, method.path(), @import("websocket_route.zig").HttpOnly(App, Route(App, method, handler, options)) }) {
    comptime assert(method.stream_type == .unary and method.idempotency == .no_side_effects);
    return .{ .get, comptime method.path(), @import("websocket_route.zig").HttpOnly(App, Route(App, method, handler, options)) };
}

const testing = std.testing;

test "a request's scratch holds storage_per_message times message_bytes, or storage_bytes when set" {
    const Note = struct {
        text: []const u8 = "",
        pub const FieldNumber = enum(u29) { text = 1 };
        pub const protobuf: proto.Descriptor = .{ .full_name = "test.Note", .fields = &.{proto.field_of(FieldNumber.text, .string, .{})} };
    };
    const handler = struct {
        fn on_say(_: *struct {}, _: *context_file.Context, _: *const context_file.Request(Note), _: *context_file.Response(Note)) ?connect.RpcError {
            return null;
        }
    }.on_say;
    const say: connect.Method = .{ .service = "test.Notes", .name = "Say", .Request = Note, .Response = Note, .stream_type = .unary };
    const message_bytes = 64;
    const storage_bytes = 32;
    // A token's size differs from each other, so no size stands in for another.
    const token_bytes = 16;
    var app: struct {} = .{};
    const sized: RouteSpec = .{ .method = say, .options = .{ .message_bytes = message_bytes, .token_bytes = token_bytes } };
    var state: CallState(sized, handler) = .{};
    try testing.expectEqual(@as(usize, message_bytes * constants.storage_per_message), scratch_of(sized, handler, &app, &state, .request).storage.len);
    try testing.expectEqual(@as(usize, 0), scratch_of(sized, handler, &app, &state, .reply).storage.len);
    const set: RouteSpec = .{ .method = say, .options = .{ .message_bytes = message_bytes, .token_bytes = token_bytes, .storage_bytes = storage_bytes } };
    var set_state: CallState(set, handler) = .{};
    try testing.expectEqual(@as(usize, storage_bytes), scratch_of(set, handler, &app, &set_state, .request).storage.len);
    const none: RouteSpec = .{ .method = say, .options = .{ .message_bytes = message_bytes, .token_bytes = token_bytes, .storage_bytes = 0 } };
    var none_state: CallState(none, handler) = .{};
    try testing.expectEqual(@as(usize, 0), scratch_of(none, handler, &app, &none_state, .request).storage.len);
}

test "a reply's scratch holds reply_bytes, or message_bytes when it is not set" {
    const handler = struct {
        fn on_say(_: *struct {}, _: *context_file.Context, _: *const context_file.Request(Empty), _: *context_file.Response(Empty)) ?connect.RpcError {
            return null;
        }
    }.on_say;
    const say: connect.Method = .{ .service = "test.Notes", .name = "Say", .Request = Empty, .Response = Empty, .stream_type = .unary };
    const prefix_len = connect.constants.protocol.envelope_prefix_len;
    // Each size differs from the others, so no size stands in for another.
    const message_bytes = 64;
    const reply_bytes = 24;
    var app: struct {} = .{};
    const sized: RouteSpec = .{ .method = say, .options = .{ .message_bytes = message_bytes, .token_bytes = 16, .reply_bytes = reply_bytes } };
    var state: CallState(sized, handler) = .{};
    const reply = scratch_of(sized, handler, &app, &state, .reply);
    try testing.expectEqual(@as(usize, reply_bytes + prefix_len), reply.message.len);
    try testing.expectEqual(@as(usize, reply_bytes + prefix_len), reply.work.len);
    // The request side keeps `message_bytes`.
    try testing.expectEqual(@as(usize, message_bytes), scratch_of(sized, handler, &app, &state, .request).message.len);
    const unset: RouteSpec = .{ .method = say, .options = .{ .message_bytes = message_bytes, .token_bytes = 16 } };
    var unset_state: CallState(unset, handler) = .{};
    try testing.expectEqual(@as(usize, message_bytes + prefix_len), scratch_of(unset, handler, &app, &unset_state, .reply).message.len);
}

/// A message with no field, for the tests of a route's scratch.
const Empty = struct {
    pub const FieldNumber = enum(u29) {};
    pub const protobuf: proto.Descriptor = .{ .full_name = "test.Empty", .fields = &.{} };
};

test "a request's decode counts in the context's messages_past_storage, when it has one" {
    const Counted = struct { messages_past_storage: u64 = 0 };
    var counted: Counted = .{};
    try testing.expectEqual(&counted.messages_past_storage, route_app.short_count_of(&counted).?);
    // The request's scratch carries the count to the decode; the reply's decodes nothing.
    const handler = struct {
        fn on_say(_: *Counted, _: *context_file.Context, _: *const context_file.Request(Empty), _: *context_file.Response(Empty)) ?connect.RpcError {
            return null;
        }
    }.on_say;
    const say: connect.Method = .{ .service = "test.Notes", .name = "Say", .Request = Empty, .Response = Empty, .stream_type = .unary };
    const spec: RouteSpec = .{ .method = say, .options = .{ .message_bytes = 64, .token_bytes = 16 } };
    var state: CallState(spec, handler) = .{};
    try testing.expectEqual(&counted.messages_past_storage, scratch_of(spec, handler, &counted, &state, .request).storage_short.?);
    try testing.expectEqual(@as(?*u64, null), scratch_of(spec, handler, &counted, &state, .reply).storage_short);
    const Plain = struct {};
    var plain: Plain = .{};
    try testing.expectEqual(@as(?*u64, null), route_app.short_count_of(&plain));
}

test "only an uncompressed Connect unary POST is read in place" {
    const unary: connect.server.Accepted = .{ .speaks = .{ .protocol = .connect, .codec = .proto, .enveloped = false }, .request_coding = .identity, .response_coding = .identity, .timeout_ns = null, .cpu_features = @import("pull_test_support.zig").cpu_features };
    try testing.expect(read_in_place(unary));
    var gzipped = unary;
    gzipped.request_coding = .gzip;
    try testing.expect(!read_in_place(gzipped));
    var get_request = unary;
    get_request.query = .{ .codec = .proto, .message = "" };
    try testing.expect(!read_in_place(get_request));
    var stream = unary;
    stream.speaks.enveloped = true;
    try testing.expect(!read_in_place(stream));
}
