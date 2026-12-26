//! The tests of a route's scratch and of the read of a body in place (`route.zig`).
const std = @import("std");
const testing = std.testing;
const connect = @import("connect");
const proto = @import("protobuf");
const constants = @import("constants.zig");
const context_file = @import("context.zig");
const route = @import("route.zig");
const route_app = @import("route_app.zig");

test "a request's scratch holds storage_per_message times message_bytes, or storage_bytes when set" {
    const Note = struct {
        text: []const u8 = "",
        pub const FieldNumber = enum(u29) { text = 1 };
        pub const protobuf: proto.Descriptor = .{ .full_name = "test.Note", .fields = &.{proto.field_of(FieldNumber.text, .string, .{})} };
    };
    const handler = struct {
        fn on_say(_: *struct {}, _: *context_file.Context, _: *const context_file.Request(Note), _: *context_file.Response(Note)) ?connect.RpcError {
            return null;
        }
    }.on_say;
    const say: connect.Method = .{ .service = "test.Notes", .name = "Say", .Request = Note, .Response = Note, .stream_type = .unary };
    const message_bytes = 64;
    const storage_bytes = 32;
    // A token's size differs from each other, so no size stands in for another.
    const token_bytes = 16;
    var app: struct {} = .{};
    const sized: route.RouteSpec = .{ .method = say, .options = .{ .message_bytes = message_bytes, .token_bytes = token_bytes } };
    var state: route.CallState(sized, handler) = .{};
    try testing.expectEqual(@as(usize, message_bytes * constants.storage_per_message), route.scratch_of(sized, handler, &app, &state, .request).storage.len);
    try testing.expectEqual(@as(usize, 0), route.scratch_of(sized, handler, &app, &state, .reply).storage.len);
    const set: route.RouteSpec = .{ .method = say, .options = .{ .message_bytes = message_bytes, .token_bytes = token_bytes, .storage_bytes = storage_bytes } };
    var set_state: route.CallState(set, handler) = .{};
    try testing.expectEqual(@as(usize, storage_bytes), route.scratch_of(set, handler, &app, &set_state, .request).storage.len);
    const none: route.RouteSpec = .{ .method = say, .options = .{ .message_bytes = message_bytes, .token_bytes = token_bytes, .storage_bytes = 0 } };
    var none_state: route.CallState(none, handler) = .{};
    try testing.expectEqual(@as(usize, 0), route.scratch_of(none, handler, &app, &none_state, .request).storage.len);
}

test "a reply's scratch holds reply_bytes, or message_bytes when it is not set" {
    const handler = struct {
        fn on_say(_: *struct {}, _: *context_file.Context, _: *const context_file.Request(Empty), _: *context_file.Response(Empty)) ?connect.RpcError {
            return null;
        }
    }.on_say;
    const say: connect.Method = .{ .service = "test.Notes", .name = "Say", .Request = Empty, .Response = Empty, .stream_type = .unary };
    const prefix_len = connect.constants.protocol.envelope_prefix_len;
    // Each size differs from the others, so no size stands in for another.
    const message_bytes = 64;
    const reply_bytes = 24;
    var app: struct {} = .{};
    const sized: route.RouteSpec = .{ .method = say, .options = .{ .message_bytes = message_bytes, .token_bytes = 16, .reply_bytes = reply_bytes } };
    var state: route.CallState(sized, handler) = .{};
    const reply = route.scratch_of(sized, handler, &app, &state, .reply);
    try testing.expectEqual(@as(usize, reply_bytes + prefix_len), reply.message.len);
    try testing.expectEqual(@as(usize, reply_bytes + prefix_len), reply.work.len);
    // The request side keeps `message_bytes`.
    try testing.expectEqual(@as(usize, message_bytes), route.scratch_of(sized, handler, &app, &state, .request).message.len);
    const unset: route.RouteSpec = .{ .method = say, .options = .{ .message_bytes = message_bytes, .token_bytes = 16 } };
    var unset_state: route.CallState(unset, handler) = .{};
    try testing.expectEqual(@as(usize, message_bytes + prefix_len), route.scratch_of(unset, handler, &app, &unset_state, .reply).message.len);
}

/// A message with no field, for the tests of a route's scratch.
const Empty = struct {
    pub const FieldNumber = enum(u29) {};
    pub const protobuf: proto.Descriptor = .{ .full_name = "test.Empty", .fields = &.{} };
};

test "a request's decode counts in the context's messages_past_storage, when it has one" {
    const Counted = struct { messages_past_storage: u64 = 0 };
    var counted: Counted = .{};
    try testing.expectEqual(&counted.messages_past_storage, route_app.short_count_of(&counted).?);
    // The request's scratch carries the count to the decode; the reply's decodes nothing.
    const handler = struct {
        fn on_say(_: *Counted, _: *context_file.Context, _: *const context_file.Request(Empty), _: *context_file.Response(Empty)) ?connect.RpcError {
            return null;
        }
    }.on_say;
    const say: connect.Method = .{ .service = "test.Notes", .name = "Say", .Request = Empty, .Response = Empty, .stream_type = .unary };
    const spec: route.RouteSpec = .{ .method = say, .options = .{ .message_bytes = 64, .token_bytes = 16 } };
    var state: route.CallState(spec, handler) = .{};
    try testing.expectEqual(&counted.messages_past_storage, route.scratch_of(spec, handler, &counted, &state, .request).storage_short.?);
    try testing.expectEqual(@as(?*u64, null), route.scratch_of(spec, handler, &counted, &state, .reply).storage_short);
    const Plain = struct {};
    var plain: Plain = .{};
    try testing.expectEqual(@as(?*u64, null), route_app.short_count_of(&plain));
}

test "only an uncompressed Connect unary POST is read in place" {
    const unary: connect.server.Accepted = .{ .wire_format = .{ .protocol = .connect, .codec = .proto, .enveloped = false }, .request_coding = .identity, .response_coding = .identity, .timeout_ns = null, .cpu_features = @import("pull_test_support.zig").cpu_features };
    try testing.expect(route.read_in_place(unary));
    var gzipped = unary;
    gzipped.request_coding = .gzip;
    try testing.expect(!route.read_in_place(gzipped));
    var get_request = unary;
    get_request.query = .{ .codec = .proto, .message = "" };
    try testing.expect(!route.read_in_place(get_request));
    var stream = unary;
    stream.wire_format.enveloped = true;
    try testing.expect(!route.read_in_place(stream));
}
