//! The route table that both programs of the example share. `main.zig` serves it in memory, and
//! `serve.zig` on a socket.
const server = @import("connect_zig").colibri.server;
const rpc = @import("connect_zig").connect_colibri;
const waiting = @import("waiting");
const board = @import("board");
const handlers = @import("handlers");
const constants = board.constants;
const App = board.App;

const options: rpc.RouteOptions = .{ .message_bytes = constants.message_bytes, .token_bytes = constants.message_bytes };

fn on_error(_: *App, _: *server.RequestContext, _: *const server.Request, _: anyerror, response: *server.Response) void {
    response.status = .internal_server_error;
}

const websocket_routes = .{
    rpc.websocket(App, waiting.BoardService.follow_notes, handlers.follow_notes, options),
};

/// The board's routes, with FollowNotes over WebSocket too. A method that Connect does not serve
/// gets 405, on every path of the table.
pub const Router = server.Router(App, .{
    .error_handler = on_error,
    .routes = waiting.BoardService.Routes(rpc, App, handlers, options).routes ++ websocket_routes ++ rpc.Refusals(App, waiting.BoardService.publish).routes,
}, .{ .requests = constants.requests, .response_buffer_bytes = constants.response_bytes, .request_body_bytes = constants.body_bytes, .request_header_bytes = 0 });
