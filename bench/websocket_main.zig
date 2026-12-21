//! The WebSocket echoes' benchmark: one echo of the small and of the medium chat message on an
//! open bidirectional call of Connect over WebSocket, each with permessage-deflate off and on
//! (bench/websocket.zig). It prints the rows of bench/main.zig's table, in the same columns. An
//! echo's bytes are its B message's: the marker and the encoded message, before any compression.
//!
//! The small message holds 64 octets of text and the medium one 1 KiB, as in the load of
//! tools/websocket_bench_check.sh. The route compresses a message of `websocket_compress_len_min`
//! octets or more. So with deflate on, the small echo inflates the client's message and sends its
//! reply as it is. The medium echo inflates and compresses.
//!
//! It is a program apart from bench/main.zig and bench/call_main.zig. The compiler lays out and
//! inlines a program as a whole, and in one program with the routed calls the codec's own counts
//! moved: small binary encode took 9% more instructions with no change to the library
//! (docs/performance.md).
//!
//! `zig build bench` runs it after bench/call_main.zig, with the same flags:
//!
//! - `--quick` takes 3 short batches an echo instead of 11 long ones: a smoke test.
//! - `--write <dir>` writes nothing: bench/go and bench/rust make no WebSocket call.
//! - `--instructions` times nothing. Under callgrind it collects `instruction_iterations` echoes
//!   and dumps the count under "<message> <operation>", which tools/perf_check.sh reads.
//!
//! This is a program, not the library: it reads the clock through `init.io`.
const std = @import("std");
const websocket = @import("websocket.zig");
const measure = @import("measure.zig");
const constants = @import("constants.zig");
const platform = @import("stdx").platform;

comptime {
    // Zig 0.16's memset stores one octet at a time on Linux, so the program exports stdx's
    // vector memset in its place (stdx's decision 41 as amended).
    if (platform.memset_applies) @export(&platform.memset, .{ .name = "memset" });
}

const full: measure.Settings = .{ .runs = constants.full_runs, .batch_ns = constants.full_batch_ns };
const quick: measure.Settings = .{ .runs = constants.quick_runs, .batch_ns = constants.quick_batch_ns };

/// The echoes whose instructions `--instructions` counts, as bench/main.zig counts its runs.
pub const instruction_iterations = 16;
/// Bytes per MB, which MB/s counts in.
const bytes_per_megabyte = 1_000_000;

const Options = struct {
    settings: measure.Settings = full,
    instructions: bool = false,
};

/// One row of the table: a message, its text's octets, and the coding of its call.
const Operation = struct {
    message: []const u8,
    text_len: usize,
    coding: websocket.Coding,
};

const operations = [_]Operation{
    .{ .message = "small", .text_len = constants.websocket_small_text_len, .coding = .identity },
    .{ .message = "small", .text_len = constants.websocket_small_text_len, .coding = .deflate },
    .{ .message = "medium", .text_len = constants.websocket_medium_text_len, .coding = .identity },
    .{ .message = "medium", .text_len = constants.websocket_medium_text_len, .coding = .deflate },
};

/// All the program holds, which `main` allocates once before the first echo (decision 42).
const State = struct {
    shared: websocket.Shared,
    calls: [operations.len]websocket.Call,
    /// The medium message's text. The small message's is its start.
    text: [constants.websocket_medium_text_len]u8,
    output: [constants.output_len]u8 align(constants.buffer_align),
};

const Context = struct {
    io: std.Io,
    writer: *std.Io.Writer,
    options: Options,
};

pub fn main(init: std.process.Init) !void {
    // Not `create`, which fills all of State with the undefined pattern and so makes
    // each of its pages resident at the start (decision 48).
    const state_memory = init.arena.allocator().rawAlloc(@sizeOf(State), .of(State), @returnAddress()) orelse
        return error.OutOfMemory;
    const state: *State = @ptrCast(@alignCast(state_memory));
    const options = try parse(init.minimal.args);
    state.shared.init();
    websocket.fill_words(&state.text);
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &state.output);
    const writer = &stdout.interface;
    const context: Context = .{ .io = init.io, .writer = writer, .options = options };
    try writer.print("| message | operation | bytes | ns/op | MB/s |\n| --- | --- | ---: | ---: | ---: |\n", .{});
    for (operations, &state.calls) |operation, *call| {
        try call.prepare(&state.shared, state.text[0..operation.text_len], operation.coding);
        try run_echo(context, operation, call);
    }
    try writer.flush();
}

fn parse(args: std.process.Args) !Options {
    var options: Options = .{};
    var arguments = args.iterate();
    _ = arguments.skip();
    for (0..constants.arguments_max) |_| {
        const argument = arguments.next() orelse return options;
        if (std.mem.eql(u8, argument, "--quick")) {
            options.settings = quick;
        } else if (std.mem.eql(u8, argument, "--instructions")) {
            options.instructions = true;
        } else if (std.mem.eql(u8, argument, "--write")) {
            // tools/bench_check.sh passes the flag to each program of `zig build bench`.
            _ = arguments.next() orelse return error.MissingDirectory;
        } else {
            std.debug.print("usage: bench-websocket [--quick] [--instructions] [--write <dir>]\n", .{});
            return error.UnknownArgument;
        }
    }
    return error.TooManyArguments;
}

/// Times or counts the echoes of one operation. It and `count_instructions` stay out of line,
/// as bench/call_main.zig's `run_calls` does.
noinline fn run_echo(context: Context, operation: Operation, call: *websocket.Call) !void {
    const label = operation.coding.label();
    const runner = call.runner();
    if (context.options.instructions) return count_instructions(operation.message, label, runner);
    const ns = try measure.median_ns(context.io, context.options.settings, runner);
    const megabytes_per_second = @as(f64, @floatFromInt(call.bytes())) / ns * std.time.ns_per_s / bytes_per_megabyte;
    try context.writer.print("| {s} | {s} | {d} | {d:.1} | {d:.1} |\n", .{ operation.message, label, call.bytes(), ns, megabytes_per_second });
    try context.writer.flush();
}

/// Collects the instructions of `instruction_iterations` echoes, after one echo that warms them,
/// and dumps them under "<message> <operation>".
noinline fn count_instructions(name: []const u8, label: []const u8, runner: websocket.Runner) !void {
    try runner.run(1);
    const callgrind = std.valgrind.callgrind;
    callgrind.toggleCollect();
    try runner.run(instruction_iterations);
    callgrind.toggleCollect();
    var dump_label: [constants.label_len]u8 = @splat(0);
    _ = try std.fmt.bufPrint(dump_label[0 .. constants.label_len - 1], "{s} {s}", .{ name, label });
    callgrind.dumpStatsAt(@ptrCast(&dump_label));
}
