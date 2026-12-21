//! The check programs of tools/ (decision 41), which are not examples:
//!
//! - `coverage`, the converter `tools/coverage_check.sh` runs against `buf convert`;
//! - `interop-server`, which `tools/interop_languages_check.sh` runs the clients of interop/
//!   against, and `zig build run-interop-server -- [port]` starts;
//! - `interop-client`, connect-zig's client against the servers of interop/, which
//!   `tools/interop_servers_check.sh` runs;
//! - `showcase-server`, which `tools/transcoding_showcase_check.sh` calls with Google's Go REST
//!   client, and `zig build run-showcase-server -- [port]` starts;
//! - `transcoding-bench-server`, which `tools/transcoding_bench_check.sh` loads beside four other
//!   HTTP transcoders, and `zig build run-transcoding-bench-server -- [port]` starts;
//! - `zig build test-generated`, which compiles the generated code and runs its round trips;
//! - `zig build test-generated-fuzz`, the fuzz properties of the generated code and of its rules.
//!
//! `add` returns the step `zig build test` runs: the generated code's tests and the interop
//! client's.
const std = @import("std");

const Graph = @import("graph.zig").Graph;

/// The generated modules of tools/gen, each with the modules its header names.
const Schemas = struct {
    coverage: *std.Build.Module,
    editions: *std.Build.Module,
    legacy: *std.Build.Module,
    interop: *std.Build.Module,
};

pub fn add(b: *std.Build, graph: Graph) *std.Build.Step {
    const step = b.step("checks", "Build the check programs of tools/ and run their tests");
    const coverage = generated(b, graph, "tools/gen/coverage/v1/coverage.pb.zig", &.{});
    const schemas: Schemas = .{
        .coverage = coverage,
        .editions = generated(b, graph, "tools/gen/editions/v1/editions.pb.zig", &.{}),
        .legacy = generated(b, graph, "tools/gen/legacy/v1/legacy.pb.zig", &.{}),
        .interop = generated(b, graph, "tools/gen/interop/v1/interop.pb.zig", &.{.{ .name = "coverage_v1_coverage", .module = coverage }}),
    };
    add_coverage(b, graph, schemas);
    step.dependOn(add_generated(b, graph));
    step.dependOn(add_generated_fuzz(b, graph));
    // The interop programs run colibri's TLS, and the server runs on Rotor: a host target alone
    // builds them, as the examples' servers.
    if (graph.oidc == null) return step;
    const test_identity = b.createModule(.{ .root_source_file = b.path("examples/harness/tls/identity.zig"), .target = graph.target, .optimize = graph.optimize });
    add_interop_server(b, graph, schemas, test_identity);
    add_showcase_server(b, graph, test_identity);
    add_transcoding_bench_server(b, graph);
    step.dependOn(add_interop_client(b, graph, schemas));
    return step;
}

fn add_coverage(b: *std.Build, graph: Graph, schemas: Schemas) void {
    const coverage = b.addExecutable(.{ .name = "coverage", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/coverage/main.zig"),
        .target = graph.target,
        .optimize = graph.optimize,
        .imports = &.{
            .{ .name = "protobuf", .module = graph.protobuf },
            .{ .name = "coverage", .module = schemas.coverage },
            .{ .name = "editions", .module = schemas.editions },
            .{ .name = "legacy", .module = schemas.legacy },
        },
    }) });
    // stdx's vector `memset`, which the program exports (stdx's decision 41 as amended).
    coverage.root_module.addImport("stdx", graph.stdx);
    b.installArtifact(coverage);
}

/// `zig build test-generated`: the code `buf generate` wrote for the examples compiles, and its
/// messages round-trip. So do the two messages of tools/wide, of 1,200 fields and of 1,100
/// repeated and map fields, which `protovalidate` also checks. `tools/generate_check.sh` compares
/// that code with what buf writes now, which needs buf, so it runs from `tools/ci.sh` and not from
/// `zig build test` (design §8 step 6).
fn add_generated(b: *std.Build, graph: Graph) *std.Build.Step {
    // A generated file reaches another by the module name its header states (design §8 step 6):
    // kitchen.proto and large.proto import shared.proto as `kitchen_v1_shared`.
    const shared = generated(b, graph, "examples/protobuf_messages/gen/kitchen/v1/shared.pb.zig", &.{});
    const shared_import: std.Build.Module.Import = .{ .name = "kitchen_v1_shared", .module = shared };
    const module = b.createModule(.{
        .root_source_file = b.path("tools/generated/generated_test.zig"),
        .target = graph.target,
        .optimize = graph.optimize,
        .imports = &.{
            .{ .name = "protobuf", .module = graph.protobuf },
            .{ .name = "kitchen", .module = generated(b, graph, "examples/protobuf_messages/gen/kitchen/v1/kitchen.pb.zig", &.{shared_import}) },
            .{ .name = "eliza", .module = generated(b, graph, "examples/eliza/gen/connectrpc/eliza/v1/eliza.pb.zig", &.{}) },
            .{ .name = "large", .module = generated(b, graph, "examples/protobuf_messages/gen/large/v1/large.pb.zig", &.{shared_import}) },
            .{ .name = "protovalidate", .module = graph.protovalidate },
            .{ .name = "wide", .module = generated(b, graph, "tools/wide/gen/wide/v1/wide.pb.zig", &.{.{ .name = "protovalidate", .module = graph.protovalidate }}) },
        },
    });
    const run = b.addRunArtifact(b.addTest(.{ .name = "generated", .root_module = module }));
    const step = b.step("test-generated", "Compile the examples' generated code and run its round trips");
    step.dependOn(&run.step);
    return step;
}

