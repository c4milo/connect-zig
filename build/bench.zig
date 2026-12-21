//! `zig build bench`: the protobuf runtime's benchmark in bench/, then the routed and the
//! transcoded calls of bench/call_main.zig, then the WebSocket echoes of bench/websocket_main.zig,
//! each built ReleaseFast. `zig build bench-validate -- [--quick] <dir>`
//! times connect-zig's protovalidate over bench/validate, a program of its own too, which
//! tools/validate_compare_check.sh runs beside the other implementations. Arguments after `--`
//! reach the three programs: `zig build bench -- --quick` runs them as a smoke test. The routed
//! calls and the echoes are programs of their own, so their code does not change how the
//! compiler lays out the codec's.
//!
//! The library's own build offers Debug and ReleaseSafe alone. The benchmark builds its own copy
//! of the protobuf module, and the generated code of bench/gen, in ReleaseFast. stdx's build
//! offers ReleaseSafe at most, so the benchmark copies stdx's module and the modules it names,
//! and the objects of their vector kernels, in ReleaseFast too: the JSON numbers then count no stdx
//! assertion, as they count none of connect-zig's.
const std = @import("std");

const optimize: std.builtin.OptimizeMode = .ReleaseFast;

/// `with_oidc` says whether the target has the `oidc` module, which needs chapulin's JWS calls
/// (decision 34).
pub fn add(b: *std.Build, public_names: *std.Build.Module, target: std.Build.ResolvedTarget, with_oidc: bool) void {
    var copies: Copies = .empty;
    // The codec's program and the validation's are programs without colibri, which the root build
    // gives a stdx with no `crypto` (decision 52): no chapulin, so no libc and no PIC code.
    const plain = codec_modules(b, &copies, b.dependency("stdx", .{ .target = target, .release = true }), public_names, target);
    // colibri's own request of stdx (colibri decision 174), so the routed calls link one stdx.
    const stdx = b.dependency("stdx", .{ .target = target, .release = true, .crypto = true });
    const protobuf = protobuf_module(b, release_fast(b, &copies, stdx.module("stdx")), public_names, target);
    const routed = routed_modules(b, &copies, stdx, protobuf, public_names, target);
    // One `connect_zig` for the routed calls' generated code: a file belongs to one module of a
    // compilation alone. The library's routes take `connect` from it (design §8 step 65).
    const connect_zig = without_colibri(b, &.{
        .{ .name = "protobuf", .module = protobuf },
        .{ .name = "stdx", .module = routed.stdx },
        .{ .name = "connect", .module = routed.connect },
    }, target);
    const messages = generated_module(b, "bench/gen/bench/v1/bench.pb.zig", connect_zig, target);
    const exe = b.addExecutable(.{
        .name = "bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/main.zig"),
            .target = target,
            .optimize = optimize,
            // `--instructions` talks to callgrind through client requests, which ReleaseFast drops
            // unless the module asks for them. Natively each is a few instructions outside the loops.
            // The judge runs on Linux; Zig refuses the request on a target valgrind does not
            // run on, such as arm64 macOS, where the benchmark must still build.
            .valgrind = if (target.result.os.tag == .linux) true else null,
            .imports = &.{
                .{ .name = "protobuf", .module = plain.protobuf },
                .{ .name = "bench_v1", .module = plain.messages },
                // stdx's vector `memset`, which the program exports (stdx's decision 41 as amended).
                .{ .name = "stdx", .module = plain.stdx },
            },
        }),
    });
    const call_exe = b.addExecutable(.{
        .name = "bench-call",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/call_main.zig"),
            .target = target,
            .optimize = optimize,
            .valgrind = if (target.result.os.tag == .linux) true else null,
            .imports = &.{
                .{ .name = "protobuf", .module = protobuf },
                .{ .name = "bench_v1", .module = messages },
                .{ .name = "connect", .module = routed.connect },
                .{ .name = "connect_colibri", .module = routed.connect_colibri },
                .{ .name = "colibri", .module = routed.colibri },
                .{ .name = "stdx", .module = routed.stdx },
                .{ .name = "transcoding_library", .module = transcoding_library(b, routed, connect_zig, target) },
            },
        }),
    });
    // The WebSocket echoes of bench/websocket_main.zig, a program of its own too, over the
    // streaming example's generated Chat.
    const websocket_exe = b.addExecutable(.{
        .name = "bench-websocket",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/websocket_main.zig"),
            .target = target,
            .optimize = optimize,
            .valgrind = if (target.result.os.tag == .linux) true else null,
            .imports = &.{
                .{ .name = "protobuf", .module = protobuf },
                .{ .name = "connect", .module = routed.connect },
                .{ .name = "connect_colibri", .module = routed.connect_colibri },
                .{ .name = "colibri", .module = routed.colibri },
                .{ .name = "stdx", .module = routed.stdx },
                .{ .name = "streaming_v1", .module = generated_module(b, "examples/streaming/gen/streaming/v1/streaming.pb.zig", connect_zig, target) },
            },
        }),
    });
    const run = b.addRunArtifact(exe);
    if (b.args) |args| run.addArgs(args);
    run.has_side_effects = true;
    // The routed calls print their rows after the codec's, and the WebSocket echoes after the
    // routed calls, so the tables never interleave.
    const call_run = b.addRunArtifact(call_exe);
    if (b.args) |args| call_run.addArgs(args);
    call_run.has_side_effects = true;
    call_run.step.dependOn(&run.step);
    const websocket_run = b.addRunArtifact(websocket_exe);
    if (b.args) |args| websocket_run.addArgs(args);
    websocket_run.has_side_effects = true;
    websocket_run.step.dependOn(&call_run.step);
    // tools/perf_check.sh runs the programs under valgrind, so it needs the binaries themselves.
    const install = b.step("install-bench", "Install the benchmark programs into zig-out/bin");
    install.dependOn(&b.addInstallArtifact(exe, .{}).step);
    install.dependOn(&b.addInstallArtifact(call_exe, .{}).step);
    install.dependOn(&b.addInstallArtifact(websocket_exe, .{}).step);
    // The UTF-8 probe of the branch claude/u64-count-probe alone.
    install.dependOn(&b.addInstallArtifact(b.addExecutable(.{
        .name = "utf8-probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/utf8_probe.zig"),
            .target = target,
            .optimize = optimize,
            .valgrind = if (target.result.os.tag == .linux) true else null,
            .imports = &.{.{ .name = "stdx", .module = routed.stdx }},
        }),
    }), .{}).step);
    // stdx, whose `regex` runs the rules and whose `platform` holds the CPU features it takes.
    install.dependOn(add_validate(b, plain.protobuf, public_names, plain.stdx, target));
    b.step("bench", "Benchmark the protobuf runtime, a routed call, a transcoded call and a WebSocket echo, ReleaseFast: zig build bench -- [--quick] [--write <dir>]").dependOn(&websocket_run.step);
    if (with_oidc) add_oidc(b, routed, public_names, target);

    // `zig build costs`: the costs table of docs/performance.md, timed on the machine that runs it.
    const costs = b.addExecutable(.{
        .name = "costs",
        .root_module = b.createModule(.{ .root_source_file = b.path("bench/costs.zig"), .target = target, .optimize = optimize }),
    });
    const costs_run = b.addRunArtifact(costs);
    costs_run.has_side_effects = true;
    b.step("costs", "Time a cache hit, a memory read, a mispredict, a copy and a system call, ReleaseFast").dependOn(&costs_run.step);
}

