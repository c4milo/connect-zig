//! A transcoded error's body: the error as a `google.rpc.Status`, in JSON (google/rpc/status.proto;
//! decision 57). The HTTP status is the one `google/rpc/code.proto` gives the code, which
//! `Code.http_status` holds.
//!
//! A detail is an Any, whose JSON spells the message in its own type's JSON. So a detail goes
//! out only when its type is one an Any may name: a well-known type, or a type of the
//! program's `protobuf_any_types` (decision 21). An error with a detail of another type goes
//! out with no detail at all: a client then reads the code and the message, and no half list.
const std = @import("std");
const assert = std.debug.assert;
const proto = @import("protobuf");
const platform = @import("stdx").platform;
const rpc_error = @import("../rpc_error.zig");
const constants = @import("../constants.zig");
const RpcError = rpc_error.RpcError;
const Status = rpc_error.Status;

pub const EncodeError = proto.JsonEncodeError;

/// Where `encode` builds an error's body. Each area is the caller's.
pub const Storage = struct {
    /// The JSON text, which `encode` returns.
    text: []u8,
    /// The error as a binary `google.rpc.Status`, which the JSON is written from.
    binary: []u8,
    /// One detail's type URL at a time.
    type_url: []u8,
};

/// Writes `failure` as a `google.rpc.Status` in JSON into `storage.text`.
pub fn encode(failure: *const RpcError, storage: *const Storage, cpu_features: platform.CpuFeatures) EncodeError![]const u8 {
    assert(failure.code != .ok);
    const encoder: proto.Encoder = .init(cpu_features);
    if (failure.details.len != 0) {
        if (detailed(failure, &encoder, storage, cpu_features)) |text| return text;
    }
    const bare: Status = .{ .code = @intFromEnum(failure.code), .message = failure.message };
    return encoder.encode(Status, &bare, storage.text, .{ .format = .json, .any_types = &.{} });
}

/// The error with each of its details, or null when one finds no space or is no message the
/// JSON can spell. The details go through the binary Status that gRPC carries, whose decode
/// reads them where they are, so no list of them takes space here.
fn detailed(failure: *const RpcError, encoder: *const proto.Encoder, storage: *const Storage, cpu_features: platform.CpuFeatures) ?[]const u8 {
    const bytes = rpc_error.encode_status(failure.*, storage.binary, storage.type_url) catch return null;
    const decoder: proto.Decoder = .init(cpu_features);
    const whole = decoder.decode(Status, bytes, .{ .format = .binary, .storage = null, .storage_usage = null }) catch return null;
    return encoder.encode(Status, &whole, storage.text, .{ .format = .json, .any_types = &.{} }) catch null;
}

const testing = std.testing;
const test_cpu_features = @import("../codec_test_support.zig").cpu_features;
const test_buffer_len = 512;

const TestBuffers = struct {
    text: [test_buffer_len]u8 = undefined,
    binary: [test_buffer_len]u8 = undefined,
    type_url: [test_buffer_len]u8 = undefined,

    fn storage(buffers: *TestBuffers) Storage {
        return .{ .text = &buffers.text, .binary = &buffers.binary, .type_url = &buffers.type_url };
    }
};

test "an error is a google.rpc.Status in JSON, with the code's number" {
    var buffers: TestBuffers = .{};
    const text = try encode(&.{ .code = .not_found, .message = "no such book" }, &buffers.storage(), test_cpu_features);
    try testing.expectEqualStrings("{\"code\":5,\"message\":\"no such book\"}", text);
    try testing.expectEqualStrings("{\"code\":13}", try encode(&.{ .code = .internal }, &buffers.storage(), test_cpu_features));
}

test "a detail of a well-known type is an Any in JSON" {
    var buffers: TestBuffers = .{};
    // A Duration of 2 seconds, and a StringValue of "x".
    const details = [_]rpc_error.Detail{
        .{ .type_name = "google.protobuf.Duration", .value = &.{ 0x08, 2 } },
        .{ .type_name = "google.protobuf.StringValue", .value = &.{ 0x0a, 1, 'x' } },
    };
    const text = try encode(&.{ .code = .unavailable, .message = "later", .details = &details }, &buffers.storage(), test_cpu_features);
    try testing.expectEqualStrings("{\"code\":14,\"message\":\"later\",\"details\":[" ++
        "{\"@type\":\"type.googleapis.com/google.protobuf.Duration\",\"value\":\"2s\"}," ++
        "{\"@type\":\"type.googleapis.com/google.protobuf.StringValue\",\"value\":\"x\"}]}", text);
}

const test_bare = "{\"code\":9,\"message\":\"m\"}";

fn encode_details(details: []const rpc_error.Detail, storage: *const Storage) EncodeError![]const u8 {
    return encode(&.{ .code = .failed_precondition, .message = "m", .details = details }, storage, test_cpu_features);
}

test "an error with a detail the JSON cannot spell goes out with no detail" {
    var buffers: TestBuffers = .{};
    // A type no Any here may name (decision 21), beside one it may.
    const unknown = [_]rpc_error.Detail{
        .{ .type_name = "google.protobuf.Duration", .value = &.{ 0x08, 2 } },
        .{ .type_name = "test.Unknown", .value = "" },
    };
    try testing.expectEqualStrings(test_bare, try encode_details(&unknown, &buffers.storage()));
    // A value that is no encoding of its type.
    const malformed = [_]rpc_error.Detail{.{ .type_name = "google.protobuf.Duration", .value = &.{0x08} }};
    try testing.expectEqualStrings(test_bare, try encode_details(&malformed, &buffers.storage()));
}

test "an error whose details find no space goes out with no detail" {
    var buffers: TestBuffers = .{};
    const one: rpc_error.Detail = .{ .type_name = "google.protobuf.Empty", .value = "" };
    // More details than a Status carries here.
    const many = [_]rpc_error.Detail{one} ** (constants.limits.details_max + 1);
    try testing.expectEqualStrings(test_bare, try encode_details(&many, &buffers.storage()));
    const most = [_]rpc_error.Detail{one} ** 2;
    try testing.expect(std.mem.indexOf(u8, try encode_details(&most, &buffers.storage()), "google.protobuf.Empty\"},{") != null);
    // A type URL with no space, and one that fits exactly.
    const url_len = rpc_error.type_url_prefix.len + one.type_name.len;
    var storage = buffers.storage();
    storage.type_url = buffers.type_url[0 .. url_len - 1];
    try testing.expectEqualStrings(test_bare, try encode_details(&.{one}, &storage));
    storage.type_url = buffers.type_url[0..url_len];
    try testing.expect(std.mem.indexOf(u8, try encode_details(&.{one}, &storage), "google.protobuf.Empty") != null);
    // A binary Status with no space.
    storage.binary = buffers.binary[0..8];
    try testing.expectEqualStrings(test_bare, try encode_details(&.{one}, &storage));
}

test "an error that finds no space for its text is refused" {
    var buffers: TestBuffers = .{};
    var storage = buffers.storage();
    storage.text = buffers.text[0..8];
    try testing.expectError(error.NoSpaceLeft, encode(&.{ .code = .internal, .message = "a long message" }, &storage, test_cpu_features));
    // The details do not fit, and the error without them does not fit either.
    const one: rpc_error.Detail = .{ .type_name = "google.protobuf.Empty", .value = "" };
    try testing.expectError(error.NoSpaceLeft, encode_details(&.{one}, &storage));
}