/// `zig build test-generated-fuzz`: the fuzz properties of the code the plugin writes and of the
/// rules it writes, a module of its own: a fuzz build compiles each test of its module in
/// ReleaseSafe, and the message of 1,200 fields of `test-generated` takes most of a host's memory
/// there (decision 54).
fn add_generated_fuzz(b: *std.Build, graph: Graph) *std.Build.Step {
    const shared = generated(b, graph, "examples/protobuf_messages/gen/kitchen/v1/shared.pb.zig", &.{});
    const module = b.createModule(.{
        .root_source_file = b.path("tools/generated_fuzz/generated_fuzz_test.zig"),
        .target = graph.target,
        .optimize = graph.optimize,
        .imports = &.{
            .{ .name = "connect_zig", .module = graph.connect_zig_core },
            .{ .name = "kitchen", .module = generated(b, graph, "examples/protobuf_messages/gen/kitchen/v1/kitchen.pb.zig", &.{.{ .name = "kitchen_v1_shared", .module = shared }}) },
            .{ .name = "bench_validate_v1", .module = generated(b, graph, "bench/validate/gen/bench/validate/v1/validate.pb.zig", &.{}) },
            // stdx, whose `testing.fuzz_input` writes the corpus (decision 54 as amended).
            .{ .name = "stdx", .module = graph.stdx },
        },
    });
    const run = b.addRunArtifact(b.addTest(.{ .name = "generated-fuzz", .root_module = module }));
    const step = b.step("test-generated-fuzz", "Run the fuzz properties of the generated code and of its rules over their corpus");
    step.dependOn(&run.step);
    return step;
}

fn add_interop_server(b: *std.Build, graph: Graph, schemas: Schemas, test_identity: *std.Build.Module) void {
    const exe = b.addExecutable(.{
        .name = "interop-server",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/interop_server/main.zig"),
            .target = graph.target,
            .optimize = graph.optimize,
            .imports = &.{
                // stdx's type of CPU features, which the server's context holds.
                .{ .name = "stdx", .module = graph.stdx },
                .{ .name = "protobuf", .module = graph.protobuf },
                .{ .name = "connect", .module = graph.connect },
                .{ .name = "connect_colibri", .module = graph.connect_colibri },
                .{ .name = "colibri", .module = graph.colibri.module("colibri") },
                .{ .name = "test_identity", .module = test_identity },
                .{ .name = "coverage", .module = schemas.coverage },
                .{ .name = "interop", .module = schemas.interop },
            },
        }),
    });
    b.installArtifact(exe);
    const serve = b.addRunArtifact(exe);
    if (b.args) |args| serve.addArgs(args);
    b.step("run-interop-server", "Serve interop.v1 on a TCP socket: zig build run-interop-server -- [port]").dependOn(&serve.step);
}

/// The server of the transcoding showcase check (design §8 step 48): gapic-showcase's Compliance
/// service, from the generated code of tools/transcoding_showcase/gen.
fn add_showcase_server(b: *std.Build, graph: Graph, test_identity: *std.Build.Module) void {
    const exe = b.addExecutable(.{
        .name = "showcase-server",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/transcoding_showcase/main.zig"),
            .target = graph.target,
            .optimize = graph.optimize,
            .imports = &.{
                // stdx's type of CPU features, which the server's context holds.
                .{ .name = "stdx", .module = graph.stdx },
                .{ .name = "connect", .module = graph.connect },
                .{ .name = "connect_colibri", .module = graph.connect_colibri },
                .{ .name = "colibri", .module = graph.colibri.module("colibri") },
                .{ .name = "test_identity", .module = test_identity },
                .{ .name = "showcase", .module = generated(b, graph, "tools/transcoding_showcase/gen/google/showcase/v1beta1/compliance.pb.zig", &.{}) },
            },
        }),
    });
    b.installArtifact(exe);
    const serve = b.addRunArtifact(exe);
    if (b.args) |args| serve.addArgs(args);
    b.step("run-showcase-server", "Serve gapic-showcase's Compliance service on a TCP socket: zig build run-showcase-server -- [port]").dependOn(&serve.step);
}

