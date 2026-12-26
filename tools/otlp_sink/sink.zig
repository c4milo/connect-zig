//! The OTLP sink's routes (design §8 step 28): `TraceService/Export` reads each request, counts
//! its spans and drops it, as OpenTelemetry's Collector does with the OTLP receiver and the `nop`
//! exporter. `GET /sink/count` answers with what it took, so the benchmark checks that every call
//! arrived whole.
//!
//! The router decodes each request in full and checks every nested message before `export` runs
//! (decision 6), and `count_spans` decodes each span again. The Collector decodes each request
//! into its own copy of the spans. Both read and check every octet.
//!
//! `otlp-sink-validate` builds with `sink_options.validate` set, over the schema of
//! tools/fullstack/validate, whose spans carry OTLP's rules. `protovalidate.Interceptor` then
//! checks each export against them before `export` runs, and refuses one that breaks a rule.
const server = @import("colibri").server;
const connect = @import("connect");
const rpc = @import("connect_colibri");
const protovalidate = @import("protovalidate");
const otlp = @import("otlp");
const service = @import("otlp_service");
const sink_options = @import("sink_options");
const platform = @import("stdx").platform;
const constants = @import("constants.zig");

/// What the routes read: the export calls the sink took, and the spans they held.
pub const App = struct {
    codings: rpc.Codings = .{},
    requests: u64 = 0,
    spans: u64 = 0,
    /// The CPU features the routes read and write each message with, and the validating sink's
    /// rules search with, which `main` detects once. connect_colibri and
    /// `protovalidate.Interceptor` read it from the `App` by this name.
    cpu_features: platform.CpuFeatures,
    /// The exports whose lists did not all fit the route's storage, which connect_colibri counts
    /// here. Each such list is decoded again by each read of it.
    messages_past_storage: u64 = 0,
};

/// The interceptor's sizes: space for about 16 violations of an export.
const validation: protovalidate.InterceptorOptions = .{};

/// What each call keeps for itself (decision 35): in the validating sink, what the error of a
/// refused export points to, until the reply is written.
pub const Values = if (sink_options.validate) struct {
    protovalidate: protovalidate.InterceptorStorage(connect, validation) = .{},
} else struct {};

const Validate = protovalidate.Interceptor(connect, Values, validation);

const route_options: rpc.RouteOptions = .{
    .message_bytes = constants.message_bytes,
    .storage_bytes = constants.storage_bytes,
    .reply_bytes = constants.reply_bytes,
    .interceptors = if (sink_options.validate) &.{Validate} else &.{},
};

pub const routes = otlp.TraceService.Routes(rpc, App, Handlers, route_options).routes ++
    .{.{ .get, constants.count_path, Count }} ++
    rpc.Refusals(App, otlp.TraceService.@"export").routes;

const Handlers = struct {
    pub fn @"export"(app: *App, _: *rpc.Context, request: *const rpc.Request(otlp.ExportTraceServiceRequest), _: *rpc.Response(otlp.ExportTraceServiceResponse)) ?connect.RpcError {
        const spans = service.count_spans(&request.message) catch return .{ .code = .invalid_argument, .message = "the request holds too many resources or scopes" };
        app.requests += 1;
        app.spans += spans;
        return null;
    }
};

/// Answers `requests <n> spans <n> past_storage <n>`, in text.
const Count = struct {
    pub fn on_request(app: *App, _: *server.RequestContext, _: *void, _: *const server.Request, response: *server.Response) !void {
        try response.header("content-type", "text/plain");
        try response.body().print("requests {d} spans {d} past_storage {d}\n", .{ app.requests, app.spans, app.messages_past_storage });
        return response.end();
    }
};
