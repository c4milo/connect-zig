//! A message's octets in either codec, and the compression of a message as a protocol sends it.
const std = @import("std");
const assert = std.debug.assert;
const proto = @import("protobuf");
const platform = @import("stdx").platform;
const protocol = @import("protocol.zig");
const compression = @import("compression.zig");
const Codec = protocol.Codec;

/// The storage one message takes while it is encoded or decoded. Each area is the caller's.
pub const Scratch = struct {
    /// A message's encoded octets, or a decompressed message.
    message: []u8,
    /// A compressed message, or the binary form of a JSON message.
    work: []u8,
    /// One JSON token's octets.
    tokens: []u8,
    /// Where a decode reads a message's repeated fields, binary or JSON, for a program that reads
    /// every field (decision 37 as amended). Empty, a decode keeps them in the binary message's
    /// octets, or a JSON message's `work`.
    storage: []u8 = &.{},
    /// A count the decode adds one to for each message whose repeated fields did not all fit in
    /// `storage`. Each field that did not fit is parsed again by each read of it, so a count that
    /// grows tells the program to give `storage` more space.
    storage_short: ?*u64 = null,
};

pub const EncodeError = proto.EncodeError || proto.JsonEncodeError || proto.HttpEncodeError;
pub const DecodeError = proto.Error || proto.JsonDecodeError;

/// Encodes `message` in `codec`. JSON is written with the program's CPU features, which the
/// server and the client keep in their `Encoders`.
pub fn encode(comptime T: type, codec: Codec, message: *const T, buffer: []u8, cpu_features: platform.CpuFeatures) EncodeError![]const u8 {
    const encoder: proto.Encoder = .init(cpu_features);
    return switch (codec) {
        .proto => encoder.encode(T, message, buffer, .{ .format = .binary }),
        .json => encoder.encode(T, message, buffer, .{ .format = .json, .any_types = &.{} }),
    };
}

/// Decodes `octets`. A JSON message's strings point into `scratch.work`, a binary one's into
/// `octets`, and either's repeated fields into `scratch.storage` while it has space. The decode checks
/// its input with the program's CPU features, which the server and the client keep in their
/// `Decoders`.
pub fn decode(comptime T: type, codec: Codec, octets: []const u8, scratch: Scratch, cpu_features: platform.CpuFeatures) DecodeError!T {
    const decoder: proto.Decoder = .init(cpu_features);
    return switch (codec) {
        .proto => if (scratch.storage.len == 0) decoder.decode(T, octets, .{ .format = .binary, .storage = null, .storage_usage = null }) else decode_stored(T, &decoder, octets, scratch),
        .json => if (scratch.storage.len == 0) decoder.decode(T, octets, .{ .format = .json, .json = .{ .binary = scratch.work, .tokens = scratch.tokens }, .storage = null, .storage_usage = null, .any_types = &.{} }) else decode_json_stored(T, &decoder, octets, scratch),
    };
}

/// Decodes a binary message into `scratch.storage`, and counts it in `scratch.storage_short` when
/// a field found no space there.
fn decode_stored(comptime T: type, decoder: *const proto.Decoder, octets: []const u8, scratch: Scratch) proto.Error!T {
    var usage: proto.StorageUsage = .{};
    const message = try decoder.decode(T, octets, .{ .format = .binary, .storage = scratch.storage, .storage_usage = &usage });
    count_short(usage, scratch);
    return message;
}

/// Decodes a JSON message as `decode_stored` decodes a binary one (decision 37 as amended).
fn decode_json_stored(comptime T: type, decoder: *const proto.Decoder, octets: []const u8, scratch: Scratch) proto.JsonDecodeError!T {
    var usage: proto.StorageUsage = .{};
    const message = try decoder.decode(T, octets, .{ .format = .json, .json = .{ .binary = scratch.work, .tokens = scratch.tokens }, .storage = scratch.storage, .storage_usage = &usage, .any_types = &.{} });
    count_short(usage, scratch);
    return message;
}

