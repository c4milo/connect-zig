//! The response of a server stream whose handler waits (decision 63). A message that finds no
//! space in the response memory waits for it, so a slow client holds the handler back.
const std = @import("std");
const assert = std.debug.assert;
const connect = @import("connect");
const call_file = @import("../call.zig");
const context_file = @import("../context.zig");
const pull = @import("../pull.zig");
const waiting_calls = @import("waiting_calls.zig");
const AnyResponse = context_file.AnyResponse;

/// Why a message did not go out. `Stopped` says that the call ended.
pub const SendError = connect.server.ReplyError || error{ Stopped, WriteFailed };

pub fn WaitingResponseStream(comptime T: type) type {
    return struct {
        any: AnyResponse,
        entry: *const waiting_calls.Entry,

        /// What sends `message` once the handler waits for it. `message` stays as it is until
        /// the wait ends. One `send` of a call runs at a time.
        pub fn send(stream: *@This(), message: *const T) Send {
            return .{ .stream = stream, .message = message };
        }

        pub fn add_header(stream: *@This(), name: []const u8, value: []const u8) context_file.HeaderError!void {
            return stream.any.add_header(name, value);
        }

        pub fn add_trailer(stream: *@This(), name: []const u8, value: []const u8) context_file.TrailerError!void {
            return stream.any.add_trailer(name, value);
        }

        pub const Send = struct {
            stream: *WaitingResponseStream(T),
            message: *const T,
            is_started: bool = false,

            pub const WaitResult = SendError!void;

            pub fn wait_poll(sending: *Send) ?WaitResult {
                // A call that ended writes nothing more: its response may be another request's.
                if (!sending.stream.entry.is_sending()) return error.Stopped;
                const call = sending.stream.any.call;
                if (!sending.is_started) {
                    sending.is_started = true;
                    start(call, sending.message) catch |failure| return failure;
                }
                if (!call_file.write_held(call)) return null;
                // A flush that fails keeps its octets in the writer, which sends them later
                // (colibri's usage guide).
                call.response.body().flush() catch {};
                return {};
            }

            /// Nothing to undo: the next poll finds that the call ended. A message that the
            /// call holds goes out before the stream's end.
            pub fn wait_stop(_: *Send) void {}

            fn start(call: *call_file.Call, message: *const T) SendError!void {
                assert(call.held.len == 0);
                call_file.write_head_once(call, .plain) catch return error.WriteFailed;
                return pull.write_or_hold(T, call, message);
            }
        };
    };
}
