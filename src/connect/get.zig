//! A unary request sent as a GET, for a method with no side effects (Connect protocol,
//! "Unary-Get-Request"). The query carries the message and how to read it:
//!
//! - `connect=v1`: the protocol version;
//! - `base64=1`: the message is in URL-safe base64, else it is percent-encoded;
//! - `compression`: the coding, when the message is compressed;
//! - `encoding`: the codec's name, "proto" or "json";
//! - `message`: the encoded message.
//!
//! A client writes them in that order, so a shared cache sees one URL for one request (Connect
//! protocol, "Query-Get"). A server reads them in any order.
const std = @import("std");
const base64 = @import("stdx").encoding.base64;
const platform = @import("stdx").platform;
const json_read = @import("json_read.zig");
const assert = std.debug.assert;
const protocol = @import("protocol.zig");
const compression = @import("compression.zig");
const constants = @import("constants.zig");
const Codec = protocol.Codec;
const Coding = compression.Coding;

/// Base64 pads with at most two "=", which a query may percent-encode.
const base64_padding_max = 2;
const escaped_padding = "%3D";

pub const Error = error{
    /// The query holds no `message` or no `encoding`, or names one this module does not read.
    InvalidQuery,
    /// `connect` names a version other than v1.
    UnsupportedVersion,
    InvalidBase64,
    NoSpaceLeft,
};

/// Writes the query of a GET for an encoded message, without the "?". The base64 encoder uses the
/// program's CPU features, `cpu_features`.
pub fn write_query(codec: Codec, coding: Coding, message: []const u8, buffer: []u8, cpu_features: platform.CpuFeatures) error{NoSpaceLeft}![]const u8 {
    // Connect protocol, "Query-Get": connect, base64, compression, encoding, then message.
    const head = if (coding == .identity)
        std.fmt.bufPrint(buffer, "connect=v1&base64=1&encoding={s}&message=", .{codec.name()})
    else
        std.fmt.bufPrint(buffer, "connect=v1&base64=1&compression={s}&encoding={s}&message=", .{ coding.name(), codec.name() });
    const written = head catch return error.NoSpaceLeft;
    // Connect protocol, "Unary-Get-Request": the URL-safe alphabet, padding omitted.
    var encoder: base64.Encoder = undefined;
    encoder.init(.{ .alphabet = .url_safe, .padding = false }, cpu_features);
    const len = try encoder.encode_all(message, buffer[written.len..]);
    return buffer[0 .. written.len + len];
}

pub const Query = struct {
    codec: Codec,
    coding: Coding = .identity,
    /// The message as the query holds it, still encoded.
    message: []const u8,
    base64: bool = false,
};

pub fn read_query(query: []const u8) Error!Query {
    var state: QueryState = .{};
    var pairs = std.mem.splitScalar(u8, query, '&');
    for (0..constants.limits.query_pairs_max) |_| {
        const pair = pairs.next() orelse break;
        const equals = std.mem.indexOfScalar(u8, pair, '=') orelse pair.len;
        const value = if (equals < pair.len) pair[equals + 1 ..] else "";
        try state.apply(pair[0..equals], value);
    }
    return .{
        .codec = state.codec orelse return error.InvalidQuery,
        .message = state.message orelse return error.InvalidQuery,
        .coding = state.coding,
        .base64 = state.base64,
    };
}

const QueryState = struct {
    codec: ?Codec = null,
    message: ?[]const u8 = null,
    coding: Coding = .identity,
    base64: bool = false,

    fn apply(state: *QueryState, name: []const u8, value: []const u8) Error!void {
        const Name = enum { message, encoding, compression, base64, connect };
        const known = std.meta.stringToEnum(Name, name) orelse return;
        switch (known) {
            .message => state.message = value,
            .encoding => state.codec = Codec.from_name(value) orelse return error.InvalidQuery,
            .compression => state.coding = Coding.from_name(value) orelse return error.InvalidQuery,
            .base64 => state.base64 = std.mem.eql(u8, value, "1"),
            // Connect protocol, "Unary-Get-Request": connect=v1 names the version.
            .connect => if (!std.mem.eql(u8, value, "v1")) return error.UnsupportedVersion,
        }
    }
};

