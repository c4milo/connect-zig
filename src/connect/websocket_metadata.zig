//! The Metadata-JSON of an M message, and the rules of its keys (Connect protocol,
//! "WebSocket-Metadata", "Request Metadata and Allow List" and "Response Metadata").
//!
//! Metadata-JSON is a JSON array of entries. Each entry is a JSON array of strings: a key, then
//! one value or more, as `[["acme-tenant","tenant-42"],["x-custom","foo","bar"]]`. Empty metadata
//! is `[]`. The value of a key that ends in "-bin" is base64 text, which this file passes on as
//! text, as the HTTP protocols pass a "-bin" header on.
const std = @import("std");
const assert = std.debug.assert;
const json = @import("stdx").encoding.json;
const platform = @import("stdx").platform;
const constants = @import("constants.zig");
const rpc_error = @import("rpc_error.zig");
const error_json = @import("error_json.zig");
const json_read = @import("json_read.zig");
const websocket = @import("websocket.zig");
const keys = @import("websocket_metadata_keys.zig");
const Header = rpc_error.Header;
const Peer = websocket.Peer;

/// The bytes of a key that the writer lower-cases in one piece, under one cache line. A longer
/// key takes several pieces.
const key_piece_len = 32;

/// The space and the horizontal tab, which a sender leaves off the ends of a value and a
/// receiver trims (Connect protocol, "WebSocket-Metadata").
const value_padding = " \t";

pub const EncodeError = error_json.EncodeError || error{
    /// A key that is no HTTP token (Connect protocol, "WebSocket-Metadata", WS-Metadata-Key).
    InvalidKey,
    /// A value with a byte that is not a tab, a space or visible ASCII (WS-Metadata-Value).
    InvalidValue,
    /// A reserved name in a client's M, or a name that begins with "connect-" in a server's.
    ReservedKey,
};

/// Writes the Metadata-JSON of `headers` into `buffer`: each key once, lower-case, with its
/// values in order.
pub fn encode(sender: Peer, headers: []const Header, buffer: []u8, cpu_features: platform.CpuFeatures) EncodeError![]const u8 {
    assert(headers.len <= constants.limits.metadata_max);
    var text = json.TextWriter.init(buffer, .text, cpu_features);
    try text.begin_array();
    for (headers, 0..) |header, index| {
        // Connect protocol, "WebSocket-Metadata": a key MUST NOT appear in more than one entry.
        if (seen_before(headers[0..index], header.name)) continue;
        try check_sent_key(sender, header.name);
        try text.begin_array();
        try write_key(&text, header.name);
        const binary = keys.is_binary(header.name);
        for (headers[index..]) |later| {
            if (std.ascii.eqlIgnoreCase(later.name, header.name)) try write_value(&text, later.value, binary);
        }
        try text.end_array();
    }
    try text.end_array();
    return text.written();
}

fn seen_before(earlier: []const Header, name: []const u8) bool {
    for (earlier) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return true;
    }
    return false;
}

fn check_sent_key(sender: Peer, key: []const u8) EncodeError!void {
    // Connect protocol, "WebSocket-Metadata": a key is a lower-case token of RFC 9110 §5.6.2.
    // The writer lower-cases it, so a token in any case passes.
    if (key.len == 0) return error.InvalidKey;
    for (key) |octet| {
        if (!keys.is_key_octet(std.ascii.toLower(octet))) return error.InvalidKey;
    }
    const refused = switch (sender) {
        // Connect protocol, "Request Metadata and Allow List": a key in a client's M MUST NOT
        // be a reserved name.
        .client => keys.reserved(key),
        // Connect protocol, "Response Metadata": a server MUST NOT send a key that begins with
        // "connect-" in its M.
        .server => keys.is_protocol_key(key),
    };
    if (refused) return error.ReservedKey;
}

/// Writes `key` as one JSON string, in lower case.
fn write_key(text: *json.TextWriter, key: []const u8) EncodeError!void {
    assert(key.len > 0);
    var piece: [key_piece_len]u8 = undefined;
    var start: usize = 0;
    // Bounded: each pass takes one piece of the key, and the last pass the rest.
    for (0..key.len / key_piece_len + 1) |_| {
        const len = @min(key_piece_len, key.len - start);
        const last = start + len == key.len;
        const lowered = std.ascii.lowerString(piece[0..len], key[start..][0..len]);
        try text.write(if (last) .{ .string = .last } else .{ .string = .more }, lowered);
        if (last) return;
        start += len;
    }
    unreachable;
}

