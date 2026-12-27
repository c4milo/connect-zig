//! What a handler and an interceptor read and write of one call (decision 36), as connect-go
//! splits a call into a context, a request and a response:
//!
//! - `Context`: the call itself, its path, protocol, codec and timeout, and the program's values
//!   for it (decision 35);
//! - `Request(T)` and `RequestStream(T)`: the request's messages, headers and query;
//! - `Response(T)` and `ResponseStream(T)`: the response's messages, headers and trailers;
//! - `AnyRequest` and `AnyResponse`: the request and the response with no message, which an
//!   interceptor takes.
//!
//! Each is a view of the call the route keeps, valid during the callback that receives it.
const std = @import("std");
const assert = std.debug.assert;
const connect = @import("connect");
const server = @import("colibri").server;
const call_file = @import("call.zig");
const Call = call_file.Call;
const waiting_calls = @import("waiting/waiting_calls.zig");

/// The call: what it is, and the program's values for it.
pub const Context = struct {
    call: *Call,
    /// The call's place in the program's pool, for a call that waits (decision 63).
    entry: ?*waiting_calls.Entry = null,

    /// The path that names the method: "/connectrpc.eliza.v1.ElizaService/Say".
    pub fn path(ctx: *const Context) []const u8 {
        return ctx.call.path;
    }

    /// The protocol the request spoke.
    pub fn protocol(ctx: *const Context) connect.Protocol {
        return ctx.call.protocol();
    }

    /// The codec the request spoke.
    pub fn codec(ctx: *const Context) connect.Codec {
        return ctx.call.codec();
    }

    /// The timeout the client asked for, in nanoseconds. The program turns it into a deadline
    /// with its own clock (decision 3).
    pub fn timeout_ns(ctx: *const Context) ?u64 {
        return ctx.call.timeout_ns();
    }

    /// The messages the call read so far.
    pub fn received(ctx: *const Context) u64 {
        return ctx.call.received;
    }

    /// The messages the call wrote so far.
    pub fn sent(ctx: *const Context) u64 {
        return ctx.call.sent;
    }

    /// The program's values for this call, of the type the route table's `.Values` names
    /// (decision 35). colibri starts each call with `.{}`, and the values last as long as the
    /// call: each callback of a stream reads the same ones.
    pub fn values(ctx: *const Context, comptime Values: type) *Values {
        return ctx.call.values(Values);
    }

    /// The instant of the event that the handler runs in, on the clock of the program's loop
    /// (colibri's `RequestContext.now_ns`). The library reads no clock.
    pub fn now_ns(ctx: *const Context) u64 {
        if (ctx.entry) |entry| return entry.now_ns;
        return ctx.call.context.now_ns();
    }

    /// The handle of the call's request, which the program keeps past the callback (colibri
    /// decision 199). Its `wake`, such as `colibri.Server.wake`, makes the route ask a type
    /// handler's `next` again, so a server sends on an open stream at any time. A handle of a call
    /// that ended wakes nothing. A handler that uses `await` calls `wait_token` instead.
    pub fn handle(ctx: *const Context) server.RequestHandle {
        return ctx.call.context.handle();
    }

    /// The instant at which the route ends this call, for a call that waits: the client's
    /// timeout, the route's `wait_ns_max` or an interceptor's `end_after`, whichever is first. A
    /// handler gives it to what it waits for. Work that cleans up takes a deadline of its own,
    /// since this one may have passed.
    pub fn deadline_ns(ctx: *const Context) u64 {
        return ctx.waiting().deadline_ns;
    }

    /// The word that names this call to `WaitingCalls.wake`, for a call that waits. A handler
    /// gives it to what it waits for, and it is never 0.
    pub fn wait_token(ctx: *const Context) u64 {
        return ctx.waiting().token();
    }

    /// Keeps `failure` as the error that ends a call that waits, for a handler or an `on_call`
    /// that returns what this returns: `return ctx.fail(.{ .code = .not_found })`. `failure`'s
    /// strings last until the call ends, so they point into no row of a query.
    pub fn fail(ctx: *const Context, failure: connect.RpcError) error{Failed} {
        ctx.waiting().failure = failure;
        return error.Failed;
    }

    /// Memory for `count` items of a reply, for a call that waits. It lasts until the call ends,
    /// unlike a local of the handler, which may end before the route writes the reply. A route's
    /// `wait_storage_bytes` bounds what a call takes.
    pub fn reserve(ctx: *const Context, comptime T: type, count: usize) error{NoSpaceLeft}![]T {
        const entry = ctx.waiting();
        const skipped = std.mem.alignPointerOffset(entry.storage.ptr, @alignOf(T)) orelse return error.NoSpaceLeft;
        const len = std.math.mul(usize, count, @sizeOf(T)) catch return error.NoSpaceLeft;
        if (skipped > entry.storage.len or len > entry.storage.len - skipped) return error.NoSpaceLeft;
        const taken = entry.storage[skipped..][0..len];
        entry.storage = entry.storage[skipped + len ..];
        return @alignCast(std.mem.bytesAsSlice(T, taken));
    }

    /// `text`, copied into the storage of `reserve`: a string of a row that the handler gives to its reply.
    pub fn copy(ctx: *const Context, text: []const u8) error{NoSpaceLeft}![]const u8 {
        const kept = try ctx.reserve(u8, text.len);
        @memcpy(kept, text);
        return kept;
    }

    fn waiting(ctx: *const Context) *waiting_calls.Entry {
        return ctx.entry orelse std.debug.panic("connect_colibri: {s} does not wait, so its context has no deadline, token or kept error (decision 63)", .{ctx.call.path});
    }

    /// Ends the call `span_ns` nanoseconds from now with `failure`, unless it ended first. Only
    /// an interceptor's `on_call` calls it, and the span counts from the instant of the event
    /// that `on_call` runs in (decision 35 as amended on 2026-12-20). The route's timer ends a
    /// stream there: a POST stream's end carries `failure`, and so does a WebSocket call's `S`.
    /// A call that ends in the callback of its `on_call`, such as a unary call, needs no timer.
    /// Of two spans the shorter stands. `failure`'s strings last as long as the call.
    pub fn end_after(ctx: *const Context, span_ns: u64, failure: connect.RpcError) void {
        const call = ctx.call;
        // The route reads the time limit once, when `on_call` returns.
        assert(call.stage == .calling);
        if (call.time_limit) |limit| {
            if (limit.span_ns <= span_ns) return;
        }
        call.time_limit = .{ .span_ns = span_ns, .failure = failure };
    }
};

