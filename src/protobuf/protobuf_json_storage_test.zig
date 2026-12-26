//! The proof harness of a JSON decode with storage (decision 37 as amended): it gives the message
//! that a JSON decode with none gives, or the same refusal, on every input. The inputs:
//!
//! - The JSON of a message with each kind of repeated field: numbers, fixed numbers, strings, a
//!   list of flat messages, a list of messages that hold lists of their own, a map, and a chain
//!   of `Lazy` children.
//! - Each one cut short at every length, and with each bit of each octet flipped.
//! - Storage of each size from none to more than the message needs, aligned and not.
//! - A list element's field that the text names twice, which the stored decode refuses and
//!   a JSON decode with none takes, and a `Struct` that nests deeper than the binary decode follows.
//!
//! With space, each list is read into storage, and the call takes as much of it as a binary
//! decode takes for the binary of the same message. A `Lazy` field keeps its payload. A fuzz property
//! runs the check on any input.
const std = @import("std");
const testing = std.testing;
const fuzz_input = @import("stdx").testing.fuzz_input;
const proto = @import("protobuf.zig");
const support = @import("test_support.zig");
const Repeated = proto.Repeated;
const Lazy = proto.Lazy;

/// A flat message: its list takes one pass.
const Leaf = struct {
    name: []const u8 = "",
    id: u32 = 0,
    pub const FieldNumber = enum(u29) { name = 1, id = 2 };
    pub const protobuf: proto.Descriptor = .{ .full_name = "test.Leaf", .fields = &.{
        proto.field_of(FieldNumber.name, .string, .{}),
        proto.field_of(FieldNumber.id, .uint32, .{}),
    } };
};

const CountsEntry = struct {
    key: []const u8 = "",
    value: i64 = 0,
    pub const FieldNumber = enum(u29) { key = 1, value = 2 };
    pub const protobuf: proto.Descriptor = .{ .full_name = "test.Node.CountsEntry", .map_entry = true, .fields = &.{
        proto.field_of(FieldNumber.key, .string, .{}),
        proto.field_of(FieldNumber.value, .int64, .{}),
    } };
};

/// A message with each kind of repeated field, and a `Lazy` child of its own type.
const Node = struct {
    label: []const u8 = "",
    numbers: Repeated(i64, .int64) = .{},
    fixed: Repeated(u32, .fixed32) = .{},
    names: Repeated([]const u8, .string) = .{},
    leaves: Repeated(Leaf, .message) = .{},
    children: Repeated(Node, .message) = .{},
    counts: Repeated(CountsEntry, .message) = .{},
    next: Lazy(Node) = .{},
    pub const FieldNumber = enum(u29) { label = 1, numbers = 2, fixed = 3, names = 4, leaves = 5, children = 6, counts = 7, next = 8 };
    pub const protobuf: proto.Descriptor = .{ .full_name = "test.Node", .fields = &.{
        proto.field_of(FieldNumber.label, .string, .{}),
        proto.field_of(FieldNumber.numbers, .int64, .{}),
        proto.field_of(FieldNumber.fixed, .fixed32, .{}),
        proto.field_of(FieldNumber.names, .string, .{}),
        proto.field_of(FieldNumber.leaves, .message, .{}),
        proto.field_of(FieldNumber.children, .message, .{}),
        proto.field_of(FieldNumber.counts, .message, .{}),
        proto.field_of(FieldNumber.next, .message, .{}),
    } };
};

/// The most octets a text of the harness takes, the most its binary takes, and the most a
/// decoded message's encoding takes again: a text changed by one bit may decode to a longer one.
const text_len_max = 1024;
const binary_len_max = 1024;
const out_len_max = 2048;
/// Storage for the longest JSON token of the harness.
const token_len_max = 256;
/// The most octets a message's storage takes, and the alignment the harness's storage starts at.
const storage_len_max = 8192;
const storage_align = 16;
/// The storage sizes each text decodes with, beside none and space for every list: too little for
/// one list, and space for some lists. Each also starts one octet past an aligned address.
const storage_too_small = 8;
const storage_some_lists = 96;
const storage_lens = [_]usize{ 0, storage_too_small, storage_some_lists, storage_len_max - 1 };
const bits_per_octet = 8;

