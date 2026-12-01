//! The value of a CEL literal's text: a number, or a string's or a bytes literal's octets with
//! each escape sequence read (CEL language definition, "Syntax" and "String and Bytes Values").
const std = @import("std");
const constants = @import("../constants.zig");
// RFC 3629's UTF-8: the bounds of a Unicode scalar value, and its encoding.
const utf8 = @import("stdx").unicode.utf8;
const token_file = @import("cel_token.zig");

pub const Error = error{Literal};

/// An INT_LIT's magnitude: decimal, or hexadecimal after "0x".
pub fn magnitude(text: []const u8) Error!u64 {
    const hexadecimal = std.mem.startsWith(u8, text, "0x");
    const digits = if (hexadecimal) text["0x".len..] else text;
    if (digits.len == 0) return error.Literal;
    return std.fmt.parseInt(u64, digits, if (hexadecimal) constants.hexadecimal_base else constants.decimal_base) catch error.Literal;
}

/// A FLOAT_LIT's value. A literal past the greatest double has no value: the nearest one is an
/// infinity, which no literal states.
pub fn double(text: []const u8) Error!f64 {
    const value = std.fmt.parseFloat(f64, text) catch return error.Literal;
    if (!std.math.isFinite(value)) return error.Literal;
    return value;
}

/// The octets a string or bytes literal states, written into `out`, which holds at least the
/// literal's own length: an escape is never shorter than what it states. `text` has its prefix
/// and its quotes. In a string an escape of a number states a code point, and in a bytes
/// literal an octet.
pub fn unescape(text: []const u8, out: []u8) Error![]const u8 {
    const quote_at = std.mem.indexOfAny(u8, text, "\"'") orelse return error.Literal;
    const prefix = text[0..quote_at];
    const raw = std.mem.indexOfAny(u8, prefix, "rR") != null;
    const octets = std.mem.indexOfAny(u8, prefix, "bB") != null;
    // A string of many lines opens and closes with three quotes.
    const quotes: usize = if (token_file.opens_triple(text[quote_at..]) and text.len >= quote_at + token_file.triple_len + token_file.triple_len) token_file.triple_len else 1;
    const body = text[quote_at + quotes .. text.len - quotes];
    if (raw) {
        @memcpy(out[0..body.len], body);
        return out[0..body.len];
    }
    var read: usize = 0;
    var written: usize = 0;
    for (0..body.len) |_| {
        if (read == body.len) break;
        if (body[read] != '\\') {
            out[written] = body[read];
            read += 1;
            written += 1;
            continue;
        }
        const escape = try read_escape(body[read..], octets);
        written += write_escape(escape, octets, out[written..]);
        read += escape.len;
    }
    return out[0..written];
}

const Escape = struct {
    /// The octets of the escape sequence, with its backslash.
    len: usize,
    /// The octet or the code point it states.
    value: u21,
    /// Whether the escape states a number, which a string reads as a code point.
    numbered: bool = false,
};

fn read_escape(rest: []const u8, octets: bool) Error!Escape {
    if (rest.len < constants.cel_escape_len_min) return error.Literal;
    const simple = "abfnrtv\\?\"'`";
    const values = "\x07\x08\x0c\n\r\t\x0b\\?\"'`";
    if (std.mem.indexOfScalar(u8, simple, rest[1])) |index| return .{ .len = constants.cel_escape_len_min, .value = values[index] };
    return switch (rest[1]) {
        'x', 'X' => numbered(rest, constants.cel_escape_len_min, constants.pct_encoded_digits, constants.hexadecimal_base),
        // "\u" and "\U" state a code point, which a bytes literal does not hold.
        'u' => if (octets) error.Literal else scalar(try numbered(rest, constants.cel_escape_len_min, constants.cel_escape_u_digits, constants.hexadecimal_base)),
        'U' => if (octets) error.Literal else scalar(try numbered(rest, constants.cel_escape_len_min, constants.cel_escape_long_u_digits, constants.hexadecimal_base)),
        '0'...'3' => numbered(rest, 1, constants.cel_escape_octal_digits, constants.octal_base),
        else => error.Literal,
    };
}

/// `escape`, when it states a Unicode scalar value. CEL language definition, "String and Bytes
/// Values": an invalid code point, and a UTF-16 surrogate, are syntactically invalid.
fn scalar(escape: Escape) Error!Escape {
    const surrogate = escape.value >= utf8.constants.surrogate_min and escape.value <= utf8.constants.surrogate_max;
    if (surrogate or escape.value > utf8.constants.code_point_max) return error.Literal;
    return escape;
}