/// Decodes a transcoded request's message: the JSON `octets` of its body, which is what `body`
/// names, then each of `fields`, which the path and the query name (decision 57). A body that is
/// a `google.api.HttpBody` is raw, and takes `content_type` (decision 57 as amended on
/// 2026-12-08). The message's strings point into `scratch.work`, and its repeated fields into
/// `scratch.storage` while it has space.
pub fn decode_http(comptime T: type, octets: []const u8, body: []const u8, content_type: []const u8, fields: []const proto.FieldText, scratch: Scratch, cpu_features: platform.CpuFeatures) DecodeError!T {
    const decoder: proto.Decoder = .init(cpu_features);
    if (scratch.storage.len == 0) {
        return decoder.decode(T, octets, .{ .format = .http, .http = .{ .binary = scratch.work, .tokens = scratch.tokens, .body = body, .content_type = content_type, .fields = fields }, .storage = null, .storage_usage = null, .any_types = &.{} });
    }
    var usage: proto.StorageUsage = .{};
    const message = try decoder.decode(T, octets, .{ .format = .http, .http = .{ .binary = scratch.work, .tokens = scratch.tokens, .body = body, .content_type = content_type, .fields = fields }, .storage = scratch.storage, .storage_usage = &usage, .any_types = &.{} });
    count_short(usage, scratch);
    return message;
}

/// Encodes a transcoded reply's body: `message` as JSON, or its one field that `response_body`
/// names (http.proto, HttpRule.response_body).
pub fn encode_http(comptime T: type, message: *const T, response_body: []const u8, buffer: []u8, cpu_features: platform.CpuFeatures) EncodeError![]const u8 {
    const encoder: proto.Encoder = .init(cpu_features);
    return encoder.encode(T, message, buffer, .{ .format = .http, .http = .{ .response_body = response_body }, .any_types = &.{} });
}

fn count_short(usage: proto.StorageUsage, scratch: Scratch) void {
    if (!usage.short) return;
    if (scratch.storage_short) |count| count.* += 1;
}

/// The octets an envelope's payload holds: as they are, or inflated with `coding`.
pub fn open(compressed: bool, coding: compression.Coding, decoders: compression.Decoders, payload: []const u8, output: []u8, cpu_features: platform.CpuFeatures) (compression.Error || error{CompressedWithoutCoding})![]const u8 {
    if (!compressed) return payload;
    // PROTOCOL-HTTP2.md, "Message-Encoding", and the Connect protocol, "Streaming-Request": a
    // message flagged compressed with no encoding named is an `internal` error.
    if (coding == .identity) return error.CompressedWithoutCoding;
    return compression.decompress(coding, decoders, payload, output, cpu_features);
}

/// The smallest reply message a server compresses. Below it, gzip's header and trailer outweigh
/// what compression saves. A client compresses from `client.Options.compress_len_min` on.
pub const compress_len_min = 1024;

/// A message encoded, and compressed when that saves octets, ready for an envelope or a body.
pub const Prepared = struct {
    octets: []const u8,
    compressed: bool,

    /// Whether the octets went out compressed, as `Reply.head` takes it.
    pub fn body(prepared: Prepared) Body {
        return if (prepared.compressed) .compressed else .plain;
    }
};

/// Whether a response body is compressed in the reply's coding, or plain.
pub const Body = enum { plain, compressed };

/// Encodes `message` into `scratch.message`, then compresses it into `scratch.work` as `compress`
/// decides.
pub fn prepare(comptime T: type, codec: Codec, coding: compression.Coding, encoders: *const compression.Encoders, message: *const T, scratch: Scratch, cpu_features: platform.CpuFeatures) EncodeError!Prepared {
    const octets = try encode(T, codec, message, scratch.message, cpu_features);
    return compress(coding, encoders, octets, scratch.work, cpu_features);
}

/// Compresses a reply's `octets` into `buffer` when `encoders` writes `coding`, the message is
/// long enough, and the coding makes it shorter, and says whether it did.
pub fn compress(coding: compression.Coding, encoders: *const compression.Encoders, octets: []const u8, buffer: []u8, cpu_features: platform.CpuFeatures) Prepared {
    if (coding == .identity or octets.len < compress_len_min) return .{ .octets = octets, .compressed = false };
    if (!encoders.writes(coding)) return .{ .octets = octets, .compressed = false };
    const packed_octets = compression.compress(coding, encoders, octets, buffer, cpu_features) catch return .{ .octets = octets, .compressed = false };
    // A message the coding cannot shrink goes out as it is: the peer would pay to inflate it for nothing.
    if (packed_octets.len >= octets.len) return .{ .octets = octets, .compressed = false };
    return .{ .octets = packed_octets, .compressed = true };
}