/// The message's octets, decoded from the query into `buffer`, with the program's CPU features.
pub fn message_octets(query: Query, buffer: []u8, cpu_features: platform.CpuFeatures) Error![]const u8 {
    if (!query.base64) return percent_decode(query.message, buffer);
    // Padding arrives as "=" or as "%3D", and either alphabet is read.
    var text = query.message;
    // Base64 pads with at most two "=".
    for (0..base64_padding_max) |_| {
        if (std.mem.endsWith(u8, text, escaped_padding)) text = text[0 .. text.len - escaped_padding.len];
        if (std.mem.endsWith(u8, text, "=")) text = text[0 .. text.len - 1];
    }
    return json_read.decode_base64(.either, text, buffer, cpu_features);
}

/// What `percent_decode` returns on a text it cannot read.
pub const PercentError = error{ InvalidQuery, NoSpaceLeft };

/// Decodes a query's name or value into `buffer`: each "%" escape is its octet, and "+" is a
/// space (WHATWG URL, "application/x-www-form-urlencoded parsing").
pub fn percent_decode(text: []const u8, buffer: []u8) PercentError![]const u8 {
    var len: usize = 0;
    var index: usize = 0;
    for (0..text.len) |_| {
        if (index == text.len) break;
        if (len == buffer.len) return error.NoSpaceLeft;
        const decoded = try decode_one(text[index..]);
        buffer[len] = decoded.octet;
        index += decoded.len;
        len += 1;
    }
    return buffer[0..len];
}

/// The octet `text` starts with, unescaped, and the octets it took.
fn decode_one(text: []const u8) error{InvalidQuery}!struct { octet: u8, len: usize } {
    assert(text.len > 0);
    // WHATWG URL, application/x-www-form-urlencoded: "+" stands for a space.
    if (text[0] == '+') return .{ .octet = ' ', .len = 1 };
    if (text[0] != '%') return .{ .octet = text[0], .len = 1 };
    const escape_len = constants.protocol.percent_escape_len;
    if (text.len < escape_len) return error.InvalidQuery;
    // WHATWG URL, "Percent-encoded bytes": "%" and two ASCII hex digits. std.fmt.parseInt would
    // also read a sign, as in "%+1".
    const digits = text[1..escape_len];
    const high = std.fmt.charToDigit(digits[0], constants.protocol.hex_base) catch return error.InvalidQuery;
    const low = std.fmt.charToDigit(digits[1], constants.protocol.hex_base) catch return error.InvalidQuery;
    return .{ .octet = high * constants.protocol.hex_base + low, .len = escape_len };
}

const testing = std.testing;
const fuzz_input = @import("stdx").testing.fuzz_input;
const test_cpu_features = @import("codec_test_support.zig").cpu_features;

test "a GET query carries the message in URL-safe base64 and reads back" {
    var buffer: [128]u8 = undefined;
    const query = try write_query(.proto, .gzip, &.{ 0xfb, 0xff }, &buffer, test_cpu_features);
    try testing.expectEqualStrings("connect=v1&base64=1&compression=gzip&encoding=proto&message=-_8", query);
    const read = try read_query(query);
    try testing.expectEqual(Codec.proto, read.codec);
    try testing.expectEqual(Coding.gzip, read.coding);
    var octets: [8]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 0xfb, 0xff }, try message_octets(read, &octets, test_cpu_features));
}

test "a JSON message may be percent-encoded, and a bad query is refused" {
    const read = try read_query("encoding=json&message=%7B%22a%22%3A1%7D");
    var octets: [16]u8 = undefined;
    try testing.expectEqualStrings("{\"a\":1}", try message_octets(read, &octets, test_cpu_features));
    try testing.expectError(error.InvalidQuery, read_query("message=e30"));
    try testing.expectError(error.UnsupportedVersion, read_query("connect=v2&encoding=json&message=e30"));
    const padded = try read_query("encoding=proto&base64=1&message=-w%3D%3D");
    try testing.expectEqualSlices(u8, &.{0xfb}, try message_octets(padded, &octets, test_cpu_features));
}

