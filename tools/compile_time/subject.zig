//! The program whose build `tools/compile_time_check.sh` times (decision 47). It holds the
//! generated code of the check's schema and validates one message of it, so the compiler reads,
//! types and unfolds each rule of the schema. What the program prints is no part of the check.
const std = @import("std");
const protovalidate = @import("protovalidate");
const schema = @import("schema");
const options = @import("options");
const platform = @import("stdx").platform;

comptime {
    // Zig 0.16's memset stores one octet at a time on Linux, so the program exports stdx's
    // vector memset in its place (stdx's decision 41 as amended).
    if (platform.memset_applies) @export(&platform.memset, .{ .name = "memset" });
}

/// The octets of the violations one message may give.
const report_len = 65_536;
const io_buffer_len = 256;

const State = struct {
    report_storage: [report_len]u8 align(@alignOf(protovalidate.Violation)),
    out_buffer: [io_buffer_len]u8,
};

pub fn main(init: std.process.Init) !void {
    // Not `create`, which fills all of State with the undefined pattern and so makes
    // each of its pages resident at the start (decision 48).
    const state_memory = init.arena.allocator().rawAlloc(@sizeOf(State), .of(State), @returnAddress()) orelse
        return error.OutOfMemory;
    const state: *State = @ptrCast(@alignCast(state_memory));
    var report: protovalidate.Report = .init(&state.report_storage);
    const message: schema.All = .{};
    protovalidate.validate(schema.All, &message, .{ .cpu_features = .detect() }, &report) catch |failure| switch (failure) {
        error.Invalid => {},
        else => return failure,
    };
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &state.out_buffer);
    // The build's number differs for each timed build, so the compiler builds each one.
    try stdout.interface.print("build {d}: {d} violations\n", .{ options.nonce, report.violations().len });
    try stdout.interface.flush();
}