/// `zig build bench-oidc -- [--quick]`: bench/oidc_main.zig, the time `oidc.Verifier.verify` takes
/// for a token of each algorithm, over the routed calls' copies of `connect` and stdx, ReleaseFast
/// (design §8, "Work not done yet").
fn add_oidc(b: *std.Build, routed: Routed, public_names: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    // The RS256 tokens that OpenSSL signed, one module that the oidc tests and the program both read.
    const rsa_vectors = b.createModule(.{ .root_source_file = b.path("src/oidc/rsa_vectors.zig"), .target = target, .optimize = optimize });
    const oidc = b.createModule(.{
        .root_source_file = b.path("src/oidc/oidc.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "connect", .module = routed.connect },
            .{ .name = "stdx", .module = routed.stdx },
            .{ .name = "public_names", .module = public_names },
            .{ .name = "oidc_rsa_vectors", .module = rsa_vectors },
        },
    });
    const exe = b.addExecutable(.{
        .name = "bench-oidc",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/oidc_main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "oidc", .module = oidc },
                .{ .name = "oidc_rsa_vectors", .module = rsa_vectors },
                .{ .name = "stdx", .module = routed.stdx },
            },
        }),
    });
    const run = b.addRunArtifact(exe);
    if (b.args) |args| run.addArgs(args);
    run.has_side_effects = true;
    b.step("bench-oidc", "Time oidc's check of a token of each algorithm, ReleaseFast: zig build bench-oidc -- [--quick]").dependOn(&run.step);
}