/// Compresses a request's `octets` into `buffer` in the coding the client asked for, when the
/// message holds `len_min` octets or more, whether or not the coding shrinks it: the request's
/// head names the coding its message is in, as connect-go sends it (decision 22). A shorter
/// message goes as it is. `encoders` must write `coding`.
pub fn compress_request(coding: compression.Coding, encoders: *const compression.Encoders, octets: []const u8, buffer: []u8, len_min: usize, cpu_features: platform.CpuFeatures) error{NoSpaceLeft}!Prepared {
    assert(encoders.writes(coding));
    if (coding == .identity or octets.len < len_min) return .{ .octets = octets, .compressed = false };
    return .{ .octets = try compression.compress(coding, encoders, octets, buffer, cpu_features), .compressed = true };
}

const testing = std.testing;
const test_cpu_features = @import("codec_test_support.zig").cpu_features;
const test_encoder: proto.Encoder = .init(test_cpu_features);

test "gzip is used only when it shrinks the message" {
    var encoder: compression.GzipEncoder = undefined;
    var buffer: [compress_len_min * 2]u8 = undefined;
    const repetitive = [_]u8{'a'} ** (compress_len_min + 1);
    try testing.expect(compress(.gzip, &.{ .gzip = &encoder }, &repetitive, &buffer, test_cpu_features).compressed);
    // Hash output has no redundancy gzip can find, so its stored form is longer than the input.
    const Sha256 = std.crypto.hash.sha2.Sha256;
    var noise: [compress_len_min]u8 = undefined;
    var block: [Sha256.digest_length]u8 = @splat(0);
    for (0..compress_len_min / block.len) |index| {
        Sha256.hash(&block, &block, .{});
        @memcpy(noise[index * block.len ..][0..block.len], &block);
    }
    const kept = compress(.gzip, &.{ .gzip = &encoder }, &noise, &buffer, test_cpu_features);
    try testing.expect(!kept.compressed);
    try testing.expectEqual(@as(usize, compress_len_min), kept.octets.len);
}

test "a request is compressed from its floor on, even when the coding cannot shrink it" {
    var encoder: compression.GzipEncoder = undefined;
    var buffer: [compress_len_min]u8 = undefined;
    const encoders: compression.Encoders = .{ .gzip = &encoder };
    // gzip's header and trailer make a two-octet message longer, and it goes compressed all the same.
    const tiny = try compress_request(.gzip, &encoders, "hi", &buffer, 0, test_cpu_features);
    try testing.expect(tiny.compressed);
    try testing.expect(tiny.octets.len > "hi".len);
    try testing.expect((try compress_request(.gzip, &encoders, "hi", &buffer, "hi".len, test_cpu_features)).compressed);
    const below = try compress_request(.gzip, &encoders, "hi", &buffer, "hi".len + 1, test_cpu_features);
    try testing.expect(!below.compressed);
    try testing.expectEqualStrings("hi", below.octets);
    try testing.expect(!(try compress_request(.identity, &encoders, "hi", &buffer, 0, test_cpu_features)).compressed);
    try testing.expectError(error.NoSpaceLeft, compress_request(.gzip, &encoders, "hi", buffer[0..1], 0, test_cpu_features));
}

/// A message with a repeated field, which a decode with `.storage` reads into storage.
const Bag = struct {
    numbers: proto.Repeated(u32, .uint32) = .{},
    pub const FieldNumber = enum(u29) { numbers = 1 };
    pub const protobuf: proto.Descriptor = .{ .full_name = "test.Bag", .fields = &.{
        proto.field_of(FieldNumber.numbers, .uint32, .{}),
    } };
};

