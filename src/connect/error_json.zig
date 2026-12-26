//! The Connect error body: `{"code": ..., "message": ..., "details": [{"type": ..., "value": ...}]}`
//! (Connect protocol, "Error End-Stream" and "Unary-Response"). A detail's value is its binary
//! encoding in standard base64, written without padding.
const std = @import("std");
const json = @import("stdx").encoding.json;
const platform = @import("stdx").platform;
const rpc_error = @import("rpc_error.zig");
const json_read = @import("json_read.zig");
const Code = @import("code.zig").Code;
const RpcError = rpc_error.RpcError;
const Detail = rpc_error.Detail;

pub const EncodeError = json.EncodeError || error{NoSpaceLeft};

/// Writes `failure` as an error body into `buffer`, with the program's CPU features.
pub fn encode(failure: *const RpcError, buffer: []u8, cpu_features: platform.CpuFeatures) EncodeError![]const u8 {
    var text = json.TextWriter.init(buffer, .text, cpu_features);
    try write(failure, &text, cpu_features);
    return text.written();
}

pub fn write(failure: *const RpcError, text: *json.TextWriter, cpu_features: platform.CpuFeatures) EncodeError!void {
    std.debug.assert(failure.code != .ok);
    try text.begin_object();
    try text.name("code");
    try text.string(failure.code.name());
    if (failure.message.len != 0) {
        try text.name("message");
        try text.string(failure.message);
    }
    if (failure.details.len != 0) {
        try text.name("details");
        try text.begin_array();
        for (failure.details) |detail| {
            try text.begin_object();
            try text.name("type");
            try text.string(detail.type_name);
            try text.name("value");
            try json_read.write_base64(detail.value, text, cpu_features);
            try text.end_object();
        }
        try text.end_array();
    }
    try text.end_object();
}

/// Where a decoded error's strings and details go.
pub const Storage = struct {
    /// One token's octets at a time.
    tokens: []u8,
    /// The message, each detail's type and each detail's decoded value.
    octets: []u8,
    details: []Detail,
    /// The program's CPU features, which the JSON reader and the base64 decoder use.
    cpu_features: platform.CpuFeatures,
};

/// What `decode` and `read_object` return on a body they cannot read.
pub const DecodeError = json_read.Error;

/// Reads an error body. A code the body does not name, names as null, or names wrongly, reads
/// as `unknown` (Connect protocol, "Error Codes").
pub fn decode(body: []const u8, storage: *const Storage) DecodeError!RpcError {
    return decode_or(body, storage, .unknown);
}

/// Reads an error body whose missing, null or unknown code reads as `fallback`: the code a
/// client takes from the HTTP status (Connect protocol, "HTTP to Error Code").
pub fn decode_or(body: []const u8, storage: *const Storage, fallback: Code) DecodeError!RpcError {
    var tokens = json_read.Tokens.init(body, storage.tokens, storage.octets, storage.cpu_features);
    try tokens.start();
    try tokens.expect(.begin_object);
    const failure = try read_object(&tokens, storage.details, fallback);
    try tokens.finish();
    return failure;
}

/// Reads the members of an error object whose `{` was read. A missing, null or unknown code
/// reads as `fallback`.
pub fn read_object(tokens: *json_read.Tokens, details: []Detail, fallback: Code) DecodeError!RpcError {
    var failure: RpcError = .{ .code = fallback };
    for (0..tokens.reader.input.len + 1) |_| {
        const member = switch (try tokens.next()) {
            .end_object => return failure,
            .name => |name| member_of(name),
            else => return error.UnexpectedToken,
        };
        switch (member) {
            .code => failure.code = try read_code(tokens, fallback),
            .message => failure.message = try tokens.keep_string(),
            .details => failure.details = try read_details(tokens, details),
            .other => try tokens.skip_value(),
        }
    }
    unreachable;
}

/// The code a `code` member names. Proto3 JSON mapping: a null value is the field's default,
/// so a null code is no code, as a missing one is.
fn read_code(tokens: *json_read.Tokens, fallback: Code) DecodeError!Code {
    return switch (try tokens.next()) {
        .null => fallback,
        .string => |name| code_of(name, fallback),
        else => error.UnexpectedToken,
    };
}

const Member = enum { code, message, details, other };

fn member_of(name: []const u8) Member {
    return std.meta.stringToEnum(Member, name) orelse .other;
}

fn code_of(name: []const u8, fallback: Code) Code {
    const code = Code.from_name(name) orelse return fallback;
    // An error is never `ok`, so the name is as wrong as an unknown one.
    return if (code == .ok) fallback else code;
}

fn read_details(tokens: *json_read.Tokens, details: []Detail) json_read.Error![]const Detail {
    try tokens.expect(.begin_array);
    var count: usize = 0;
    for (0..tokens.reader.input.len + 1) |_| {
        switch (try tokens.next()) {
            .end_array => return details[0..count],
            .begin_object => {},
            else => return error.UnexpectedToken,
        }
        if (count == details.len) return error.TooManyDetails;
        details[count] = try read_detail(tokens);
        count += 1;
    }
    unreachable;
}

fn read_detail(tokens: *json_read.Tokens) json_read.Error!Detail {
    var detail: Detail = .{ .type_name = "", .value = "" };
    for (0..tokens.reader.input.len + 1) |_| {
        const name = switch (try tokens.next()) {
            .end_object => return detail,
            .name => |name| name,
            else => return error.UnexpectedToken,
        };
        if (std.mem.eql(u8, name, "type")) {
            detail.type_name = try tokens.keep_string();
        } else if (std.mem.eql(u8, name, "value")) {
            detail.value = try tokens.keep_base64();
        } else try tokens.skip_value();
    }
    unreachable;
}