/// `zig build bench-validate`: bench/validate_main.zig over `protovalidate` and the generated code
/// of bench/validate, each in ReleaseFast, as the root build makes them. Returns the step that
/// installs it, which `install-bench` takes for tools/perf_check.sh.
fn add_validate(b: *std.Build, protobuf: *std.Build.Module, public_names: *std.Build.Module, stdx_module: *std.Build.Module, target: std.Build.ResolvedTarget) *std.Build.Step {
    const descriptor = b.createModule(.{
        .root_source_file = b.path("src/protovalidate/gen/google/protobuf/descriptor.pb.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "protobuf", .module = protobuf }},
    });
    const rules = b.createModule(.{
        .root_source_file = b.path("src/protovalidate/gen/buf/validate/validate.pb.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "protobuf", .module = protobuf },
            .{ .name = "google_protobuf_descriptor", .module = descriptor },
        },
    });
    const protovalidate = b.createModule(.{
        .root_source_file = b.path("src/protovalidate/protovalidate.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "protobuf", .module = protobuf },
            .{ .name = "buf_validate_validate", .module = rules },
            .{ .name = "google_protobuf_descriptor", .module = descriptor },
            .{ .name = "public_names", .module = public_names },
            .{ .name = "stdx", .module = stdx_module },
        },
    });
    const connect_zig = without_colibri(b, &.{
        .{ .name = "protobuf", .module = protobuf },
        .{ .name = "protovalidate", .module = protovalidate },
        .{ .name = "stdx", .module = stdx_module },
        .{ .name = "buf_validate_validate", .module = rules },
        .{ .name = "google_protobuf_descriptor", .module = descriptor },
    }, target);
    const messages = b.createModule(.{
        .root_source_file = b.path("bench/validate/gen/bench/validate/v1/validate.pb.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "connect_zig", .module = connect_zig }},
    });
    const exe = b.addExecutable(.{
        .name = "bench-validate",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/validate_main.zig"),
            .target = target,
            .optimize = optimize,
            // `--instructions` talks to callgrind, as bench/main.zig does.
            .valgrind = if (target.result.os.tag == .linux) true else null,
            .imports = &.{
                .{ .name = "protobuf", .module = protobuf },
                .{ .name = "protovalidate", .module = protovalidate },
                .{ .name = "stdx", .module = stdx_module },
                .{ .name = "bench_validate_v1", .module = messages },
            },
        }),
    });
    const run = b.addRunArtifact(exe);
    if (b.args) |args| run.addArgs(args);
    run.has_side_effects = true;
    b.step("bench-validate", "Time connect-zig's protovalidate over bench/validate, ReleaseFast: zig build bench-validate -- [--quick] <dir>").dependOn(&run.step);
    const install = b.addInstallArtifact(exe, .{});
    b.step("install-bench-validate", "Install the validation benchmark into zig-out/bin").dependOn(&install.step);
    return &install.step;
}

/// The protobuf module and the generated code of bench/gen, in ReleaseFast, over one stdx.
const Codec = struct { stdx: *std.Build.Module, protobuf: *std.Build.Module, messages: *std.Build.Module };

fn codec_modules(b: *std.Build, copies: *Copies, stdx: *std.Build.Dependency, public_names: *std.Build.Module, target: std.Build.ResolvedTarget) Codec {
    const stdx_module = release_fast(b, copies, stdx.module("stdx"));
    const protobuf = protobuf_module(b, stdx_module, public_names, target);
    // `connect_zig` reads stdx whatever a program names (decision 34 as amended).
    const connect_zig = without_colibri(b, &.{
        .{ .name = "protobuf", .module = protobuf },
        .{ .name = "stdx", .module = stdx_module },
    }, target);
    const messages = generated_module(b, "bench/gen/bench/v1/bench.pb.zig", connect_zig, target);
    return .{ .stdx = stdx_module, .protobuf = protobuf, .messages = messages };
}

fn protobuf_module(b: *std.Build, stdx_module: *std.Build.Module, public_names: *std.Build.Module, target: std.Build.ResolvedTarget) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("src/protobuf/protobuf.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "stdx", .module = stdx_module },
            .{ .name = "public_names", .module = public_names },
        },
    });
}

/// The generated code at `path`, in ReleaseFast, which reads the runtime through `connect_zig`.
fn generated_module(b: *std.Build, path: []const u8, connect_zig: *std.Build.Module, target: std.Build.ResolvedTarget) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path(path),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "connect_zig", .module = connect_zig }},
    });
}

