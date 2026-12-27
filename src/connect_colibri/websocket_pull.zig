//! A WebSocket call whose handler declares `next` (decision 60 as amended on 2026-12-27): the route asks
//! it for one message at a time, as `pull.zig` does over HTTP, so a server can send at any time.
const assert = @import("std").debug.assert;
const call_file = @import("call.zig");
const constants = @import("constants.zig");
const context_file = @import("context.zig");
const dispatch = @import("dispatch.zig");
const pull = @import("pull.zig");
const route = @import("route.zig");
const websocket_tunnel = @import("websocket_tunnel.zig");

/// Sends what the handler has while the response memory takes it. It does nothing for a handler with
/// no `next`.
pub fn ask_next(comptime spec: route.RouteSpec, comptime handler: anytype, app: anytype, state: anytype) !void {
    if (comptime !dispatch.pulls(handler)) return;
    const tunnel = &state.tunnel;
    // Connect protocol, "Request Metadata and Allow List": no handler runs before the interceptors read
    // the client's M message.
    if (!state.started) return;
    // Bounded: each pass sends a message, ends the call, or stops.
    for (0..constants.messages_per_writable_max) |_| {
        if (tunnel.phase != .open) return;
        // A message that waits for space keeps the reply's scratch. colibri calls the route again once
        // the response memory has space.
        websocket_tunnel.write_pending(&state.call, tunnel);
        if (tunnel.frame_len != 0) return;
        if (!try send_next(spec, handler, app, state)) return;
    }
}

/// Asks the handler for its next message, and sends it or ends the call. It returns false when the
/// handler has no message yet.
fn send_next(comptime spec: route.RouteSpec, comptime handler: type, app: anytype, state: anytype) !bool {
    const call = &state.call;
    assert(state.tunnel.phase == .open);
    var ctx: context_file.Context = .{ .call = call };
    var response: context_file.Response(spec.method.Response) = .{ .any = .{ .call = call } };
    const failure = switch (handler.next(app, &ctx, &state.handler_state, &response)) {
        .message => sent: {
            websocket_tunnel.send_one(spec.method.Response, call, &state.tunnel, &response.message) catch |failure| break :sent pull.failure_of(failure);
            // The response holds a header that an M message cannot carry, so the call ends with
            // `override` as its error.
            if (state.tunnel.override == null) return true;
            break :sent null;
        },
        .wait => return false,
        .end => null,
        .failure => |failure| failure,
    };
    const I = dispatch.Interceptors(spec.options.interceptors);
    try call_file.finish(call, I.on_finish(app, call, failure));
    return true;
}
