//! Tests of the `google.api.http` rules the plugin writes on each method, and of the transcoded
//! routes of the generated `Routes` (http.proto, HttpRule; decision 57; design §8 step 43), and
//! of its WebSocket routes (decision 60 as amended on 2026-12-20; design §8 step 74).
const std = @import("std");
const testing = std.testing;
const proto = @import("protobuf");
const pb = @import("descriptor_pb.zig");
const main = @import("main.zig");

const protobuf_decoder: proto.Decoder = .init(.target());
const protobuf_encoder: proto.Encoder = .init(.target());

fn respond(arena: std.mem.Allocator, methods: []const pb.MethodDescriptorProto) !pb.CodeGeneratorResponse {
    const file: pb.FileDescriptorProto = .{
        .name = "demo/v1/demo.proto",
        .package = "demo.v1",
        .message_type = .of(&.{.{ .name = "Book" }}),
        .service = .of(&.{.{ .name = "Library", .method = .of(methods) }}),
        .syntax = "proto3",
    };
    const request: pb.CodeGeneratorRequest = .{ .file_to_generate = .of(&.{"demo/v1/demo.proto"}), .proto_file = .of(&.{file}) };
    const bytes = try protobuf_encoder.encode(pb.CodeGeneratorRequest, &request, try arena.alloc(u8, try proto.encoded_len(pb.CodeGeneratorRequest, &request)), .{ .format = .binary });
    return main.respond(arena, &protobuf_decoder, bytes);
}

fn generated(arena: std.mem.Allocator, methods: []const pb.MethodDescriptorProto) ![]const u8 {
    const response = try respond(arena, methods);
    if (response.@"error") |message| {
        std.debug.print("{s}\n", .{message});
        return error.GenerationFailed;
    }
    var files = response.file.iterator();
    return (try files.next()).?.content.?;
}

fn method_of(name: []const u8, rule: ?pb.HttpRule) pb.MethodDescriptorProto {
    return .{ .name = name, .input_type = ".demo.v1.Book", .output_type = ".demo.v1.Book", .options = if (rule) |http| .{ .http = http } else null };
}

fn expect_contains(text: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, text, part) == null) {
        std.debug.print("missing:\n{s}\nin:\n{s}\n", .{ part, text });
        return error.TestExpectedContains;
    }
}

test "each pattern of a rule is written with its HTTP method, its body and its response body" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try generated(arena, &.{
        method_of("GetBook", .{ .pattern = .{ .get = "/v1/{name=shelves/*/books/*}" } }),
        method_of("ReplaceBook", .{ .pattern = .{ .put = "/v1/{book.name=shelves/*/books/*}" }, .body = "book" }),
        method_of("CreateBook", .{ .pattern = .{ .post = "/v1/{parent=shelves/*}/books" }, .body = "*", .response_body = "book" }),
        method_of("DeleteBook", .{ .pattern = .{ .delete = "/v1/{name=shelves/*/books/*}" } }),
        method_of("UpdateBook", .{ .pattern = .{ .patch = "/v1/{book.name=shelves/*/books/*}" }, .body = "book" }),
        method_of("HeadBook", .{ .pattern = .{ .custom = .{ .kind = "HEAD", .path = "/v1/books" } } }),
    });
    try expect_contains(text, "        .idempotency = .unknown,\n        .http = &.{\n" ++
        "            .{ .method = \"GET\", .path = \"/v1/{name=shelves/*/books/*}\" },\n        },\n    };\n");
    try expect_contains(text, "            .{ .method = \"PUT\", .path = \"/v1/{book.name=shelves/*/books/*}\", .body = \"book\" },\n");
    try expect_contains(text, "            .{ .method = \"POST\", .path = \"/v1/{parent=shelves/*}/books\", .body = \"*\", .response_body = \"book\" },\n");
    try expect_contains(text, "            .{ .method = \"DELETE\", .path = \"/v1/{name=shelves/*/books/*}\" },\n");
    try expect_contains(text, "            .{ .method = \"PATCH\", .path = \"/v1/{book.name=shelves/*/books/*}\", .body = \"book\" },\n");
    // http.proto, HttpRule.custom: the pattern's kind is the HTTP method.
    try expect_contains(text, "            .{ .method = \"HEAD\", .path = \"/v1/books\" },\n");
}

