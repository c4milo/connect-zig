//! A `connect.Method` served over WebSocket, as a struct route of colibri's `server.Router`
//! (decision 60; Connect protocol, "WebSocket Streaming RPCs"). A browser's `fetch` writes no
//! request stream, so a client-streaming or a bidirectional call from a browser runs over one
//! WebSocket connection (RFC 6455), which carries that one call.
//!
//! The route answers the handshake, an HTTP/1.1 GET that asks the upgrade, with 101. colibri
//! then gives the route each octet of the tunnel (colibri decision 191), and colibri's
//! `websocket.Connection` reads the frames. `websocket_serve.zig` reads the client's messages
//! and calls the handler, and `websocket_tunnel.zig` writes the server's.
//!
//! The handler is the one the method's POST route calls, and it sees the same call: the route
//! speaks Connect's streaming protocol to it, with the codec the handshake chose. A method that
//! WebSocket does not carry, unary or server-streaming, gets its error in band and no handler.
const std = @import("std");
const assert = std.debug.assert;
const connect = @import("connect");
const server = @import("colibri").server;
const websocket = @import("colibri").websocket;
const constants = @import("constants.zig");
const call_file = @import("call.zig");
const dispatch = @import("dispatch.zig");
const route = @import("route.zig");
const route_app = @import("route_app.zig");
const websocket_close = @import("websocket_close.zig");
const websocket_headers = @import("websocket_headers.zig");
const websocket_pull = @import("websocket_pull.zig");
const websocket_serve = @import("websocket_serve.zig");
const websocket_tunnel = @import("websocket_tunnel.zig");

const prefix_len = connect.constants.protocol.envelope_prefix_len;
const marker_len = connect.constants.protocol.websocket.marker_len;

/// What a WebSocket route keeps in its request's entry of the router pool.
pub fn CallState(comptime spec: route.RouteSpec, comptime handler: anytype) type {
    const carried = connect.websocket.carries(spec.method.stream_type);
    return StateOf(spec.options, if (carried) dispatch.HandlerState(handler) else dispatch.NoState, carried);
}

fn StateOf(comptime options: route.Options, comptime Handler: type, comptime carried: bool) type {
    return struct {
        /// The interceptors' `on_call` ran.
        started: bool = false,
        /// The client's C message is among the octets that this callback reads, and the
        /// handler's end runs after the last of them.
        end_pending: bool = false,
        /// The route answered the handshake with 101, so `tunnel` and `call` are set.
        upgraded: bool = false,
        /// colibri called the route after the 101, and the response memory holds a frame.
        entered: bool = false,
        /// The longest request message the call reads (`receive_limit_of`).
        limit: usize = options.message_bytes,
        /// The octets of `gathered` that hold whole messages.
        gathered_len: usize = 0,
        // colibri resets the state one top-level field at a time at each request, and a field
        // whose default is `undefined` costs no store (colibri decision 163).
        call: call_file.Call = undefined,
        tunnel: websocket_tunnel.Tunnel = undefined,
        /// The client's messages, each as an envelope: five octets, then the message. The
        /// message being read has its marker in the last of those five octets, and the route
        /// writes the envelope's prefix over them once the message is whole. A type handler's
        /// route holds one message. A function handler's holds the whole request.
        gathered: [gather_bytes]u8 = undefined,
        request_work: [if (carried) options.message_bytes else 0]u8 = undefined,
        tokens: [options.token_bytes]u8 = undefined,
        storage: [if (carried) options.storage_bytes orelse options.message_bytes * constants.storage_per_message else 0]u8 align(@alignOf(u64)) = undefined,
        /// A reply message of `reply_bytes`, after the octets where its marker goes.
        reply_message: [if (carried) (options.reply_bytes orelse options.message_bytes) + prefix_len else prefix_len]u8 = undefined,
        /// A WebSocket message has no coding of its own, so the reply compresses nothing here
        /// (Connect protocol, "Compression and Size Limits").
        reply_work: [prefix_len]u8 = undefined,
        memory: call_file.ReplyMemory = undefined,
        headers: call_file.RequestHeaders = undefined,
        query: call_file.RequestQuery = undefined,
        /// The keys and values of the client's M message, which the call's headers point into.
        metadata_octets: [constants.request_header_bytes]u8 = undefined,
        /// The handshake's Sec-WebSocket-Protocol lines, while the route decides it.
        protocol_lines: [constants.websocket_protocol_lines_max][]const u8 = undefined,
        /// The text of a refusal that names a key of the client's M message.
        refusal: [constants.websocket_refusal_message_bytes]u8 = undefined,
        metadata_entries: [constants.request_headers_max]connect.Header = undefined,
        handler_state: Handler = .{},

        /// The longest request, the five octets before one message more, and one octet. So the
        /// client's C message is read after a request that fills `request_bytes`, and a space
        /// with no octet left always means a request that passed them.
        const gather_bytes = request_bytes + prefix_len + marker_len;
        /// The octets that the envelopes of a function handler's request take, at most.
        pub const request_bytes = options.request_bytes orelse options.message_bytes + prefix_len;
        comptime {
            if (request_bytes < options.message_bytes + prefix_len) @compileError("connect_colibri: a WebSocket route's request_bytes holds one message of message_bytes and the five octets before it at least");
        }
    };
}

