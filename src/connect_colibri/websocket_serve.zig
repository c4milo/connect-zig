//! What a WebSocket route reads of its tunnel (decision 60): the client's frames, the messages
//! they make, and the handler's calls (Connect protocol, "WebSocket-Request").
//!
//! colibri gives the tunnel's octets as the request's body. A client masks each frame, and
//! colibri's `websocket.Connection` unmasks in place, so the route copies each piece into the
//! tunnel's `input` first. A message's octets then go into the call's `gathered` storage, where
//! a compressed message is inflated directly. A whole message there is one envelope of Connect's
//! streaming protocol, which `connect.server.Messages` reads as it reads a POST's body.
const std = @import("std");
const assert = std.debug.assert;
const connect = @import("connect");
const server = @import("colibri").server;
const websocket = @import("colibri").websocket;
const constants = @import("constants.zig");
const call_file = @import("call.zig");
const context_file = @import("context.zig");
const dispatch = @import("dispatch.zig");
const route = @import("route.zig");
const route_app = @import("route_app.zig");
const websocket_headers = @import("websocket_headers.zig");
const websocket_tunnel = @import("websocket_tunnel.zig");

const prefix_len = connect.constants.protocol.envelope_prefix_len;
const marker_len = connect.constants.protocol.websocket.marker_len;
/// Where the marker of the message being read sits, after the start of its envelope.
const marker_at = prefix_len - marker_len;

/// Reads each piece of the tunnel that arrived, and writes what the tunnel then has to send.
pub fn serve(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, ctx: *server.RequestContext, state: anytype, body: *server.RequestBodyStream, response: *server.Response) !void {
    // A handshake the route refused ended its response in `on_request`, and colibri calls
    // `on_data` no more once the response ended (colibri decision 163).
    assert(state.upgraded);
    try enter(state, ctx, response);
    // Bounded: each piece holds one new octet at least.
    for (0..constants.pieces_per_data_max) |_| {
        const piece = body.next() orelse break;
        // Connect protocol, "Deadlines and Keepalive": a frame of any kind keeps the call from
        // its idle timeout. The route sees no frame's instant, so each octet counts.
        state.tunnel.timing.received = true;
        try take_piece(spec, handler, app, state, piece);
    }
    // The handler's end runs once, after each octet that arrived with the client's C message,
    // unless one of them ended the call first. The build compiles no handler's call for a
    // method that WebSocket does not carry.
    if (comptime connect.websocket.carries(spec.method.stream_type)) {
        if (state.end_pending and state.tunnel.phase == .open) {
            // Connect protocol, "End of Stream and Cancellation": until its S message the
            // server still answers a Ping. The Pong leaves before the handler's end makes the
            // server's Close frame, after which the connection writes none.
            websocket_tunnel.write_pending(&state.call, &state.tunnel);
            try end_input(spec, handler, app, state);
        }
    }
    return settle(state);
}

/// Gives the call colibri's response and context of this callback. The first callback after the
/// 101 also checks the response memory, which the route sees there first.
pub fn enter(state: anytype, ctx: *server.RequestContext, response: *server.Response) !void {
    state.call.response = response;
    state.call.context = ctx;
    if (state.entered) return;
    // The body's writer holds the response memory after the 101's header lines, and no octet of
    // the tunnel yet. A frame that the memory never holds whole would wait with no end.
    if (response.body().unusedCapacitySlice().len < constants.websocket_frame_bytes) return error.WebSocketResponseMemoryShort;
    state.entered = true;
}

/// Writes each frame the tunnel has to send, and ends the response once the tunnel closed: both Close
/// frames passed, or the route read `websocket_drain_bytes_max` octets after its own.
pub fn settle(state: anytype) !void {
    const tunnel = &state.tunnel;
    // colibri calls a route no more once its response ended (colibri decisions 163 and 192).
    assert(tunnel.phase != .ended);
    websocket_tunnel.write_pending(&state.call, tunnel);
    if (tunnel.phase != .closing) return;
    time_close(state);
    // A frame that found no space leaves first, at colibri's next call. `write_pending` leaves a
    // frame there whenever a message or a frame waits behind it.
    if (tunnel.frame_len != 0) return;
    if (waits_for_close(tunnel)) return;
    tunnel.phase = .ended;
    return state.call.response.end();
}

