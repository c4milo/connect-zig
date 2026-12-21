//! The sans_io_call example (decision 41): two calls of the ELIZA service through the `connect`
//! module alone, with no network and no HTTP library.
//!
//! - `zig build run` runs the program; `zig build test` does the same, and fails on a wrong
//!   answer.
//! - The ELIZA schema belongs to the eliza example. This project depends on that project by path
//!   and imports its module `eliza`, the generated code.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // Assertions stay on, as in connect-zig: Debug, or ReleaseSafe with `-Drelease`.
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });
    const release = optimize == .ReleaseSafe;
    // The program runs the protocol on no HTTP library, so it asks for connect-zig without
    // colibri and links no TLS library (decision 52). The eliza project asks for connect-zig with
    // these four options, so Zig gives both requests one package (decision 41).
    const connect_zig = b.dependency("connect_zig", .{ .target = target, .release = release, .rotor = true, .colibri = false });
    // stdx with the options connect-zig asks for, so Zig gives both requests one stdx (connect-zig
    // decision 34). Each program exports its vector `memset` (stdx's decision 41 as amended).
    const stdx = b.dependency("stdx", .{ .target = target, .release = release, .crypto = false });
    const eliza = b.dependency("eliza", .{ .target = target, .release = release, .colibri = false });
    const exe = b.addExecutable(.{ .name = "sans_io_call", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "connect_zig", .module = connect_zig.module("connect_zig") },
            .{ .name = "eliza", .module = eliza.module("eliza") },
        },
    }) });
    exe.root_module.addImport("stdx", stdx.module("stdx"));
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    b.step("run", "Run Connect and gRPC-Web calls through the connect module alone").dependOn(&run.step);
    b.step("test", "Run the example, which fails on a wrong answer").dependOn(&run.step);
}
