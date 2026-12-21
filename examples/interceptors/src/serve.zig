//! The Whoami service, interceptors.v1.WhoamiService, on a socket, to play with:
//! `zig build serve -- [port]`, 8443 by default. It serves h11 and h2 over TLS on a TCP port, and
//! h3 on the UDP socket of the same port, under the test identity of the harness (decision 25).
//!
//! Whoami answers with the name in the bearer token, and `Auth` refuses a call with no token. The
//! answer's `callsBefore` gives the calls that `Logging` counted before it. From the project's
//! folder:
//!
//! ```sh
//! curl --cacert ../harness/tls/ca.pem -H 'authorization: Bearer Ada' --json '{}' \
//!   https://127.0.0.1:8443/interceptors.v1.WhoamiService/Whoami
//! ```
const std = @import("std");
const harness = @import("harness");
const app_file = @import("app.zig");
const platform = @import("stdx").platform;

comptime {
    // Zig 0.16's memset stores one octet at a time on Linux, so the program exports stdx's
    // vector memset in its place (stdx's decision 41 as amended).
    if (platform.memset_applies) @export(&platform.memset, .{ .name = "memset" });
}

/// All the program holds, which `main` allocates once (decision 42).
const State = struct {
    app: app_file.App,
    served: harness.Served(app_file.App, app_file.Router),
};

pub fn main(init: std.process.Init) !void {
    // Not `create`, which fills all of State with the undefined pattern and so makes
    // each of its pages resident at the start (decision 48).
    const state_memory = init.arena.allocator().rawAlloc(@sizeOf(State), .of(State), @returnAddress()) orelse
        return error.OutOfMemory;
    const state: *State = @ptrCast(@alignCast(state_memory));
    // The program detects the CPU's features once, as it starts.
    state.app = .{ .cpu_features = .detect() };
    try state.served.run(init, &state.app);
}