const testing = std.testing;
const fuzz_input = @import("stdx").testing.fuzz_input;
const test_cpu_features = @import("codec_test_support.zig").cpu_features;

test "an error body is written with its code's name and unpadded details" {
    var buffer: [256]u8 = undefined;
    const failure: RpcError = .{ .code = .unavailable, .message = "busy", .details = &.{.{ .type_name = "a.B", .value = &.{0xff} }} };
    try testing.expectEqualStrings(
        "{\"code\":\"unavailable\",\"message\":\"busy\",\"details\":[{\"type\":\"a.B\",\"value\":\"/w\"}]}",
        try encode(&failure, &buffer, test_cpu_features),
    );
}

test "an error body reads back, with padding, unknown members and an unknown code" {
    var tokens: [64]u8 = undefined;
    var octets: [64]u8 = undefined;
    var details: [2]Detail = undefined;
    const storage: Storage = .{ .tokens = &tokens, .octets = &octets, .details = &details, .cpu_features = test_cpu_features };
    const body = "{\"code\":\"not_found\",\"debug\":{\"x\":[1]},\"details\":[{\"type\":\"a.B\",\"value\":\"/w==\",\"debug\":1}]}";
    const failure = try decode(body, &storage);
    try testing.expectEqual(Code.not_found, failure.code);
    try testing.expectEqualSlices(u8, &.{0xff}, failure.details[0].value);
    try testing.expectEqual(Code.unknown, (try decode("{\"code\":\"teapot\"}", &storage)).code);
    try testing.expectEqual(Code.unknown, (try decode("{\"code\":\"ok\"}", &storage)).code);
    try testing.expectError(error.TooManyDetails, decode("{\"details\":[{},{},{}]}", &storage));
    // Connect protocol, "Error End-Stream": a detail's value is in the standard alphabet.
    try testing.expectError(error.InvalidBase64, decode("{\"details\":[{\"type\":\"a.B\",\"value\":\"_w\"}]}", &storage));
}

test "a detail longer than one piece writes the base64 that std.base64 writes" {
    var value: [100]u8 = undefined;
    for (&value, 0..) |*octet, index| octet.* = @truncate(index * 7);
    const failure: RpcError = .{ .code = .internal, .details = &.{.{ .type_name = "a.B", .value = &value }} };
    var buffer: [512]u8 = undefined;
    const body = try encode(&failure, &buffer, test_cpu_features);
    var reference: [256]u8 = undefined;
    const want = std.base64.standard_no_pad.Encoder.encode(&reference, &value);
    try testing.expect(std.mem.indexOf(u8, body, want) != null);
    var tokens: [256]u8 = undefined;
    var octets: [256]u8 = undefined;
    var details: [2]Detail = undefined;
    const back = try decode(body, &.{ .tokens = &tokens, .octets = &octets, .details = &details, .cpu_features = test_cpu_features });
    try testing.expectEqualSlices(u8, &value, back.details[0].value);
}

/// What a fuzz input of the error body's property holds at most.
const fuzz_input_len_max = 256;
/// Storage for an encoded body: a JSON escape writes up to six octets for one.
const fuzz_encoded_len_max = 2048;
const fuzz_details_max = 4;

fn fuzz_body(_: void, smith: *testing.Smith) anyerror!void {
    var input: [fuzz_input_len_max]u8 = @splat(0);
    const body = input[0..smith.slice(&input)];
    var tokens: [fuzz_input_len_max]u8 = @splat(0);
    var octets: [fuzz_input_len_max]u8 = @splat(0);
    var details: [fuzz_details_max]Detail = @splat(.{ .type_name = "", .value = "" });
    const storage: Storage = .{ .tokens = &tokens, .octets = &octets, .details = &details, .cpu_features = test_cpu_features };
    const first = decode(body, &storage) catch return;
    var written: [fuzz_encoded_len_max]u8 = @splat(0);
    const encoded = try encode(&first, &written, test_cpu_features);
    var tokens_again: [fuzz_encoded_len_max]u8 = @splat(0);
    var octets_again: [fuzz_encoded_len_max]u8 = @splat(0);
    var details_again: [fuzz_details_max]Detail = @splat(.{ .type_name = "", .value = "" });
    const again = try decode(encoded, &.{ .tokens = &tokens_again, .octets = &octets_again, .details = &details_again, .cpu_features = test_cpu_features });
    try testing.expectEqual(first.code, again.code);
    try testing.expectEqualStrings(first.message, again.message);
    try testing.expectEqual(first.details.len, again.details.len);
    for (first.details, again.details) |detail, back| {
        try testing.expectEqualStrings(detail.type_name, back.type_name);
        try testing.expectEqualSlices(u8, detail.value, back.value);
    }
}

test "fuzz: an error body that reads writes back to one that reads the same" {
    try testing.fuzz({}, fuzz_body, .{ .corpus = fuzz_input.slices(&.{
        "{\"code\":\"not_found\",\"message\":\"d\\u00e9j\\u00e0\",\"details\":[{\"type\":\"a.B\",\"value\":\"/w==\"}]}",
        "{\"code\":\"teapot\",\"debug\":{\"x\":[1]}}",
        "{\"code\":null,\"message\":\"\\ud83d\\ude00\"}",
    }) });
}
