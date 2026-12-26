//! What both programs of the example share: the `App` the routes read, and the route table.
//! `main.zig` serves it in memory, and `serve.zig` on a socket.
const server = @import("connect_zig").colibri.server;
const CpuFeatures = @import("connect_zig").CpuFeatures;
const rpc = @import("connect_zig").connect_colibri;
const eliza = @import("eliza");
const service = @import("eliza_service");
const constants = @import("constants.zig");

/// What the routes read: ELIZA's storage.
pub const App = struct {
    /// The CPU features the routes read and write each message with, stdx's type. The program
    /// detects them once, as it starts.
    cpu_features: CpuFeatures,
    eliza: service.Storage = .{},
};

fn on_error(_: *App, _: *server.RequestContext, _: *const server.Request, _: anyerror, response: *server.Response) void {
    response.status = .internal_server_error;
}

/// ELIZA's routes, over HTTP and over WebSocket. A method Connect does not serve gets 405, on
/// every path of the table.
pub const Router = server.Router(App, .{
    .error_handler = on_error,
    .routes = service.Service(App).routes ++ service.Service(App).websocket_routes ++ rpc.Refusals(App, eliza.ElizaService.say).routes,
}, .{ .requests = constants.requests, .response_buffer_bytes = constants.response_bytes, .request_body_bytes = constants.body_bytes, .request_header_bytes = 0 });
