//! A round trip of a message of every field kind, on any input. A decode that takes the input
//! gives a message whose encoding decodes to a message with the same encoding, and
//! `encoded_len` gives that length. A decode with `.storage` refuses each input the decode with
//! none refuses, with the same error (decision 37). The fuzz property takes any input, and a test
//! takes a message of every kind cut at each length and with each bit flipped.
const std = @import("std");
const testing = std.testing;
const fuzz_input = @import("stdx").testing.fuzz_input;
const proto = @import("protobuf.zig");
const support = @import("test_support.zig");
const protobuf_test = @import("protobuf_test.zig");
const All = protobuf_test.All;
const Inner = protobuf_test.Inner;
const Node = protobuf_test.Node;

/// The longest input a check decodes.
const input_len_max = 1024;
/// Storage for an input's encoding, four times `input_len_max`. An unpacked field writes a tag for
/// each element of a packed record, and a closed enum's unknown numbers go out as a record each,
/// so an encoding can take more than twice the octets of its input.
const output_len_max = 4096;
/// Storage for the elements a decode with `.storage` reads, eight times `input_len_max`.
const storage_len_max = 8192;
const storage_align = 16;
const bits_per_octet = @bitSizeOf(u8);

/// A closed enum: a number it does not name goes to the unknown fields (editions, "enum_type").
const Size = enum(i32) {
    unspecified = 0,
    small = 1,
    large = 2,
    _,
    pub const protobuf: proto.EnumDescriptor = .{ .full_name = "test.Size", .closed = true, .values = &.{
        .{ .name = "SIZE_UNSPECIFIED", .number = @intFromEnum(@This().unspecified) },
        .{ .name = "SMALL", .number = @intFromEnum(@This().small) },
        .{ .name = "LARGE", .number = @intFromEnum(@This().large) },
    } };
};

/// An `All`, a list of them, and each kind `All` lacks: sint64, fixed32, sfixed64, a closed enum
/// and a list of it, a group and a list of groups, an unchecked string, lists of floats, sint64s
/// and bools, and the unknown fields.
const Every = struct {
    all: ?All = null,
    sint64_field: i64 = 0,
    fixed32_field: u32 = 0,
    sfixed64_field: i64 = 0,
    size: ?Size = null,
    sizes: proto.Repeated(Size, .@"enum") = .{},
    item: ?Inner = null,
    items: proto.Repeated(Inner, .group) = .{},
    raw: []const u8 = "",
    floats: proto.Repeated(f32, .float) = .{},
    sint64s: proto.Repeated(i64, .sint64) = .{},
    bools: proto.Repeated(bool, .bool) = .{},
    alls: proto.Repeated(All, .message) = .{},
    _unknown: proto.Unknown = .{},
    pub const FieldNumber = enum(u29) { all = 1, sint64_field = 2, fixed32_field = 3, sfixed64_field = 4, size = 5, sizes = 6, item = 7, items = 8, raw = 9, floats = 10, sint64s = 11, bools = 12, alls = 13 };
    pub const protobuf: proto.Descriptor = .{ .full_name = "test.Every", .fields = &.{
        proto.field_of(FieldNumber.all, .message, .{}),
        proto.field_of(FieldNumber.sint64_field, .sint64, .{}),
        proto.field_of(FieldNumber.fixed32_field, .fixed32, .{}),
        proto.field_of(FieldNumber.sfixed64_field, .sfixed64, .{}),
        proto.field_of(FieldNumber.size, .@"enum", .{}),
        proto.field_of(FieldNumber.sizes, .@"enum", .{}),
        proto.field_of(FieldNumber.item, .group, .{}),
        proto.field_of(FieldNumber.items, .group, .{}),
        proto.field_of(FieldNumber.raw, .unvalidated_string, .{}),
        proto.field_of(FieldNumber.floats, .float, .{}),
        proto.field_of(FieldNumber.sint64s, .sint64, .{}),
        proto.field_of(FieldNumber.bools, .bool, .{}),
        proto.field_of(FieldNumber.alls, .message, .{}),
    } };
};

/// `size` 9, a number the closed enum does not name.
const unknown_size = "\x28\x09";
/// Field 99 as a varint, field 98 as a group that holds field 1, and field 97 as two octets:
/// numbers `Every` does not name.
const unknown_varint = "\x98\x06\x01";
const unknown_group = "\x93\x06\x08\x02\x94\x06";
const unknown_octets = "\x8a\x06\x02ab";
/// `sizes` packed, with 7 among its numbers, and the record 7 goes back out in: a varint of
/// `sizes` alone.
const sizes_with_unknown = "\x32\x03\x01\x07\x02";
const sizes_unknown_record = "\x30\x07";
/// Records no field of `Every` keeps.
const unknown_records = unknown_size ++ unknown_varint ++ unknown_group ++ unknown_octets ++ sizes_with_unknown;