/// Sets the request's timer while the call runs: the soonest of what is left of its deadline, of
/// the next Ping, and of the next check of its idle timeout (Connect protocol, "Deadlines and
/// Keepalive"). The span counts from the instant of the event that colibri's callback handles
/// (colibri decision 192).
pub fn time_call(state: anytype) void {
    const timing = &state.tunnel.timing;
    assert(state.tunnel.phase == .open);
    timing.span_ns = timing.span();
    state.call.response.set_timer(timing.span_ns);
}

/// Sets the request's timer once, when the tunnel closes: the time limit of the wait for the
/// client's Close frame (Connect protocol, "Connection Closure"). It replaces the call's timer.
pub fn time_close(state: anytype) void {
    const tunnel = &state.tunnel;
    assert(tunnel.phase == .closing);
    if (tunnel.timing.close_timed) return;
    tunnel.timing.close_timed = true;
    state.call.response.set_timer(tunnel.timing.close_wait_ns);
}

/// The request's timer passed. While the call runs, it is the call's deadline, the instant of a
/// Ping, or a check of the idle timeout. Once the tunnel closes, it ends the wait for the
/// client's Close frame.
pub fn timed(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, ctx: *server.RequestContext, state: anytype, response: *server.Response) !void {
    // The route sets a timer only after its 101.
    assert(state.upgraded);
    try enter(state, ctx, response);
    const tunnel = &state.tunnel;
    switch (tunnel.phase) {
        .open => try tick(spec, handler, app, state),
        // Connect protocol, "Connection Closure": the server reads until the client's Close
        // frame, a byte limit or a time limit, and then closes the TCP connection.
        .closing => {
            assert(tunnel.timing.close_timed);
            tunnel.phase = .ended;
            return response.end();
        },
        // colibri runs no `on_timer` after the response ended.
        .ended => unreachable,
    }
    return settle(state);
}

/// A timer of the call that runs passed: its deadline when nothing is left of it, its idle
/// timeout when the client sent nothing for that long, and else the instant of a Ping or a check.
fn tick(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, state: anytype) !void {
    switch (state.tunnel.timing.pass()) {
        // Connect protocol, "Deadlines and Keepalive": when the server's deadline expires, the
        // server MUST send M (if not yet sent), send S with code `deadline_exceeded`, and close
        // with 1000. This applies even if the client's M has not yet arrived.
        .deadline => return stop(spec, handler, app, state, deadline_passed),
        // Decision 35 as amended on 2026-12-20: the time that an interceptor's `on_call` left
        // the call passed, and the call ends as at its deadline, with the interceptor's error.
        .limit => return stop(spec, handler, app, state, state.call.time_limit.?.failure),
        // Connect protocol, "Deadlines and Keepalive": when no frame arrives within its idle
        // timeout, a server cancels the RPC and closes with 1011 ("Connection Closure": no S).
        // The handler's end does not run, as for a connection that closes before S.
        .idle => {
            finish_unended(spec, app, state, idle_passed);
            return websocket_tunnel.cancel(&state.tunnel, .internal_error);
        },
        .ping => websocket_tunnel.ping(&state.tunnel),
        .none => {},
    }
    time_call(state);
}

/// colibri finished the request. When the tunnel is still open, the client's connection closed
/// before the server's S, and the call ends with no S (Connect protocol, "End of Stream and
/// Cancellation": the call is canceled). colibri finishes a request once, and calls the route
/// no more. Its router passes one context for each request, so the call's context is still the
/// one of its last callback.
pub fn finished(comptime spec: route.RouteSpec, app: anytype, state: anytype) void {
    // The route's `on_finished` calls it for a tunnel that its 101 opened. A route that ended its
    // response left `open` first.
    assert(state.upgraded);
    if (state.tunnel.phase != .open) return;
    finish_unended(spec, app, state, connection_closed);
}

/// Runs the interceptors' `on_finish` for a call that ends with no S message, when their
/// `on_call` ran. The tunnel leaves `open` after it, and each end of a call that sends S runs
/// `on_finish` before its S and leaves `open` too, so `on_finish` runs once for each call. No S
/// leaves, so the outcome that `on_finish` returns, and a trailer that it adds, are dropped. The
/// protocol names no such call: connect-zig runs it so that an interceptor sees how each call
/// that it let in ended (decision 60 as amended on 2026-12-20, the owner's ruling).
fn finish_unended(comptime spec: route.RouteSpec, app: anytype, state: anytype, failure: connect.RpcError) void {
    assert(state.tunnel.phase == .open);
    if (!state.started) return;
    const I = dispatch.Interceptors(spec.options.interceptors);
    _ = I.on_finish(app, &state.call, failure);
}

