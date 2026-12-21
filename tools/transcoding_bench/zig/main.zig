//! connect-zig's server of the transcoding benchmark (decision 58; design §8 step 52): the library
//! of `library.zig` on `colibri.Server`, h11 and h2 in cleartext on a TCP socket, with no TLS and
//! no h3. `tools/transcoding_bench_check.sh` loads it beside five other transcoders. Run it with
//! `zig build run-transcoding-bench-server -- [port]`. Port 0 lets the kernel choose. It prints
//! `listening on port <port>`, and serves until it is killed.
const std = @import("std");
const server = @import("colibri").server;
const colibri = @import("colibri");
const constants = @import("constants.zig");
const service = @import("library.zig");
const App = @import("app.zig").App;
const platform = @import("stdx").platform;

comptime {
    // Zig 0.16's memset stores one octet at a time on Linux, so the program exports stdx's
    // vector memset in its place (stdx's decision 41 as amended).
    if (platform.memset_applies) @export(&platform.memset, .{ .name = "memset" });
}

fn on_error(_: *App, _: *server.RequestContext, _: *const server.Request, _: anyerror, response: *server.Response) void {
    response.status = .internal_server_error;
}

/// The router, with its pool.
const Router = server.Router(App, .{
    .error_handler = on_error,
    .routes = service.table,
}, .{ .requests = constants.requests, .response_buffer_bytes = constants.response_bytes, .request_body_bytes = constants.body_bytes, .request_header_bytes = 0 });

const Server = colibri.Server(.{ .tcp_connections = constants.tcp_connections, .quic_connections = constants.quic_connections }, .private);

/// All the program holds, which `main` allocates once before the first call (decision 42).
const State = struct {
    http_server: Server,
    router: Router,
    app: App,
};

pub fn main(init: std.process.Init) !void {
    const port = try port_of(init);
    // Not `create`, which fills all of State with the undefined pattern and so makes
    // each of its pages resident at the start (decision 48).
    const state_memory = init.arena.allocator().rawAlloc(@sizeOf(State), .of(State), @returnAddress()) orelse
        return error.OutOfMemory;
    const state: *State = @ptrCast(@alignCast(state_memory));
    state.router.init();
    // Each message runs the fastest path the CPU it runs on holds (decision 10).
    state.app = .{ .cpu_features = .detect() };
    // The Unix time when the server starts, which colibri's options require.
    const unix_seconds: u64 = @intCast(@max(std.Io.Clock.real.now(init.io).toSeconds(), 0));
    // colibri serves h11 and h2 in cleartext, and no h3, when the server has no identity.
    try state.http_server.init(&.{
        .port = port,
        .identity = null,
        .unix_seconds = unix_seconds,
        .engine = .{ .cpu_features = state.app.cpu_features },
    }, &state.router, &state.app);
    defer state.http_server.deinit();
    // A script that asked for port 0 reads the port from this line.
    std.debug.print("listening on port {d}\n", .{state.http_server.port()});
    try state.http_server.run();
}

fn port_of(init: std.process.Init) !u16 {
    var args = try init.minimal.args.iterateAllocator(init.arena.allocator());
    _ = args.skip();
    const text = args.next() orelse return constants.port_default;
    return std.fmt.parseInt(u16, text, constants.decimal);
}
