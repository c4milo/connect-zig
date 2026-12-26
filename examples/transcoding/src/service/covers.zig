//! The covers service, library.v1.CoverService: the cover of each book that the library service's
//! storage holds. A cover is a `google.api.HttpBody`, which connect-zig ships. So a transcoded call
//! sends and gets a cover's octets as the raw body, under the cover's content type (decision 57
//! as amended on 2026-12-08). A program's `App` serves it beside the library service, with the
//! same space.
const std = @import("std");
const assert = std.debug.assert;
const connect = @import("connect_zig").connect;
const rpc = @import("connect_zig").connect_colibri;
const HttpBody = @import("connect_zig").google_api_httpbody.HttpBody;
const covers = @import("covers");
const constants = @import("constants.zig");
const service = @import("service.zig");

const no_cover: connect.RpcError = .{ .code = .not_found, .message = "the book has no cover" };
const big_cover: connect.RpcError = .{ .code = .invalid_argument, .message = "a cover is longer than the library keeps" };

/// A book's cover, in the storage's own memory. A request's octets last one call.
pub const Kept = struct {
    held: bool = false,
    content_type: [constants.text_len_max]u8 = undefined,
    content_type_len: usize = 0,
    data: [constants.cover_bytes_max]u8 = undefined,
    data_len: usize = 0,

    /// Keeps `cover`, which `fits` checked.
    fn set(kept: *Kept, cover: *const HttpBody) void {
        assert(cover.content_type.len <= kept.content_type.len);
        assert(cover.data.len <= kept.data.len);
        @memcpy(kept.content_type[0..cover.content_type.len], cover.content_type);
        kept.content_type_len = cover.content_type.len;
        @memcpy(kept.data[0..cover.data.len], cover.data);
        kept.data_len = cover.data.len;
        kept.held = true;
    }

    /// The cover as a message, whose octets point into the storage.
    fn body(kept: *const Kept) HttpBody {
        assert(kept.held);
        return .{ .content_type = kept.content_type[0..kept.content_type_len], .data = kept.data[0..kept.data_len] };
    }
};

/// The service's handlers over `App`, and their entries in a route table: `Service(App).routes`.
/// Each passes the call's messages to the function below, with the library service's storage.
pub fn Service(comptime App: type) type {
    return struct {
        /// The Connect route of each method, then the transcoded route of each rule.
        pub const routes = covers.CoverService.Routes(rpc, App, @This(), service.route_options).routes;

        pub fn get_cover(app: *App, _: *rpc.Context, request: *const rpc.Request(covers.GetCoverRequest), response: *rpc.Response(HttpBody)) ?connect.RpcError {
            return get_cover_in(&app.library, &request.message, &response.message);
        }

        pub fn update_cover(app: *App, _: *rpc.Context, request: *const rpc.Request(covers.UpdateCoverRequest), response: *rpc.Response(covers.Cover)) ?connect.RpcError {
            return update_cover_in(&app.library, &request.message, &response.message);
        }

        pub fn check_cover(_: *App, _: *rpc.Context, request: *const rpc.Request(HttpBody), response: *rpc.Response(covers.CoverCheck)) ?connect.RpcError {
            return check_cover_in(&request.message, &response.message);
        }
    };
}

/// The error of a cover that the library does not keep, or null.
fn refusal_of(cover: *const HttpBody) ?connect.RpcError {
    if (cover.data.len > constants.cover_bytes_max) return big_cover;
    if (cover.content_type.len > constants.text_len_max) return service.too_long;
    return null;
}

fn get_cover_in(storage: *service.Storage, request: *const covers.GetCoverRequest, response: *HttpBody) ?connect.RpcError {
    const slot = storage.find(request.name) orelse return service.no_book;
    if (!slot.cover.held) return no_cover;
    response.* = slot.cover.body();
    return null;
}

/// Keeps the cover of the book `name`. In a transcoded call, the name comes from the path, and the
/// cover is the request's body, under its Content-Type.
fn update_cover_in(storage: *service.Storage, request: *const covers.UpdateCoverRequest, response: *covers.Cover) ?connect.RpcError {
    const slot = storage.find(request.name) orelse return service.no_book;
    const cover: HttpBody = request.cover orelse .{};
    if (refusal_of(&cover)) |refusal| return refusal;
    slot.cover.set(&cover);
    response.* = .{ .name = request.name, .cover = slot.cover.body() };
    return null;
}

/// Answers what the request held: in a transcoded call, its Content-Type and its body.
fn check_cover_in(request: *const HttpBody, response: *covers.CoverCheck) ?connect.RpcError {
    if (refusal_of(request)) |refusal| return refusal;
    response.* = .{ .content_type = request.content_type, .data = request.data };
    return null;
}