/// Numbers whose varints take two octets and more, and fixed numbers of each width of value.
const two_octets = 300;
const wide = 0x100_0000_0000;
const fixed_small = 7;
const fixed_wide = 0xdead_beef;

const numbers = [_]i64{ 0, 1, -1, two_octets, std.math.maxInt(i64), std.math.minInt(i64) };
const few_numbers = [_]i64{ 1, -1 };
const fixed = [_]u32{ fixed_small, fixed_wide };
const names = [_][]const u8{ "", "a", "données", "日本語" };
const few_names = [_][]const u8{ "a", "données" };
const leaves = [_]Leaf{ .{ .name = "one", .id = 1 }, .{}, .{ .name = "three", .id = two_octets } };
const counts = [_]CountsEntry{ .{ .key = "x", .value = -1 }, .{ .key = "y", .value = wide } };
const grandchildren = [_]Node{ .{ .label = "g", .numbers = .of(&few_numbers) }, .{ .names = .of(&few_names) } };
const children = [_]Node{ .{ .label = "c", .children = .of(&grandchildren), .leaves = .of(leaves[0..1]) }, .{}, .{ .counts = .of(&counts) } };
const tail: Node = .{ .label = "tail", .numbers = .of(&numbers) };
const middle: Node = .{ .label = "middle", .next = .of(&tail), .leaves = .of(&leaves) };

/// A node with every kind of repeated field and no `Lazy` child, whose storage a binary decode
/// takes alike.
const listed: Node = .{
    .label = "root",
    .numbers = .of(&numbers),
    .fixed = .of(&fixed),
    .names = .of(&names),
    .leaves = .of(&leaves),
    .children = .of(&children),
    .counts = .of(&counts),
};

/// A node with every kind of repeated field, and a chain of two `Lazy` children.
const full: Node = .{
    .label = "root",
    .numbers = .of(&numbers),
    .fixed = .of(&fixed),
    .names = .of(&names),
    .leaves = .of(&leaves),
    .children = .of(&children),
    .counts = .of(&counts),
    .next = .of(&middle),
};

/// What a decode gave: the binary encoding of its message, or its refusal.
const Outcome = union(enum) {
    message: []const u8,
    refusal: anyerror,
};

/// Decodes `text` with no storage, or with `storage` when it is set, and
/// encodes the message into `out` at once: it points into the decode's buffers.
fn outcome(comptime T: type, text: []const u8, storage: ?[]u8, out: []u8) Outcome {
    var binary: [binary_len_max]u8 = @splat(0);
    var tokens: [token_len_max]u8 = @splat(0);
    const decoded = if (storage) |space|
        support.decoder.decode(T, text, .{ .format = .json, .json = .{ .binary = &binary, .tokens = &tokens }, .storage = space, .storage_usage = null, .any_types = &.{} })
    else
        support.decoder.decode(T, text, .{ .format = .json, .json = .{ .binary = &binary, .tokens = &tokens }, .storage = null, .storage_usage = null, .any_types = &.{} });
    const message = decoded catch |failure| return .{ .refusal = failure };
    return .{ .message = support.encoder.encode(T, &message, out, .{ .format = .binary }) catch |failure| return .{ .refusal = failure } };
}

/// Decodes `text` with no storage, and with storage of each size, and
/// requires one outcome.
fn check(comptime T: type, text: []const u8) !void {
    var want_out: [out_len_max]u8 = @splat(0);
    const want = outcome(T, text, null, &want_out);
    var storage: [storage_len_max + 1]u8 align(storage_align) = @splat(0);
    for (storage_lens) |len| {
        for ([_]usize{ 0, 1 }) |offset| {
            var got_out: [out_len_max]u8 = @splat(0);
            const got = outcome(T, text, storage[offset..][0..len], &got_out);
            switch (want) {
                .refusal => |refusal| try testing.expectEqual(Outcome{ .refusal = refusal }, got),
                .message => |message| {
                    try testing.expect(got == .message);
                    try testing.expectEqualSlices(u8, message, got.message);
                },
            }
        }
    }
}

