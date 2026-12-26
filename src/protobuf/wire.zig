//! The protobuf wire format: varints, zigzag, fixed-width numbers, tags and length-delimited
//! records, read through a bounds-checked `Reader` and written through a bounds-checked `Writer`
//! (https://protobuf.dev/programming-guides/encoding/). Every multi-byte fixed number is
//! little-endian ("Non-varint Numbers"), read and written byte by byte.
const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const group_bits = constants.protocol.varint_group_bits;
const continuation = constants.protocol.varint_continuation;
const payload_mask = constants.protocol.varint_payload_mask;

/// The six wire types of "Message Structure". 6 and 7 are not wire types.
pub const WireType = enum(u3) {
    varint = 0,
    i64 = 1,
    len = 2,
    start_group = 3,
    end_group = 4,
    i32 = 5,
    _,
};

/// What reading an encoded message can fail with. Each is a refusal of the input.
pub const Error = error{
    /// The input ended inside a field.
    Truncated,
    /// A varint ran past 10 bytes, or a tag past 5 ("Base 128 Varints", "Message Structure").
    VarintTooLong,
    /// The tag named wire type 6 or 7 ("Message Structure").
    InvalidWireType,
    /// The tag named field number 0, which no field has ("Field Numbers").
    InvalidFieldNumber,
    /// A length prefix named more bytes than the input holds.
    LengthTooLarge,
    /// An end-group tag did not match the open group, or arrived with none open.
    GroupMismatch,
    /// Messages or groups nested deeper than `constants.limits.depth_max`.
    DepthExceeded,
    /// A `string` field held bytes that are not UTF-8 (proto3 language guide, "Scalar Value Types").
    InvalidUtf8,
    /// A known field arrived with a wire type its kind cannot take.
    WireTypeMismatch,
    /// A singular message field arrived again and would merge into a message that already holds
    /// a `Repeated` view or a `Lazy` field from the first occurrence. The view names one span of
    /// bytes, so it cannot hold both occurrences' elements (docs/decisions.md entry 6).
    MergeUnsupported,
};

/// A field's tag: its number and its wire type ("Message Structure").
pub const Tag = struct {
    number: u32,
    wire_type: WireType,

    pub fn encode(tag: Tag) u64 {
        assert(tag.number != 0 and tag.number <= constants.protocol.field_number_max);
        return (@as(u64, tag.number) << constants.protocol.wire_type_bits) | @intFromEnum(tag.wire_type);
    }
};

/// Maps a signed number to an unsigned one so that small magnitudes stay short ("Signed Integers").
pub fn zigzag_encode(value: i64) u64 {
    return @bitCast((value << 1) ^ (value >> (@bitSizeOf(i64) - 1)));
}

pub fn zigzag_decode(value: u64) i64 {
    const shifted: i64 = @bitCast(value >> 1);
    const sign: i64 = -@as(i64, @intCast(value & 1));
    return shifted ^ sign;
}

/// The terms of `varint_len`'s division by 7: (bits * 9 + 64) / 64 equals ceil(bits / 7) for
/// each count of bits from 1 to 64, which a test checks.
const len_scale = 9;
const len_bias = 64;
const len_shift = 6;

/// The bytes a varint of `value` takes.
pub fn varint_len(value: u64) usize {
    const bits: usize = @bitSizeOf(u64) - @clz(value | 1);
    // ceil(bits / 7) for 1 to 64 bits, with a multiply-add and a shift in place of a division.
    const len = (bits * len_scale + len_bias) >> len_shift;
    assert(len >= 1 and len <= constants.protocol.varint_len_max);
    return len;
}