/// The server of the transcoding benchmark (design §8 step 52, decision 58): the transcoding
/// example's library, from the generated code of examples/transcoding/gen, in cleartext.
/// `zig build transcoding-bench-server` installs it to zig-out/bin.
fn add_transcoding_bench_server(b: *std.Build, graph: Graph) void {
    const library = generated(b, graph, "examples/transcoding/gen/library/v1/library.pb.zig", &.{});
    const exe = b.addExecutable(.{
        .name = "transcoding-bench-server",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/transcoding_bench/zig/main.zig"),
            .target = graph.target,
            .optimize = graph.optimize,
            .imports = &.{
                // stdx's type of CPU features, which the server's context holds.
                .{ .name = "stdx", .module = graph.stdx },
                .{ .name = "connect", .module = graph.connect },
                .{ .name = "connect_colibri", .module = graph.connect_colibri },
                .{ .name = "colibri", .module = graph.colibri.module("colibri") },
                .{ .name = "library", .module = library },
                // The example's books, which the server holds too.
                .{ .name = "transcoding_example", .module = b.createModule(.{
                    .root_source_file = b.path("examples/transcoding/src/service/constants.zig"),
                    .target = graph.target,
                    .optimize = graph.optimize,
                    .imports = &.{.{ .name = "library", .module = library }},
                }) },
            },
        }),
    });
    b.step("transcoding-bench-server", "Install the transcoding benchmark's server to zig-out/bin").dependOn(&b.addInstallArtifact(exe, .{}).step);
    const serve = b.addRunArtifact(exe);
    if (b.args) |args| serve.addArgs(args);
    b.step("run-transcoding-bench-server", "Serve the transcoding benchmark's library in cleartext: zig build run-transcoding-bench-server -- [port]").dependOn(&serve.step);
}

/// `zig build interop-client` installs connect-zig's client against the servers of interop/, which
/// `tools/interop_servers_check.sh` runs. It drives its pool with the conformance client's
/// transport, over TCP with `poll` (decision 32). Returns the step that runs its unit tests,
/// which also builds it.
fn add_interop_client(b: *std.Build, graph: Graph, schemas: Schemas) *std.Build.Step {
    const transport = b.createModule(.{
        .root_source_file = b.path("conformance/client_transport.zig"),
        .target = graph.target,
        .optimize = graph.optimize,
        .imports = &.{
            .{ .name = "colibri", .module = graph.colibri.module("colibri") },
            // stdx's `crypto`, whose context each TLS value holds (colibri decision 175).
            .{ .name = "stdx", .module = graph.stdx },
        },
    });
    const exe = b.addExecutable(.{ .name = "interop-client", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/interop_client/main.zig"),
        .target = graph.target,
        .optimize = graph.optimize,
        .imports = &.{
            .{ .name = "protobuf", .module = graph.protobuf },
            .{ .name = "connect", .module = graph.connect },
            .{ .name = "connect_colibri", .module = graph.connect_colibri },
            .{ .name = "colibri", .module = graph.colibri.module("colibri") },
            .{ .name = "client_transport", .module = transport },
            .{ .name = "coverage", .module = schemas.coverage },
            .{ .name = "interop", .module = schemas.interop },
        },
    }) });
    // stdx's vector `memset`, which the program exports (stdx's decision 41 as amended).
    exe.root_module.addImport("stdx", graph.stdx);
    const install = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&install.step);
    b.step("interop-client", "Build the client of tools/interop_servers_check.sh into zig-out/bin").dependOn(&install.step);
    const unit = b.addTest(.{ .name = "interop-client", .root_module = exe.root_module });
    const run = b.addRunArtifact(unit);
    run.step.dependOn(&install.step);
    return &run.step;
}

fn generated(b: *std.Build, graph: Graph, path: []const u8, extra: []const std.Build.Module.Import) *std.Build.Module {
    const module = b.createModule(.{ .root_source_file = b.path(path), .target = graph.target, .optimize = graph.optimize });
    module.addImport("protobuf", graph.protobuf);
    module.addImport("connect_zig", graph.connect_zig_core);
    for (extra) |import| module.addImport(import.name, import.module);
    return module;
}
