//! A probe of the branch claude/u64-count-probe alone, not for main. Under
//! `valgrind --tool=callgrind --collect-atstart=no` it counts stdx's `utf8.is_valid` over one text
//! at each of 32 offsets from a 64-octet line, and dumps each count under "<text> <len> <offset>".
//! Before each count it holds the verdict to std's on the text, and on the text with a fault at
//! each of its first and last 40 octets.

const std = @import("std");
const stdx = @import("stdx");
const utf8 = stdx.unicode.utf8;
const platform = stdx.platform;

const iterations = 16;
const offsets = 32;
const lens = [_]usize{ 1020, 1024, 1026, 1104 };
const fault_reach = 40;
const label_len = 64;

const Text = enum { ascii, two_octets };

const ascii_pattern = "the quick brown fox jumps over the lazy dog ";
// Six octets, so a text whose length is a multiple of six ends between characters.
const two_octets_pattern = "caf\xc3\xa9 ";

var storage: [2048 + 64]u8 align(64) = undefined;

pub fn main(init: std.process.Init) !void {
    _ = init;
    const features: platform.CpuFeatures = .target();
    const callgrind = std.valgrind.callgrind;
    for (std.enums.values(Text)) |text| {
        const pattern: []const u8 = switch (text) {
            .ascii => ascii_pattern,
            .two_octets => two_octets_pattern,
        };
        for (lens) |len| {
            if (text == .two_octets and len % two_octets_pattern.len != 0) continue;
            for (0..offsets) |offset| {
                const octets = storage[offset..][0..len];
                for (octets, 0..) |*octet, index| octet.* = pattern[index % pattern.len];
                try check(octets, features, text, offset);
                callgrind.toggleCollect();
                for (0..iterations) |_| std.mem.doNotOptimizeAway(utf8.is_valid(octets, features));
                callgrind.toggleCollect();
                var label: [label_len]u8 = @splat(0);
                _ = try std.fmt.bufPrint(label[0 .. label_len - 1], "{s} {d} {d}", .{ @tagName(text), len, offset });
                callgrind.dumpStatsAt(@ptrCast(&label));
            }
        }
    }
}

/// Holds the verdict on `octets` to std's, as they are and with 0xff or 0xc3 in place of each of
/// the first and the last `fault_reach` octets.
fn check(octets: []u8, features: platform.CpuFeatures, text: Text, offset: usize) !void {
    try check_one(octets, features, text, offset, null);
    for (0..octets.len) |index| {
        if (index >= fault_reach and index < octets.len - fault_reach) continue;
        const kept = octets[index];
        for ([_]u8{ 0xff, 0xc3 }) |fault| {
            octets[index] = fault;
            try check_one(octets, features, text, offset, index);
        }
        octets[index] = kept;
    }
}

fn check_one(octets: []const u8, features: platform.CpuFeatures, text: Text, offset: usize, fault: ?usize) !void {
    const expected = std.unicode.utf8ValidateSlice(octets);
    const got = utf8.is_valid(octets, features);
    if (got == expected) return;
    std.debug.print("verdict {} where std says {}: {s} {d} at offset {d}, fault at {?d}\n", .{ got, expected, @tagName(text), octets.len, offset, fault });
    return error.Verdict;
}
