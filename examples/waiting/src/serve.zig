//! The board service, waiting.v1.BoardService, on a socket, to play with:
//! `zig build serve -- [port]`, 8443 by default. It serves h11 and h2 over TLS on a TCP port, and
//! h3 on the UDP socket of the same port, under the test identity of the harness (decision 25).
const std = @import("std");
const harness = @import("harness");
const board = @import("board");
const Router = @import("routes.zig").Router;
const platform = @import("stdx").platform;

comptime {
    // Zig 0.16's memset stores one octet at a time on Linux, so the program exports stdx's
    // vector memset in its place (stdx's decision 41 as amended).
    if (platform.memset_applies) @export(&platform.memset, .{ .name = "memset" });
}

/// All the program holds, which `main` allocates once (decision 42).
const State = struct {
    app: board.App,
    served: harness.Served(board.App, Router),
};

pub fn main(init: std.process.Init) !void {
    // Not `create`, which fills all of State with the undefined pattern and so makes
    // each of its pages resident at the start (decision 48).
    const state_memory = init.arena.allocator().rawAlloc(@sizeOf(State), .of(State), @returnAddress()) orelse
        return error.OutOfMemory;
    const state: *State = @ptrCast(@alignCast(state_memory));
    // The program detects the CPU's features once, as it starts. colibri's server wakes a request.
    state.app = .{ .cpu_features = .detect(), .host = .of(&state.served.http_server) };
    // The client of an open stream may send nothing for a long time, so the server sets no limit on
    // how long a request's body takes. A public server also limits the streams of each client.
    try state.served.run_with(init, &state.app, .{ .body_rate_min = null, .body_ns = null });
}