/// The struct route that serves `method` over WebSocket with `handler`, the handler of the
/// method's POST route (`route.Route`). A type handler takes each message as it arrives. A
/// function handler takes the whole request, which the route keeps in `options.request_bytes`.
/// A method that WebSocket does not carry ignores `handler`.
pub fn Route(comptime App: type, comptime method: connect.Method, comptime handler: anytype, comptime options: route.Options) type {
    const spec: route.RouteSpec = .{ .method = method, .options = options };
    comptime if (connect.websocket.carries(method.stream_type)) {
        dispatch.check(method, handler);
        // It fails the build for each stream that WebSocket carries, when something of it waits.
        assert(!dispatch.call_waits(method, handler, options.interceptors));
    };
    return struct {
        pub const State = CallState(spec, handler);

        pub fn on_request(app: *App, ctx: *server.RequestContext, state: *State, request: *const server.Request, response: *server.Response) !void {
            return begin(spec, app, ctx, state, request, response);
        }

        pub fn on_data(app: *App, ctx: *server.RequestContext, state: *State, body: *server.RequestBodyStream, response: *server.Response) !void {
            return websocket_serve.serve(spec, handler, app, ctx, state, body, response);
        }

        /// colibri calls it while the response memory has space, and after the program's `wake`: a
        /// frame that found no space leaves, and a handler with `next` sends.
        pub fn next(app: *App, ctx: *server.RequestContext, state: *State, response: *server.Response) !void {
            // colibri calls `next` while the response is open, and a handshake that the route
            // refused ended its response in `on_request`.
            assert(state.upgraded);
            try websocket_serve.enter(state, ctx, response);
            if (comptime connect.websocket.carries(method.stream_type)) try websocket_pull.ask_next(spec, handler, app, state);
            return websocket_close.settle(state);
        }

        /// The request's timer passed (colibri decision 192): the call's deadline, the instant
        /// of a Ping, a check of the idle timeout, or the end of the wait for the client's Close
        /// frame.
        pub fn on_timer(app: *App, ctx: *server.RequestContext, state: *State, response: *server.Response) !void {
            return websocket_serve.timed(spec, handler, app, ctx, state, response);
        }

        /// The request finished. A call whose tunnel is still open ends with no S, and its
        /// interceptors' `on_finish` sees `canceled`. A message that was being inflated gives
        /// its decoder back, and a compressed message that waited gives the loop's encoder back.
        pub fn on_finished(app: *App, _: *server.RequestContext, state: *State, _: server.Result) void {
            if (!state.upgraded) return;
            websocket_serve.finished(spec, app, state);
            _ = state.tunnel.connection.transport_closed();
            state.tunnel.release_encoder();
        }
    };
}

/// The router entry that serves `method` over WebSocket, on the GET of its path.
pub fn entry(comptime App: type, comptime method: connect.Method, comptime handler: anytype, comptime options: route.Options) @TypeOf(.{ .get, method.path(), Route(App, method, handler, options) }) {
    // A method served as a GET keeps its path for that request, and its route answers a
    // handshake with 400 (`HttpOnly`).
    comptime assert(!(method.stream_type == .unary and method.idempotency == .no_side_effects));
    return .{ .get, comptime method.path(), Route(App, method, handler, options) };
}