/// An escape of `digits` digits in `base`, which start `skip` octets into `rest`.
fn numbered(rest: []const u8, skip: usize, digits: usize, base: u8) Error!Escape {
    if (rest.len < skip + digits) return error.Literal;
    const text = rest[skip..][0..digits];
    // CEL language definition, "String and Bytes Values": an escape's digits are digits alone.
    // `parseInt` would take a sign and a "_" between two of them too.
    for (text) |digit| _ = std.fmt.charToDigit(digit, base) catch return error.Literal;
    const value = std.fmt.parseInt(u21, text, base) catch return error.Literal;
    return .{ .len = skip + digits, .value = value, .numbered = true };
}

fn write_escape(escape: Escape, octets: bool, out: []u8) usize {
    if (octets or !escape.numbered) {
        out[0] = @truncate(escape.value);
        return 1;
    }
    // `scalar` refused each code point that UTF-8 holds no encoding of, and "\x" and an octal
    // escape state one below U+0100.
    const len = utf8.encoded_len(escape.value);
    utf8.encode(escape.value, out[0..len]);
    return len;
}

const testing = std.testing;

fn expect_octets(expected: []const u8, text: []const u8) !void {
    var buffer: [constants.refusal_message_len_max]u8 = undefined;
    try testing.expectEqualStrings(expected, try unescape(text, &buffer));
}

test "a number's text gives its value, in decimal or after 0x in hexadecimal" {
    try testing.expectEqual(@as(u64, 42), try magnitude("42"));
    try testing.expectEqual(@as(u64, 0x1f), try magnitude("0x1F"));
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), try magnitude("18446744073709551615"));
    try testing.expectError(error.Literal, magnitude("18446744073709551616"));
    try testing.expectError(error.Literal, magnitude("0x"));
    try testing.expectEqual(@as(f64, 1500), try double("1.5e3"));
    try testing.expectError(error.Literal, magnitude("0X1F"));
    // A double past the greatest one has no value, and one below the least is 0.
    try testing.expectEqual(std.math.floatMax(f64), try double("1.7976931348623157e308"));
    try testing.expectError(error.Literal, double("1e309"));
    try testing.expectEqual(@as(f64, 0), try double("1e-999"));
}

test "a string's escapes read as the characters they state" {
    try expect_octets("plain", "'plain'");
    try expect_octets("a\"b", "\"a\\\"b\"");
    try expect_octets("\x07\x08\x0c\n\r\t\x0b\\?\"'`", "'\\a\\b\\f\\n\\r\\t\\v\\\\\\?\\\"\\'\\`'");
    // In a string a numbered escape is a code point: U+00E9 takes two octets of UTF-8.
    try expect_octets("\u{e9}", "'\\xe9'");
    try expect_octets("\u{e9}", "'\\351'");
    try expect_octets("\u{20ac}", "'\\u20ac'");
    try expect_octets("\u{1f600}", "'\\U0001f600'");
    try expect_octets("", "''");
}

test "a bytes literal's numbered escape is one octet, and a raw literal keeps its backslashes" {
    try expect_octets("\xe9\x00\xff", "b'\\xe9\\000\\377'");
    try expect_octets("\\d+\\.", "r'\\d+\\.'");
    try expect_octets("\\x41", "br'\\x41'");
    // A string of many lines keeps its line ends and its single quotes, and reads its escapes.
    try expect_octets("a'b\nc", "'''a'b\nc'''");
    try expect_octets("\xe9", "b\"\"\"\\xe9\"\"\"");
    try expect_octets("", "''''''");
    try expect_octets("\\n", "r'''\\n'''");
    var buffer: [constants.refusal_message_len_max]u8 = undefined;
    for ([_][]const u8{ "'\\q'", "'\\x4'", "'\\u12'", "b'\\u0041'", "'\\'", "'\\8'", "'\\xzz'" }) |text| {
        try testing.expectError(error.Literal, unescape(text, &buffer));
    }
}

test "an escape's digits are digits alone, and a code point is a Unicode scalar value" {
    var buffer: [constants.refusal_message_len_max]u8 = undefined;
    // `parseInt` takes a sign and a "_" between two digits, which no escape holds.
    for ([_][]const u8{ "'\\x+1'", "'\\u+041'", "'\\u0_41'", "'\\3_7'", "b'\\x-1'", "'\\U+0001f60'" }) |text| {
        try testing.expectError(error.Literal, unescape(text, &buffer));
    }
    // The surrogates and the code points past U+10FFFF are syntactically invalid; the scalar
    // values beside them are not.
    for ([_][]const u8{ "'\\ud800'", "'\\uDFFF'", "'\\U0000d800'", "'\\U00110000'", "'\\Uffffffff'" }) |text| {
        try testing.expectError(error.Literal, unescape(text, &buffer));
    }
    try expect_octets("\u{d7ff}\u{e000}\u{10ffff}", "'\\ud7ff\\ue000\\U0010ffff'");
}