fn write_value(text: *json.TextWriter, value: []const u8, binary: bool) EncodeError!void {
    // Connect protocol, "WebSocket-Metadata": senders SHOULD NOT include leading or trailing
    // space or horizontal tab.
    var trimmed = std.mem.trim(u8, value, value_padding);
    // Connect protocol, "WebSocket-Metadata": a value is tabs, spaces and visible ASCII.
    if (!keys.valid_value(trimmed)) return error.InvalidValue;
    // Connect protocol, "WebSocket-Metadata": senders MUST NOT pad base64 values.
    if (binary) trimmed = std.mem.trimEnd(u8, trimmed, &.{constants.protocol.websocket.base64_padding});
    try text.string(trimmed);
}

/// What `decode` reads with: the JSON reader's tokens, the bytes the keys and values are
/// copied into, and the entries it returns, one for each value.
pub const Storage = struct {
    tokens: []u8,
    octets: []u8,
    metadata: []Header,
    /// The program's CPU features, which the JSON reader uses.
    cpu_features: platform.CpuFeatures,
};

/// Each one is a protocol error (Connect protocol, "WebSocket-Metadata").
pub const DecodeError = json_read.Error || error{
    /// A key with an upper-case letter or a byte that no token holds, or an empty key.
    InvalidKey,
    /// A key in a second entry.
    DuplicateKey,
    /// A value with a byte that is not a tab, a space or visible ASCII.
    InvalidValue,
    /// An entry with no key, or with a key and no value.
    EntryTooShort,
};

/// Reads Metadata-JSON. It returns one header for each value, with its key, in the order of the
/// text. Each value has its leading and trailing spaces and tabs removed.
pub fn decode(payload: []const u8, storage: *const Storage) DecodeError![]const Header {
    var tokens = json_read.Tokens.init(payload, storage.tokens, storage.octets, storage.cpu_features);
    try tokens.start();
    // Connect protocol, "WebSocket-Metadata": a JSON object or null is a protocol error.
    try tokens.expect(.begin_array);
    var count: usize = 0;
    // Bounded: each pass reads one token at least.
    for (0..payload.len + 1) |_| {
        switch (try tokens.next()) {
            .end_array => break,
            .begin_array => count = try read_entry(&tokens, storage.metadata, count),
            // Connect protocol, "WebSocket-Metadata": a non-array entry is a protocol error.
            else => return error.UnexpectedToken,
        }
    }
    try tokens.finish();
    return storage.metadata[0..count];
}

/// Reads one entry after its "[", and returns the count of headers with its values added.
fn read_entry(tokens: *json_read.Tokens, metadata: []Header, count: usize) DecodeError!usize {
    const key = try read_key(tokens, metadata[0..count]);
    var next = count;
    // Bounded: each pass reads one token.
    for (0..tokens.reader.input.len + 1) |_| {
        const value = switch (try tokens.next()) {
            .end_array => break,
            .string => |octets| try keep_value(tokens, octets),
            // Connect protocol, "WebSocket-Metadata": a non-string element is a protocol error.
            else => return error.UnexpectedToken,
        };
        if (next == metadata.len) return error.TooManyMetadata;
        metadata[next] = .{ .name = key, .value = value };
        next += 1;
    }
    // Connect protocol, "WebSocket-Metadata": an entry with fewer than two elements is an error.
    if (next == count) return error.EntryTooShort;
    return next;
}

fn read_key(tokens: *json_read.Tokens, earlier: []const Header) DecodeError![]const u8 {
    const key = switch (try tokens.next()) {
        .string => |octets| octets,
        // Connect protocol, "WebSocket-Metadata": an entry holds a key and one value at least.
        .end_array => return error.EntryTooShort,
        else => return error.UnexpectedToken,
    };
    // Connect protocol, "WebSocket-Metadata": upper-case or invalid characters in a key are
    // protocol errors.
    if (!keys.valid_key(key)) return error.InvalidKey;
    for (earlier) |header| {
        // Connect protocol, "WebSocket-Metadata": duplicate keys are protocol errors.
        if (std.mem.eql(u8, header.name, key)) return error.DuplicateKey;
    }
    return tokens.keep(key);
}

fn keep_value(tokens: *json_read.Tokens, value: []const u8) DecodeError![]const u8 {
    // Connect protocol, "WebSocket-Metadata": receivers MUST trim leading and trailing space
    // and horizontal tab, from the value of a "-bin" key too.
    const trimmed = std.mem.trim(u8, value, value_padding);
    // Connect protocol, "WebSocket-Metadata": a value is tabs, spaces and visible ASCII. Base64
    // letters are visible ASCII, so the value of a "-bin" key keeps the rule. Its base64 is
    // judged where the application decodes it.
    if (!keys.valid_value(trimmed)) return error.InvalidValue;
    return tokens.keep(trimmed);
}

const testing = std.testing;
const test_cpu_features = @import("codec_test_support.zig").cpu_features;