/// Reads an encoded message's bytes. Every read checks the bound first and returns
/// `error.Truncated` when the input ends early.
pub const Reader = struct {
    bytes: []const u8,
    position: usize = 0,

    pub fn at_end(reader: *const Reader) bool {
        assert(reader.position <= reader.bytes.len);
        return reader.position == reader.bytes.len;
    }

    pub inline fn varint(reader: *Reader) Error!u64 {
        return reader.varint_of(constants.protocol.varint_len_max);
    }

    /// A varint of at most `len_max` bytes. A varint of one or two bytes takes no call, so a
    /// shorter bound costs the common case nothing.
    inline fn varint_of(reader: *Reader, comptime len_max: usize) Error!u64 {
        // "Base 128 Varints": an octet with no continuation bit is the last of its varint. A first
        // octet without it is the whole varint, as most tags and short lengths are.
        if (reader.position < reader.bytes.len) {
            const first = reader.bytes[reader.position];
            if (first < continuation) {
                reader.position += 1;
                return first;
            }
            // Two octets, the second with no continuation bit: most lengths of a nested message.
            if (two_octets <= reader.bytes.len - reader.position) {
                const second = reader.bytes[reader.position + 1];
                if (second < continuation) {
                    reader.position += two_octets;
                    return @as(u64, first & payload_mask) | @as(u64, second) << group_bits;
                }
            }
        }
        return reader.varint_long(len_max);
    }

    /// A varint of two octets or more, or the refusal of one, out of line, so each inlined call
    /// keeps the one-octet path alone.
    noinline fn varint_long(reader: *Reader, comptime len_max: usize) Error!u64 {
        comptime assert(len_max >= two_octets and len_max <= constants.protocol.varint_len_max);
        var value: u64 = 0;
        for (0..len_max) |index| {
            if (reader.position == reader.bytes.len) return error.Truncated;
            const byte = reader.bytes[reader.position];
            reader.position += 1;
            // The tenth byte carries bit 63 alone; higher bits fall off the 64-bit value, as
            // "Base 128 Varints" decodes into a 64-bit integer.
            const shift: u6 = @intCast(index * group_bits);
            value |= @as(u64, byte & payload_mask) << shift;
            if (byte & continuation == 0) return value;
        }
        // "Base 128 Varints": a varint holds at most 10 bytes, and a tag at most 5.
        return error.VarintTooLong;
    }

    pub fn fixed32(reader: *Reader) Error!u32 {
        const octets = try reader.take(constants.protocol.fixed32_len);
        return std.mem.readInt(u32, octets[0..constants.protocol.fixed32_len], .little);
    }

    pub fn fixed64(reader: *Reader) Error!u64 {
        const octets = try reader.take(constants.protocol.fixed64_len);
        return std.mem.readInt(u64, octets[0..constants.protocol.fixed64_len], .little);
    }

    /// A length-delimited record's payload: a varint length, then that many bytes.
    pub fn length_delimited(reader: *Reader) Error![]const u8 {
        const len = try reader.varint();
        // "Length-Delimited Records": the length must fit in what remains.
        if (len > reader.bytes.len - reader.position) return error.LengthTooLarge;
        return reader.take(@intCast(len));
    }

    pub fn tag(reader: *Reader) Error!Tag {
        // "Message Structure": a tag is a uint32 varint, so it takes 5 bytes at most.
        const value = try reader.varint_of(constants.protocol.tag_len_max);
        const wire_type: WireType = @enumFromInt(@as(u3, @truncate(value)));
        // "Message Structure": wire types 6 and 7 are not defined.
        if (@intFromEnum(wire_type) > @intFromEnum(WireType.i32)) return error.InvalidWireType;
        const number = value >> constants.protocol.wire_type_bits;
        // "Field Numbers": 0 is not a valid field number, and numbers stop at 2^29 - 1.
        if (number == 0 or number > constants.protocol.field_number_max) return error.InvalidFieldNumber;
        return .{ .number = @intCast(number), .wire_type = wire_type };
    }

    pub fn take(reader: *Reader, len: usize) Error![]const u8 {
        if (len > reader.bytes.len - reader.position) return error.Truncated;
        const start = reader.position;
        reader.position += len;
        return reader.bytes[start..reader.position];
    }

    /// Skips the value of a field whose tag `skipped` was just read. A group is skipped to its
    /// matching end tag, following nested groups at most `depth_left` deep.
    pub fn skip(reader: *Reader, skipped: Tag, depth_left: u32) Error!void {
        switch (skipped.wire_type) {
            .varint => _ = try reader.varint(),
            .i64 => _ = try reader.take(constants.protocol.fixed64_len),
            .i32 => _ = try reader.take(constants.protocol.fixed32_len),
            .len => _ = try reader.length_delimited(),
            .start_group => try reader.skip_group(skipped.number, depth_left),
            // "Groups": an end tag with no group open is malformed.
            .end_group => return error.GroupMismatch,
            _ => return error.InvalidWireType,
        }
    }

    /// The fields of a group whose start tag was read, up to its end tag, which it reads too
    /// ("Groups"). The end tag's own octets are where it starts, whatever their encoding.
    pub fn group_payload(reader: *Reader, number: u32, depth_left: u32) Error![]const u8 {
        if (depth_left == 0) return error.DepthExceeded;
        const start = reader.position;
        // Each field takes at least one byte, so the input's length bounds the fields.
        for (0..reader.bytes.len - reader.position + 1) |_| {
            const before = reader.position;
            const inner = try reader.tag();
            if (inner.wire_type == .end_group) {
                if (inner.number != number) return error.GroupMismatch;
                return reader.bytes[start..before];
            }
            try reader.skip(inner, depth_left - 1);
        }
        return error.Truncated;
    }

    fn skip_group(reader: *Reader, number: u32, depth_left: u32) Error!void {
        if (depth_left == 0) return error.DepthExceeded;
        // Each field takes at least one byte, so the input's length bounds the fields.
        for (0..reader.bytes.len - reader.position + 1) |_| {
            const inner = try reader.tag();
            if (inner.wire_type == .end_group) {
                // "Groups": the end tag carries the group's own field number.
                if (inner.number != number) return error.GroupMismatch;
                return;
            }
            try reader.skip(inner, depth_left - 1);
        }
        return error.Truncated;
    }
};

