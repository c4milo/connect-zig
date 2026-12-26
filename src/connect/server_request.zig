//! The messages of a request's body, decompressed and decoded one at a time (Connect protocol,
//! "Unary-Request" and "Streaming-Request"; PROTOCOL-HTTP2.md, "Requests").
//!
//! A Connect unary body is the message itself, and a GET carries it in the query. A transcoded body
//! is the message's JSON, or one field's, and the path and the query hold the other fields
//! (decision 57). Every other body is envelopes. A request's envelope may not carry the
//! end-stream or trailers flag.
const std = @import("std");
const assert = std.debug.assert;
const compression = @import("compression.zig");
const envelope = @import("envelope.zig");
const get = @import("get.zig");
const message_codec = @import("message_codec.zig");
const server_head = @import("server_head.zig");
const rpc_error = @import("rpc_error.zig");
const Code = @import("code.zig").Code;
const RpcError = rpc_error.RpcError;

pub const Error = message_codec.DecodeError || compression.Error || envelope.Error || get.Error || error{
    /// A request envelope flagged end-stream or trailers.
    InvalidEnvelope,
    /// A request envelope flagged compressed while the request names no coding.
    CompressedWithoutCoding,
};

pub const Messages = struct {
    accepted: server_head.Accepted,
    body: []const u8,
    scratch: message_codec.Scratch,
    decoders: compression.Decoders,
    reader: envelope.Reader,
    /// Whether the one message of a unary Connect body was read.
    unary_read: bool = false,

    pub fn init(accepted: *const server_head.Accepted, body: []const u8, scratch: *const message_codec.Scratch, decoders: *const compression.Decoders) Messages {
        return .{
            .accepted = accepted.*,
            .body = body,
            .scratch = scratch.*,
            .decoders = decoders.*,
            .reader = .{ .body = body, .payload_len_max = scratch.message.len },
        };
    }

    /// The next message, or null after the last. Its strings point into the body or the scratch
    /// storage, which the next call overwrites.
    pub fn next(messages: *Messages, comptime T: type) Error!?T {
        const octets = try messages.next_octets() orelse return null;
        return try message_codec.decode(T, messages.accepted.wire_format.codec, octets, messages.scratch, messages.accepted.cpu_features);
    }

    /// The one message of a transcoded request, or null after it: its body and the fields outside
    /// it, as `transcoded` holds them (decision 57). A transcoded route calls this in place of
    /// `next`. The two are apart so that a call of another protocol runs no transcoding branch: a
    /// branch in `next` cost a routed call of the medium message 229 instructions (design §8 step
    /// 49).
    pub fn next_http(messages: *Messages, comptime T: type, transcoded: *const server_head.HttpRequest) Error!?T {
        assert(messages.accepted.wire_format.protocol == .http);
        const octets = try messages.next_octets() orelse return null;
        return try message_codec.decode_http(T, octets, transcoded.rule.body, transcoded.raw_content_type orelse "", transcoded.fields, messages.scratch, messages.accepted.cpu_features);
    }

    fn next_octets(messages: *Messages) Error!?[]const u8 {
        if (messages.accepted.wire_format.enveloped) return messages.next_envelope();
        if (messages.unary_read) return null;
        messages.unary_read = true;
        const coding = messages.accepted.request_coding;
        if (messages.accepted.query) |query| {
            // The octets `decode` reads must not sit in `scratch.work`, where reading JSON writes
            // its binary form: the output would overwrite input not yet read. With no coding the
            // query decodes straight into `scratch.message`.
            if (coding == .identity) return try get.message_octets(query, messages.scratch.message, messages.accepted.cpu_features);
            const encoded = try get.message_octets(query, messages.scratch.work, messages.accepted.cpu_features);
            return try compression.decompress(coding, messages.decoders, encoded, messages.scratch.message, messages.accepted.cpu_features);
        }
        return try compression.decompress(coding, messages.decoders, messages.body, messages.scratch.message, messages.accepted.cpu_features);
    }

    fn next_envelope(messages: *Messages) Error!?[]const u8 {
        const next_one = try messages.reader.next() orelse return null;
        // Connect protocol, "Streaming-Request": a client never sends the end-stream flag, and
        // gRPC-Web's trailers flag is the server's alone.
        if (next_one.flags.end_stream or next_one.flags.trailers) return error.InvalidEnvelope;
        return try message_codec.open(next_one.flags.compressed, messages.accepted.request_coding, messages.decoders, next_one.payload, messages.scratch.message, messages.accepted.cpu_features);
    }
};

/// The error a server answers a request whose body it could not read with.
pub fn failure_of(failure: Error) RpcError {
    return switch (failure) {
        // A message, or one of its JSON tokens, larger than the server's buffers is a limit the
        // server set, not a fault of the message (statuscodes.md, RESOURCE_EXHAUSTED).
        error.MessageTooLarge, error.NoSpaceLeft => .{ .code = .resource_exhausted, .message = "message larger than the server reads" },
        error.UnsupportedCoding => .{ .code = .internal, .message = "unsupported compression" },
        // PROTOCOL-HTTP2.md, "Message-Encoding", and the Connect protocol, "Streaming-Request":
        // a compressed message with no encoding named is `internal`.
        error.CompressedWithoutCoding => .{ .code = .internal, .message = "compressed message with no encoding" },
        error.InvalidEnvelope, error.InvalidFlags, error.Truncated => .{ .code = .invalid_argument, .message = "malformed envelope" },
        else => .{ .code = .invalid_argument, .message = "malformed message" },
    };
}