fn encode_test(sender: Peer, headers: []const Header, buffer: []u8) EncodeError![]const u8 {
    return encode(sender, headers, buffer, test_cpu_features);
}

test "WebSocket-Metadata: each key is written once, lower-case, with its values in order" {
    var buffer: [256]u8 = undefined;
    try testing.expectEqualStrings("[]", try encode_test(.client, &.{}, &buffer));
    const headers = [_]Header{
        .{ .name = "X-Custom", .value = "foo" },
        .{ .name = "acme-tenant", .value = "tenant-42" },
        .{ .name = "x-custom", .value = "bar" },
        .{ .name = "x-empty", .value = "" },
    };
    try testing.expectEqualStrings(
        "[[\"x-custom\",\"foo\",\"bar\"],[\"acme-tenant\",\"tenant-42\"],[\"x-empty\",\"\"]]",
        try encode_test(.server, &headers, &buffer),
    );
    // A key longer than one piece is written whole.
    const long = "X-" ++ "A" ** (key_piece_len * 2) ++ "-end";
    const written = try encode_test(.client, &.{.{ .name = long, .value = "v" }}, &buffer);
    try testing.expectEqualStrings("[[\"x-" ++ "a" ** (key_piece_len * 2) ++ "-end\",\"v\"]]", written);
    const exact = "k" ** key_piece_len;
    try testing.expectEqualStrings("[[\"" ++ exact ++ "\",\"v\"]]", try encode_test(.client, &.{.{ .name = exact, .value = "v" }}, &buffer));
}

test "WebSocket-Metadata: a sender trims a value, and writes base64 with no padding" {
    var buffer: [128]u8 = undefined;
    const headers = [_]Header{
        .{ .name = "x-test-bin", .value = "aGVsbG8=" },
        .{ .name = "x-test-bin", .value = "/w==" },
        .{ .name = "x-test", .value = " \ta=\tb= \t" },
    };
    try testing.expectEqualStrings("[[\"x-test-bin\",\"aGVsbG8\",\"/w\"],[\"x-test\",\"a=\\tb=\"]]", try encode_test(.client, &headers, &buffer));
}

test "WebSocket-Metadata: a sender refuses a key that is no token and a value outside ASCII" {
    var buffer: [128]u8 = undefined;
    for ([_][]const u8{ "", "a b", "a:b", "k\x7f", "caf\xc3\xa9", "a\"b" }) |key| {
        try testing.expectError(error.InvalidKey, encode_test(.client, &.{.{ .name = key, .value = "v" }}, &buffer));
    }
    for ([_][]const u8{ "a\x00b", "a\r\nb", "caf\xc3\xa9", "a\x7fb" }) |value| {
        try testing.expectError(error.InvalidValue, encode_test(.server, &.{.{ .name = "k", .value = value }}, &buffer));
    }
    try testing.expectError(error.NoSpaceLeft, encode_test(.client, &.{.{ .name = "k", .value = "v" }}, buffer[0.."[[\"k\",".len]));
}

test "Request Metadata and Allow List, Response Metadata: neither peer writes a name it may not send" {
    var buffer: [128]u8 = undefined;
    for ([_][]const u8{ "cookie", "Host", "sec-websocket-protocol", "Proxy-Authorization", "connect-timeout-ms", "content-type" }) |key| {
        try testing.expectError(error.ReservedKey, encode_test(.client, &.{.{ .name = key, .value = "v" }}, &buffer));
    }
    // A server's M names any key but those that begin with "connect-".
    try testing.expectError(error.ReservedKey, encode_test(.server, &.{.{ .name = "Connect-Foo", .value = "v" }}, &buffer));
    try testing.expectEqualStrings("[[\"set-cookie\",\"a=b\"]]", try encode_test(.server, &.{.{ .name = "set-cookie", .value = "a=b" }}, &buffer));
    try testing.expectEqualStrings("[[\"connected\",\"v\"]]", try encode_test(.server, &.{.{ .name = "connected", .value = "v" }}, &buffer));
}

/// The bytes of the test's token and text storage.
const test_storage_len = 512;
/// The headers the test's storage holds.
const test_metadata_max = 8;

const DecodeTest = struct {
    tokens: [test_storage_len]u8 = undefined,
    octets: [test_storage_len]u8 = undefined,
    metadata: [test_metadata_max]Header = undefined,

    fn decode_text(self: *DecodeTest, payload: []const u8) DecodeError![]const Header {
        return decode(payload, &.{ .tokens = &self.tokens, .octets = &self.octets, .metadata = &self.metadata, .cpu_features = test_cpu_features });
    }
};

fn expect_headers(expected: []const Header, actual: []const Header) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| {
        try testing.expectEqualStrings(want.name, got.name);
        try testing.expectEqualStrings(want.value, got.value);
    }
}