/// Writes an encoded message into storage the caller owns. Every write checks the space first.
pub const Writer = struct {
    buffer: []u8,
    len: usize = 0,

    pub const WriteError = error{NoSpaceLeft};

    pub fn written(writer: *const Writer) []u8 {
        return writer.buffer[0..writer.len];
    }

    pub inline fn bytes(writer: *Writer, octets: []const u8) WriteError!void {
        const at = writer.len;
        if (octets.len > writer.buffer.len - at) return error.NoSpaceLeft;
        @memcpy(writer.buffer[at..][0..octets.len], octets);
        writer.len = at + octets.len;
    }

    pub inline fn byte(writer: *Writer, value: u8) WriteError!void {
        const at = writer.len;
        if (at == writer.buffer.len) return error.NoSpaceLeft;
        writer.buffer[at] = value;
        writer.len = at + 1;
    }

    /// Writes `value` as a varint, in exactly the octets it takes: a length written before octets
    /// already in place must not store past itself.
    pub inline fn varint(writer: *Writer, value: u64) WriteError!void {
        // The length is read once, before any octet is stored, and stored once after: an octet
        // stored through the buffer could be the length, so a read after it would wait for it.
        const at = writer.len;
        // "Base 128 Varints": a value below 2^7 is one octet with no continuation bit, as most
        // tags and short lengths are.
        if (value < continuation) {
            if (at == writer.buffer.len) return error.NoSpaceLeft;
            writer.buffer[at] = @intCast(value);
            writer.len = at + 1;
            return;
        }
        // Two octets hold a value below 2^14: most lengths, and the tags of fields 16 to 2047.
        if (value < 1 << (two_octets * group_bits)) {
            if (two_octets > writer.buffer.len - at) return error.NoSpaceLeft;
            writer.buffer[at..][0..two_octets].* = .{ @as(u8, @truncate(value)) | continuation, @intCast(value >> group_bits) };
            writer.len = at + two_octets;
            return;
        }
        // With space for the longest varint, the call returns the position past it in a register.
        if (constants.protocol.varint_len_max <= writer.buffer.len - at) {
            writer.len = varint_long(writer.buffer.ptr, at, value);
            return;
        }
        writer.len = try varint_near_end(writer.buffer, at, value);
    }

    /// Writes `value` as `varint` does, and three or four octets inline too: binary encode's
    /// samples, counts and ids take that many. The JSON transcoder keeps `varint`, whose callers
    /// the larger code kept from being inlined: tree's JSON decode took 3.58% more instructions.
    pub inline fn varint_wide(writer: *Writer, value: u64) WriteError!void {
        // One and two octets first, as `varint` writes them: tags and most lengths.
        if (value < 1 << (two_octets * group_bits)) return writer.varint(value);
        const at = writer.len;
        if (value < 1 << (four_octets * group_bits) and four_octets <= writer.buffer.len - at) {
            const octets = writer.buffer[at..][0..four_octets];
            octets[0] = @as(u8, @truncate(value)) | continuation;
            octets[1] = @as(u8, @truncate(value >> group_bits)) | continuation;
            const third: u8 = @truncate(value >> two_octets * group_bits);
            if (value < 1 << (three_octets * group_bits)) {
                octets[two_octets] = third;
                writer.len = at + three_octets;
                return;
            }
            octets[two_octets] = third | continuation;
            octets[three_octets] = @intCast(value >> three_octets * group_bits);
            writer.len = at + four_octets;
            return;
        }
        return writer.varint(value);
    }

    /// A varint of three octets or more, out of line: inlined at every call, it made the callers
    /// too large to inline in turn, and Small's encode took 21% more instructions. It takes the
    /// buffer and the position by value and returns the position past the varint: the writer's
    /// address, or an error union, would make each caller keep its length in memory.
    noinline fn varint_long(buffer: [*]u8, at: usize, value: u64) usize {
        const len = varint_len(value);
        write_groups(buffer[at..][0..len], value);
        return at + len;
    }

    /// A varint of three octets or more with less space than the longest varint takes.
    noinline fn varint_near_end(buffer: []u8, at: usize, value: u64) WriteError!usize {
        const len = varint_len(value);
        if (len > buffer.len - at) return error.NoSpaceLeft;
        write_groups(buffer[at..][0..len], value);
        return at + len;
    }

    /// A placeholder of `constants.limits.padded_length_len` octets for a length written once it
    /// is known, which the writer then shrinks to fit. It holds a padded zero, a valid varint.
    pub fn padded_varint(writer: *Writer) WriteError!usize {
        const at = writer.len;
        try writer.bytes(&padded_zero);
        return at;
    }

    pub inline fn fixed32(writer: *Writer, value: u32) WriteError!void {
        const len = constants.protocol.fixed32_len;
        const at = writer.len;
        if (len > writer.buffer.len - at) return error.NoSpaceLeft;
        std.mem.writeInt(u32, writer.buffer[at..][0..len], value, .little);
        writer.len = at + len;
    }

    pub inline fn fixed64(writer: *Writer, value: u64) WriteError!void {
        const len = constants.protocol.fixed64_len;
        const at = writer.len;
        if (len > writer.buffer.len - at) return error.NoSpaceLeft;
        std.mem.writeInt(u64, writer.buffer[at..][0..len], value, .little);
        writer.len = at + len;
    }

    pub fn tag(writer: *Writer, number: u32, wire_type: WireType) WriteError!void {
        try writer.varint((Tag{ .number = number, .wire_type = wire_type }).encode());
    }
};

