//! The fixture of `zig build waiting-check` (decision 63, `build/waiting_check.zig`). The build
//! option `case` names a route whose handler waits, and the fixture compiles that route alone. Each
//! case but `accepted` must fail to compile, with the case's message.
const std = @import("std");
const connect = @import("connect");
const proto = @import("protobuf");
const platform = @import("stdx").platform;
const rpc = @import("connect_colibri");
const case = @import("waiting_case").case;

const Note = struct {
    text: []const u8 = "",
    pub const FieldNumber = enum(u29) { text = 1 };
    pub const protobuf: proto.Descriptor = .{ .full_name = "test.Note", .fields = &.{proto.field_of(FieldNumber.text, .string, .{})} };
};

/// A frame that ends at once.
const Frame = struct {
    pub const WaitResult = anyerror!void;

    pub fn wait_poll(_: *Frame) ?WaitResult {
        return {};
    }

    pub fn wait_stop(_: *Frame) void {}
};

const App = struct {
    cpu_features: platform.CpuFeatures = .none(),
    waiting: rpc.WaitingCalls(.{ .calls = 1, .call_bytes = call_bytes }) = .{},
};
const call_bytes = if (is_case("pool_too_small")) 1 else call_bytes_enough;
const call_bytes_enough = 65_536;
const Bare = struct { cpu_features: platform.CpuFeatures = .none() };

const message_bytes = 64;
const options: rpc.RouteOptions = .{ .message_bytes = message_bytes, .token_bytes = message_bytes };
const waiting_options: rpc.RouteOptions = .{ .message_bytes = message_bytes, .token_bytes = message_bytes, .interceptors = &.{Waits} };

const Waits = struct {
    pub fn on_call(_: *App, _: *rpc.Context, _: *const rpc.AnyRequest, _: *rpc.AnyResponse) Frame {
        return .{};
    }
};

fn is_case(comptime name: []const u8) bool {
    return std.mem.eql(u8, case, name);
}

fn method_of(comptime stream_type: connect.StreamType) connect.Method {
    return .{ .service = "test.Waits", .name = "Call", .Request = Note, .Response = Note, .stream_type = stream_type };
}

fn unary(comptime Context: type) fn (*Context, *rpc.Context, *const rpc.Request(Note), *rpc.Response(Note)) Frame {
    return struct {
        fn call(_: *Context, _: *rpc.Context, _: *const rpc.Request(Note), _: *rpc.Response(Note)) Frame {
            return .{};
        }
    }.call;
}

fn client_stream(_: *App, _: *rpc.Context, _: *rpc.RequestStream(Note), _: *rpc.Response(Note)) Frame {
    return .{};
}

fn bidi_stream(_: *App, _: *rpc.Context, _: *rpc.RequestStream(Note), _: *rpc.ResponseStream(Note)) Frame {
    return .{};
}

const TypeHandler = struct {
    pub fn on_message(_: *App, _: *rpc.Context, _: *void, _: *const rpc.Request(Note), _: *rpc.ResponseStream(Note)) ?connect.RpcError {
        return null;
    }

    pub fn on_end(_: *App, _: *rpc.Context, _: *void, _: *rpc.ResponseStream(Note)) ?connect.RpcError {
        return null;
    }
};

/// The one route of the case.
const entry = if (is_case("client_stream"))
    rpc.post(App, method_of(.client_stream), client_stream, options)
else if (is_case("bidi_stream"))
    rpc.post(App, method_of(.bidi_stream), bidi_stream, options)
else if (is_case("websocket"))
    rpc.websocket(App, method_of(.bidi_stream), bidi_stream, options)
else if (is_case("type_handler"))
    rpc.post(App, method_of(.bidi_stream), TypeHandler, waiting_options)
else if (is_case("no_pool"))
    rpc.post(Bare, method_of(.unary), unary(Bare), options)
else
    rpc.post(App, method_of(.unary), unary(App), waiting_options);

comptime {
    // The handler of the route's entry, whose body the compiler reads here.
    _ = &entry[2].on_request;
}