/// Ends a call whose connection closes with no S message: `on_finish` sees `failure`, and the
/// tunnel then must send the Close frame that colibri's connection writes.
fn close_unended(comptime spec: route.RouteSpec, app: anytype, state: anytype, failure: connect.RpcError) void {
    finish_unended(spec, app, state, failure);
    state.tunnel.phase = .closing;
}

/// statuscodes.md, DEADLINE_EXCEEDED: the call's deadline passed before the call ended.
const deadline_passed: connect.RpcError = .{ .code = .deadline_exceeded, .message = "the deadline passed" };
/// statuscodes.md, UNAVAILABLE: what `on_finish` sees for a call that its idle timeout canceled.
/// No S leaves, and a client reports `unavailable` for a close with 1011 and no S (Connect
/// protocol, "Connection Closure"), so the interceptors read what the client reads.
const idle_passed: connect.RpcError = .{ .code = .unavailable, .message = "the client sent nothing for the idle timeout" };
/// statuscodes.md, CANCELLED: what `on_finish` sees for a call whose connection closed before the
/// server's S: the client's Close frame arrived, or colibri finished the request (Connect
/// protocol, "End of Stream and Cancellation": the call is canceled).
const connection_closed: connect.RpcError = .{ .code = .canceled, .message = "the connection closed before the end of the stream" };
/// What `on_finish` sees for a call whose client broke a rule of RFC 6455 or RFC 7692, so that
/// the connection failed with no S: the code of the S message that the route sends for the same
/// fault when it finds it itself. Connect protocol, "Compression and Size Limits": a message past
/// the limit is `resource_exhausted`. "Protocol Errors": each other fault is `internal`.
fn connection_failed(failure: websocket.Connection.Failure) connect.RpcError {
    return switch (failure) {
        error.MessageTooBig => .{ .code = .resource_exhausted, .message = "request larger than the server reads" },
        else => .{ .code = .internal, .message = "the websocket connection failed" },
    };
}

/// Whether a tunnel whose own Close frame left still reads. Connect protocol, "Connection
/// Closure": after its Close frame a server reads and discards until the client's Close frame or
/// a byte limit, and then closes the TCP connection first (RFC 6455 §7.1.1).
fn waits_for_close(tunnel: *const websocket_tunnel.Tunnel) bool {
    // RFC 6455 §7.1.7: an endpoint that failed the connection processes no more of the peer's
    // data, a Close frame included, so it closes at once.
    if (tunnel.connection.failure != null) return false;
    if (tunnel.connection.closed()) return false;
    return tunnel.drained <= constants.websocket_drain_bytes_max;
}

/// Copies `piece` into the tunnel's input, as much as fits at a time, and reads its frames.
fn take_piece(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, state: anytype, piece: []const u8) !void {
    const tunnel = &state.tunnel;
    var rest = piece;
    // Bounded: each pass copies one octet at least.
    for (0..piece.len) |_| {
        if (rest.len == 0) return;
        const space = tunnel.input[tunnel.input_len..];
        // The frames read before left less than a frame's header, or than a control frame.
        assert(space.len > 0);
        const len = @min(space.len, rest.len);
        @memcpy(space[0..len], rest[0..len]);
        tunnel.input_len += len;
        rest = rest[len..];
        try read_frames(spec, handler, app, state);
    }
}

comptime {
    // RFC 6455 §5.2, §5.5: the input holds a frame's longest header and a control frame's
    // longest payload whole, so the connection always reads on.
    assert(constants.websocket_input_bytes > websocket.constants.protocol.frame_header_len_max + websocket.constants.protocol.control_payload_len_max);
}

/// Reads each event the tunnel's input makes, and keeps the octets of a cut frame.
fn read_frames(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, state: anytype) !void {
    const tunnel = &state.tunnel;
    var offset: usize = 0;
    // Bounded: each pass reads an octet, or one of the two events of a message's ends.
    for (0..constants.websocket_events_per_piece_max) |_| {
        // A message that fills the storage leaves an inflater no space, and it would wait.
        if (tunnel.message_type != null and message_space(state).len == 0) try stop_too_large(spec, handler, app, state);
        const received = tunnel.connection.receive(tunnel.input[offset..tunnel.input_len], message_space(state)) catch {
            fail_connection(spec, app, state);
            offset = tunnel.input_len;
            break;
        };
        offset += received.consumed;
        const event = received.event orelse {
            if (received.consumed == 0) break;
            continue;
        };
        try take_event(spec, handler, app, state, event);
    } else return error.WebSocketEventsExceeded;
    const left = tunnel.input_len - offset;
    @memmove(tunnel.input[0..left], tunnel.input[offset..tunnel.input_len]);
    tunnel.input_len = left;
}