test "a query's escape takes two hexadecimal digits" {
    var octets: [8]u8 = undefined;
    // std.fmt.parseInt reads "+1" as 1 and "-0" as 0, which no escape writes.
    try testing.expectError(error.InvalidQuery, percent_decode("%+1", &octets));
    try testing.expectError(error.InvalidQuery, percent_decode("%-0", &octets));
    try testing.expectEqualStrings("\x01 \xff", try percent_decode("%01+%fF", &octets));
}

/// What a fuzz input of the query's property holds at most.
const fuzz_input_len_max = 256;
/// Storage for a query that carries `fuzz_input_len_max` octets in base64, with its names.
const fuzz_query_len_max = 512;

/// The octets of a percent-encoded message, as WHATWG URL writes the rule, apart from the code:
/// "+" is a space, "%" and two hex digits an octet, and a "%" before anything else no query.
fn reference_decode(text: []const u8, buffer: []u8) Error![]const u8 {
    var len: usize = 0;
    var index: usize = 0;
    for (0..text.len) |_| {
        if (index == text.len) break;
        if (len == buffer.len) return error.NoSpaceLeft;
        const one = try reference_octet(text[index..]);
        buffer[len] = one.octet;
        index += one.len;
        len += 1;
    }
    return buffer[0..len];
}

fn reference_octet(rest: []const u8) Error!struct { octet: u8, len: usize } {
    const escape_len = constants.protocol.percent_escape_len;
    if (rest[0] == '+') return .{ .octet = ' ', .len = 1 };
    if (rest[0] != '%') return .{ .octet = rest[0], .len = 1 };
    if (rest.len < escape_len) return error.InvalidQuery;
    const digits = rest[1..escape_len];
    if (!std.ascii.isHex(digits[0]) or !std.ascii.isHex(digits[1])) return error.InvalidQuery;
    return .{ .octet = std.fmt.parseInt(u8, digits, constants.protocol.hex_base) catch unreachable, .len = escape_len };
}

fn check_decode(text: []const u8, space: usize) !void {
    var want: [fuzz_input_len_max]u8 = @splat(0);
    var got: [fuzz_input_len_max]u8 = @splat(0);
    const reference = reference_decode(text, want[0..space]);
    const decoded = percent_decode(text, got[0..space]);
    if (reference) |octets| try testing.expectEqualSlices(u8, octets, try decoded) else |refusal| try testing.expectError(refusal, decoded);
}

fn check_round_trip(message: []const u8, codec: Codec, coding: Coding) !void {
    var buffer: [fuzz_query_len_max]u8 = @splat(0);
    const query = try read_query(try write_query(codec, coding, message, &buffer, test_cpu_features));
    try testing.expectEqual(codec, query.codec);
    try testing.expectEqual(coding, query.coding);
    var octets: [fuzz_input_len_max]u8 = @splat(0);
    try testing.expectEqualSlices(u8, message, try message_octets(query, &octets, test_cpu_features));
}

fn fuzz_query(_: void, smith: *testing.Smith) anyerror!void {
    var input: [fuzz_input_len_max]u8 = @splat(0);
    const text = input[0..smith.slice(&input)];
    try check_decode(text, smith.index(text.len + 1));
    try check_round_trip(text, smith.value(Codec), smith.value(Coding));
    // Any query reads, or is refused, and its message decodes, or is refused.
    const query = read_query(text) catch return;
    var octets: [fuzz_input_len_max]u8 = @splat(0);
    _ = message_octets(query, &octets, test_cpu_features) catch {};
}

test "fuzz: a query's message decodes as its rule says, and any message round-trips" {
    try testing.fuzz({}, fuzz_query, .{ .corpus = fuzz_input.slices(&.{
        "encoding=json&message=%7B%22a%22%3A1%7D",
        "encoding=proto&base64=1&message=-w%3D%3D",
        "%+1%-0+%zz",
        "connect=v2&encoding=json&message=e30",
    }) });
}