/// Requires a decode of `input` to round-trip, as the file's header says.
fn check(input: []const u8) !void {
    var storage: [storage_len_max]u8 align(storage_align) = @splat(0);
    const views = support.decoder.decode(Every, input, .{ .format = .binary, .storage = null, .storage_usage = null });
    const stored = support.decoder.decode(Every, input, .{ .format = .binary, .storage = &storage, .storage_usage = null });
    const message = views catch |refusal| return testing.expectError(refusal, stored);
    _ = try stored;
    var first: [output_len_max]u8 = @splat(0);
    const encoded = try support.encoder.encode(Every, &message, &first, .{ .format = .binary });
    try testing.expectEqual(encoded.len, try proto.encoded_len(Every, &message));
    const again = try support.decoder.decode(Every, encoded, .{ .format = .binary, .storage = null, .storage_usage = null });
    var second: [output_len_max]u8 = @splat(0);
    try testing.expectEqualSlices(u8, encoded, try support.encoder.encode(Every, &again, &second, .{ .format = .binary }));
}

/// The encoding of `every`, with the unknown records after it.
fn with_unknown_records(every: *const Every, buffer: []u8) ![]const u8 {
    const known = try support.encoder.encode(Every, every, buffer, .{ .format = .binary });
    if (buffer.len - known.len < unknown_records.len) return error.NoSpace;
    @memcpy(buffer[known.len..][0..unknown_records.len], unknown_records);
    return buffer[0 .. known.len + unknown_records.len];
}

test "a message of every kind round-trips, whole, cut at each length, and with each bit flipped" {
    // A value in each field of `Every` and of its `All`.
    const node: Node = .{ .value = -1, .next = .of(&.{ .value = 2 }) };
    const all: All = .{
        .int32_field = -5,
        .uint64_field = std.math.maxInt(u64),
        .sint32_field = -300,
        .fixed64_field = 0x0102030405060708,
        .sfixed32_field = -2,
        .float_field = 1.5,
        .double_field = -0.25,
        .bool_field = true,
        .string_field = "héllo",
        .bytes_field = &.{ 0, 255 },
        .color = .green,
        .optional_int = 0,
        .inner = .{ .a = 7, .tags = .of(&.{ "x", "y" }) },
        .numbers = .of(&.{ 1, -1, 300 }),
        .unpacked = .of(&.{ 4, 5 }),
        .inners = .of(&.{ .{ .a = 1 }, .{ .a = 2 } }),
        .counts = .of(&.{ .{ .key = "k", .value = 1 }, .{ .key = "j", .value = 9 } }),
        .choice = .{ .sub = .{ .a = 3 } },
        .node = .of(&node),
    };
    const every: Every = .{
        .all = all,
        .sint64_field = std.math.minInt(i64),
        .fixed32_field = std.math.maxInt(u32),
        .sfixed64_field = -7,
        .size = .large,
        .sizes = .of(&.{ .small, .large }),
        .item = .{ .a = 4, .tags = .of(&.{"g"}) },
        .items = .of(&.{ .{ .a = 5 }, .{ .tags = .of(&.{"h"}) } }),
        .raw = "\xff raw",
        .floats = .of(&.{ -0.0, 2.5 }),
        .sint64s = .of(&.{ -1, 1, std.math.maxInt(i64) }),
        .bools = .of(&.{ true, false }),
        .alls = .of(&.{ .{ .int32_field = 1 }, .{ .choice = .{ .name = "n" } } }),
    };
    var space: [output_len_max]u8 = @splat(0);
    const bytes = try with_unknown_records(&every, &space);
    try testing.expect(bytes.len <= input_len_max);
    for (0..bytes.len + 1) |len| try check(bytes[0..len]);
    var input: [input_len_max]u8 = @splat(0);
    for (0..bytes.len * bits_per_octet) |bit| {
        @memcpy(input[0..bytes.len], bytes);
        input[bit / bits_per_octet] ^= @as(u8, 1) << @intCast(bit % bits_per_octet);
        try check(input[0..bytes.len]);
    }
}

test "the unknown records go back out, and the closed enum's unknown numbers with them" {
    const message = try support.decoder.decode(Every, unknown_records, .{ .format = .binary, .storage = null, .storage_usage = null });
    try testing.expectEqual(@as(?Size, null), message.size);
    var sizes = message.sizes.iterator();
    try testing.expectEqual(Size.small, (try sizes.next()).?);
    try testing.expectEqual(Size.large, (try sizes.next()).?);
    try testing.expectEqual(@as(?Size, null), try sizes.next());
    var out: [output_len_max]u8 = @splat(0);
    const encoded = try support.encoder.encode(Every, &message, &out, .{ .format = .binary });
    for ([_][]const u8{ unknown_size, unknown_varint, unknown_group, unknown_octets, sizes_unknown_record }) |record| {
        try testing.expect(std.mem.indexOf(u8, encoded, record) != null);
    }
    try check(unknown_records);
}

fn fuzz_one(_: void, smith: *testing.Smith) anyerror!void {
    var input: [input_len_max]u8 = @splat(0);
    const len = smith.slice(&input);
    try check(input[0..len]);
}

test "fuzz: a message of every kind round-trips, on any input" {
    try testing.fuzz({}, fuzz_one, .{
        .corpus = fuzz_input.slices(&.{
            unknown_records,
            // An empty packed record of the closed enum's list, which once failed to encode.
            "\x32\x00",
            "\x0a\x00",
            "\x3b\x08\x05\x12\x01g\x3c",
            "\x0a\x06\x72\x04\x0a\x02\x08\x01",
            "\x52\x08\x00\x00\x00\x80\x00\x00\x20\x40\x5a\x04\x01\x02\xfe\x01",
            "\x6a\x03\x08\x96\x01\x6a\x00\x0a\x02\x08\x01",
        }),
    });
}