/// Where the next octets of the message being read go. A tunnel that closes reads on to find
/// the client's Close frame, and drops each message: its octets go over the storage's start.
fn message_space(state: anytype) []u8 {
    if (state.tunnel.phase != .open) return &state.gathered;
    const start = state.gathered_len + marker_at + state.tunnel.message_len;
    // `keep` takes no octet past the storage, so a message that fills it leaves no space.
    assert(start <= state.gathered.len);
    return state.gathered[start..];
}

/// The peer's octets broke a rule of RFC 6455 or RFC 7692, so the connection failed (§7.1.7):
/// it must send a Close frame with the rule's status code. Connect protocol, "Protocol Errors": text
/// that is not UTF-8 ends the stream with 1007 and a message past the limit with 1009, each
/// with no S message.
fn fail_connection(comptime spec: route.RouteSpec, app: anytype, state: anytype) void {
    if (state.tunnel.phase != .open) return;
    // colibri's connection names the rule of each failure (`websocket.Connection.failure`).
    close_unended(spec, app, state, connection_failed(state.tunnel.connection.failure.?));
}

fn take_event(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, state: anytype, event: websocket.Connection.Event) !void {
    const tunnel = &state.tunnel;
    switch (event) {
        .message => |kind| {
            tunnel.message_type = switch (kind) {
                .text => .text,
                .binary => .binary,
            };
            // Connect protocol, "End of Stream and Cancellation": a server MUST NOT deliver any
            // message arriving after C and MUST treat it as a protocol error. The order leaves
            // `closed` at the server's S message, and colibri reports no message after the
            // client's Close frame, so the tunnel is open here.
            if (tunnel.order == .closed) return stop_protocol_error(spec, handler, app, state, "a message after the client's end of stream");
            // `take_body` keeps `request_bytes` of whole messages at most, and the storage holds
            // a marker and one octet past them.
            assert(message_space(state).len != 0);
        },
        .data => |bytes| try keep(spec, handler, app, state, bytes),
        .end => try take_message(spec, handler, app, state),
        // RFC 6455 §5.5.2, §5.5.3: the connection must send the Pong of a Ping, and a Pong asks none.
        .ping, .pong => {},
        .close => {
            // Connect protocol, "End of Stream and Cancellation": a connection that closes before
            // the server's S cancels the call, and the server does not attempt to send S. The
            // connection must send the Close frame that answers the client's (RFC 6455 §5.5.1).
            if (tunnel.phase == .open) close_unended(spec, app, state, connection_closed);
        },
    }
}

/// Keeps octets of the message being read. An inflated message's octets are in their place.
fn keep(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, state: anytype, bytes: []const u8) !void {
    const tunnel = &state.tunnel;
    if (tunnel.phase != .open) {
        tunnel.drained += bytes.len;
        return;
    }
    const space = message_space(state);
    if (bytes.len > space.len) return stop_too_large(spec, handler, app, state);
    if (bytes.ptr != space.ptr) @memcpy(space[0..bytes.len], bytes);
    tunnel.message_len += bytes.len;
}

/// Reads the whole message that ended, by its marker and by the order of the client's messages.
fn take_message(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, state: anytype) !void {
    const tunnel = &state.tunnel;
    const frame_type = tunnel.message_type.?;
    const message_len = tunnel.message_len;
    // The space of the next message starts after the marker's place again.
    tunnel.message_type = null;
    tunnel.message_len = 0;
    // Connect protocol, "Connection Closure": a server that sent its Close frame stops
    // interpreting incoming messages.
    if (tunnel.phase != .open) return;
    // The route rejected a method that WebSocket does not carry at its handshake, so its tunnel
    // is never open here, and the build compiles no handler's call for it.
    if (comptime !connect.websocket.carries(spec.method.stream_type)) unreachable;
    const start = state.gathered_len + marker_at;
    const whole = state.gathered[start .. start + message_len];
    const message = connect.websocket.read(.client, state.call.codec(), frame_type, whole) catch |failure|
        return stop_protocol_error(spec, handler, app, state, connect.websocket.describe(failure));
    const before = tunnel.order;
    switch (tunnel.order.receive(std.meta.activeTag(message))) {
        .accept => {},
        // Connect protocol, "Message Ordering and Cardinality": after S the server discards the
        // client's messages that were in flight. The tunnel closes with its S message, so the
        // check above dropped each of them.
        .discard => unreachable,
        .refuse => return stop_protocol_error(spec, handler, app, state, order_violation(before)),
    }
    switch (message) {
        .metadata => |text| return take_metadata(spec, handler, app, state, text),
        .body => |payload| return take_body(spec, handler, app, state, payload.len),
        // Connect protocol, "End of Stream and Cancellation": until its S message the server
        // reads on, and a data message is a protocol error. The handler's end makes the S
        // message, so `serve` runs it after the octets that arrived with this message.
        .client_end => state.end_pending = true,
        // `read` refuses an S message from a client.
        .server_end => unreachable,
    }
}

