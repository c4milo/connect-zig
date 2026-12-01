//! fuzz-seeds: each entry of a fuzz property's corpus is written with `fuzz_input`, in the form
//! that `std.testing.Smith` reads (decision 54 as amended). A Smith reads the first four octets of
//! plain text as a slice's length, so it gives "Wikipedia" as "pedia", and "1500" as an empty
//! slice. A corpus of plain text gives its property none of its seeds as written, in `zig build
//! test` or as the fuzzer's start, and no test fails.
//!
//! The rule reads the text. A line that sets `.corpus` passes when it names `fuzz_input`. A line
//! that opens a list, `.corpus = &.{`, passes when each entry of the list is a call, which writes
//! its seed with `fuzz_input`. An entry that starts with a string literal, or that is a bare name,
//! holds a seed's plain text, and the rule refuses it. The rule refuses every other `.corpus`
//! line too, such as `.corpus = &texts`. A comment is no code.
const std = @import("std");
const pepegrillo = @import("pepegrillo");
const lint = pepegrillo.lint;
const report = lint.report;

/// The field of `std.testing.FuzzInputOptions` that holds a property's corpus.
const corpus_field = ".corpus = ";
/// The module that writes a corpus entry.
const writer_module = "fuzz_input";
/// What opens a list of entries after the field, and what starts its closing line.
const list_open = "&.{";
const list_close = "}";
/// What starts a comment line, and a string literal.
const comment_start = "//";
const string_start = "\"";
/// What ends an entry of a list.
const entry_end = ",";

/// The rule over the files of `scope`: a type with the `name` and `check` the driver dispatches to.
pub fn Rule(comptime scope: lint.Scope) type {
    return struct {
        pub const name = "fuzz-seeds";

        pub fn check(context: *report.Context, file: *const report.File) !void {
            if (!scope.applies(file.path)) return;
            var in_list = false;
            var lines: lint.LineIterator = .{ .source = file.source };
            while (lines.next()) |line| {
                const code = std.mem.trim(u8, line.text, " \t");
                if (std.mem.startsWith(u8, code, comment_start)) continue;
                const at = refused_at(code, &in_list) orelse continue;
                const indent_len = line.text.len - std.mem.trimStart(u8, line.text, " \t").len;
                try context.findings.add(file.path, line.number, indent_len + at + 1, name, "{s}{s}", .{
                    "a fuzz corpus entry is written with fuzz_input: std.testing.Smith reads the first ",
                    "four octets of plain text as a length (decision 54 as amended)",
                });
            }
        }
    };
}

/// Reads one line of code, trimmed and no comment, while `in_list` says whether a corpus's list
/// is open, which the call updates. Returns where in `code` a refused entry or field starts, or
/// null.
fn refused_at(code: []const u8, in_list: *bool) ?usize {
    if (in_list.*) {
        in_list.* = !std.mem.startsWith(u8, code, list_close);
        return if (in_list.* and plain_entry(code)) 0 else null;
    }
    const index = std.mem.indexOf(u8, code, corpus_field) orelse return null;
    if (std.mem.indexOf(u8, code, writer_module) != null) return null;
    if (std.mem.eql(u8, code[index + corpus_field.len ..], list_open)) {
        in_list.* = true;
        return null;
    }
    return index;
}

/// Whether an entry of a list holds a seed's plain text: a string literal, or a bare name.
fn plain_entry(code: []const u8) bool {
    if (std.mem.startsWith(u8, code, string_start)) return true;
    const entry = std.mem.trimEnd(u8, code, entry_end);
    if (entry.len == 0) return false;
    for (entry) |octet| {
        if (!std.ascii.isAlphanumeric(octet) and octet != '_') return false;
    }
    return true;
}

const testing = std.testing;

const tests: lint.Scope = .{ .extensions = &.{lint.paths.zig_extension}, .include_directories = &.{"src"} };

fn findings_of(source: [:0]const u8, path: []const u8) !usize {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const found = try lint.harness.run(arena_state.allocator(), Rule(tests), path, source);
    return found.len;
}

/// A test block around `body`, so the source parses as Zig.
fn in_test(comptime body: []const u8) [:0]const u8 {
    return "test {\n" ++ body ++ "}\n";
}

test "the fuzz-seeds rule refuses each corpus of plain text" {
    const refused = [_][:0]const u8{
        in_test("    try testing.fuzz({}, one, .{ .corpus = &.{ \"1500\", \"3S\" } });\n"),
        in_test("    try testing.fuzz({}, one, .{ .corpus = &texts });\n"),
        in_test("    try testing.fuzz({}, one, .{ .corpus = &.{\n        // A seed.\n        \"\\x0a\\x00\",\n    } });\n"),
        in_test("    try testing.fuzz({}, one, .{ .corpus = &.{\n        seed(.tree, \"a\"),\n        every_text,\n    } });\n"),
    };
    for (refused) |source| try testing.expectEqual(1, try findings_of(source, "src/connect/timeout.zig"));
}

test "the fuzz-seeds rule passes entries that fuzz_input writes, comments, and other files" {
    const passed = [_][:0]const u8{
        in_test("    try testing.fuzz({}, one, .{ .corpus = fuzz_input.slices(&.{ \"1500\", \"3S\" }) });\n"),
        in_test("    try testing.fuzz({}, one, .{ .corpus = fuzz_input.slices(&texts) });\n"),
        in_test("    try testing.fuzz({}, one, .{ .corpus = &.{\n        // \"plain\",\n        seed(.tree, \"a\"),\n" ++
            "        comptime (seed(.tree, \"\") ++ fuzz_input.value(1)),\n    } });\n    const after = \"text\";\n    _ = after;\n"),
        "// .corpus = &.{ \"1500\" }\n",
    };
    for (passed) |source| try testing.expectEqual(0, try findings_of(source, "src/connect/timeout.zig"));
    try testing.expectEqual(0, try findings_of(in_test("    try testing.fuzz({}, one, .{ .corpus = &texts });\n"), "tools/x.zig"));
}
