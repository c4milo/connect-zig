//! `Decoder`: what decodes a message, binary, JSON or HTTP transcoding, with the program's CPU
//! features. A program makes one as it starts, with the features it detected once, and decodes with
//! it from then on. The decode checks each string of its input for UTF-8 with those features, once:
//! a repeated field's iterator and `Lazy.get` read the checked bytes later and check them no more.
const std = @import("std");
const platform = @import("stdx").platform;
const constants = @import("constants.zig");
const decode_file = @import("decode.zig");
const json_decode = @import("json_decode.zig");
const transcoding_decode = @import("transcoding/transcoding_decode.zig");
const json_scalar = @import("json_scalar.zig");
const any = @import("any.zig");
const call_options = @import("call_options.zig");

/// What a decode took of its `.storage`: the octets it filled from the start, and whether a
/// repeated field or a `Lazy` field found no space. Such a field points into the input, and each
/// read of it parses it again, so a program that sees `short` gives the decode more storage
/// (decision 37).
pub const StorageUsage = struct {
    octets: usize = 0,
    short: bool = false,
};

/// Decision 53: `decode` takes its options as a struct literal of any type, which
/// `call_options` checks at compile time, in place of a named options type (pepegrillo's API
/// guide, section 3.6): a named type would keep `null` and the format to run time.
pub const Decoder = struct {
    /// The CPU features each check of the input runs with: the program's, which it detects once
    /// with stdx's `platform.CpuFeatures.detect`.
    cpu_features: platform.CpuFeatures,

    pub fn init(cpu_features: platform.CpuFeatures) Decoder {
        return .{ .cpu_features = cpu_features };
    }

    /// Decodes `input` as a `T`, as `options` says (decision 53, `call_options`):
    ///
    /// - `.format = .binary`: `input` is the binary encoding. Strings and bytes point into it,
    ///   and so does each repeated field when `.storage` is `null`.
    /// - `.format = .json`: `input` is a proto3 JSON text, which the transcoder writes as the
    ///   binary encoding into `.json.binary`, reading one token at a time into `.json.tokens`
    ///   (decision 9). Strings and bytes point into `.json.binary`.
    /// - `.format = .http`: `input` is the JSON body of a transcoded request, and `.http.fields`
    ///   the fields its path and its query name (`FieldText`). `.http.body` says what the body is,
    ///   as the rule's `HttpRule.body` does: "*" for the message, a field's .proto name for that
    ///   field's value, and "" for a request with no body, whose `input` is empty. The
    ///   transcoder writes the body and then the fields as one binary encoding into
    ///   `.http.binary`, which strings and bytes point into (decision 57). A field of the path
    ///   or the query wins over the body's. A field that is not repeated takes one of
    ///   `.http.fields`, which holds at most `constants.limits.http_fields_max`. A body that is a
    ///   `google.api.HttpBody` is raw: `input` is its `data`, and `.http.content_type`, the
    ///   request's Content-Type, its `content_type` (decision 57 as amended on 2026-12-08).
    /// - `.storage`: the buffer the decode reads each repeated field's elements into while it has
    ///   space, so a later read of them parses nothing again, and a binary decode each `Lazy`
    ///   field's message too (decision 37). A program that reads every field passes one. A field
    ///   that finds no space stays a view of the input. The message points into the storage, which
    ///   must outlive it.
    /// - `.storage_usage`: what the decode took of `.storage`, and whether a field found no space.
    /// - `.any_types`: the types a JSON Any may name besides the well-known types (decision 21).
    ///
    /// A JSON or an HTTP decode with storage takes what the decode with none takes, and refuses
    /// what it refuses. That decode reads one level, so a message that the stored decode refuses
    /// below its top level is decoded as it would decode it, with nothing in `.storage`: a list
    /// element's field that the text names twice, which it leaves for the read of the element.
    ///
    /// Each call compiles to the private function its options name, and no option is tested as
    /// it runs. `decode` is `inline`: as a plain function, of which each set of options makes a
    /// copy, it took the benchmark's routed call of `medium` 84 more instructions.
    pub inline fn decode(decoder: *const Decoder, comptime T: type, input: []const u8, options: anytype) DecodeFailure(@TypeOf(options))!T {
        const plan = comptime call_options.decode_plan(@TypeOf(options));
        if (comptime plan.format == .json) {
            const registry = comptime registry_of(plan.any_types);
            if (comptime !plan.stores) return json_views(decoder, T, input, options.json.binary, options.json.tokens, registry);
            if (comptime !plan.reports) return json_stored(decoder, T, input, options.json.binary, options.json.tokens, options.storage, registry);
            return json_stored_usage(decoder, T, input, options.json.binary, options.json.tokens, options.storage, options.storage_usage, registry);
        }
        if (comptime plan.format == .http) {
            const registry = comptime registry_of(plan.any_types);
            const bytes = try transcoding_decode.transcode(T, input, options.http.body, options.http.content_type, options.http.fields, options.http.binary, options.http.tokens, decoder.cpu_features, registry);
            if (comptime !plan.stores) return decode_transcoded(T, bytes);
            if (comptime !plan.reports) return transcoded_stored(decoder, T, bytes, options.storage);
            return transcoded_stored_usage(decoder, T, bytes, options.storage, options.storage_usage);
        }
        if (comptime !plan.stores) return binary_views(decoder, T, input);
        if (comptime !plan.reports) return binary_stored(decoder, T, input, options.storage);
        return binary_stored_usage(decoder, T, input, options.storage, options.storage_usage);
    }
};

