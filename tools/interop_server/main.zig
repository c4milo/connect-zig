//! The server that `tools/interop_languages_check.sh` runs the clients of interop/ against:
//! `interop.v1.InteropService` on `colibri.Server`, h11 and h2 over TLS on a TCP socket, and h3 on
//! the UDP socket of the same port, under the test identity (decision 25). Run it with `zig build
//! run-interop-server -- [port]`. Port 0 lets the kernel choose. It prints `listening on port
//! <port>`, and serves until it is killed.
const std = @import("std");
const connect = @import("connect");
const server = @import("colibri").server;
const colibri = @import("colibri");
const stdx = @import("stdx");
const rpc = @import("connect_colibri");
const identity = @import("test_identity");
const coverage = @import("coverage");
const interop = @import("interop");
const constants = @import("constants.zig");
const service = @import("interop.zig");
const App = @import("app.zig").App;

comptime {
    // Zig 0.16's memset stores one octet at a time on Linux, so the program exports stdx's
    // vector memset in its place (stdx's decision 41 as amended).
    if (stdx.platform.memset_applies) @export(&stdx.platform.memset, .{ .name = "memset" });
}

/// The types an Any in a JSON message may name: the coverage cases' (decision 21), which the
/// interop service echoes.
pub const protobuf_any_types: []const type = &.{ coverage.Everything, coverage.Nested, coverage.Scalars };

fn on_error(_: *App, _: *server.RequestContext, _: *const server.Request, _: anyerror, response: *server.Response) void {
    response.status = .internal_server_error;
}

/// The router, with its pool. A method Connect does not serve gets 405, on every path.
const Router = server.Router(App, .{
    .error_handler = on_error,
    .routes = service.routes ++ rpc.Refusals(App, interop.InteropService.echo).routes,
}, .{ .requests = constants.requests, .response_buffer_bytes = constants.response_bytes, .request_body_bytes = constants.body_bytes, .request_header_bytes = 0 });

const Server = colibri.Server(.{ .tcp_connections = constants.tcp_connections, .quic_connections = constants.quic_connections }, .private);

/// The system's secure entropy, through the program's I/O: the random source of the server's
/// `stdx.crypto` context, which each TLS session draws its secrets from.
const SecureRandom = struct {
    io: std.Io,

    fn fill(pointer: *anyopaque, bytes: []u8) void {
        const self: *SecureRandom = @ptrCast(@alignCast(pointer));
        self.io.randomSecure(bytes) catch |failure| std.debug.panic("no entropy: {t}", .{failure});
    }

    fn random(self: *SecureRandom) std.Random {
        return .{ .ptr = self, .fillFn = fill };
    }
};

/// All the program holds, which `main` allocates once before the first call (decision 42).
const State = struct {
    http_server: Server,
    router: Router,
    app: App,
    /// The server reads gzip and zstd messages, and answers in the one a client accepts first.
    gzip_decoder: connect.GzipDecoder,
    gzip_encoder: connect.GzipEncoder,
    zstd_decoder: connect.ZstdDecoder,
    zstd_encoder: connect.ZstdEncoder,
    /// The TLS session of each TCP connection (colibri decision 167).
    tls_buffer: [server.Config.tls_buffer_len(constants.tcp_connections)]u8,
};

pub fn main(init: std.process.Init) !void {
    const port = try port_of(init);
    // Not `create`, which fills all of State with the undefined pattern and so makes
    // each of its pages resident at the start (decision 48).
    const state_memory = init.arena.allocator().rawAlloc(@sizeOf(State), .of(State), @returnAddress()) orelse
        return error.OutOfMemory;
    const state: *State = @ptrCast(@alignCast(state_memory));
    state.router.init();
    // Each codec runs the fastest path the CPU it runs on holds (decision 10).
    state.app = .{ .cpu_features = .detect(), .codings = .{
        .decoders = .{ .gzip = &state.gzip_decoder, .zstd = &state.zstd_decoder },
        .encoders = .{ .gzip = &state.gzip_encoder, .zstd = &state.zstd_encoder },
    } };
    // The Unix time when the server starts, which its TLS session tickets carry.
    const unix_seconds: u64 = @intCast(@max(std.Io.Clock.real.now(init.io).toSeconds(), 0));
    // The server's `stdx.crypto` context states no CPU feature, so each TLS session runs ChaCha20
    // alone (colibri decision 175).
    var secure: SecureRandom = .{ .io = init.io };
    try state.http_server.init(&.{
        .port = port,
        .identity = .{ .chain = identity.chain_pem, .key = identity.key_pem },
        .crypto = stdx.crypto.init(.none(), secure.random()),
        .unix_seconds = unix_seconds,
        .engine = .{ .tls_buffer = &state.tls_buffer, .cpu_features = state.app.cpu_features },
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
