//! Connect's end-stream message: the last envelope of a streaming response, flagged 0x02, holding
//! `{"error": {...}, "metadata": {"name": ["value", ...]}}` (Connect protocol,
//! "Streaming-Response" and "Error End-Stream"). Both members are optional.
const std = @import("std");
const json = @import("stdx").encoding.json;
const platform = @import("stdx").platform;
const rpc_error = @import("rpc_error.zig");
const error_json = @import("error_json.zig");
const json_read = @import("json_read.zig");
const constants = @import("constants.zig");
const RpcError = rpc_error.RpcError;
const Header = rpc_error.Header;

pub const EndStream = struct {
    failure: ?RpcError = null,
    metadata: []const Header = &.{},
};

pub const EncodeError = error_json.EncodeError;
pub const DecodeError = error_json.DecodeError;

/// Writes `end` into `buffer`, with the program's CPU features.
pub fn encode(end: *const EndStream, buffer: []u8, cpu_features: platform.CpuFeatures) EncodeError![]const u8 {
    std.debug.assert(end.metadata.len <= constants.limits.metadata_max);
    var text = json.TextWriter.init(buffer, .text, cpu_features);
    try text.begin_object();
    if (end.failure) |failure| {
        try text.name("error");
        try error_json.write(&failure, &text, cpu_features);
    }
    if (end.metadata.len != 0) {
        try text.name("metadata");
        try write_metadata(end.metadata, &text);
    }
    try text.end_object();
    return text.written();
}

/// Writes each name once, with every value of that name in order.
fn write_metadata(metadata: []const Header, text: *json.TextWriter) error_json.EncodeError!void {
    try text.begin_object();
    for (metadata, 0..) |header, index| {
        if (seen_before(metadata[0..index], header.name)) continue;
        try text.name(header.name);
        try text.begin_array();
        for (metadata[index..]) |later| {
            if (std.ascii.eqlIgnoreCase(later.name, header.name)) try text.string(later.value);
        }
        try text.end_array();
    }
    try text.end_object();
}

fn seen_before(earlier: []const Header, name: []const u8) bool {
    for (earlier) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return true;
    }
    return false;
}

pub const Storage = struct {
    tokens: []u8,
    octets: []u8,
    details: []rpc_error.Detail,
    metadata: []Header,
    /// The program's CPU features, which the JSON reader and the base64 decoder use.
    cpu_features: platform.CpuFeatures,
};

pub fn decode(payload: []const u8, storage: *const Storage) DecodeError!EndStream {
    var tokens = json_read.Tokens.init(payload, storage.tokens, storage.octets, storage.cpu_features);
    try tokens.start();
    try tokens.expect(.begin_object);
    var end: EndStream = .{};
    for (0..payload.len + 1) |_| {
        const name = switch (try tokens.next()) {
            .end_object => break,
            .name => |name| name,
            else => return error.UnexpectedToken,
        };
        if (std.mem.eql(u8, name, "error")) {
            end.failure = try read_error(&tokens, storage.details);
        } else if (std.mem.eql(u8, name, "metadata")) {
            end.metadata = try read_metadata(&tokens, storage.metadata);
        } else try tokens.skip_value();
    }
    try tokens.finish();
    return end;
}

/// The `error` member's value: an error, or none when it is null (proto3 JSON mapping: null is
/// the default, and Connect protocol, "Error End-Stream": an end-stream message with no error
/// ends a stream that succeeded).
fn read_error(tokens: *json_read.Tokens, details: []rpc_error.Detail) DecodeError!?rpc_error.RpcError {
    return switch (try tokens.next()) {
        .null => null,
        .begin_object => try error_json.read_object(tokens, details, .unknown),
        else => error.UnexpectedToken,
    };
}

fn read_metadata(tokens: *json_read.Tokens, metadata: []Header) json_read.Error![]const Header {
    try tokens.expect(.begin_object);
    var count: usize = 0;
    for (0..tokens.reader.input.len + 1) |_| {
        const name = switch (try tokens.next()) {
            .end_object => return metadata[0..count],
            .name => |name| try tokens.keep(name),
            else => return error.UnexpectedToken,
        };
        try tokens.expect(.begin_array);
        for (0..tokens.reader.input.len + 1) |_| {
            const value = switch (try tokens.next()) {
                .end_array => break,
                .string => |octets| try tokens.keep(octets),
                else => return error.UnexpectedToken,
            };
            if (count == metadata.len) return error.TooManyMetadata;
            metadata[count] = .{ .name = name, .value = value };
            count += 1;
        }
    }
    unreachable;
}

