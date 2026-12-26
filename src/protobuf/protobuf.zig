//! protobuf: the binary encoding and the proto3 JSON mapping of protocol buffers, over structs
//! that `protoc-gen-connect-zig` generates, with no allocator and no I/O (docs/design.md §4).
//!
//! A generated message is a struct whose `pub const protobuf: Descriptor` names its fields.
//! `Decoder.decode`, `Encoder.encode` and `encoded_len` read that table at comptime. A program
//! makes one `Decoder` and one `Encoder` as it starts, with the CPU features it detected once,
//! and decodes and encodes either format with their one call each, whose options it writes at
//! the call site (decision 53). A decode copies nothing: strings, bytes and repeated fields point
//! into the input, which must outlive the message, unless `.storage` names a buffer for the
//! repeated fields of a program that reads every field (decision 37). The caller owns every
//! buffer.
const std = @import("std");
const json = @import("stdx").encoding.json;
const platform = @import("stdx").platform;

pub const constants = @import("constants.zig");

const files = struct {
    pub const wire = @import("wire.zig");
    pub const descriptor = @import("descriptor.zig");
    pub const scalar = @import("scalar.zig");
    pub const repeated = @import("repeated.zig");
    pub const decode = @import("decode.zig");
    pub const decode_run = @import("decode_run.zig");
    pub const call_options = @import("call_options.zig");
    pub const encode = @import("encode.zig");
    pub const json_scalar = @import("json_scalar.zig");
    pub const json_base64 = @import("json_base64.zig");
    pub const json_float = @import("json_float.zig");
    pub const json_encode = @import("json_encode.zig");
    pub const json_decode = @import("json_decode.zig");
    pub const json_decode_wkt = @import("json_decode_wkt.zig");
    pub const transcoding_decode = @import("transcoding/transcoding_decode.zig");
    pub const transcoding_encode = @import("transcoding/transcoding_encode.zig");
    pub const transcoding_raw = @import("transcoding/transcoding_raw.zig");
    pub const any = @import("any.zig");
    pub const time_text = @import("time_text.zig");
    pub const wkt = @import("wkt.zig");
    pub const decoder = @import("decoder.zig");
    pub const encoder = @import("encoder.zig");
};

/// A field's type in the .proto file.
pub const Kind = files.descriptor.Kind;
/// The wire type a field's tag carries (protobuf encoding guide, "Message Structure").
pub const WireType = files.wire.WireType;
pub const Field = files.descriptor.Field;
pub const FieldOptions = files.descriptor.FieldOptions;
/// A hand-written message's field, numbered by a member of its `FieldNumber` enum.
pub const field_of = files.descriptor.field_of;
pub const Descriptor = files.descriptor.Descriptor;
pub const EnumValue = files.descriptor.EnumValue;
pub const EnumDescriptor = files.descriptor.EnumDescriptor;
/// Where a decoded repeated field's elements lie.
pub const View = files.descriptor.View;
/// The fields a message does not know, which a generated message keeps (decision 24).
pub const Unknown = files.descriptor.Unknown;
pub const Repeated = files.repeated.Repeated;
pub const Lazy = files.repeated.Lazy;
/// What a binary decode refuses an input with.
pub const Error = files.decode.Error;
/// What a binary encode and `encoded_len` fail with.
pub const EncodeError = files.encode.Error;

/// The encoding a decode reads or an encode writes: `.binary`, `.json` or `.http` (decisions 53
/// and 57).
pub const Format = files.call_options.Format;
/// One field that a transcoded request's path or query names, with its value's text (decision 57).
pub const FieldText = files.transcoding_decode.FieldText;
/// Why one text cannot fill the field a path names, which a route asks of each variable of a
/// path template at compile time (decision 57).
pub const field_text_refusal = files.transcoding_decode.field_text_refusal;
pub const FieldTextRefusal = files.transcoding_decode.FieldTextRefusal;
/// Decodes either format with the program's CPU features, which it takes once, at `init`.
pub const Decoder = files.decoder.Decoder;
/// Encodes either format with the program's CPU features, which it takes once, at `init`.
pub const Encoder = files.encoder.Encoder;
/// What a decode took of its `.storage` (decision 37).
pub const StorageUsage = files.decoder.StorageUsage;

