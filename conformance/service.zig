//! connectrpc.conformance.v1.ConformanceService on colibri's router: a route for each method a
//! server implements (docs/testing_servers.md in the conformance suite, "Endpoints").
//!
//! Unimplemented has no route, so the router answers it as it answers any path it does not
//! know, and the client reads `unimplemented` (Connect protocol, "Error Codes"; gRPC
//! PROTOCOL-HTTP2.md, HTTP status 404).
//!
//! Each method that Connect does not serve as a GET also has a WebSocket route on the GET of its
//! path (decision 60). A client stream and a bidirectional stream run there with the handler of
//! their POST route. A unary call and a server stream get `unimplemented` in band (Connect
//! protocol, "Handshake Failures and In-Band Rejections"). The table names each one, and takes
//! no generated `websocket_routes`: that list holds a route on Unimplemented's path too, and a
//! path with a route answers a POST that no route serves with 405, not 404.
const server = @import("colibri").server;
const rpc = @import("connect_colibri");
const service = @import("connectrpc_conformance_v1_service");
const unary = @import("unary.zig");
const streams = @import("streams.zig");
const constants = @import("constants.zig");
const App = @import("app.zig").App;
const Service = service.ConformanceService;

const options: rpc.RouteOptions = .{ .message_bytes = constants.message_bytes, .token_bytes = constants.token_bytes };

/// A route's error that is not an RPC's: the router answers 500.
fn on_error(_: *App, _: *server.RequestContext, _: *const server.Request, failure: anyerror, response: *server.Response) void {
    @import("std").debug.print("route error: {s}\n", .{@errorName(failure)});
    response.status = .internal_server_error;
}

const unary_handler = unary.Unary(service.UnaryRequest, service.UnaryResponse).handle;
const idempotent_handler = unary.Unary(service.IdempotentUnaryRequest, service.IdempotentUnaryResponse).handle;

pub const Router = server.Router(App, .{
    .error_handler = on_error,
    .routes = .{
        rpc.post(App, Service.unary, unary_handler, options),
        rpc.post(App, Service.idempotent_unary, idempotent_handler, options),
        rpc.get(App, Service.idempotent_unary, idempotent_handler, options),
        rpc.post(App, Service.server_stream, unary.server_stream, options),
        rpc.post(App, Service.client_stream, streams.ClientStream, options),
        rpc.post(App, Service.bidi_stream, streams.BidiStream, options),
        rpc.websocket(App, Service.unary, unary_handler, options),
        rpc.websocket(App, Service.server_stream, unary.server_stream, options),
        rpc.websocket(App, Service.client_stream, streams.ClientStream, options),
        rpc.websocket(App, Service.bidi_stream, streams.BidiStream, options),
        // IdempotentUnary's path serves GET, so its refusals name no GET, and no entry of the
        // table names GET twice.
    } ++ rpc.Refusals(App, Service.idempotent_unary).routes,
}, .{
    .requests = constants.requests_at_once,
    .response_buffer_bytes = constants.response_bytes,
    .request_body_bytes = constants.body_bytes,
    .request_header_bytes = 0,
});
