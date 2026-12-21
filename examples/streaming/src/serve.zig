//! The streaming service, streaming.v1.StreamingService, on a socket, to play with:
//! `zig build serve -- [port]`, 8443 by default. It serves h11 and h2 over TLS on a TCP port, and
//! h3 on the UDP socket of the same port, under the test identity of the harness (decision 25).
//!
//! Each method is a stream, so each message of a Connect call goes in an envelope: one flags
//! octet, then the message's length in four octets, big-endian. buf curl writes the envelopes.
//! From the project's folder:
//!
//! ```sh
//! buf curl --schema proto --cacert ../harness/tls/ca.pem --data '{"from":3}' \
//!   https://127.0.0.1:8443/streaming.v1.StreamingService/Countdown
//! ```
//!
//! A second word names the origin of a page that may call Chat and Sum over WebSocket, as a
//! browser writes it: `zig build serve -- 8443 http://127.0.0.1:8080`. A browser sends its
//! page's origin with each WebSocket handshake, and the routes answer an origin that is neither
//! the server's own nor a permitted one with 403 (Connect protocol, "Origin Validation").
//! `tools/browser_demo` serves such a page.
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
    /// The origin the command line names, which `app.websocket.origins` then holds.
    origins: [1][]const u8,
};

pub fn main(init: std.process.Init) !void {
    // Not `create`, which fills all of State with the undefined pattern and so makes
    // each of its pages resident at the start (decision 48).
    const state_memory = init.arena.allocator().rawAlloc(@sizeOf(State), .of(State), @returnAddress()) orelse
        return error.OutOfMemory;
    const state: *State = @ptrCast(@alignCast(state_memory));
    // The program detects the CPU's features once, as it starts.
    state.app = .{ .cpu_features = .detect() };
    if (try page_origin(init)) |origin| {
        state.origins = .{origin};
        state.app.websocket.origins = &state.origins;
    }
    try state.served.run(init, &state.app);
}

/// The second word of the command line: the origin of a page that may call over WebSocket, or
/// null with none. The arena holds the word for as long as the program runs.
fn page_origin(init: std.process.Init) !?[]const u8 {
    var args = try init.minimal.args.iterateAllocator(init.arena.allocator());
    _ = args.skip();
    // The first word is the port, which the harness reads.
    _ = args.next() orelse return null;
    return args.next();
}