/// What a decode with options of the type `O` fails with: `Error` for the binary encoding, and
/// `JsonDecodeError` for JSON and for HTTP transcoding.
fn DecodeFailure(comptime O: type) type {
    return switch (call_options.decode_plan(O).format) {
        .binary => decode_file.Error,
        .json, .http => json_scalar.DecodeError,
    };
}

/// The types an Any may name: the well-known types, and the program's when it names some.
fn registry_of(comptime any_types: []const type) []const type {
    return if (any_types.len == 0) any.types else any.with(any_types);
}

fn binary_views(decoder: *const Decoder, comptime T: type, bytes: []const u8) decode_file.Error!T {
    // "Size Limitations": a message holds less than 2 GiB.
    if (bytes.len > constants.limits.message_len_max) return error.LengthTooLarge;
    return decode_file.decode_depth(T, bytes, constants.limits.depth_max, .checked, &decoder.cpu_features);
}

fn binary_stored(decoder: *const Decoder, comptime T: type, bytes: []const u8, storage: []u8) decode_file.Error!T {
    // Its own body, not a call of `binary_stored_usage`: through that call, the compiler laid out
    // the benchmark's decode and walk of `varints` in 2,225 instructions where this takes 2,022.
    if (bytes.len > constants.limits.message_len_max) return error.LengthTooLarge;
    var store: decode_file.Store = .{ .buffer = storage, .cpu_features = &decoder.cpu_features };
    return decode_file.decode_depth(T, bytes, constants.limits.depth_max, .stored, &store);
}

fn binary_stored_usage(decoder: *const Decoder, comptime T: type, bytes: []const u8, storage: []u8, usage: *StorageUsage) decode_file.Error!T {
    if (bytes.len > constants.limits.message_len_max) return error.LengthTooLarge;
    var store: decode_file.Store = .{ .buffer = storage, .cpu_features = &decoder.cpu_features };
    const message = try decode_file.decode_depth(T, bytes, constants.limits.depth_max, .stored, &store);
    usage.* = .{ .octets = store.len, .short = store.short };
    return message;
}

fn json_views(decoder: *const Decoder, comptime T: type, text: []const u8, binary: []u8, tokens: []u8, comptime registry: []const type) json_scalar.DecodeError!T {
    return decode_transcoded(T, try json_decode.transcode(T, text, binary, tokens, decoder.cpu_features, registry));
}

fn json_stored(decoder: *const Decoder, comptime T: type, text: []const u8, binary: []u8, tokens: []u8, storage: []u8, comptime registry: []const type) json_scalar.DecodeError!T {
    const bytes = try json_decode.transcode(T, text, binary, tokens, decoder.cpu_features, registry);
    var store: decode_file.Store = .{ .buffer = storage, .cpu_features = &decoder.cpu_features };
    const message = decode_file.decode_depth(T, bytes, constants.limits.depth_max, .transcoded, &store) catch
        return decode_transcoded(T, bytes);
    return message;
}

/// A message decoded with nothing in storage took nothing, and no field of it found no space.
fn json_stored_usage(decoder: *const Decoder, comptime T: type, text: []const u8, binary: []u8, tokens: []u8, storage: []u8, usage: *StorageUsage, comptime registry: []const type) json_scalar.DecodeError!T {
    const bytes = try json_decode.transcode(T, text, binary, tokens, decoder.cpu_features, registry);
    var store: decode_file.Store = .{ .buffer = storage, .cpu_features = &decoder.cpu_features };
    const message = decode_file.decode_depth(T, bytes, constants.limits.depth_max, .transcoded, &store) catch {
        usage.* = .{};
        return decode_transcoded(T, bytes);
    };
    usage.* = .{ .octets = store.len, .short = store.short };
    return message;
}

/// Decodes the binary a transcoded request's transcoder wrote into `storage`, as `json_stored`
/// decodes a JSON text's.
fn transcoded_stored(decoder: *const Decoder, comptime T: type, bytes: []const u8, storage: []u8) json_scalar.DecodeError!T {
    var store: decode_file.Store = .{ .buffer = storage, .cpu_features = &decoder.cpu_features };
    const message = decode_file.decode_depth(T, bytes, constants.limits.depth_max, .transcoded, &store) catch
        return decode_transcoded(T, bytes);
    return message;
}

fn transcoded_stored_usage(decoder: *const Decoder, comptime T: type, bytes: []const u8, storage: []u8, usage: *StorageUsage) json_scalar.DecodeError!T {
    var store: decode_file.Store = .{ .buffer = storage, .cpu_features = &decoder.cpu_features };
    const message = decode_file.decode_depth(T, bytes, constants.limits.depth_max, .transcoded, &store) catch {
        usage.* = .{};
        return decode_transcoded(T, bytes);
    };
    usage.* = .{ .octets = store.len, .short = store.short };
    return message;
}

/// Decodes the binary the transcoder wrote (decision 9). The transcoder read the JSON to its full
/// depth and checked each value as it wrote it, its strings included (RFC 8259 §8.1), so
/// `decode`'s check of each nested payload would read the subtree again: the binary decodes one
/// level, as `Lazy.get` decodes bytes that `decode` checked. A test holds that what the
/// transcoder writes passes `decode` whole.
fn decode_transcoded(comptime T: type, bytes: []const u8) json_scalar.DecodeError!T {
    return decode_file.decode_shallow(T, bytes);
}