/// The request with no message: its headers and its query.
pub const AnyRequest = struct {
    call: *Call,

    /// A request header's value, by a name in any case, or null.
    pub fn header(request: *const AnyRequest, name: []const u8) ?[]const u8 {
        return request.call.request_header(name);
    }

    /// The request's headers, every line in the order it arrived. A name may repeat.
    pub fn headers(request: *const AnyRequest) []const connect.Header {
        return request.call.request_headers();
    }

    /// The request's query, after the path's "?", or empty: a unary GET's parameters (Connect
    /// protocol, "Unary-Get-Request").
    pub fn query(request: *const AnyRequest) []const u8 {
        return request.call.query;
    }
};

pub const HeaderError = error{ TooManyHeaders, HeadSent, InvalidField };
pub const TrailerError = error{ TooManyTrailers, InvalidField };

/// The response with no message: what adds its headers and its trailers.
pub const AnyResponse = struct {
    call: *Call,

    /// Adds a response header. It goes out with the response's head, so a handler adds it
    /// before it sends its first message.
    pub fn add_header(response: *AnyResponse, name: []const u8, value: []const u8) HeaderError!void {
        return response.call.add_header(name, value);
    }

    /// Adds a trailer: in the end-stream message, gRPC's trailers or gRPC-Web's trailers
    /// frame, and for a Connect unary response in a header "trailer-<name>" (Connect protocol,
    /// "Unary-Response").
    pub fn add_trailer(response: *AnyResponse, name: []const u8, value: []const u8) TrailerError!void {
        return response.call.add_trailer(name, value);
    }
};

/// A request of one message: a unary call's, or a server stream's.
pub fn Request(comptime T: type) type {
    return struct {
        /// The message. Its strings and bytes point into the request body, which lasts until
        /// the callback returns.
        message: T,
        any: AnyRequest,

        pub fn header(request: *const @This(), name: []const u8) ?[]const u8 {
            return request.any.header(name);
        }

        pub fn headers(request: *const @This()) []const connect.Header {
            return request.any.headers();
        }

        pub fn query(request: *const @This()) []const u8 {
            return request.any.query();
        }
    };
}