/// What a message out of order violated (Connect protocol, "Message Ordering and Cardinality").
fn order_violation(before: connect.websocket.ServerState) []const u8 {
    return switch (before) {
        .awaiting_metadata => "the first websocket message is not a metadata message",
        .open => "a second metadata message",
        // The route refuses a message after the client's C message where the message starts,
        // and the tunnel closes with the server's S message.
        .closed, .done => unreachable,
    };
}

/// Reads the client's M message into the call's headers, and starts the call.
fn take_metadata(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, state: anytype, text: []const u8) !void {
    const I = dispatch.Interceptors(spec.options.interceptors);
    const cpu_features = state.call.reply.accepted.cpu_features;
    const storage: connect.websocket.metadata.Storage = .{ .tokens = &state.tokens, .octets = &state.metadata_octets, .metadata = &state.metadata_entries, .cpu_features = cpu_features };
    const metadata = connect.websocket.metadata.decode(text, &storage) catch |failure| return stop_metadata(spec, handler, app, state, failure);
    // Connect protocol, "Request Metadata and Allow List": a reserved key, and a key that is
    // not on the allow list, are protocol errors whose message names the key.
    if (connect.websocket.metadata.check_request(metadata, route_app.websocket_of(app).allowed_metadata)) |refusal|
        return stop_protocol_error(spec, handler, app, state, refusal.describe(&state.refusal));
    websocket_headers.merge(&state.headers, metadata) catch |failure| return stop_metadata(spec, handler, app, state, failure);
    // Connect protocol, "Request Metadata and Allow List": the effective headers are what
    // interceptors see and what authentication MUST inspect. So `on_call` runs with them, at
    // the M message, before any handler's message (decision 60 as amended on 2026-12-20).
    assert(!state.started);
    state.started = true;
    // Connect protocol, "Handshake Failures and In-Band Rejections": a refusal ends the stream
    // in band, with the server's M message, its S message and a Close frame.
    if (I.on_call(app, &state.call)) |refusal| return stop(spec, handler, app, state, refusal);
    // The time that `on_call` left the call counts from this callback's event. The request's
    // one timer starts again from there, so what ran of the timer before is not counted.
    const limit = state.call.time_limit orelse return;
    state.tunnel.timing.limit_left_ns = limit.span_ns;
    time_call(state);
}

/// Makes an envelope of the B message that ended, and passes it on: to a type handler now, or
/// to a function handler with the rest of its request at the client's end of stream.
fn take_body(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, state: anytype, payload_len: usize) !void {
    const call = &state.call;
    const base = state.gathered_len;
    connect.envelope.write_prefix(.{}, payload_len, state.gathered[base..][0..prefix_len]);
    const envelope = state.gathered[base .. base + prefix_len + payload_len];
    // Decision 60: the envelopes of a function handler's request take `request_bytes` at most.
    if (base + envelope.len > @TypeOf(state.*).request_bytes) return stop_too_large(spec, handler, app, state);
    var scratch = request_scratch(spec, handler, app, state);
    // A function handler decodes the message again when it reads its request, and counts it
    // then. The route reads it here so that a message that does not decode ends the stream at
    // once (Connect protocol, "Protocol Errors").
    if (comptime !dispatch.is_streaming(handler)) scratch.storage_short = null;
    var messages = connect.server.Messages.init(&call.reply.accepted, envelope, &scratch, &.{});
    const decoded = messages.next(spec.method.Request) catch |failure| return stop_undecodable(spec, handler, app, state, connect.server.failure_of(failure));
    if (comptime !dispatch.is_streaming(handler)) {
        state.gathered_len = base + envelope.len;
        return;
    }
    const I = dispatch.Interceptors(spec.options.interceptors);
    const request: context_file.Request(spec.method.Request) = .{ .message = decoded.?, .any = .{ .call = call } };
    if (dispatch.deliver(spec.method, handler, I, app, call, &state.handler_state, &request)) |failure| return stop(spec, handler, app, state, failure);
}