const testing = std.testing;
const fuzz_input = @import("stdx").testing.fuzz_input;
const test_cpu_features = @import("codec_test_support.zig").cpu_features;

test "an end-stream message holds the error and the trailers, grouped by name" {
    var buffer: [256]u8 = undefined;
    const end: EndStream = .{
        .failure = .{ .code = .aborted },
        .metadata = &.{ .{ .name = "x-a", .value = "1" }, .{ .name = "x-b", .value = "2" }, .{ .name = "x-a", .value = "3" } },
    };
    const text = try encode(&end, &buffer, test_cpu_features);
    try testing.expectEqualStrings("{\"error\":{\"code\":\"aborted\"},\"metadata\":{\"x-a\":[\"1\",\"3\"],\"x-b\":[\"2\"]}}", text);
    var tokens: [32]u8 = undefined;
    var octets: [64]u8 = undefined;
    var details: [1]rpc_error.Detail = undefined;
    var metadata: [4]Header = undefined;
    const back = try decode(text, &.{ .tokens = &tokens, .octets = &octets, .details = &details, .metadata = &metadata, .cpu_features = test_cpu_features });
    try testing.expectEqual(@import("code.zig").Code.aborted, back.failure.?.code);
    try testing.expectEqual(@as(usize, 3), back.metadata.len);
    try testing.expectEqualStrings("3", back.metadata[1].value);
    try testing.expectEqualStrings("{}", try encode(&.{}, &buffer, test_cpu_features));
}

/// What a fuzz input of the end-stream message's property holds at most.
const fuzz_input_len_max = 256;
/// Storage for an encoded message: a JSON escape writes up to six octets for one.
const fuzz_encoded_len_max = 2048;
const fuzz_details_max = 4;
const fuzz_metadata_max = 16;

/// What an end-stream message wrote back: its text, and the code of its error, if it held one.
const Written = struct { failed: bool, code: @import("code.zig").Code, encoded: []const u8 };

/// Decodes `payload` into storage of its own, and encodes what it read into `written`; null when
/// the payload does not decode.
fn read_and_write(payload: []const u8, tokens: []u8, octets: []u8, written: []u8) EncodeError!?Written {
    var details: [fuzz_details_max]rpc_error.Detail = @splat(.{ .type_name = "", .value = "" });
    var metadata: [fuzz_metadata_max]Header = @splat(.{ .name = "", .value = "" });
    const end = decode(payload, &.{ .tokens = tokens, .octets = octets, .details = &details, .metadata = &metadata, .cpu_features = test_cpu_features }) catch return null;
    const code = if (end.failure) |failure| failure.code else .ok;
    return .{ .failed = end.failure != null, .code = code, .encoded = try encode(&end, written, test_cpu_features) };
}

fn fuzz_end_stream(_: void, smith: *testing.Smith) anyerror!void {
    var input: [fuzz_input_len_max]u8 = @splat(0);
    const payload = input[0..smith.slice(&input)];
    var tokens: [fuzz_input_len_max]u8 = @splat(0);
    var octets: [fuzz_input_len_max]u8 = @splat(0);
    var written: [fuzz_encoded_len_max]u8 = @splat(0);
    const first = try read_and_write(payload, &tokens, &octets, &written) orelse return;
    var tokens_again: [fuzz_encoded_len_max]u8 = @splat(0);
    var octets_again: [fuzz_encoded_len_max]u8 = @splat(0);
    var written_again: [fuzz_encoded_len_max]u8 = @splat(0);
    // The encoder groups the metadata by name, so the second encoding is the first one again.
    const again = try read_and_write(first.encoded, &tokens_again, &octets_again, &written_again) orelse return error.WrittenMessageDoesNotRead;
    try testing.expectEqualStrings(first.encoded, again.encoded);
    try testing.expectEqual(first.failed, again.failed);
    try testing.expectEqual(first.code, again.code);
}

test "fuzz: an end-stream message that reads writes back to one that writes the same" {
    try testing.fuzz({}, fuzz_end_stream, .{ .corpus = fuzz_input.slices(&.{
        "{\"error\":{\"code\":\"aborted\"},\"metadata\":{\"x-a\":[\"1\",\"3\"],\"x-b\":[\"2\"]}}",
        "{\"error\":null,\"metadata\":{}}",
        "{\"metadata\":{\"x-a\":[\"1\"],\"x-a\":[\"2\"]},\"other\":[1]}",
    }) });
}
