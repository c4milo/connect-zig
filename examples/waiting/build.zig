//! The waiting example (decision 63): waiting.v1.BoardService, whose handlers wait for a note
//! that another call publishes, and answer later on the same event loop.
//!
//! - `zig build run` runs the client against the service in memory, over h2 and h3.
//! - `zig build test` does the same, and then runs `check.sh`, which starts the server and calls
//!   it with curl. Both fail on a wrong answer.
//! - `zig build serve -- [port]` serves the board on a socket, over TLS, for curl and buf curl.
//! - `zig build plugin` installs connect-zig's plugin, and `buf generate` then writes gen/ from
//!   proto/.
//!
//! The generator oruga reads `src/handlers.zig`, and the program builds the file that it writes.
const std = @import("std");
const oruga_build = @import("oruga");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // Assertions stay on, as in connect-zig: Debug, or ReleaseSafe with `-Drelease`.
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });
    const release = optimize == .ReleaseSafe;
    const connect_zig = b.dependency("connect_zig", .{ .target = target, .release = release, .rotor = true });
    const harness = b.dependency("harness", .{ .target = target, .release = release });
    // stdx with the options connect-zig asks for, so Zig gives both requests one stdx (connect-zig
    // decision 34). Each program exports its vector `memset` (stdx's decision 41 as amended).
    const stdx = b.dependency("stdx", .{ .target = target, .release = release, .crypto = true });
    const plugin = b.addInstallArtifact(connect_zig.artifact("protoc-gen-connect-zig"), .{});
    b.step("plugin", "Install connect-zig's protoc plugin to zig-out/bin").dependOn(&plugin.step);

    const common: std.Build.Module.CreateOptions = .{ .target = target, .optimize = optimize, .imports = &.{
        .{ .name = "connect_zig", .module = connect_zig.module("connect_zig") },
    } };
    const waiting = module(b, common, b.path("gen/waiting/v1/waiting.pb.zig"));
    const board = module(b, common, b.path("src/board.zig"));

    // The generator runs on the host, and its module `oruga` is what the written file imports.
    const oruga = b.dependency("oruga", .{ .target = b.graph.host });
    const handlers = module(b, common, oruga_build.generate(b, oruga, b.path("src/handlers.zig")));
    handlers.addImport("oruga", oruga.module("oruga"));
    handlers.addImport("waiting", waiting);
    handlers.addImport("board", board);

    const run = b.addRunArtifact(program(b, common, "waiting", "src/main.zig"));
    const server = program(b, common, "waiting-server", "src/serve.zig");
    for ([_]*std.Build.Module{ run.producer.?.root_module, server.root_module }) |root| {
        root.addImport("harness", harness.module("harness"));
        root.addImport("stdx", stdx.module("stdx"));
        root.addImport("waiting", waiting);
        root.addImport("board", board);
        root.addImport("handlers", handlers);
    }
    b.step("run", "Run the client against the board service").dependOn(&run.step);
    const serve = b.addRunArtifact(server);
    if (b.args) |args| serve.addArgs(args);
    b.step("serve", "Serve the board on a socket: zig build serve -- [port]").dependOn(&serve.step);

    const check = b.addSystemCommand(&.{"sh"});
    check.addFileArg(b.path("check.sh"));
    check.addArtifactArg(server);
    check.addFileArg(b.path("../harness/tls/ca.pem"));
    const test_step = b.step("test", "Run the example and its server, which fail on a wrong answer");
    test_step.dependOn(&run.step);
    test_step.dependOn(&check.step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/notes.zig"), .target = target, .optimize = optimize }) })).step);
}

fn module(b: *std.Build, common: std.Build.Module.CreateOptions, source: std.Build.LazyPath) *std.Build.Module {
    var options = common;
    options.root_source_file = source;
    return b.createModule(options);
}

fn program(b: *std.Build, common: std.Build.Module.CreateOptions, name: []const u8, path: []const u8) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{ .name = name, .root_module = module(b, common, b.path(path)) });
    b.installArtifact(exe);
    return exe;
}