/// The octets of the longest varint `Writer.varint` writes inline and `Reader.varint` reads inline.
const two_octets = 2;
/// The octets `Writer.varint_wide` writes inline beside them.
const three_octets = 3;
const four_octets = 4;

/// A padded varint of 0: every byte but the last carries the continuation bit alone.
const padded_zero: [constants.limits.padded_length_len]u8 = .{continuation} ** (constants.limits.padded_length_len - 1) ++ .{0};

comptime {
    assert(padded_zero.len == constants.limits.padded_length_len);
}

const testing = std.testing;

/// Writes `value` as 7-bit groups into all of `octets`, low group first, with the continuation
/// bit on every octet but the last ("Base 128 Varints"). `octets` holds every group of `value`.
fn write_groups(octets: []u8, value: u64) void {
    assert(octets.len != 0);
    var rest = value;
    for (octets[0 .. octets.len - 1]) |*octet| {
        octet.* = @as(u8, @truncate(rest)) | continuation;
        rest >>= group_bits;
    }
    octets[octets.len - 1] = @intCast(rest);
}

test "varints round-trip at each length boundary" {
    const values = [_]u64{ 0, 1, 127, 128, 16383, 16384, std.math.maxInt(u32), std.math.maxInt(u64) };
    const lens = [_]usize{ 1, 1, 1, 2, 2, 3, 5, 10 };
    for (values, lens) |value, len| {
        var buffer: [10]u8 = undefined;
        var writer: Writer = .{ .buffer = &buffer };
        try writer.varint(value);
        try testing.expectEqual(len, writer.len);
        var reader: Reader = .{ .bytes = writer.written() };
        try testing.expectEqual(value, try reader.varint());
        try testing.expect(reader.at_end());
    }
}

test "a varint's length is its significant bits over 7, rounded up, for each count of bits" {
    for (1..@bitSizeOf(u64) + 1) |bits| {
        const value = @as(u64, 1) << @intCast(bits - 1);
        try testing.expectEqual(try std.math.divCeil(usize, bits, group_bits), varint_len(value));
        try testing.expectEqual(try std.math.divCeil(usize, bits, group_bits), varint_len(value | (value - 1)));
    }
}

test "a varint of 11 bytes is refused, and a short one is truncated" {
    var reader: Reader = .{ .bytes = &([_]u8{0xff} ** 10 ++ [_]u8{0x01}) };
    try testing.expectError(error.VarintTooLong, reader.varint());
    var short: Reader = .{ .bytes = &.{ 0x80, 0x80 } };
    try testing.expectError(error.Truncated, short.varint());
}