test "WebSocket-Metadata: the entries read as one header for each value, in order" {
    var storage: DecodeTest = .{};
    try expect_headers(&.{}, try storage.decode_text("[]"));
    try expect_headers(&.{}, try storage.decode_text(" [ ] "));
    try expect_headers(&.{
        .{ .name = "acme-tenant", .value = "tenant-42" },
        .{ .name = "x-custom", .value = "foo" },
        .{ .name = "x-custom", .value = "bar, baz" },
    }, try storage.decode_text("[[\"acme-tenant\", \"tenant-42\"], [\"x-custom\", \"foo\", \"bar, baz\"]]"));
    // Each character of WS-Metadata-Key that is no letter or digit.
    try expect_headers(&.{.{ .name = "!#$%&'*+-.^_`|~09az", .value = "" }}, try storage.decode_text("[[\"!#$%&'*+-.^_`|~09az\",\"\"]]"));
}

test "WebSocket-Metadata: a receiver trims each value, and keeps a tab and base64 as text" {
    var storage: DecodeTest = .{};
    try expect_headers(&.{
        .{ .name = "x-test", .value = "a \t b" },
        .{ .name = "x-test", .value = "" },
        .{ .name = "x-test-bin", .value = "aGVsbG8" },
        .{ .name = "x-test-bin", .value = "aGVsbG8=" },
        .{ .name = "x-test-bin", .value = "not base64 !" },
    }, try storage.decode_text("[[\"x-test\",\" \\ta \\t b\\t \",\" \\t \"],[\"x-test-bin\",\" \\taGVsbG8\\t \",\"aGVsbG8=\",\"not base64 !\"]]"));
}

test "WebSocket-Metadata: text that is no array of arrays of strings is refused" {
    var storage: DecodeTest = .{};
    for ([_][]const u8{ "{}", "null", "\"x\"", "[\"k\",\"v\"]", "[{}]", "[null]", "[[\"k\",1]]", "[[\"k\",null]]", "[[\"k\",[\"v\"]]]", "[[1,\"v\"]]" }) |payload| {
        try testing.expectError(error.UnexpectedToken, storage.decode_text(payload));
    }
    for ([_][]const u8{ "[[]]", "[[\"k\"]]", "[[\"a\",\"1\"],[\"k\"]]" }) |payload| {
        try testing.expectError(error.EntryTooShort, storage.decode_text(payload));
    }
    // Text after the array, and an array that does not end, are the JSON reader's errors.
    try testing.expect(std.meta.isError(storage.decode_text("[[\"k\",\"v\"]] x")));
    try testing.expect(std.meta.isError(storage.decode_text("[[\"k\",\"v\"]")));
    try testing.expect(std.meta.isError(storage.decode_text("")));
}

test "WebSocket-Metadata: a key in upper case, with a byte no token holds, or in two entries is refused" {
    var storage: DecodeTest = .{};
    for ([_][]const u8{ "[[\"\",\"v\"]]", "[[\"X-Test\",\"v\"]]", "[[\"x test\",\"v\"]]", "[[\"x:test\",\"v\"]]", "[[\"x-t\\u00e9\",\"v\"]]", "[[\"x{\",\"v\"]]", "[[\"x\\\"\",\"v\"]]" }) |payload| {
        try testing.expectError(error.InvalidKey, storage.decode_text(payload));
    }
    try testing.expectError(error.DuplicateKey, storage.decode_text("[[\"x-test\",\"a\"],[\"x-other\",\"b\"],[\"x-test\",\"c\"]]"));
}

test "WebSocket-Metadata: a value with a control byte or a byte outside ASCII is refused" {
    var storage: DecodeTest = .{};
    for ([_][]const u8{ "[[\"k\",\"a\\u0000b\"]]", "[[\"k\",\"a\\nb\"]]", "[[\"k\",\"caf\\u00e9\"]]", "[[\"k\",\"a\\u007fb\"]]", "[[\"k-bin\",\"a\\r\\nb\"]]" }) |payload| {
        try testing.expectError(error.InvalidValue, storage.decode_text(payload));
    }
}

test "WebSocket-Metadata: more values than the storage holds are refused" {
    var storage: DecodeTest = .{};
    try testing.expectError(error.TooManyMetadata, storage.decode_text("[[\"k\",\"1\",\"2\",\"3\",\"4\",\"5\",\"6\",\"7\",\"8\",\"9\"]]"));
    const all = try storage.decode_text("[[\"k\",\"1\",\"2\",\"3\",\"4\"],[\"l\",\"5\",\"6\",\"7\",\"8\"]]");
    try testing.expectEqual(storage.metadata.len, all.len);
}
