//! google.showcase.v1beta1.Compliance, the service of gapic-showcase that each of Google's
//! client generators calls to prove its transcoded requests (decision 57; design §8 step 48). The
//! generated `Routes` lists a transcoded route for each `google.api.http` rule of the service,
//! beside each method's route for Connect, gRPC and gRPC-Web.
//!
//! Each RepeatData method answers with the request as the route read it: from the body, the
//! path and the query. `tools/transcoding_showcase_check.sh` compares it with the request that
//! Google's Go REST client sent. The answer's `binding_uri` stays empty, since a handler does not
//! learn which rule took its request.
const connect = @import("connect");
const rpc = @import("connect_colibri");
const showcase = @import("showcase");
const constants = @import("constants.zig");
const App = @import("app.zig").App;

fn repeat(_: *App, _: *rpc.Context, request: *const rpc.Request(showcase.RepeatRequest), response: *rpc.Response(showcase.RepeatResponse)) ?connect.RpcError {
    response.message = .{ .request = request.message };
    return null;
}

const not_called: connect.RpcError = .{ .code = .unimplemented, .message = "the compliance suite does not call this method" };

fn refuse_get_enum(_: *App, _: *rpc.Context, _: *const rpc.Request(showcase.EnumRequest), _: *rpc.Response(showcase.EnumResponse)) ?connect.RpcError {
    return not_called;
}

fn refuse_verify_enum(_: *App, _: *rpc.Context, _: *const rpc.Request(showcase.EnumResponse), _: *rpc.Response(showcase.EnumResponse)) ?connect.RpcError {
    return not_called;
}

/// The handler of each method, under the name the generated `Routes` reads.
const Handlers = struct {
    pub const repeat_data_body = repeat;
    pub const repeat_data_body_info = repeat;
    pub const repeat_data_query = repeat;
    pub const repeat_data_simple_path = repeat;
    pub const repeat_data_path_resource = repeat;
    pub const repeat_data_path_trailing_resource = repeat;
    pub const repeat_data_body_put = repeat;
    pub const repeat_data_body_patch = repeat;
    pub const get_enum = refuse_get_enum;
    pub const verify_enum = refuse_verify_enum;
};

const options: rpc.RouteOptions = .{ .message_bytes = constants.message_bytes, .token_bytes = constants.token_bytes };

pub const routes = showcase.Compliance.Routes(rpc, App, Handlers, options).routes;
