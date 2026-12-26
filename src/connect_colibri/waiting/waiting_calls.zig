//! The calls whose handlers wait (decision 63): a fixed pool that the program keeps in the field
//! `waiting` of its context, and what wakes a call.
//!
//! A handler that waits may still clean up after its request ended, such as by a rollback. So its
//! call lives here and not in colibri's entry of the request, which the next request takes.
//!
//! The program gives `Context.wait_token` to what the handler waits for, such as a query. When
//! that has an answer, the program's loop passes the token to `wake`. A call that still answers
//! its client runs in colibri's next callback of the request. One that only cleans up runs
//! inside `wake`.
const std = @import("std");
const assert = std.debug.assert;
const connect = @import("connect");
const server = @import("colibri").server;

/// The bits of a token that hold the call's place in the pool. The rest hold its generation.
const index_bits = 32;

/// The alignment of each call's memory: the largest that a call's fields ask for.
pub const memory_alignment = 16;

pub const Options = struct {
    /// The calls that wait at once, at most, those that clean up included. A request past them
    /// gets 503, which each protocol reads as `unavailable`.
    calls: u32,
    /// The octets of the largest call of the program's routes. A route whose call takes more
    /// stops the build, and the error names the count that it needs.
    call_bytes: usize,
};

/// A call of the pool, with no type of its method.
pub const Entry = struct {
    index: u32 = 0,
    /// Advances when the call ends, so an old token names no later call.
    generation: u32 = 1,
    is_used: bool = false,
    /// The request has not finished, so colibri calls the route for it again.
    is_request_open: bool = false,
    /// The route decided how the call ends. The handler may still clean up.
    is_ended: bool = false,
    request: server.RequestHandle = .none,
    /// The instant of the last event of the call, and the one at which the route ends the call.
    now_ns: u64 = 0,
    deadline_ns: u64 = 0,
    /// The error that `Context.fail` keeps for `error.Failed`.
    failure: ?connect.RpcError = null,
    /// What `Context.reserve` has left for the handler's reply.
    storage: []u8 = &.{},
    /// Runs the handler of a call that ended, with the program's context as a pointer of no
    /// type, since the pool names no method.
    clean_up: *const fn (app: *anyopaque, entry: *Entry) void = undefined,

    pub fn token(entry: *const Entry) u64 {
        return @as(u64, entry.generation) << index_bits | entry.index;
    }

    /// Whether the call still sends messages to its client.
    pub fn is_sending(entry: *const Entry) bool {
        return entry.is_request_open and !entry.is_ended;
    }
};

/// The pool of a program's waiting calls. It starts as `.{}`.
pub fn WaitingCalls(comptime options: Options) type {
    comptime assert(options.calls > 0);
    return struct {
        entries: [options.calls]Entry = @splat(.{}),
        memory: [options.calls][call_bytes]u8 align(memory_alignment) = undefined,
        used: u32 = 0,

        const Self = @This();
        /// Rounded up, so each call of `memory` is aligned.
        pub const call_bytes = std.mem.alignForward(usize, options.call_bytes, memory_alignment);

        /// Goes on with the call that `token` names, at the instant `now_ns` of the program's
        /// loop. `host` is what serves the program's routes, such as its `colibri.Server`: it has
        /// colibri's `wake`. False when the call ended, so a late answer needs no check. The
        /// program's loop calls it, and never a handler.
        pub fn wake(calls: *Self, app: anytype, host: anytype, token: u64, now_ns: u64) bool {
            const entry = calls.find(token) orelse return false;
            if (entry.is_sending()) return host.wake(entry.request);
            entry.now_ns = now_ns;
            entry.clean_up(app, entry);
            return true;
        }

        /// The calls that did not end, those that clean up included. A program that stops serves
        /// its loop until this is 0, and then closes what the handlers wait for.
        pub fn count(calls: *const Self) u32 {
            return calls.used;
        }

        /// The entry of a new call, or null when each one is in use.
        pub fn open(calls: *Self, request: server.RequestHandle, now_ns: u64) ?*Entry {
            const index = free_index(&calls.entries) orelse return null;
            const entry = &calls.entries[index];
            entry.* = .{
                .index = index,
                .generation = entry.generation,
                .is_used = true,
                .is_request_open = true,
                .request = request,
                .now_ns = now_ns,
            };
            calls.used += 1;
            return entry;
        }

        /// Gives back the entry of a call whose request finished and whose handler ended.
        pub fn close(calls: *Self, entry: *Entry) void {
            assert(entry.is_used and !entry.is_request_open);
            entry.is_used = false;
            // 0 names no call, so a token is never 0.
            entry.generation = @max(entry.generation +% 1, 1);
            calls.used -= 1;
        }

        pub fn memory_of(calls: *Self, entry: *const Entry) *align(memory_alignment) [call_bytes]u8 {
            return @alignCast(&calls.memory[entry.index]);
        }

        fn find(calls: *Self, token: u64) ?*Entry {
            const index: u32 = @truncate(token);
            if (index >= options.calls) return null;
            const entry = &calls.entries[index];
            if (!entry.is_used or entry.token() != token) return null;
            return entry;
        }
    };
}

fn free_index(entries: []const Entry) ?u32 {
    for (entries, 0..) |*entry, index| {
        if (!entry.is_used) return @intCast(index);
    }
    return null;
}

const testing = std.testing;

test "a token names its call until the call ends, and no later one" {
    const Calls = WaitingCalls(.{ .calls = 2, .call_bytes = 1 });
    var calls: Calls = .{};
    const first = calls.open(.none, 0).?;
    const second = calls.open(.none, 0).?;
    try testing.expectEqual(null, calls.open(.none, 0));
    try testing.expect(first.token() != second.token());
    try testing.expect(calls.memory_of(first) != calls.memory_of(second));
    const old = first.token();
    try testing.expectEqual(first, calls.find(old).?);
    first.is_request_open = false;
    calls.close(first);
    try testing.expectEqual(null, calls.find(old));
    try testing.expectEqual(1, calls.count());
    const third = calls.open(.none, 0).?;
    try testing.expectEqual(first, third);
    try testing.expectEqual(null, calls.find(old));
    try testing.expectEqual(null, calls.find(std.math.maxInt(u64)));
}

test "a generation that wraps skips 0, so no token is 0" {
    var calls: WaitingCalls(.{ .calls = 1, .call_bytes = 1 }) = .{};
    calls.entries[0].generation = std.math.maxInt(u32);
    const entry = calls.open(.none, 0).?;
    entry.is_request_open = false;
    calls.close(entry);
    try testing.expectEqual(1, calls.entries[0].generation);
}