/// The routes of the transcoding benchmark's server, `tools/transcoding_bench/zig/library.zig`,
/// over the routed calls' modules (design §8 step 65).
fn transcoding_library(b: *std.Build, routed: Routed, connect_zig: *std.Build.Module, target: std.Build.ResolvedTarget) *std.Build.Module {
    const library = generated_module(b, "examples/transcoding/gen/library/v1/library.pb.zig", connect_zig, target);
    return b.createModule(.{
        .root_source_file = b.path("tools/transcoding_bench/zig/library.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "stdx", .module = routed.stdx },
            .{ .name = "connect", .module = routed.connect },
            .{ .name = "connect_colibri", .module = routed.connect_colibri },
            .{ .name = "library", .module = library },
            // The example's books, which the server holds too.
            .{ .name = "transcoding_example", .module = b.createModule(.{
                .root_source_file = b.path("examples/transcoding/src/service/constants.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "library", .module = library }},
            }) },
        },
    });
}

/// The module `connect_zig` without colibri (decision 52), over the benchmark's ReleaseFast copies
/// in `imports`. Generated code imports it; a name the benchmark does not read needs no import.
fn without_colibri(b: *std.Build, imports: []const std.Build.Module.Import, target: std.Build.ResolvedTarget) *std.Build.Module {
    const options = b.addOptions();
    options.addOption(bool, "colibri", false);
    options.addOption(bool, "oidc", false);
    const module = b.createModule(.{ .root_source_file = b.path("src/connect.zig"), .target = target, .optimize = optimize });
    module.addImport("connect_zig_options", options.createModule());
    for (imports) |import| module.addImport(import.name, import.module);
    return module;
}

/// The modules a routed call runs (bench/call.zig), in ReleaseFast.
const Routed = struct {
    connect: *std.Build.Module,
    connect_colibri: *std.Build.Module,
    /// colibri's one module, which names its others (colibri decision 170).
    colibri: *std.Build.Module,
    /// stdx, whose `platform` holds the type of CPU features the route's context holds.
    stdx: *std.Build.Module,
};

/// `connect` and `connect_colibri` as the root build makes them, over copies of colibri's modules
/// in ReleaseFast. colibri in ReleaseSafe asks stdx with `.release = true`, as `add` does, so both
/// share one copy of stdx. The benchmark needs no Rotor.
fn routed_modules(b: *std.Build, copies: *Copies, stdx: *std.Build.Dependency, protobuf: *std.Build.Module, public_names: *std.Build.Module, target: std.Build.ResolvedTarget) Routed {
    const colibri = b.dependency("colibri", .{ .target = target, .release = true, .rotor = false });
    const colibri_module = release_fast(b, copies, colibri.module("colibri"));
    const stdx_module = release_fast(b, copies, stdx.module("stdx"));
    const connect = b.createModule(.{
        .root_source_file = b.path("src/connect/connect.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "protobuf", .module = protobuf },
            .{ .name = "stdx", .module = stdx_module },
            .{ .name = "public_names", .module = public_names },
        },
    });
    const connect_colibri = b.createModule(.{
        .root_source_file = b.path("src/connect_colibri/connect_colibri.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "connect", .module = connect },
            .{ .name = "protobuf", .module = protobuf },
            .{ .name = "colibri", .module = colibri_module },
            .{ .name = "stdx", .module = stdx_module },
            .{ .name = "public_names", .module = public_names },
        },
    });
    return .{ .connect = connect, .connect_colibri = connect_colibri, .colibri = colibri_module, .stdx = stdx_module };
}

/// Each module copied so far, by its original: a module two others import is copied once, as a
/// file may belong to one module of a compilation alone.
const Copies = std.AutoHashMapUnmanaged(*std.Build.Module, *std.Build.Module);

/// A copy of a dependency's `module` in ReleaseFast: its root, its target, its imports copied the
/// same way, and each object it links, which holds a vector kernel built for one CPU level. A
/// module with no mode of its own, such as an options module, is shared as it is. The original
/// stays as the dependency built it, since `zig build test -Drelease` shares that instance.
fn release_fast(b: *std.Build, copies: *Copies, module: *std.Build.Module) *std.Build.Module {
    if (module.optimize == null) return module;
    if (copies.get(module)) |copied| return copied;
    const copy = b.createModule(.{
        .root_source_file = module.root_source_file,
        .target = module.resolved_target,
        .optimize = optimize,
    });
    copies.put(b.allocator, module, copy) catch @panic("out of memory");
    for (module.import_table.keys(), module.import_table.values()) |name, imported| {
        copy.addImport(name, release_fast(b, copies, imported));
    }
    for (module.link_objects.items) |object| switch (object) {
        .other_step => |compile| copy.addObject(b.addObject(.{
            .name = compile.name,
            .root_module = release_fast(b, copies, compile.root_module),
            .use_llvm = compile.use_llvm,
        })),
        else => std.debug.panic("stdx's {s} links an object the benchmark cannot copy", .{@tagName(object)}),
    };
    return copy;
}
