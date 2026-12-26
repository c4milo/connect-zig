//! The `App` and the route table of the socket server: every example's service under one router,
//! each with its storage in the field it names (decision 41).
const server = @import("connect_zig").colibri.server;
const CpuFeatures = @import("connect_zig").CpuFeatures;
const rpc = @import("connect_zig").connect_colibri;
const oidc = @import("connect_zig").oidc;
const eliza = @import("eliza");
const eliza_service = @import("eliza_service");
const streaming_service = @import("streaming_service");
const interceptors_service = @import("interceptors_service");
const errors_service = @import("errors_service");
const github_service = @import("github_service");
const account_service = @import("account_service");
const otlp_service = @import("otlp_service");
const library_service = @import("library_service");
const constants = @import("constants.zig");

/// What the routes read: each service's storage, the verifier of the account service's tokens, and
/// the codings connect_colibri reads and writes messages in.
pub const App = struct {
    /// The CPU features the routes read and write each message with, stdx's type. The program
    /// detects them once, as it starts.
    cpu_features: CpuFeatures,
    codings: rpc.Codings = .{},
    eliza: eliza_service.Storage = .{},
    streaming: streaming_service.Storage = .{},
    whoami: interceptors_service.Storage = .{},
    calculator: errors_service.Storage = .{},
    github: github_service.Storage = .{},
    oidc: oidc.Verifier = undefined,
    otlp: otlp_service.Storage = .{},
    library: library_service.Storage = .{},
};

fn on_error(_: *App, _: *server.RequestContext, _: *const server.Request, _: anyerror, response: *server.Response) void {
    response.status = .internal_server_error;
}

/// Every service's routes. A method Connect does not serve gets 405, on every path of the table.
pub const Router = server.Router(App, .{
    .error_handler = on_error,
    // What each call keeps for itself: the claims the account service's interceptor reads
    // (decision 35). colibri gives a table one type of values, for every route.
    .Values = account_service.Values,
    .routes = eliza_service.Service(App).routes ++
        streaming_service.Service(App).routes ++
        interceptors_service.Service(App).routes ++
        errors_service.Service(App).routes ++
        github_service.Service(App).routes ++
        account_service.Service(App).routes ++
        otlp_service.Service(App).routes ++
        // The Connect routes of the library service and of its covers, and the transcoded route
        // of each of their rules.
        library_service.Service(App).routes ++
        library_service.Covers(App).routes ++
        rpc.Refusals(App, eliza.ElizaService.say).routes,
}, .{ .requests = constants.requests, .response_buffer_bytes = constants.response_bytes, .request_body_bytes = constants.body_bytes, .request_header_bytes = 0 });
