//! fuzz_input: the entries of a fuzz property's corpus, written in the form that
//! `std.testing.Smith` reads (decision 54 as amended). `zig build test` runs a property over each
//! entry, and Zig's fuzzer takes each one as a seed, and both read it through a Smith. A Smith
//! reads a slice as its length in four octets, little-endian, and then that many octets, cut at
//! the end of the input. It reads a value as eight octets, little-endian. So it reads the first
//! four octets of plain text as a length, which for text passes the end: "Wikipedia" reads as
//! "pedia", and "1500" as an empty slice. Test-only.
const std = @import("std");

/// Octets of a slice's length in a fuzz input (`std.testing.Smith.sliceWeightedWithHash`).
const slice_len_len = @sizeOf(u32);
/// Octets of a value in a fuzz input (`std.testing.Smith.valueWeightedWithHashInner`).
const value_len = @sizeOf(u64);

/// The input that `smith.slice` reads as `octets`.
pub fn slice(comptime octets: []const u8) *const [slice_len_len + octets.len]u8 {
    return comptime input: {
        std.debug.assert(octets.len <= std.math.maxInt(u32));
        const entry = std.mem.toBytes(std.mem.nativeToLittle(u32, octets.len)) ++ octets[0..octets.len].*;
        break :input &entry;
    };
}

/// The input that `smith.value`, `smith.index` and `smith.valueRangeAtMost` of an unsigned
/// integer read as `number`. `smith.value` of an enum reads it as the tag whose value is
/// `number`.
pub fn value(comptime number: u64) *const [value_len]u8 {
    return comptime input: {
        const entry = std.mem.toBytes(std.mem.nativeToLittle(u64, number));
        break :input &entry;
    };
}

/// The corpus of a property whose first read is a slice: for each of `texts`, the input that
/// `smith.slice` reads as that text.
pub fn slices(comptime texts: []const []const u8) *const [texts.len][]const u8 {
    return comptime input: {
        var entries: [texts.len][]const u8 = @splat("");
        for (texts, &entries) |text, *entry| entry.* = slice(text);
        const fixed = entries;
        break :input &fixed;
    };
}

const testing = std.testing;

test "the root exports the names a test calls" {
    try @import("public_names").expect(@This(), &.{ "slice", "value", "slices" });
}

test "a Smith reads a slice's entry as its octets, and plain text without its first four" {
    var buffer: [16]u8 = undefined;
    var prefixed: testing.Smith = .{ .in = slice("1500") };
    try testing.expectEqualStrings("1500", buffer[0..prefixed.slice(&buffer)]);
    var plain: testing.Smith = .{ .in = "Wikipedia" };
    try testing.expectEqualStrings("pedia", buffer[0..plain.slice(&buffer)]);
    var short: testing.Smith = .{ .in = "1500" };
    try testing.expectEqual(@as(u32, 0), short.slice(&buffer));
    // An empty text is an entry of its length alone.
    var empty: testing.Smith = .{ .in = slice("") };
    try testing.expectEqual(@as(u32, 0), empty.slice(&buffer));
    try testing.expectEqual(@as(usize, slice_len_len), slice("").len);
}

test "a Smith reads values and slices in the order an entry joins them" {
    const Pick = enum { first, second, third };
    var buffer: [16]u8 = undefined;
    var smith: testing.Smith = .{ .in = value(@intFromEnum(Pick.third)) ++ slice("ab") ++ value(300) };
    try testing.expectEqual(Pick.third, smith.value(Pick));
    try testing.expectEqualStrings("ab", buffer[0..smith.slice(&buffer)]);
    try testing.expectEqual(@as(usize, 300), smith.index(1000));
    // The entry is spent: each read after it gives its least value.
    try testing.expectEqual(Pick.first, smith.value(Pick));
}

test "slices gives an entry for each text, in order" {
    const entries = slices(&.{ "a", "bcd" });
    var buffer: [16]u8 = undefined;
    for (entries, [_][]const u8{ "a", "bcd" }) |entry, text| {
        var smith: testing.Smith = .{ .in = entry };
        try testing.expectEqualStrings(text, buffer[0..smith.slice(&buffer)]);
    }
}