test "the spec's example: 150 is 96 01, and a padded varint reads the same value" {
    var reader: Reader = .{ .bytes = &.{ 0x96, 0x01 } };
    try testing.expectEqual(@as(u64, 150), try reader.varint());
    // "Base 128 Varints": a parser accepts a varint padded with continuation groups.
    var padded: Reader = .{ .bytes = &.{ 0x96, 0x81, 0x80, 0x80, 0x00 } };
    try testing.expectEqual(@as(u64, 150), try padded.varint());
}

test "zigzag maps -1 to 1 and 1 to 2, and round-trips the extremes" {
    try testing.expectEqual(@as(u64, 1), zigzag_encode(-1));
    try testing.expectEqual(@as(u64, 2), zigzag_encode(1));
    for ([_]i64{ 0, -1, 1, std.math.minInt(i64), std.math.maxInt(i64) }) |value| {
        try testing.expectEqual(value, zigzag_decode(zigzag_encode(value)));
    }
}

test "tags refuse field number 0 and wire types 6 and 7" {
    var zero: Reader = .{ .bytes = &.{0x00} };
    try testing.expectError(error.InvalidFieldNumber, zero.tag());
    var six: Reader = .{ .bytes = &.{0x0e} };
    try testing.expectError(error.InvalidWireType, six.tag());
    var good: Reader = .{ .bytes = &.{0x08} };
    try testing.expectEqual(Tag{ .number = 1, .wire_type = .varint }, try good.tag());
}

test "a tag of 5 bytes is read, and one of 6 is refused though its value is small" {
    // Field 1's varint tag, 8, padded with continuation bytes to 5 and to 6 bytes.
    var five: Reader = .{ .bytes = &.{ 0x88, 0x80, 0x80, 0x80, 0x00 } };
    try testing.expectEqual(Tag{ .number = 1, .wire_type = .varint }, try five.tag());
    var six: Reader = .{ .bytes = &.{ 0x88, 0x80, 0x80, 0x80, 0x80, 0x00 } };
    try testing.expectError(error.VarintTooLong, six.tag());
    // The largest field number's tag takes 5 bytes.
    var largest: Reader = .{ .bytes = &.{ 0xf8, 0xff, 0xff, 0xff, 0x0f } };
    try testing.expectEqual(constants.protocol.field_number_max, (try largest.tag()).number);
}

test "a group is skipped to its end tag, and a mismatched or too deep group is refused" {
    // Field 1 group { field 2 varint 5 } end group 1, then field 3 varint 1.
    var reader: Reader = .{ .bytes = &.{ 0x0b, 0x10, 0x05, 0x0c, 0x18, 0x01 } };
    try reader.skip(try reader.tag(), constants.limits.depth_max);
    try testing.expectEqual(Tag{ .number = 3, .wire_type = .varint }, try reader.tag());
    var mismatched: Reader = .{ .bytes = &.{ 0x0b, 0x14 } };
    try testing.expectError(error.GroupMismatch, mismatched.skip(try mismatched.tag(), 4));
    var nested: Reader = .{ .bytes = &.{ 0x0b, 0x0b, 0x0c, 0x0c } };
    try testing.expectError(error.DepthExceeded, nested.skip(try nested.tag(), 1));
}

test "a length prefix past the input is refused, and writes past the buffer fail" {
    var reader: Reader = .{ .bytes = &.{ 0x05, 0x01 } };
    try testing.expectError(error.LengthTooLarge, reader.length_delimited());
    var buffer: [1]u8 = undefined;
    var writer: Writer = .{ .buffer = &buffer };
    try testing.expectError(error.NoSpaceLeft, writer.fixed32(1));
}

test "a fixed-width value fits the space left exactly, and fails with one octet less" {
    const used = 1;
    inline for (.{ constants.protocol.fixed32_len, constants.protocol.fixed64_len }) |len| {
        // One octet is taken first, so the space left is the buffer less that octet.
        var exact: [used + len]u8 = undefined;
        var short: [used + len - 1]u8 = undefined;
        for ([_][]u8{ &exact, &short }, [_]bool{ true, false }) |buffer, fits| {
            var writer: Writer = .{ .buffer = buffer };
            try writer.byte(0);
            const result = if (len == constants.protocol.fixed32_len) writer.fixed32(1) else writer.fixed64(1);
            if (fits) {
                try result;
                try testing.expectEqual(buffer.len, writer.len);
            } else {
                try testing.expectError(error.NoSpaceLeft, result);
                try testing.expectEqual(used, writer.len);
            }
        }
    }
}
