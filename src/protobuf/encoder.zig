//! `Encoder`: what writes a message, binary, proto3 JSON or HTTP transcoding, with the program's
//! CPU features. A program makes one as it starts, with the features it detected once, and encodes
//! with it from then on. The binary encoding uses no CPU feature; it is the encoder's so that a
//! program writes either form with one call (decision 53).
const std = @import("std");
const json = @import("stdx").encoding.json;
const platform = @import("stdx").platform;
const wire = @import("wire.zig");
const encode_file = @import("encode.zig");
const json_encode = @import("json_encode.zig");
const transcoding_encode = @import("transcoding/transcoding_encode.zig");
const transcoding_raw = @import("transcoding/transcoding_raw.zig");
const json_scalar = @import("json_scalar.zig");
const any = @import("any.zig");
const call_options = @import("call_options.zig");

/// Decision 53: `encode` takes its options as a struct literal of any type, which `call_options`
/// checks at compile time, in place of a named options type (pepegrillo's API guide, section
/// 3.6): a named type would keep the format to run time.
pub const Encoder = struct {
    /// The CPU features the JSON writer runs with: the program's, which it detects once with
    /// stdx's `platform.CpuFeatures.detect`.
    cpu_features: platform.CpuFeatures,

    pub fn init(cpu_features: platform.CpuFeatures) Encoder {
        return .{ .cpu_features = cpu_features };
    }

    /// Writes `message` into `output`, from its start, as `options` says, and returns the octets
    /// written (decision 53, `call_options`):
    ///
    /// - `.format = .binary`: the binary encoding, fields in number order ("Field Order").
    ///   `encoded_len` gives its length.
    /// - `.format = .json`: one proto3 JSON text. An Any names its type from the well-known types
    ///   and `.any_types` (decision 21).
    /// - `.format = .http`: the body of a transcoded response, in JSON (decision 57).
    ///   `.http.response_body` says what the body is, as the rule's `HttpRule.response_body`
    ///   does: "" for the message, and a field's .proto name for that field's value, which is
    ///   written when it holds its default too. A body that is a `google.api.HttpBody` is its
    ///   `data`, raw (decision 57 as amended on 2026-12-08).
    ///
    /// Each call compiles to the private function its options name.
    pub inline fn encode(encoder: *const Encoder, comptime T: type, message: *const T, output: []u8, options: anytype) EncodeFailure(@TypeOf(options))![]const u8 {
        const plan = comptime call_options.encode_plan(@TypeOf(options));
        if (comptime plan.format == .binary) return encode_binary(T, message, output);
        if (comptime plan.format == .http) return encode_http(encoder, T, message, options.http.response_body, output, comptime registry_of(plan.any_types));
        return encode_json(encoder, T, message, output, comptime registry_of(plan.any_types));
    }
};

/// What an encode with options of the type `O` fails with: `EncodeError` for the binary
/// encoding, `JsonEncodeError` for JSON, and `HttpEncodeError` for HTTP transcoding.
fn EncodeFailure(comptime O: type) type {
    return switch (call_options.encode_plan(O).format) {
        .binary => encode_file.Error,
        .json => json_scalar.EncodeError,
        .http => transcoding_encode.Error,
    };
}

/// The types an Any may name: the well-known types, and the program's when it names some.
fn registry_of(comptime any_types: []const type) []const type {
    return if (any_types.len == 0) any.types else any.with(any_types);
}

fn encode_binary(comptime T: type, message: *const T, buffer: []u8) encode_file.Error![]u8 {
    var writer: wire.Writer = .{ .buffer = buffer };
    try encode_file.encode_into(T, message, &writer);
    return writer.written();
}

/// The old `encode_json`'s two calls, kept as they were: through one call, the compiler laid out
/// the benchmark's JSON encode of `small` in 1,368 instructions where this takes 1,320.
fn encode_json(encoder: *const Encoder, comptime T: type, message: *const T, buffer: []u8, comptime registry: []const type) json_scalar.EncodeError![]const u8 {
    return encode_json_registry(T, message, buffer, encoder.cpu_features, registry);
}

fn encode_json_registry(comptime T: type, message: *const T, buffer: []u8, cpu_features: platform.CpuFeatures, comptime registry: []const type) json_scalar.EncodeError![]const u8 {
    var text = json.TextWriter.init(buffer, .text, cpu_features);
    try json_encode.write_message(T, message, &text, registry);
    return text.written();
}

fn encode_http(encoder: *const Encoder, comptime T: type, message: *const T, response_body: []const u8, buffer: []u8, comptime registry: []const type) transcoding_encode.Error![]const u8 {
    // httpbody.proto: a reply that is a `google.api.HttpBody`, or whose body is one, is its
    // `data`, raw (decision 57 as amended on 2026-12-08).
    if (transcoding_raw.data_of(T, message, response_body)) |data| {
        if (data.len > buffer.len) return error.NoSpaceLeft;
        @memcpy(buffer[0..data.len], data);
        return buffer[0..data.len];
    }
    var text = json.TextWriter.init(buffer, .text, encoder.cpu_features);
    try transcoding_encode.write(T, message, response_body, &text, registry);
    return text.written();
}
