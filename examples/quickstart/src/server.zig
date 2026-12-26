//! The README's server, as a program: GreetService on `colibri.Server`, h11 and h2 over TLS on a
//! TCP socket and h3 on the UDP socket of the same port.
//!
//! ```sh
//! greet-server <port> <chain.pem> <key.pem>
//! ```
//!
//! The chain is the server's certificate first, then each certificate that signs it. Port 0 lets
//! the kernel choose. The server prints `listening on port <port>`, and serves until it is
//! killed.
const std = @import("std");
const connect_zig = @import("connect_zig");
const CpuFeatures = connect_zig.CpuFeatures;
const connect = connect_zig.connect;
const rpc = connect_zig.connect_colibri;
const server = connect_zig.colibri.server;
const colibri = connect_zig.colibri;
const oidc = connect_zig.oidc;
const greet_v1 = @import("greet_v1");
const constants = @import("constants.zig");
const SecureRandom = @import("secure_random.zig").SecureRandom;
const stdx = @import("stdx");

comptime {
    // Zig 0.16's memset stores one octet at a time on Linux, so the program exports stdx's
    // vector memset in its place (stdx's decision 41 as amended).
    if (stdx.platform.memset_applies) @export(&stdx.platform.memset, .{ .name = "memset" });
}
const Service = greet_v1.GreetService;

pub const Error = error{ArgumentMissing};

/// What the routes read. The verifier is never asked for a token here: its `init` is a call into
/// chapulin through `oidc`, in a program that links colibri's chapulin too, so the build proves
/// that both ask for one chapulin object (decision 34).
const App = struct {
    /// The CPU features the routes read and write each message with, stdx's type. The program
    /// detects them once, as it starts.
    cpu_features: CpuFeatures,
    text: [constants.greeting_len_max]u8 = undefined,
    oidc: oidc.Verifier = undefined,
};

/// Greet answers a name with a greeting. The handler of each method has the method's name.
pub fn greet(app: *App, _: *rpc.Context, request: *const rpc.Request(greet_v1.GreetRequest), response: *rpc.Response(greet_v1.GreetResponse)) ?connect.RpcError {
    if (request.message.name.len == 0) return .{ .code = .invalid_argument, .message = "name someone" };
    response.message.greeting = std.fmt.bufPrint(&app.text, "Hello, {s}", .{request.message.name}) catch {
        return .{ .code = .resource_exhausted, .message = "name too long" };
    };
    return null;
}

fn on_error(_: *App, _: *server.RequestContext, _: *const server.Request, _: anyerror, response: *server.Response) void {
    response.status = .internal_server_error;
}

const route_options: rpc.RouteOptions = .{ .message_bytes = constants.message_bytes };

const Router = server.Router(App, .{
    .error_handler = on_error,
    .routes = Service.Routes(rpc, App, @This(), route_options).routes,
}, .{ .requests = constants.requests, .request_body_bytes = constants.body_bytes, .response_buffer_bytes = constants.response_bytes, .request_header_bytes = 0 });

const Server = colibri.Server(.{ .tcp_connections = constants.tcp_connections, .quic_connections = constants.quic_connections });

/// All the program holds, which `main` allocates once before the first call (decision 42).
const State = struct {
    http_server: Server,
    router: Router,
    app: App,
    chain_pem: [constants.pem_len_max]u8,
    key_pem: [constants.pem_len_max]u8,
    /// The TLS session of each TCP connection: about 132 KB each (colibri decisions 167 and 176).
    tls_buffer: [server.Config.tls_buffer_len(constants.tcp_connections)]u8,
};

pub fn main(init: std.process.Init) !void {
    var args = try init.minimal.args.iterateAllocator(init.arena.allocator());
    _ = args.skip();
    const port = try std.fmt.parseInt(u16, args.next() orelse return error.ArgumentMissing, constants.decimal);
    const chain_path = args.next() orelse return error.ArgumentMissing;
    const key_path = args.next() orelse return error.ArgumentMissing;
    // Not `create`, which fills all of State with the undefined pattern and so makes
    // each of its pages resident at the start (decision 48).
    const state_memory = init.arena.allocator().rawAlloc(@sizeOf(State), .of(State), @returnAddress()) orelse
        return error.OutOfMemory;
    const state: *State = @ptrCast(@alignCast(state_memory));
    state.router.init();
    // The program detects the CPU's features once, as it starts.
    state.app = .{ .cpu_features = .detect() };
    const cwd = std.Io.Dir.cwd();
    const chain = try cwd.readFile(init.io, chain_path, &state.chain_pem);
    const key = try cwd.readFile(init.io, key_path, &state.key_pem);
    // The program's one `stdx.crypto` context, which the verifier and the server share.
    var secure: SecureRandom = .{ .io = init.io };
    _ = stdx.platform.set_data_independent_timing(state.app.cpu_features, true);
    const crypto = stdx.crypto.init(state.app.cpu_features, secure.random());
    try state.app.oidc.init(&.{ .issuer = "https://issuer.example", .audience = "quickstart", .crypto = crypto });
    std.debug.assert(state.app.oidc.keys_stale());
    // The Unix time when the server starts, which its TLS session tickets carry.
    const unix_seconds: u64 = @intCast(@max(std.Io.Clock.real.now(init.io).toSeconds(), 0));
    try state.http_server.init(&.{
        .port = port,
        .identity = .{ .chain = chain, .key = key },
        .crypto = crypto,
        .unix_seconds = unix_seconds,
        .engine = .{ .tls_buffer = &state.tls_buffer, .cpu_features = state.app.cpu_features },
    }, &state.router, &state.app);
    defer state.http_server.deinit();
    std.debug.print("listening on port {d}\n", .{state.http_server.port()});
    try state.http_server.run();
}