/// Each text cut short at every length, and with each bit of each octet flipped.
fn check_each_change(comptime T: type, text: []const u8) !void {
    try check(T, text);
    var changed: [text_len_max]u8 = @splat(0);
    for (0..text.len) |len| try check(T, text[0..len]);
    for (0..text.len) |index| {
        for (0..bits_per_octet) |bit| {
            @memcpy(changed[0..text.len], text);
            changed[index] ^= @as(u8, 1) << @intCast(bit);
            try check(T, changed[0..text.len]);
        }
    }
}

fn json_of(message: *const Node, buffer: []u8) ![]const u8 {
    return support.encoder.encode(Node, message, buffer, .{ .format = .json, .any_types = &.{} });
}

test "a JSON decode with storage gives the message or the refusal one with none gives" {
    var buffer: [text_len_max]u8 = @splat(0);
    try check_each_change(Node, try json_of(&full, &buffer));
    try check_each_change(Node, try json_of(&middle, &buffer));
    try check_each_change(Node, try json_of(&.{ .children = .of(&children) }, &buffer));
}

test "a JSON decode reads each list into storage, and takes what a binary decode takes" {
    var text_buffer: [text_len_max]u8 = @splat(0);
    const full_text = try json_of(&full, &text_buffer);
    var binary: [binary_len_max]u8 = @splat(0);
    var tokens: [token_len_max]u8 = @splat(0);
    var storage: [storage_len_max]u8 align(storage_align) = @splat(0);
    const node = try support.decoder.decode(Node, full_text, .{ .format = .json, .json = .{ .binary = &binary, .tokens = &tokens }, .storage = &storage, .storage_usage = null, .any_types = &.{} });
    try testing.expectEqual(numbers.len, node.numbers.items.len);
    try testing.expectEqual(fixed.len, node.fixed.items.len);
    try testing.expectEqual(names.len, node.names.items.len);
    try testing.expectEqual(leaves.len, node.leaves.items.len);
    try testing.expectEqual(children.len, node.children.items.len);
    try testing.expectEqual(counts.len, node.counts.items.len);
    // A `Lazy` field keeps its payload, as a decode with no storage keeps it.
    try testing.expect(node.next.present() and node.next.value == null);
    // The transcoder writes the binary `encode` writes, so both decodes fill the same octets.
    const text = try json_of(&listed, &text_buffer);
    var encoded_buffer: [binary_len_max]u8 = @splat(0);
    const encoded = try support.encoder.encode(Node, &listed, &encoded_buffer, .{ .format = .binary });
    var binary_storage: [storage_len_max]u8 align(storage_align) = @splat(0);
    var ample: proto.StorageUsage = .{};
    _ = try support.decoder.decode(Node, encoded, .{ .format = .binary, .storage = &binary_storage, .storage_usage = &ample });
    // One length past what the message takes, and the one after it.
    const past = 2;
    for (0..ample.octets + past) |len| {
        var want: proto.StorageUsage = .{};
        _ = try support.decoder.decode(Node, encoded, .{ .format = .binary, .storage = binary_storage[0..len], .storage_usage = &want });
        var got: proto.StorageUsage = .{};
        _ = try support.decoder.decode(Node, text, .{ .format = .json, .json = .{ .binary = &binary, .tokens = &tokens }, .storage = storage[0..len], .storage_usage = &got, .any_types = &.{} });
        try testing.expectEqual(want, got);
    }
}