test "a binary message's repeated fields go into the scratch's storage, and stay in its octets with none" {
    const numbers = [_]u32{ 1, 2, 3 };
    var octets: [compress_len_min]u8 = undefined;
    const encoded = try test_encoder.encode(Bag, &.{ .numbers = .of(&numbers) }, &octets, .{ .format = .binary });
    var storage: [compress_len_min]u8 align(@alignOf(u64)) = undefined;
    const scratch: Scratch = .{ .message = &.{}, .work = &.{}, .tokens = &.{}, .storage = &storage };
    const stored = try decode(Bag, .proto, encoded, scratch, test_cpu_features);
    try testing.expectEqualSlices(u32, &numbers, stored.numbers.items);
    var none = scratch;
    none.storage = &.{};
    const kept = try decode(Bag, .proto, encoded, none, test_cpu_features);
    try testing.expectEqual(@as(usize, 0), kept.numbers.items.len);
    try testing.expectEqual(numbers.len, try kept.numbers.count());
}

test "a binary message whose repeated fields do not fit the storage is counted, and one that fits is not" {
    const numbers = [_]u32{ 1, 2, 3 };
    var octets: [compress_len_min]u8 = undefined;
    const encoded = try test_encoder.encode(Bag, &.{ .numbers = .of(&numbers) }, &octets, .{ .format = .binary });
    var storage: [compress_len_min]u8 align(@alignOf(u64)) = undefined;
    var short: u64 = 0;
    var scratch: Scratch = .{ .message = &.{}, .work = &.{}, .tokens = &.{}, .storage = &storage, .storage_short = &short };
    _ = try decode(Bag, .proto, encoded, scratch, test_cpu_features);
    try testing.expectEqual(@as(u64, 0), short);
    // Storage for two of the three numbers.
    scratch.storage = storage[0 .. 2 * @sizeOf(u32)];
    const kept = try decode(Bag, .proto, encoded, scratch, test_cpu_features);
    try testing.expectEqual(@as(u64, 1), short);
    try testing.expectEqual(numbers.len, try kept.numbers.count());
    // A scratch with no storage keeps the fields in the message by choice, so none is counted.
    scratch.storage = &.{};
    _ = try decode(Bag, .proto, encoded, scratch, test_cpu_features);
    try testing.expectEqual(@as(u64, 1), short);
}

/// The JSON of a `Bag` holding 1, 2 and 3.
const bag_json = "{\"numbers\":[1,2,3]}";

test "a JSON message's repeated fields go into the scratch's storage, and stay in its binary with none" {
    const numbers = [_]u32{ 1, 2, 3 };
    var work: [compress_len_min]u8 = undefined;
    var tokens: [compress_len_min]u8 = undefined;
    var storage: [compress_len_min]u8 align(@alignOf(u64)) = undefined;
    const scratch: Scratch = .{ .message = &.{}, .work = &work, .tokens = &tokens, .storage = &storage };
    const stored = try decode(Bag, .json, bag_json, scratch, test_cpu_features);
    try testing.expectEqualSlices(u32, &numbers, stored.numbers.items);
    var none = scratch;
    none.storage = &.{};
    const kept = try decode(Bag, .json, bag_json, none, test_cpu_features);
    try testing.expectEqual(@as(usize, 0), kept.numbers.items.len);
    try testing.expectEqual(numbers.len, try kept.numbers.count());
}

test "a JSON message whose repeated fields do not fit the storage is counted, and one that fits is not" {
    const numbers = [_]u32{ 1, 2, 3 };
    var work: [compress_len_min]u8 = undefined;
    var tokens: [compress_len_min]u8 = undefined;
    var storage: [compress_len_min]u8 align(@alignOf(u64)) = undefined;
    var short: u64 = 0;
    var scratch: Scratch = .{ .message = &.{}, .work = &work, .tokens = &tokens, .storage = &storage, .storage_short = &short };
    _ = try decode(Bag, .json, bag_json, scratch, test_cpu_features);
    try testing.expectEqual(@as(u64, 0), short);
    // Storage for two of the three numbers.
    scratch.storage = storage[0 .. 2 * @sizeOf(u32)];
    const kept = try decode(Bag, .json, bag_json, scratch, test_cpu_features);
    try testing.expectEqual(@as(u64, 1), short);
    try testing.expectEqual(numbers.len, try kept.numbers.count());
    // A scratch with no storage keeps the fields in its binary by choice, so none is counted.
    scratch.storage = &.{};
    _ = try decode(Bag, .json, bag_json, scratch, test_cpu_features);
    try testing.expectEqual(@as(u64, 1), short);
}
