//! memset-export: each program that links stdx exports stdx's vector `memset` from its root file
//! (stdx's decision 41 as amended, and decision 52 as amended on 2026-12-21).
//!
//! Zig 0.16's `memset` stores one octet at a time on Linux, and it serves every `memset` of a
//! program. A library cannot export the vector one, since a second definition fails the link, so
//! each program root does. The rule reads the text: a file in its scope that declares
//! `pub fn main(` holds the export, `@export(&platform.memset, .{ .name = "memset" })`. The scope
//! leaves out the programs whose build links no stdx.
const std = @import("std");
const pepegrillo = @import("pepegrillo");
const lint = pepegrillo.lint;
const report = lint.report;

/// The declaration that makes a file a program root.
const main_start = "pub fn main(";
/// The name the export gives the symbol, which only the export spells.
const export_name = ".{ .name = \"memset\" }";

/// The rule over the files of `scope`: a type with the `name` and `check` the driver dispatches to.
pub fn Rule(comptime scope: lint.Scope) type {
    return struct {
        pub const name = "memset-export";

        pub fn check(context: *report.Context, file: *const report.File) !void {
            if (!scope.applies(file.path)) return;
            if (std.mem.indexOf(u8, file.source, export_name) != null) return;
            var lines: lint.LineIterator = .{ .source = file.source };
            while (lines.next()) |line| {
                if (!std.mem.startsWith(u8, line.text, main_start)) continue;
                try context.findings.add(file.path, line.number, 1, name, "{s}{s}", .{
                    "a program that links stdx exports its vector memset where `memset_applies` ",
                    "holds (stdx's decision 41 as amended, decision 52)",
                });
                return;
            }
        }
    };
}

const testing = std.testing;

const programs: lint.Scope = .{
    .extensions = &.{lint.paths.zig_extension},
    .include_directories = &.{"bench"},
    .exclude_paths = &.{"bench/costs.zig"},
};

fn findings_of(source: [:0]const u8, path: []const u8) !usize {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const found = try lint.harness.run(arena_state.allocator(), Rule(programs), path, source);
    return found.len;
}

test "the memset-export rule refuses a program root with no export" {
    const source = "const std = @import(\"std\");\n\npub fn main() void {}\n";
    try testing.expectEqual(1, try findings_of(source, "bench/main.zig"));
}

test "the memset-export rule passes a root with the export, a file with no main, and other files" {
    const exported =
        \\const platform = @import("stdx").platform;
        \\
        \\comptime {
        \\    if (platform.memset_applies) @export(&platform.memset, .{ .name = "memset" });
        \\}
        \\
        \\pub fn main() void {}
        \\
    ;
    try testing.expectEqual(0, try findings_of(exported, "bench/main.zig"));
    try testing.expectEqual(0, try findings_of("pub fn run() void {}\n", "bench/measure.zig"));
    try testing.expectEqual(0, try findings_of("pub fn main() void {}\n", "bench/costs.zig"));
    try testing.expectEqual(0, try findings_of("pub fn main() void {}\n", "tools/lint/main.zig"));
}