/// The client's C message: its stream ended (Connect protocol, "End of Stream and
/// Cancellation"). A type handler's `on_end` runs, or a function handler with its whole request.
fn end_input(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, state: anytype) !void {
    const I = dispatch.Interceptors(spec.options.interceptors);
    const call = &state.call;
    assert(state.tunnel.phase == .open);
    if (comptime dispatch.is_streaming(handler)) return dispatch.end_stream(spec.method, handler, I, app, call, &state.handler_state);
    var messages = connect.server.Messages.init(&call.reply.accepted, state.gathered[0..state.gathered_len], &request_scratch(spec, handler, app, state), &.{});
    // The interceptors' `on_call` let the call in at its M message.
    return dispatch.answer(spec.method, handler, I, app, call, &messages, {});
}

/// The storage a request message is decoded with. A WebSocket message has no coding of its own,
/// so no call writes `message`: `Messages` reads its length alone, as the longest payload.
fn request_scratch(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, state: anytype) connect.Scratch {
    _ = handler;
    assert(state.limit <= spec.options.message_bytes);
    assert(state.call.reply.accepted.request_coding == .identity);
    return .{ .message = state.gathered[0..state.limit], .work = &state.request_work, .tokens = &state.tokens, .storage = &state.storage, .storage_short = route_app.short_count_of(app) };
}

/// Ends the call with `failure`: the S message, and the Close frame with the tunnel's code. The
/// interceptors see the outcome when their `on_call` ran.
fn stop(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, state: anytype, failure: connect.RpcError) !void {
    _ = handler;
    const I = dispatch.Interceptors(spec.options.interceptors);
    return call_file.finish(&state.call, if (state.started) I.on_finish(app, &state.call, failure) else failure);
}

/// Connect protocol, "Protocol Errors": the server ends the stream with its M message when that
/// did not leave, an S message with `internal`, and a Close frame with 1002.
fn stop_protocol_error(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, state: anytype, violation: []const u8) !void {
    state.tunnel.close_code = connect.websocket.close_of_protocol_error(.server);
    return stop(spec, handler, app, state, .{ .code = .internal, .message = violation });
}

/// What reading an M message into the call's headers fails with.
const MetadataError = connect.websocket.metadata.DecodeError || error{HeadersTooLarge};

/// Ends the call at an M message that the route does not keep.
fn stop_metadata(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, state: anytype, failure: MetadataError) !void {
    switch (failure) {
        // statuscodes.md, RESOURCE_EXHAUSTED: more values or octets than the route keeps are a
        // limit the server set, and no fault of the message. The Close frame holds 1009, as
        // for a message past the size limit.
        error.NoSpaceLeft, error.TooManyMetadata, error.HeadersTooLarge => {
            state.tunnel.close_code = .message_too_big;
            return stop(spec, handler, app, state, websocket_headers.too_many);
        },
        // Connect protocol, "Protocol Errors": a malformed or invalid M payload is reported as
        // `internal`.
        else => return stop_protocol_error(spec, handler, app, state, "the websocket metadata message is not valid"),
    }
}

/// Connect protocol, "Protocol Errors": a B payload that does not decode is reported with
/// `invalid_argument`, and the server still closes with 1002. A message past a limit of the
/// server's storage closes with 1009, as one past its size limit.
fn stop_undecodable(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, state: anytype, failure: connect.RpcError) !void {
    state.tunnel.close_code = if (failure.code == .resource_exhausted) .message_too_big else connect.websocket.close_of_protocol_error(.server);
    return stop(spec, handler, app, state, failure);
}

/// Connect protocol, "Compression and Size Limits": a server that rejects an oversized message
/// may send an S message with `resource_exhausted`, and closes with 1009.
fn stop_too_large(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, state: anytype) !void {
    state.tunnel.close_code = .message_too_big;
    return stop(spec, handler, app, state, .{ .code = .resource_exhausted, .message = "request larger than the server reads" });
}
