//! The protobuf module's named limits and the values the encoding fixes. Every bound a loop or a
//! recursion in this module obeys is named here (TigerStyle, docs/decisions.md entry 4).
const std = @import("std");

/// The protobuf encoding's own values (https://protobuf.dev/programming-guides/encoding/).
pub const protocol = struct {
    /// A varint holds at most 64 bits in 7-bit groups, so at most 10 bytes ("Base 128 Varints").
    pub const varint_len_max = 10;
    /// The largest field number: 2^29 - 1 ("Field Numbers", language guide).
    pub const field_number_max: u32 = (1 << 29) - 1;
    /// Field numbers 19000 to 19999 are reserved for the implementation ("Field Numbers").
    pub const reserved_number_first: u32 = 19_000;
    pub const reserved_number_last: u32 = 19_999;
    /// The low three bits of a tag hold the wire type ("Message Structure").
    pub const wire_type_bits = 3;
    /// A tag is a uint32 varint, so it takes at most 5 bytes: protobuf's parsers refuse a longer
    /// one even when its value is small (the conformance suite's "BadTag_OverlongVarint").
    pub const tag_len_max = 5;
    /// A fixed32 field is 4 bytes and a fixed64 field 8 bytes, little-endian ("Non-varint Numbers").
    pub const fixed32_len = 4;
    pub const fixed64_len = 8;
    /// A varint carries 7 bits in each byte, least significant group first; the high bit says
    /// another byte follows ("Base 128 Varints").
    pub const varint_group_bits = 7;
    pub const varint_continuation: u8 = 0x80;
    pub const varint_payload_mask: u8 = 0x7f;
};

/// The bounds this module chose.
pub const limits = struct {
    /// The deepest nesting of messages and groups `decode` follows. The reference implementations
    /// use 100 as their default recursion limit, and the conformance suite expects it.
    pub const depth_max = 100;
    /// The most bytes one encoded message may hold: 2 GiB - 1, the encoding's own limit
    /// ("Size Limitations").
    pub const message_len_max: usize = (1 << 31) - 1;
    /// The most fields a generated message names. A loop over a descriptor's fields is bounded
    /// by its length, which is checked against this at comptime.
    pub const fields_max = 4096;
    /// The most elements an iterator over a `Repeated` field yields. An element takes at least
    /// one byte, so a message of `message_len_max` bytes holds no more.
    pub const elements_max: usize = message_len_max;
    /// The backward branches the compiler may take for each field of a message where it
    /// compares the field's names at compile time: more than the octets of a field's two names.
    /// Zig's default is 1000 for a whole evaluation, which a message of about 40 fields
    /// passes; protobuf's own test messages hold about 150.
    pub const eval_branches_per_field = 512;
    /// The backward branches such an evaluation may take beside its fields: Zig's default.
    pub const eval_branches_base = 1000;
    /// The backward branches the compiler may take in a function that calls `Decoder.decode` or
    /// `Encoder.encode`, where it checks each call's options at compile time. Zig counts them
    /// against one limit for the function, and each distinct set of options takes about 150:
    /// the default stops a function at its seventh. This allows more than 600.
    pub const eval_branches_options = 100_000;
    /// The octets `encode` sets aside for a nested message's length before it writes the
    /// message: 2 hold any length below 2^14, which most children have. A child whose length
    /// takes another count of octets moves once, when its length is known. A flat child, with
    /// no message and no repeated field, is measured first instead, and never moves.
    pub const child_length_guess_len = 2;
    /// The octets a short child moves as one chunk when the buffer holds that many past it: one
    /// AVX2 register, two SSE ones. A store past the child's end lands in space no one has written
    /// yet. 32 moved Medium's 40-octet addresses with no call; 64 saved 1% more there
    /// (`tools/perf_check.sh`, 2026-11-09).
    pub const child_move_chunk_len = 32;
    /// The longest field name the JSON transcoder compares octet by octet, unrolled at comptime,
    /// after it compares the length: a longer one goes to `std.mem.eql`'s vector loop.
    pub const json_name_unrolled_len_max = 16;
    /// The length a nested message's prefix takes when the JSON transcoder writes it before it
    /// knows the length: 5 bytes hold any length below 2^35, padded with continuation bits.
    pub const padded_length_len = 5;
    /// The most entries of one map that JSON encode checks for a key that a later entry holds
    /// again. A JSON object holds each name once, and a map's last entry of a key wins ("Maps",
    /// language guide), so JSON encode leaves out each earlier one. The check compares each pair
    /// of entries, at most 32,640 here, so a larger map is written as it was received.
    pub const json_map_entries_checked_max = 256;
    /// The deepest nesting of JSON values the transcoder follows.
    pub const json_depth_max = depth_max;
    /// The most decimal digits the JSON integer fast path reads. Any 19 digits fit in a u64, as
    /// 10^19 - 1 < 2^64, so it accumulates them with no overflow check. A longer text takes the
    /// general path: a check of a 20th digit cost large JSON decode 1.7% more instructions than
    /// it saved (`tools/perf_check.sh`, 2026-11-09).
    pub const json_integer_digits_len_max = 19;
    /// The magnitude a JSON integer's exponent saturates at. Past it every number is 0, out of
    /// range or no integer, as at it, while the text is at most `json_number_len_max` long.
    pub const json_exponent_magnitude_max = std.math.maxInt(i32);
    /// The longest number text the JSON integer reader takes: half the exponent's saturation,
    /// so the count of digits never meets it. A longer one is refused.
    pub const json_number_len_max = json_exponent_magnitude_max / 2;
    /// The most significant digits of a double the JSON writer's fast path writes, and of a
    /// float: a decimal of at most that many digits that equals the value is its shortest text,
    /// as 10^-15 > 2^-52 and 10^-6 > 2^-23 (json_float.zig says why).
    pub const json_double_exact_digits_max = 15;
    pub const json_float_exact_digits_max = 6;
    /// The most fields of a transcoded request's path and query that one decode takes
    /// (`FieldText`). The transcoder keeps the fields of each message as the bits of one
    /// integer, and each field is compared with the others, at most 2,016 pairs for each
    /// level of a path.
    pub const http_fields_max = 64;
};

comptime {
    std.debug.assert(limits.padded_length_len * 7 >= 31);
    std.debug.assert(protocol.varint_len_max * 7 >= 64);
    std.debug.assert(std.math.pow(u128, 10, limits.json_integer_digits_len_max) - 1 <= std.math.maxInt(u64));
}