/// A request of a stream of messages, which a function handler of a client or bidirectional
/// stream reads whole. A message that does not decode, or that an interceptor's `on_message`
/// refuses, ends the stream, and the call then fails with `failure`.
pub fn RequestStream(comptime T: type) type {
    return struct {
        messages: *connect.server.Messages,
        any: AnyRequest,
        failure: ?connect.RpcError = null,
        /// The interceptors' `on_message`, which the route sets when one declares it
        /// (`dispatch.zig`, decision 47).
        hook: ?Hook = null,

        /// What reads each message before the handler: the route's interceptors, with the
        /// program's `App` as a pointer of no type, since a handler's stream names no `App`.
        pub const Hook = struct {
            app: *anyopaque,
            on_message: *const fn (app: *anyopaque, call: *Call, message: *const T) ?connect.RpcError,
        };

        /// The next message, or null at the stream's end and after a failure.
        pub fn next(stream: *@This()) ?T {
            // A stream that failed gives no message more: the call ends with its failure.
            if (stream.failure != null) return null;
            const message = (stream.messages.next(T) catch |failure| {
                stream.failure = connect.server.failure_of(failure);
                return null;
            }) orelse return null;
            stream.any.call.received += 1;
            const hook = stream.hook orelse return message;
            stream.failure = hook.on_message(hook.app, stream.any.call, &message) orelse return message;
            return null;
        }

        pub fn header(stream: *const @This(), name: []const u8) ?[]const u8 {
            return stream.any.header(name);
        }

        pub fn headers(stream: *const @This()) []const connect.Header {
            return stream.any.headers();
        }

        pub fn query(stream: *const @This()) []const u8 {
            return stream.any.query();
        }
    };
}

/// A response of one message, which the handler fills: a unary call's, a client stream's, or
/// one message of a stream a handler with `next` gives.
pub fn Response(comptime T: type) type {
    return struct {
        message: T = .{},
        any: AnyResponse,

        pub fn add_header(response: *@This(), name: []const u8, value: []const u8) HeaderError!void {
            return response.any.add_header(name, value);
        }

        pub fn add_trailer(response: *@This(), name: []const u8, value: []const u8) TrailerError!void {
            return response.any.add_trailer(name, value);
        }
    };
}

/// A response of a stream of messages: each message goes out as it is sent, so a client reads
/// it before the stream ends.
pub fn ResponseStream(comptime T: type) type {
    return struct {
        any: AnyResponse,

        pub fn send(stream: *@This(), message: *const T) !void {
            return call_file.send_message(T, stream.any.call, message);
        }

        pub fn add_header(stream: *@This(), name: []const u8, value: []const u8) HeaderError!void {
            return stream.any.add_header(name, value);
        }

        pub fn add_trailer(stream: *@This(), name: []const u8, value: []const u8) TrailerError!void {
            return stream.any.add_trailer(name, value);
        }
    };
}

comptime {
    // A context is two pointers, and each other view holds the call alone.
    assert(@sizeOf(Context) == @sizeOf([2]*Call));
    assert(@sizeOf(AnyRequest) == @sizeOf(*Call) and @sizeOf(AnyResponse) == @sizeOf(*Call));
}

const testing = std.testing;

test "decision 35 as amended: of two time limits that on_call sets, the shorter stands" {
    const headers: call_file.RequestHeaders = .{};
    var call: Call = .{ .reply = undefined, .response = undefined, .memory = undefined, .headers = &headers, .context = undefined, .path = "", .stage = .calling };
    const ctx: Context = .{ .call = &call };
    const first: connect.RpcError = .{ .code = .unauthenticated, .message = "first" };
    const second: connect.RpcError = .{ .code = .permission_denied, .message = "second" };
    const span_ns = 7;
    ctx.end_after(span_ns, first);
    // A longer span leaves the shorter one and its error.
    ctx.end_after(span_ns + 1, second);
    try testing.expectEqual(@as(u64, span_ns), call.time_limit.?.span_ns);
    try testing.expectEqualStrings("first", call.time_limit.?.failure.message);
    // A shorter span replaces it, error and all.
    ctx.end_after(span_ns - 1, second);
    try testing.expectEqual(@as(u64, span_ns - 1), call.time_limit.?.span_ns);
    try testing.expectEqual(connect.Code.permission_denied, call.time_limit.?.failure.code);
}