/// The bytes a binary `Encoder.encode` writes for `message`.
pub fn encoded_len(comptime T: type, message: *const T) EncodeError!usize {
    return files.encode.encoded_len(T, message);
}

/// What a JSON encode fails with.
pub const JsonEncodeError = files.json_scalar.EncodeError;
/// What a JSON decode and an HTTP decode refuse a text with, or fail with for want of space.
pub const JsonDecodeError = files.json_scalar.DecodeError;
/// What an HTTP encode fails with: a JSON encode's errors, and a `response_body` that names no
/// field.
pub const HttpEncodeError = files.transcoding_encode.Error;

/// The well-known types with their own JSON form (design §5).
pub const wkt = struct {
    pub const Timestamp = files.wkt.Timestamp;
    pub const Duration = files.wkt.Duration;
    pub const Empty = files.wkt.Empty;
    pub const FieldMask = files.wkt.FieldMask;
    pub const Any = files.wkt.Any;
    pub const DoubleValue = files.wkt.DoubleValue;
    pub const FloatValue = files.wkt.FloatValue;
    pub const Int64Value = files.wkt.Int64Value;
    pub const UInt64Value = files.wkt.UInt64Value;
    pub const Int32Value = files.wkt.Int32Value;
    pub const UInt32Value = files.wkt.UInt32Value;
    pub const BoolValue = files.wkt.BoolValue;
    pub const StringValue = files.wkt.StringValue;
    pub const BytesValue = files.wkt.BytesValue;
    pub const NullValue = files.wkt.NullValue;
    pub const Struct = files.wkt.Struct;
    pub const Value = files.wkt.Value;
    pub const ListValue = files.wkt.ListValue;
};

/// The value of the last entry of a map field whose key is `key` ("Maps": the last key wins).
pub const map_get = files.repeated.map_get;

test "the root exports the names a program calls" {
    try @import("public_names").expect(@This(), &.{
        "constants",       "Kind",            "Field",              "Descriptor",       "EnumValue", "EnumDescriptor",
        "View",            "Unknown",         "Repeated",           "Lazy",             "Error",     "EncodeError",
        "Decoder",         "Encoder",         "StorageUsage",       "encoded_len",      "Format",    "map_get",
        "JsonEncodeError", "JsonDecodeError", "wkt",                "FieldOptions",     "field_of",  "WireType",
        "FieldText",       "HttpEncodeError", "field_text_refusal", "FieldTextRefusal",
    });
}

test "the decoder and the encoder each hold one call" {
    try @import("public_names").expect(Decoder, &.{ "init", "decode" });
    try @import("public_names").expect(Encoder, &.{ "init", "encode" });
}

test {
    std.testing.refAllDecls(files);
    _ = @import("protobuf_test.zig");
    _ = @import("protobuf_json_test.zig");
    _ = @import("protobuf_json_map_test.zig");
    _ = @import("protobuf_json_wkt_test.zig");
    _ = @import("protobuf_group_test.zig");
    _ = @import("protobuf_unknown_test.zig");
    _ = @import("protobuf_closed_test.zig");
    _ = @import("protobuf_fast_path_test.zig");
    _ = @import("protobuf_fast_path_message_test.zig");
    _ = @import("protobuf_fast_path_flat_test.zig");
    _ = @import("protobuf_storage_test.zig");
    _ = @import("protobuf_json_storage_test.zig");
    _ = @import("protobuf_fast_path_number_test.zig");
    _ = @import("protobuf_round_trip_test.zig");
    _ = @import("protobuf_json_round_trip_test.zig");
    _ = @import("transcoding/transcoding_decode_test.zig");
    _ = @import("transcoding/transcoding_encode_test.zig");
    _ = @import("transcoding/transcoding_forms_test.zig");
    _ = @import("transcoding/transcoding_raw_test.zig");
    _ = @import("transcoding/transcoding_fuzz_test.zig");
}
