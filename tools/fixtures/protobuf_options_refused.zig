//! The fixture of `zig build options-check` (decision 53, `build/options_check.zig`). The build
//! option `case` names one call of `Decoder.decode` or `Encoder.encode`, and the fixture compiles
//! that call alone. Each case but `accepted` writes options that `call_options` refuses, and its
//! compile must fail with the case's message. `accepted` writes every form the options take, and
//! its compile must succeed.
const std = @import("std");
const proto = @import("protobuf");
const case = @import("options_case").case;

/// Storage for the bytes of each call: none of them runs.
const buffer_len = 16;
const Message = proto.wkt.Timestamp;

export fn options_case() callconv(.c) void {
    call() catch {};
}

fn is(comptime name: []const u8) bool {
    return comptime std.mem.eql(u8, case, name);
}

fn call() !void {
    var bytes: [buffer_len]u8 = @splat(0);
    var storage: [buffer_len]u8 = @splat(0);
    var tokens: [buffer_len]u8 = @splat(0);
    var usage: proto.StorageUsage = .{};
    const decoder: proto.Decoder = .init(.none());
    const encoder: proto.Encoder = .init(.none());
    const message: Message = .{};
    if (comptime is("accepted")) return accepted(&decoder, &encoder, &message, &bytes, &storage, &tokens, &usage);
    if (comptime is("not_struct")) _ = try decoder.decode(Message, &bytes, buffer_len);
    if (comptime is("lacks_format")) _ = try decoder.decode(Message, &bytes, .{ .storage = null, .storage_usage = null });
    if (comptime is("format_at_run_time")) {
        var format: proto.Format = .binary;
        _ = &format;
        _ = try decoder.decode(Message, &bytes, .{ .format = format, .storage = null, .storage_usage = null });
    }
    if (comptime is("format_unknown")) _ = try decoder.decode(Message, &bytes, .{ .format = .xml, .storage = null, .storage_usage = null });
    if (comptime is("lacks_storage_usage")) _ = try decoder.decode(Message, &bytes, .{ .format = .binary, .storage = null });
    if (comptime is("unknown_option")) _ = try decoder.decode(Message, &bytes, .{ .format = .binary, .storage = null, .storage_usage = null, .storgae = null });
    if (comptime is("json_option_on_binary")) _ = try decoder.decode(Message, &bytes, .{ .format = .binary, .json = .{ .binary = &bytes, .tokens = &tokens }, .storage = null, .storage_usage = null });
    if (comptime is("any_types_on_binary")) _ = try decoder.decode(Message, &bytes, .{ .format = .binary, .storage = null, .storage_usage = null, .any_types = &.{} });
    if (comptime is("json_lacks_buffers")) _ = try decoder.decode(Message, &bytes, .{ .format = .json, .storage = null, .storage_usage = null, .any_types = &.{} });
    if (comptime is("json_buffers_wrong")) _ = try decoder.decode(Message, &bytes, .{ .format = .json, .json = .{ .binary = &bytes }, .storage = null, .storage_usage = null, .any_types = &.{} });
    if (comptime is("usage_without_storage")) _ = try decoder.decode(Message, &bytes, .{ .format = .binary, .storage = null, .storage_usage = &usage });
    if (comptime is("any_types_at_run_time")) _ = try decoder.decode(Message, &bytes, .{ .format = .json, .json = .{ .binary = &bytes, .tokens = &tokens }, .storage = null, .storage_usage = null, .any_types = bytes[0..] });
    if (comptime is("encode_lacks_any_types")) _ = try encoder.encode(Message, &message, &bytes, .{ .format = .json });
    if (comptime is("encode_any_types_on_binary")) _ = try encoder.encode(Message, &message, &bytes, .{ .format = .binary, .any_types = &.{} });
    try call_http(&decoder, &encoder, &message, &bytes, &tokens);
}

/// The cases of a transcoded call's options (decision 57).
fn call_http(decoder: *const proto.Decoder, encoder: *const proto.Encoder, message: *const Message, bytes: []u8, tokens: []u8) !void {
    const fields: []const proto.FieldText = &.{};
    if (comptime is("http_lacks_request")) _ = try decoder.decode(Message, bytes, .{ .format = .http, .storage = null, .storage_usage = null, .any_types = &.{} });
    if (comptime is("http_request_wrong")) _ = try decoder.decode(Message, bytes, .{ .format = .http, .http = .{ .binary = bytes, .tokens = tokens, .content_type = "", .fields = fields }, .storage = null, .storage_usage = null, .any_types = &.{} });
    if (comptime is("http_request_extra")) _ = try decoder.decode(Message, bytes, .{ .format = .http, .http = .{ .binary = bytes, .tokens = tokens, .body = "*", .content_type = "", .fields = fields, .query = fields }, .storage = null, .storage_usage = null, .any_types = &.{} });
    if (comptime is("json_option_on_http")) _ = try decoder.decode(Message, bytes, .{ .format = .http, .http = .{ .binary = bytes, .tokens = tokens, .body = "*", .content_type = "", .fields = fields }, .json = .{ .binary = bytes, .tokens = tokens }, .storage = null, .storage_usage = null, .any_types = &.{} });
    if (comptime is("encode_http_lacks_response")) _ = try encoder.encode(Message, message, bytes, .{ .format = .http, .any_types = &.{} });
    if (comptime is("encode_http_response_wrong")) _ = try encoder.encode(Message, message, bytes, .{ .format = .http, .http = .{ .body = "" }, .any_types = &.{} });
}

/// Every form of the options, which each must compile.
fn accepted(decoder: *const proto.Decoder, encoder: *const proto.Encoder, message: *const Message, bytes: []u8, storage: []u8, tokens: []u8, usage: *proto.StorageUsage) !void {
    _ = try decoder.decode(Message, bytes, .{ .format = .binary, .storage = null, .storage_usage = null });
    _ = try decoder.decode(Message, bytes, .{ .format = .binary, .storage = storage, .storage_usage = null });
    _ = try decoder.decode(Message, bytes, .{ .format = proto.Format.binary, .storage = storage, .storage_usage = usage });
    const json = .{ .binary = bytes, .tokens = tokens };
    _ = try decoder.decode(Message, bytes, .{ .format = .json, .json = json, .storage = null, .storage_usage = null, .any_types = &.{} });
    _ = try decoder.decode(Message, bytes, .{ .format = .json, .json = json, .storage = storage, .storage_usage = usage, .any_types = &.{Message} });
    _ = try encoder.encode(Message, message, bytes, .{ .format = .binary });
    _ = try encoder.encode(Message, message, bytes, .{ .format = .json, .any_types = &.{Message} });
    // Eleven distinct sets of options in one function: `call_options` raises the limit of
    // compile-time branches, which Zig counts for the function that holds the calls.
    const fields: []const proto.FieldText = &.{.{ .path = "seconds", .text = "1" }};
    const http = .{ .binary = bytes, .tokens = tokens, .body = "*", .content_type = "", .fields = fields };
    _ = try decoder.decode(Message, bytes, .{ .format = .http, .http = http, .storage = null, .storage_usage = null, .any_types = &.{} });
    _ = try decoder.decode(Message, bytes, .{ .format = proto.Format.http, .http = http, .storage = storage, .storage_usage = usage, .any_types = &.{Message} });
    _ = try encoder.encode(Message, message, bytes, .{ .format = .http, .http = .{ .response_body = "" }, .any_types = &.{} });
    _ = try encoder.encode(Message, message, bytes, .{ .format = .http, .http = .{ .response_body = "seconds" }, .any_types = &.{Message} });
}