const testing = std.testing;
const test_cpu_features = @import("codec_test_support.zig").cpu_features;
const proto = @import("protobuf");

const Note = struct {
    text: []const u8 = "",
    pub const FieldNumber = enum(u29) { text = 1 };
    pub const protobuf: proto.Descriptor = .{ .full_name = "test.Note", .fields = &.{
        proto.field_of(FieldNumber.text, .string, .{}),
    } };
};

fn accepted_for(protocol: @import("protocol.zig").Protocol, enveloped: bool) server_head.Accepted {
    return .{ .wire_format = .{ .protocol = protocol, .codec = .proto, .enveloped = enveloped }, .request_coding = .identity, .response_coding = .identity, .timeout_ns = null, .cpu_features = test_cpu_features };
}

test "a unary body is one message, and envelopes are read in order" {
    var buffers: [3][64]u8 = undefined;
    const scratch: message_codec.Scratch = .{ .message = &buffers[0], .work = &buffers[1], .tokens = &buffers[2] };
    var unary = Messages.init(&accepted_for(.connect, false), &.{ 0x0a, 1, 'a' }, &scratch, &.{});
    try testing.expectEqualStrings("a", (try unary.next(Note)).?.text);
    try testing.expectEqual(@as(?Note, null), try unary.next(Note));
    const body = [_]u8{ 0, 0, 0, 0, 3, 0x0a, 1, 'b', 0, 0, 0, 0, 0 };
    var stream = Messages.init(&accepted_for(.grpc, true), &body, &scratch, &.{});
    try testing.expectEqualStrings("b", (try stream.next(Note)).?.text);
    try testing.expectEqualStrings("", (try stream.next(Note)).?.text);
    try testing.expectEqual(@as(?Note, null), try stream.next(Note));
}

test "a JSON token larger than the server's token buffer is resource_exhausted, not malformed" {
    var buffers: [2][64]u8 = undefined;
    var tokens: [4]u8 = undefined;
    const scratch: message_codec.Scratch = .{ .message = &buffers[0], .work = &buffers[1], .tokens = &tokens };
    const accepted: server_head.Accepted = .{ .wire_format = .{ .protocol = .connect, .codec = .json, .enveloped = false }, .request_coding = .identity, .response_coding = .identity, .timeout_ns = null, .cpu_features = test_cpu_features };
    var messages = Messages.init(&accepted, "{\"text\":\"a long sentence\"}", &scratch, &.{});
    if (messages.next(Note)) |_| return error.TestExpectedError else |failure| {
        try testing.expectEqual(Code.resource_exhausted, failure_of(failure).code);
    }
}

test "a request envelope flagged end-stream, or compressed with no coding, is refused" {
    var buffers: [3][64]u8 = undefined;
    const scratch: message_codec.Scratch = .{ .message = &buffers[0], .work = &buffers[1], .tokens = &buffers[2] };
    var ended = Messages.init(&accepted_for(.connect, true), &.{ 0x02, 0, 0, 0, 0 }, &scratch, &.{});
    try testing.expectError(error.InvalidEnvelope, ended.next(Note));
    var compressed = Messages.init(&accepted_for(.grpc, true), &.{ 0x01, 0, 0, 0, 0 }, &scratch, &.{});
    if (compressed.next(Note)) |_| return error.TestExpectedError else |failure| {
        try testing.expectEqual(error.CompressedWithoutCoding, failure);
        try testing.expectEqual(Code.internal, failure_of(failure).code);
    }
    var large = Messages.init(&accepted_for(.grpc, true), &.{ 0, 0, 0, 1, 0 }, &scratch, &.{});
    if (large.next(Note)) |_| return error.TestExpectedError else |failure| {
        try testing.expectEqual(Code.resource_exhausted, failure_of(failure).code);
    }
}

const Counter = struct {
    n: i32 = 0,
    text: []const u8 = "",
    pub const FieldNumber = enum(u29) { n = 1, text = 2 };
    pub const protobuf: proto.Descriptor = .{ .full_name = "test.Counter", .fields = &.{
        proto.field_of(FieldNumber.n, .int32, .{}),
        proto.field_of(FieldNumber.text, .string, .{}),
    } };
};

test "a GET's JSON message decodes in full, though its binary form is longer than its text" {
    var buffers: [3][64]u8 = undefined;
    const scratch: message_codec.Scratch = .{ .message = &buffers[0], .work = &buffers[1], .tokens = &buffers[2] };
    var accepted = accepted_for(.connect, false);
    accepted.wire_format.codec = .json;
    // -1 takes ten octets as an int32 varint, more than the JSON text that holds it.
    accepted.query = .{ .codec = .json, .message = "%7B%22n%22%3A-1%2C%22text%22%3A%22hello%22%7D" };
    var messages = Messages.init(&accepted, "", &scratch, &.{});
    const counter = (try messages.next(Counter)).?;
    try testing.expectEqual(@as(i32, -1), counter.n);
    try testing.expectEqualStrings("hello", counter.text);
}