/// A GET route of Connect over HTTP, `Inner`, that refuses a WebSocket handshake. Connect
/// protocol, "WebSocket-Request": a request with the upgrade headers is never a
/// Unary-Get-Request, and a path that serves HTTP alone rejects the handshake with 400.
pub fn HttpOnly(comptime App: type, comptime Inner: type) type {
    const Head = struct {
        pub fn on_request(app: *App, ctx: *server.RequestContext, state: *Inner.State, request: *const server.Request, response: *server.Response) !void {
            if (request.websocket) return route.answer_status(state, response, constants.status_bad_request);
            return Inner.on_request(app, ctx, state, request, response);
        }
    };
    // A method served as a GET is unary, so its route declares `next` only when its call waits.
    if (@hasDecl(Inner, "next")) return struct {
        pub const State = Inner.State;
        pub const on_request = Head.on_request;
        pub const on_data = Inner.on_data;
        pub const next = Inner.next;
        pub const on_timer = Inner.on_timer;
        pub const on_finished = Inner.on_finished;
    };
    return struct {
        pub const State = Inner.State;
        pub const on_request = Head.on_request;
        pub const on_data = Inner.on_data;
    };
}

/// Answers the handshake: with an HTTP status that refuses it, or with 101 and the tunnel.
fn begin(comptime spec: route.RouteSpec, app: anytype, ctx: *server.RequestContext, state: anytype, request: *const server.Request, response: *server.Response) !void {
    // Connect over HTTP serves each method as a POST, so a GET that asks no upgrade gets 405
    // (RFC 9110 §15.5.6).
    if (!request.websocket) return answer_not_allowed(response);
    const settings = route_app.websocket_of(app);
    const opening = websocket.handshake.read_request(request.headers) catch |failure| return answer_unread(response, failure);
    const accepted = switch (decide(spec.method.stream_type, request, &settings, &state.protocol_lines)) {
        .accepted => |accepted| accepted,
        // Connect protocol, "WebSocket-Response": a connection-level failure is rejected with an
        // HTTP status and no upgrade, so a page of another origin reads no error in band.
        .refused => |status| return answer_status(response, @enumFromInt(status)),
    };
    const query = copy_head(app, state, spec.options.message_bytes, request) catch |failure| return answer_status(response, route.head_status(failure));
    // Connect protocol, "Compression and Size Limits": compression runs only as
    // permessage-deflate with no context takeover, or stays off.
    const agreed = if (settings.deflate != null) websocket.deflate.accept(request.headers) else null;
    // colibri copies each value of the head, and the client's M message arrives after it.
    try write_switch(response, &opening, accepted.codec, agreed, &state.metadata_octets);
    const cpu_features = route_app.cpu_features_of(app);
    state.tunnel.init(.{
        .role = .server,
        // Connect protocol, "Compression and Size Limits": the marker byte does not count
        // toward the limit.
        .message_len_max = state.limit + marker_len,
        .deflate = agreed,
        .decoders = if (agreed != null) settings.deflate.?.decoders else null,
        .cpu_features = cpu_features,
    }, if (agreed != null) settings.deflate.?.encoder else null, .{
        // Connect protocol, "Deadlines and Keepalive": the effective deadline is the shorter of
        // the client's and the server's, and the server's timer starts when it accepts the
        // handshake.
        .deadline_left_ns = @min(accepted.timeout_ns orelse settings.deadline_ns, settings.deadline_ns),
        .ping_interval_ns = settings.ping_interval_ns,
        .idle_ns = settings.idle_ns,
        .close_wait_ns = settings.close_wait_ns,
    });
    state.call = .{
        // The handler sees a Connect stream in the handshake's codec, with no coding: each
        // WebSocket message holds one message as it is.
        .reply = .{ .accepted = .{
            .wire_format = .{ .protocol = .connect, .codec = accepted.codec, .enveloped = true },
            .request_coding = .identity,
            .response_coding = .identity,
            .timeout_ns = accepted.timeout_ns,
            .cpu_features = cpu_features,
        }, .scratch = .{ .message = &state.reply_message, .work = &state.reply_work, .tokens = &state.tokens } },
        .response = response,
        .memory = &state.memory,
        .headers = &state.headers,
        .context = ctx,
        .path = comptime spec.method.path(),
        .query = query orelse "",
        .websocket = &state.tunnel,
    };
    state.upgraded = true;
    // Connect protocol, "Handshake Failures and In-Band Rejections": the server completes the
    // upgrade and reports the error in band, with no handler and no wait for the client's M.
    if (accepted.rejection) |rejection| {
        websocket_tunnel.reject(&state.call, &state.tunnel, rejection);
        return websocket_close.time_close(state);
    }
    websocket_serve.time_call(state);
}