test "a rule's additional bindings follow it, and a method with no option has no rules" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bindings = [_]pb.HttpRule{
        .{ .pattern = .{ .get = "/v1/users/{user_id}/messages/{message_id}" } },
        .{ .pattern = .{ .post = "/v1/messages:get" }, .body = "*" },
    };
    const text = try generated(arena, &.{
        method_of("GetMessage", .{ .pattern = .{ .get = "/v1/messages/{message_id}" }, .additional_bindings = .of(&bindings) }),
        method_of("Plain", null),
    });
    try expect_contains(text, "        .http = &.{\n" ++
        "            .{ .method = \"GET\", .path = \"/v1/messages/{message_id}\" },\n" ++
        "            .{ .method = \"GET\", .path = \"/v1/users/{user_id}/messages/{message_id}\" },\n" ++
        "            .{ .method = \"POST\", .path = \"/v1/messages:get\", .body = \"*\" },\n        },\n    };\n");
    try expect_contains(text, "        .name = \"Plain\",\n        .Request = Book,\n        .Response = Book,\n" ++
        "        .stream_type = .unary,\n        .idempotency = .unknown,\n    };\n");
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, ".http = "));
}

test "the Routes list a transcoded route for each unary method with rules, after the other routes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var watch = method_of("WatchBook", .{ .pattern = .{ .get = "/v1/books:watch" } });
    watch.server_streaming = true;
    // A method with options and no rule among them gets no transcoded route.
    var counted = method_of("CountBooks", null);
    counted.options = .{ .idempotency_level = .idempotent };
    const text = try generated(arena, &.{
        method_of("GetBook", .{ .pattern = .{ .get = "/v1/books/{name}" } }),
        method_of("Plain", null),
        watch,
        counted,
        method_of("DeleteBook", .{ .pattern = .{ .delete = "/v1/books/{name}" } }),
    });
    // A stream keeps its rule as data, and gets no transcoded route (decision 57).
    try expect_contains(text, "            .{ .method = \"GET\", .path = \"/v1/books:watch\" },\n");
    try expect_contains(text, "                transport.post(App, delete_book, Handlers.delete_book, options),\n" ++
        "            } ++ transport.http(App, .{\n" ++
        "                .{ get_book, Handlers.get_book },\n" ++
        "                .{ delete_book, Handlers.delete_book },\n" ++
        "            }, options);\n");
    // A service with no rule keeps the table it had.
    const plain = try generated(arena, &.{method_of("Plain", null)});
    try expect_contains(plain, "                transport.post(App, plain, Handlers.plain, options),\n            };\n");
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, plain, "transport.http"));
}

test "the WebSocket routes list each method whose path has no GET" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var read = method_of("ReadBook", null);
    read.options = .{ .idempotency_level = .no_side_effects };
    var gather = method_of("GatherBooks", null);
    gather.client_streaming = true;
    var talk = method_of("TalkBooks", null);
    talk.client_streaming = true;
    talk.server_streaming = true;
    var watch = method_of("WatchBooks", null);
    watch.server_streaming = true;
    watch.options = .{ .idempotency_level = .no_side_effects };
    const text = try generated(arena, &.{ read, method_of("Plain", null), gather, talk, watch });
    // ReadBook is served as a GET, so its path keeps that GET; each other method gets an entry,
    // and a server stream with no side effects is no GET (Connect protocol, "Unary-Get-Request").
    try expect_contains(text, "            pub const websocket_routes = .{\n" ++
        "                transport.websocket(App, plain, Handlers.plain, options),\n" ++
        "                transport.websocket(App, gather_books, Handlers.gather_books, options),\n" ++
        "                transport.websocket(App, talk_books, Handlers.talk_books, options),\n" ++
        "                transport.websocket(App, watch_books, Handlers.watch_books, options),\n" ++
        "            };\n");
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, text, "transport.websocket(App, read_book"));
    // A service whose methods are all GETs writes the empty tuple, which `++` joins as nothing.
    const reads = try generated(arena, &.{read});
    try expect_contains(reads, "            pub const websocket_routes = .{};\n");
}

test "a rule with no pattern, an empty path or method, or nested bindings fails the generation" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const nested = [_]pb.HttpRule{.{ .pattern = .{ .get = "/v1/a" }, .additional_bindings = .of(&.{.{ .pattern = .{ .get = "/v1/b" } }}) }};
    const refused = [_]pb.HttpRule{
        .{ .body = "*" },
        .{ .pattern = .{ .get = "" } },
        .{ .pattern = .{ .custom = .{ .kind = "", .path = "/v1/a" } } },
        .{ .pattern = .{ .custom = .{ .kind = "HEAD", .path = "" } } },
        // http.proto, HttpRule.additional_bindings: the nesting may only be one level deep.
        .{ .pattern = .{ .get = "/v1/a" }, .additional_bindings = .of(&nested) },
        .{ .pattern = .{ .get = "/v1/a" }, .additional_bindings = .of(&.{.{ .body = "*" }}) },
    };
    for (refused) |rule| {
        const response = try respond(arena, &.{method_of("GetBook", rule)});
        try testing.expectEqualStrings("protoc-gen-connect-zig: InvalidHttpRule", response.@"error".?);
    }
}
