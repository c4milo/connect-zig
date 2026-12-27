//! connect_colibri: Connect, gRPC and gRPC-Web servers and clients over colibri's h11, h2 and h3
//! (design §7). A server serves each `connect.Method` as a route of `server.Router`; a client
//! writes each call as a `client.Request` for its `client.ConnectionPool`.
const std = @import("std");

pub const constants = @import("constants.zig");

const files = struct {
    pub const route = @import("route.zig");
    pub const route_app = @import("route_app.zig");
    pub const refusal = @import("refusal.zig");
    pub const call = @import("call.zig");
    pub const context = @import("context.zig");
    pub const client_call = @import("client_call.zig");
    pub const client_stream = @import("client_stream.zig");
    pub const client_websocket = @import("client_websocket.zig");
    pub const client_websocket_send = @import("client_websocket_send.zig");
    pub const client_websocket_receive = @import("client_websocket_receive.zig");
    pub const client_websocket_handshake = @import("client_websocket_handshake.zig");
    pub const client_websocket_space = @import("client_websocket_space.zig");
    pub const client_websocket_timer = @import("client_websocket_timer.zig");
    pub const client_websocket_options = @import("client_websocket_options.zig");
    pub const dispatch = @import("dispatch.zig");
    pub const pull = @import("pull.zig");
    pub const websocket_route = @import("websocket_route.zig");
    pub const websocket_serve = @import("websocket_serve.zig");
    pub const websocket_tunnel = @import("websocket_tunnel.zig");
    pub const websocket_timing = @import("websocket_timing.zig");
    pub const websocket_headers = @import("websocket_headers.zig");
    pub const waiting_calls = @import("waiting/waiting_calls.zig");
    pub const waiting_call = @import("waiting/waiting_call.zig");
    pub const waiting_route = @import("waiting/waiting_route.zig");
    pub const waiting_send = @import("waiting/waiting_send.zig");
    pub const transcoding = @import("transcoding/transcoding.zig");
    pub const transcoding_pattern = @import("transcoding/transcoding_pattern.zig");
    pub const transcoding_allow = @import("transcoding/transcoding_allow.zig");
    pub const transcoding_fields = @import("transcoding/transcoding_fields.zig");
};

/// The struct route that serves a method, and its router entries.
pub const Route = files.route.Route;
pub const RouteOptions = files.route.Options;
pub const Codings = files.route_app.Codings;
pub const post = files.route.post;
pub const get = files.route.get;
/// The router entry that serves a method over WebSocket, on the GET of its path, and what its
/// routes read of the program's context (decision 60).
pub const websocket = files.websocket_route.entry;
pub const WebSocket = files.route_app.WebSocket;
/// The router entries that serve the `google.api.http` rules of a service's methods through HTTP
/// transcoding (decision 57).
pub const http = files.transcoding.http;
/// The router entries that answer 405 for the HTTP methods Connect does not serve.
pub const Refusals = files.refusal.Refusals;
/// What a handler and an interceptor read and write of a call: the call's context, its request
/// and its response (decision 36).
pub const Context = files.context.Context;
pub const Request = files.context.Request;
pub const RequestStream = files.context.RequestStream;
pub const Response = files.context.Response;
pub const ResponseStream = files.context.ResponseStream;
pub const AnyRequest = files.context.AnyRequest;
pub const AnyResponse = files.context.AnyResponse;
/// The pool of the calls whose handlers wait, and the response stream of one (decision 63).
pub const WaitingCalls = files.waiting_calls.WaitingCalls;
pub const WaitingCallsOptions = files.waiting_calls.Options;
pub const WaitingResponseStream = files.waiting_send.WaitingResponseStream;
/// What a type handler's `next` answers when its route asks for the stream's next message.
pub const Next = files.pull.Next;
/// A client call over colibri's pool.
pub const ClientCall = files.client_call.ClientCall;
pub const ClientCallOptions = files.client_call.Options;
pub const ClientCallBuffers = files.client_call.Buffers;
pub const failure_of = files.client_call.failure_of;
/// What a streamed call's `Sender` returns, and whether a stream over a protocol is full-duplex.
pub const ClientSendError = files.client_call.SendError;
pub const full_duplex = files.client_stream.full_duplex;
/// A client call over one WebSocket connection of colibri's pool, its buffers, the source of its
/// random octets, and the options of its tunnel (decision 61).
pub const ClientWebSocketCall = files.client_websocket.ClientWebSocketCall;
pub const ClientWebSocketBuffers = files.client_websocket.Buffers;
pub const ClientWebSocketRandom = files.client_websocket.Random;
pub const ClientWebSocketOptions = files.client_websocket.Options;

test "the root exports the names a program calls" {
    try @import("public_names").expect(@This(), &.{
        "constants",             "Route",                  "RouteOptions",          "Codings",                "post",              "get",
        "Refusals",              "Context",                "Request",               "RequestStream",          "Response",          "ResponseStream",
        "AnyRequest",            "AnyResponse",            "ClientCall",            "ClientCallOptions",      "ClientCallBuffers", "failure_of",
        "ClientSendError",       "full_duplex",            "Next",                  "http",                   "websocket",         "WebSocket",
        "ClientWebSocketCall",   "ClientWebSocketBuffers", "ClientWebSocketRandom", "ClientWebSocketOptions", "WaitingCalls",      "WaitingCallsOptions",
        "WaitingResponseStream",
    });
    try @import("public_names").expect(Context, &.{ "path", "protocol", "codec", "timeout_ns", "received", "sent", "values", "end_after", "now_ns", "handle", "deadline_ns", "wait_token", "fail", "reserve", "copy" });
}

test {
    std.testing.refAllDecls(files);
    _ = @import("connect_colibri_test.zig");
    _ = @import("client_stream_test.zig");
    _ = @import("client_websocket_test.zig");
    _ = @import("client_websocket_errors_test.zig");
    _ = @import("client_websocket_space_test.zig");
    _ = @import("client_websocket_timer_test.zig");
    _ = @import("client_websocket_deflate_test.zig");
    _ = @import("pull_test.zig");
    _ = @import("pull_wake_test.zig");
    _ = @import("route_end.zig");
    _ = @import("pull_engine_test.zig");
    _ = @import("waiting/waiting_protocol_test.zig");
    _ = @import("waiting/waiting_engine_test.zig");
    _ = @import("waiting/waiting_test.zig");
    _ = @import("route_test.zig");
    _ = @import("route_finish_test.zig");
    _ = @import("route_limit_test.zig");
    _ = @import("values_test.zig");
    _ = @import("context_test.zig");
    _ = @import("message_hook_test.zig");
    _ = @import("route_app_test.zig");
    _ = @import("client_fuzz_test.zig");
    _ = @import("route_fuzz_test.zig");
    _ = @import("websocket_route_test.zig");
    _ = @import("websocket_end_test.zig");
    _ = @import("websocket_storage_test.zig");
    _ = @import("websocket_errors_test.zig");
    _ = @import("websocket_space_test.zig");
    _ = @import("websocket_timer_test.zig");
    _ = @import("websocket_idle_test.zig");
    _ = @import("websocket_finish_test.zig");
    _ = @import("websocket_limit_test.zig");
    _ = @import("websocket_wake_test.zig");
    _ = @import("transcoding/transcoding_test.zig");
    _ = @import("transcoding/transcoding_raw_test.zig");
    _ = @import("transcoding/transcoding_fuzz_test.zig");
}