/// Decides the handshake by Connect's rules: its origin, its subprotocols and its deadline.
fn decide(stream_type: connect.StreamType, request: *const server.Request, settings: *const route_app.WebSocket, lines: *[constants.websocket_protocol_lines_max][]const u8) connect.websocket.Decision {
    var count: usize = 0;
    var each = request.headers.iterator();
    // Bounded by the request's header lines.
    for (0..request.headers.len()) |_| {
        const line = each.next() orelse break;
        if (!std.ascii.eqlIgnoreCase(line.name, websocket.handshake.names.protocol)) continue;
        // Connect protocol, "WebSocket-Response": a handshake that offers no token the server
        // reads gets 400. One with more lines than the route reads is refused the same way.
        if (count == lines.len) return .{ .refused = @intFromEnum(constants.status_bad_request) };
        lines[count] = line.value;
        count += 1;
    }
    const origin = request.headers.find("origin");
    return connect.websocket.accept(&.{
        .protocols = lines[0..count],
        .origin = if (origin) |line| line.value else null,
        // colibri gives h11's Host field as the request's authority.
        .host = request.authority,
        .query = request.query,
    }, &.{ .stream_type = stream_type, .origins = settings.origins });
}

/// Copies the handshake's headers that are the call's (Connect protocol, "Request Metadata and
/// Allow List"), and its query, into the call's state. It returns the query's copy.
fn copy_head(app: anytype, state: anytype, comptime message_bytes: usize, request: *const server.Request) call_file.HeadError!?[]const u8 {
    state.limit = route_app.receive_limit_of(app, message_bytes);
    state.memory.response_header_count = 0;
    state.memory.metadata_count = 0;
    try websocket_headers.copy(&state.headers, request.headers);
    return state.query.copy(request.query);
}

/// Writes the head of the 101: the accept value of the key, the subprotocol of the codec, and
/// the extension when both sides agreed it, whose value it writes in `space`. colibri adds
/// Upgrade and Connection, and copies each value.
fn write_switch(response: *server.Response, opening: *const websocket.handshake.Request, codec: connect.Codec, agreed: ?websocket.deflate.Agreed, space: *[constants.request_header_bytes]u8) !void {
    response.status = constants.status_switching_protocols;
    // RFC 6455 §4.2.2 item 5: the 101 holds the Sec-WebSocket-Accept of the request's key.
    try response.header(websocket.handshake.names.accept, &websocket.handshake.accept_of(opening.key));
    // Connect protocol, "WebSocket-Response": the server echoes exactly the token it selected.
    try response.header(websocket.handshake.names.protocol, connect.websocket.token(codec));
    const extension = agreed orelse return;
    comptime assert(constants.request_header_bytes >= websocket.deflate.response_len_max);
    // RFC 7692 §7.1: a server accepts the offer by naming the extension in its response.
    try response.header(websocket.handshake.names.extensions, websocket.deflate.write_response(extension, space) catch unreachable);
}

/// Answers a GET that asks no upgrade with 405 and the method the path takes.
fn answer_not_allowed(response: *server.Response) !void {
    response.status = constants.status_method_not_allowed;
    // RFC 9110 §15.5.6: the server must generate an Allow header in a 405 response.
    try response.header("allow", "POST");
    return response.end();
}

/// Answers a handshake whose key or version RFC 6455 refuses.
fn answer_unread(response: *server.Response, failure: websocket.handshake.RequestError) !void {
    response.status = websocket.handshake.status_of(failure);
    // RFC 6455 §4.2.2 item 4: a server that does not speak the version answers with a
    // Sec-WebSocket-Version field that names the versions it speaks.
    if (failure == error.VersionUnsupported) try response.header(websocket.handshake.names.version, websocket.handshake.version);
    return response.end();
}

fn answer_status(response: *server.Response, status: server.Status) !void {
    response.status = status;
    return response.end();
}
