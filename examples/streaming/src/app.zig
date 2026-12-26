//! What both programs of the example share: the `App` the routes read, and the route table.
//! `main.zig` serves it in memory, and `serve.zig` on a socket.
const server = @import("connect_zig").colibri.server;
const CpuFeatures = @import("connect_zig").CpuFeatures;
const rpc = @import("connect_zig").connect_colibri;
const streaming = @import("streaming");
const service = @import("streaming_service");
const constants = @import("constants.zig");

/// What the routes read: the streaming service's storage.
pub const App = struct {
    /// The CPU features the routes read and write each message with, stdx's type. The program
    /// detects them once, as it starts.
    cpu_features: CpuFeatures,
    /// What the WebSocket routes read (decision 60). A page of another origin calls them once
    /// `origins` names that origin, and a call's `M` message holds the keys of
    /// `allowed_metadata` alone.
    websocket: rpc.WebSocket = .{},
    streaming: service.Storage = .{},
};

fn on_error(_: *App, _: *server.RequestContext, _: *const server.Request, _: anyerror, response: *server.Response) void {
    response.status = .internal_server_error;
}

/// The streaming service's routes, over HTTP and over WebSocket. A method Connect does not serve
/// gets 405, on every path of the table. The refusals name Countdown, whose GET no route
/// serves: the GET of Chat and of Sum opens a WebSocket connection.
pub const Router = server.Router(App, .{
    .error_handler = on_error,
    .routes = service.Service(App).routes ++ service.Service(App).websocket_routes ++ rpc.Refusals(App, streaming.StreamingService.countdown).routes,
}, .{ .requests = constants.requests, .response_buffer_bytes = constants.response_bytes, .request_body_bytes = constants.body_bytes, .request_header_bytes = 0 });