/// A `Struct` of this many levels, each one a member named "a" whose value is the next level. The
/// transcoder follows two JSON values for each level, and the binary nests three messages for
/// each, `Value`, `Struct` and the map's entry, so the binary nests past `depth_max`. A decode
/// that followed each `Lazy` value would refuse it.
const struct_levels = 40;
const struct_open = "{\"a\":";

fn nested_struct(levels: usize, buffer: []u8) []const u8 {
    var len: usize = 0;
    for (0..levels) |_| {
        @memcpy(buffer[len..][0..struct_open.len], struct_open);
        len += struct_open.len;
    }
    buffer[len] = '1';
    len += 1;
    @memset(buffer[len..][0..levels], '}');
    return buffer[0 .. len + levels];
}

test "a message the stored decode refuses below its top is decoded as with no storage" {
    // A list element's `Lazy` field that the text names twice: a JSON decode with no storage leaves it
    // for the read of the element to refuse.
    const twice = "{\"children\":[{\"next\":{\"label\":\"a\"},\"next\":{\"label\":\"b\"}}]}";
    var binary: [binary_len_max]u8 = @splat(0);
    var tokens: [token_len_max]u8 = @splat(0);
    var storage: [storage_len_max]u8 align(storage_align) = @splat(0);
    _ = try support.decoder.decode(Node, twice, .{ .format = .json, .json = .{ .binary = &binary, .tokens = &tokens }, .storage = null, .storage_usage = null, .any_types = &.{} });
    _ = try support.decoder.decode(Node, twice, .{ .format = .json, .json = .{ .binary = &binary, .tokens = &tokens }, .storage = &storage, .storage_usage = null, .any_types = &.{} });
    // Encoding either message reads the element, which refuses its second `next` alike.
    try check(Node, twice);
    var usage: proto.StorageUsage = .{ .octets = 1, .short = true };
    _ = try support.decoder.decode(Node, twice, .{ .format = .json, .json = .{ .binary = &binary, .tokens = &tokens }, .storage = &storage, .storage_usage = &usage, .any_types = &.{} });
    try testing.expectEqual(proto.StorageUsage{}, usage);
}

test "a Struct deeper than the binary decode follows keeps its values as with no storage" {
    comptime std.debug.assert(struct_levels * 3 > proto.constants.limits.depth_max);
    var text_buffer: [text_len_max]u8 = @splat(0);
    const deep = nested_struct(struct_levels, &text_buffer);
    var want_out: [out_len_max]u8 = @splat(0);
    try testing.expect(outcome(proto.wkt.Struct, deep, null, &want_out) == .message);
    try check(proto.wkt.Struct, deep);
    var binary: [binary_len_max]u8 = @splat(0);
    var tokens: [token_len_max]u8 = @splat(0);
    var storage: [storage_len_max]u8 align(storage_align) = @splat(0);
    var usage: proto.StorageUsage = .{};
    _ = try support.decoder.decode(proto.wkt.Struct, deep, .{ .format = .json, .json = .{ .binary = &binary, .tokens = &tokens }, .storage = &storage, .storage_usage = &usage, .any_types = &.{} });
    // The top level's entry is in storage, and the value below it keeps its payload.
    try testing.expect(usage.octets > 0 and !usage.short);
}

fn fuzz_one(_: void, smith: *testing.Smith) anyerror!void {
    var input: [text_len_max]u8 = @splat(0);
    const len = smith.slice(&input);
    try check(Node, input[0..len]);
}

test "fuzz: a JSON decode with storage gives what one with none gives, on any input" {
    try testing.fuzz({}, fuzz_one, .{ .corpus = fuzz_input.slices(&.{
        "{\"numbers\":[\"1\",-1,300]}",
        "{\"leaves\":[{\"name\":\"one\",\"id\":1},{}]}",
        "{\"children\":[{\"children\":[{\"label\":\"g\"}]}]}",
        "{\"counts\":{\"x\":\"-1\"},\"next\":{\"next\":{\"label\":\"t\"}}}",
    }) });
}
