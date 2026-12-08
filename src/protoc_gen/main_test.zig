//! The plugin's tests: a CodeGeneratorRequest built with the runtime itself, as protoc sends it,
//! and the code the plugin writes for it. CI also runs `buf generate` over `examples/` and
//! compiles what it writes (design §8 step 6).
const std = @import("std");
const testing = std.testing;
const proto = @import("protobuf");
/// The tests decode and encode with the build target's CPU features.
const protobuf_decoder: proto.Decoder = .init(.target());
const protobuf_encoder: proto.Encoder = .init(.target());
const pb = @import("descriptor_pb.zig");
const main = @import("main.zig");

/// The file-length rule's limit on hand-written code (CLAUDE.md); generated code has none.
const hand_written_lines_max = 500;

fn field(name: []const u8, number: i32, kind: pb.Type, label: pb.Label) pb.FieldDescriptorProto {
    return .{ .name = name, .number = number, .type = kind, .label = label, .json_name = name };
}

fn generated(arena: std.mem.Allocator, request: *const pb.CodeGeneratorRequest) ![]const u8 {
    const files = try generated_files(arena, request);
    try testing.expectEqual(@as(usize, 1), files.len);
    try testing.expectEqualStrings("demo/v1/demo.pb.zig", files[0].name.?);
    return files[0].content.?;
}

fn generated_files(arena: std.mem.Allocator, request: *const pb.CodeGeneratorRequest) ![]const pb.GeneratedFile {
    const bytes = try protobuf_encoder.encode(pb.CodeGeneratorRequest, request, try arena.alloc(u8, try proto.encoded_len(pb.CodeGeneratorRequest, request)), .{ .format = .binary });
    const response = try main.respond(arena, &protobuf_decoder, bytes);
    if (response.@"error") |message| {
        std.debug.print("{s}\n", .{message});
        return error.GenerationFailed;
    }
    try testing.expectEqual(@as(?u64, pb.feature_proto3_optional | pb.feature_supports_editions), response.supported_features);
    try testing.expectEqual(@as(?i32, pb.edition_2024), response.maximum_edition);
    var files = response.file.iterator();
    var list: std.ArrayList(pb.GeneratedFile) = .empty;
    while (try files.next()) |output| try list.append(arena, output.*);
    return list.items;
}

fn expect_contains(text: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, text, part) == null) {
        std.debug.print("missing:\n{s}\nin:\n{s}\n", .{ part, text });
        return error.TestExpectedContains;
    }
}

test "messages, enums, oneofs, maps, recursion and services are generated" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const entry: pb.DescriptorProto = .{
        .name = "LabelsEntry",
        .field = .of(&.{ field("key", 1, .string, .optional), field("value", 2, .string, .optional) }),
        .options = .{ .map_entry = true },
    };
    var choice_text = field("text", 6, .string, .optional);
    choice_text.oneof_index = 0;
    var choice_number = field("number", 7, .int32, .optional);
    choice_number.oneof_index = 0;
    var maybe = field("maybe", 8, .int64, .optional);
    maybe.oneof_index = 1;
    maybe.proto3_optional = true;
    var next = field("next", 3, .message, .optional);
    next.type_name = ".demo.v1.Node";
    var labels = field("labels", 4, .message, .repeated);
    labels.type_name = ".demo.v1.Node.LabelsEntry";
    var color = field("color", 5, .@"enum", .optional);
    color.type_name = ".demo.v1.Color";
    var loose = field("loose", 10, .int32, .repeated);
    loose.options = .{ .@"packed" = false };
    var stamp = field("type", 9, .message, .optional);
    stamp.type_name = ".google.protobuf.Timestamp";
    const node: pb.DescriptorProto = .{
        .name = "Node",
        .field = .of(&.{ field("id", 1, .uint64, .optional), field("tags", 2, .string, .repeated), next, labels, color, choice_text, choice_number, maybe, stamp, loose }),
        .nested_type = .of(&.{entry}),
        .oneof_decl = .of(&.{ .{ .name = "choice" }, .{ .name = "_maybe" } }),
    };
    const enumeration: pb.EnumDescriptorProto = .{ .name = "Color", .value = .of(&.{
        .{ .name = "COLOR_UNSPECIFIED", .number = 0 }, .{ .name = "COLOR_RED", .number = 1 }, .{ .name = "COLOR_ROJO", .number = 1 },
    }) };
    const method: pb.MethodDescriptorProto = .{
        .name = "GetNode",
        .input_type = ".demo.v1.Node",
        .output_type = ".demo.v1.Node",
        .server_streaming = true,
        .options = .{ .idempotency_level = .no_side_effects },
    };
    const file: pb.FileDescriptorProto = .{
        .name = "demo/v1/demo.proto",
        .package = "demo.v1",
        .dependency = .of(&.{"google/protobuf/timestamp.proto"}),
        .message_type = .of(&.{node}),
        .enum_type = .of(&.{enumeration}),
        .service = .of(&.{.{ .name = "NodeService", .method = .of(&.{method}) }}),
        .syntax = "proto3",
    };
    const request: pb.CodeGeneratorRequest = .{ .file_to_generate = .of(&.{"demo/v1/demo.proto"}), .proto_file = .of(&.{file}) };
    const text = try generated(arena, &request);
    try expect_contains(text, "pub const Node = struct {\n    id: u64 = 0,\n    tags: RepeatedString = .{},\n");
    try expect_contains(text, "    next: proto.Lazy(Node) = .{},\n");
    try expect_contains(text, "    labels: RepeatedNodeLabelsEntry = .{},\n");
    try expect_contains(text, "fields would not compile if each field called `proto.Repeated` itself.\n" ++
        "const RepeatedString = proto.Repeated([]const u8, .string);\n" ++
        "const RepeatedNodeLabelsEntry = proto.Repeated(Node.LabelsEntry, .message);\nconst RepeatedInt32 = proto.Repeated(i32, .int32);\n\npub const Node");
    try expect_contains(text, "    color: Color = @enumFromInt(0),\n");
    try expect_contains(text, "    choice: ?union(enum) {\n        text: []const u8,\n        number: i32,\n    } = null,\n");
    try expect_contains(text, "    maybe: ?i64 = null,\n");
    try expect_contains(text, "    type: ?proto.wkt.Timestamp = null,\n");
    try expect_contains(text, ".{ .name = \"text\", .number = @intFromEnum(@This().FieldNumber.text), .kind = .string, .json_name = \"text\", .proto_name = \"text\", .oneof = \"choice\" },");
    try expect_contains(text, "    pub const FieldNumber = enum(u29) {\n        id = 1,\n        tags = 2,\n");
    try expect_contains(text, "            .map_entry = true,\n");
    try expect_contains(text, ".proto_name = \"loose\", .@\"packed\" = false },");
    try expect_contains(text, ".proto_name = \"tags\" },");
    try expect_contains(text, "    color_red = 1,\n    _,\n");
    try expect_contains(text, ".{ .name = \"COLOR_ROJO\", .number = @intFromEnum(@This().color_red) },");
    try expect_contains(text, "    pub const get_node: connect.Method = .{\n        .service = service_name,\n        .name = \"GetNode\",\n");
    try expect_contains(text, "        .stream_type = .server_stream,\n        .idempotency = .no_side_effects,\n");
    // Routes lists each method for a transport. GetNode has no side effects but is a stream,
    // and only a unary call may be a GET, so it has no GET route.
    try expect_contains(text, "    pub fn Routes(comptime transport: type, comptime App: type, comptime Handlers: type, comptime options: transport.RouteOptions) type {\n");
    try expect_contains(text, "                transport.post(App, get_node, Handlers.get_node, options),\n            };\n");
}

test "a field and an enum value named as the type's descriptor gain an underscore" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Each generated type declares `protobuf`, so a member of that name would be declared twice:
    // the conformance suite's own `WireFormat` holds the value PROTOBUF.
    const carrier: pb.DescriptorProto = .{ .name = "Carrier", .field = .of(&.{ field("protobuf", 1, .bytes, .optional), field("json", 2, .string, .optional) }) };
    const format: pb.EnumDescriptorProto = .{ .name = "Format", .value = .of(&.{
        .{ .name = "UNSPECIFIED", .number = 0 }, .{ .name = "PROTOBUF", .number = 1 }, .{ .name = "PROTOBUF_JSON", .number = 2 },
    }) };
    const file: pb.FileDescriptorProto = .{
        .name = "demo/v1/demo.proto",
        .package = "demo.v1",
        .message_type = .of(&.{carrier}),
        .enum_type = .of(&.{format}),
        .syntax = "proto3",
    };
    const request: pb.CodeGeneratorRequest = .{ .file_to_generate = .of(&.{"demo/v1/demo.proto"}), .proto_file = .of(&.{file}) };
    const text = try generated(arena, &request);
    try expect_contains(text, "pub const Carrier = struct {\n    protobuf_: []const u8 = \"\",\n    json: []const u8 = \"\",\n");
    try expect_contains(text, "        protobuf_ = 1,\n        json = 2,\n");
    // The descriptor reads the field by its Zig name, and keeps the name the .proto file gives.
    try expect_contains(text, ".{ .name = \"protobuf_\", .number = @intFromEnum(@This().FieldNumber.protobuf_), .kind = .bytes, .json_name = \"protobuf\", .proto_name = \"protobuf\" },");
    try expect_contains(text, "    unspecified = 0,\n    protobuf_ = 1,\n    protobuf_json = 2,\n    _,\n");
    try expect_contains(text, ".{ .name = \"PROTOBUF\", .number = @intFromEnum(@This().protobuf_) },");
}

test "a request that names a missing file gets an error response" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request: pb.CodeGeneratorRequest = .{ .file_to_generate = .of(&.{"none.proto"}) };
    const bytes = try protobuf_encoder.encode(pb.CodeGeneratorRequest, &request, try arena.alloc(u8, 64), .{ .format = .binary });
    const response = try main.respond(arena, &protobuf_decoder, bytes);
    try testing.expectEqualStrings("protoc-gen-connect-zig: MissingFile", response.@"error".?);
}

/// A message of `count` int64 fields, which takes about three lines a field once generated.
fn wide_message(arena: std.mem.Allocator, name: []const u8, count: usize) !pb.DescriptorProto {
    const fields = try arena.alloc(pb.FieldDescriptorProto, count);
    for (fields, 1..) |*each, number| {
        each.* = field(try std.fmt.allocPrint(arena, "f{d}", .{number}), @intCast(number), .int64, .optional);
    }
    return .{ .name = name, .field = .of(fields) };
}

test "a file past the hand-written line limit stays one file" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var inner = try wide_message(arena, "Inner", 2);
    inner.enum_type = .of(&.{.{ .name = "Kind", .value = .of(&.{.{ .name = "KIND_A", .number = 0 }}) }});
    var outer = try wide_message(arena, "Outer", 100);
    outer.nested_type = .of(&.{inner});
    var link = field("link", 101, .message, .optional);
    link.type_name = ".demo.v1.Second";
    var kind = field("kind", 102, .@"enum", .optional);
    kind.type_name = ".demo.v1.Outer.Inner.Kind";
    var second = try wide_message(arena, "Second", 100);
    second.field = .of(try std.mem.concat(arena, pb.FieldDescriptorProto, &.{ second.field.items, &.{ link, kind } }));
    const file: pb.FileDescriptorProto = .{
        .name = "demo/v1/demo.proto",
        .package = "demo.v1",
        .message_type = .of(&.{ outer, second }),
        .service = .of(&.{.{ .name = "Demo", .method = .of(&.{.{ .name = "Get", .input_type = ".demo.v1.Outer", .output_type = ".demo.v1.Second" }}) }}),
        .syntax = "proto3",
    };
    const request: pb.CodeGeneratorRequest = .{ .file_to_generate = .of(&.{"demo/v1/demo.proto"}), .proto_file = .of(&.{file}) };
    const files = try generated_files(arena, &request);
    try testing.expectEqual(1, files.len);
    try testing.expectEqualStrings("demo/v1/demo.pb.zig", files[0].name.?);
    const content = files[0].content.?;
    // Longer than the hand-written code's limit, and still one file (decision 17).
    try testing.expect(std.mem.count(u8, content, "\n") > hand_written_lines_max);
    try expect_contains(content, "//! The build gives this file the modules connect_zig.\nconst proto = @import(\"connect_zig\").protobuf;\nconst connect = @import(\"connect_zig\").connect;\n");
    try expect_contains(content, "    pub const Inner = struct {\n");
    try expect_contains(content, "        pub const Kind = enum(i32) {\n");
    try expect_contains(content, "    link: proto.Lazy(Second) = .{},\n    kind: Outer.Inner.Kind = @enumFromInt(0),\n");
    try testing.expect(std.mem.indexOf(u8, content, "@import(\"demo/") == null);
}

test "a type of another file is named through that file's module" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tag = field("tag", 1, .message, .optional);
    tag.type_name = ".shared.v1.Tag";
    var tags = field("tags", 2, .message, .repeated);
    tags.type_name = ".shared.v1.Tag";
    const shared: pb.FileDescriptorProto = .{ .name = "shared/v1/shared.proto", .package = "shared.v1", .message_type = .of(&.{.{ .name = "Tag" }}), .syntax = "proto3" };
    const file: pb.FileDescriptorProto = .{
        .name = "demo/v1/demo.proto",
        .package = "demo.v1",
        .dependency = .of(&.{"shared/v1/shared.proto"}),
        .message_type = .of(&.{.{ .name = "Holder", .field = .of(&.{ tag, tags }) }}),
        .syntax = "proto3",
    };
    const request: pb.CodeGeneratorRequest = .{ .file_to_generate = .of(&.{"demo/v1/demo.proto"}), .proto_file = .of(&.{ shared, file }) };
    const text = try generated(arena, &request);
    try expect_contains(text, "//! The build gives this file the modules connect_zig, shared_v1_shared.\nconst proto = @import(\"connect_zig\").protobuf;\n");
    try expect_contains(text, "const shared_v1_shared = @import(\"shared_v1_shared\");\n");
    try expect_contains(text, "    tag: ?shared_v1_shared.Tag = null,\n    tags: RepeatedTag = .{},\n");
    // A repeated type is named by its path in its own file, without the module's name.
    try expect_contains(text, "const RepeatedTag = proto.Repeated(shared_v1_shared.Tag, .message);\n");
}

test "a file of messages alone imports connect_zig, and names connect-zig's own code through it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var violations = field("violations", 1, .message, .optional);
    violations.type_name = ".buf.validate.Violations";
    const rules: pb.FileDescriptorProto = .{ .name = "buf/validate/validate.proto", .package = "buf.validate", .message_type = .of(&.{.{ .name = "Violations" }}), .syntax = "proto2" };
    const file: pb.FileDescriptorProto = .{
        .name = "demo/v1/demo.proto",
        .package = "demo.v1",
        .dependency = .of(&.{"buf/validate/validate.proto"}),
        .message_type = .of(&.{.{ .name = "Holder", .field = .of(&.{violations}) }}),
        .syntax = "proto3",
    };
    const request: pb.CodeGeneratorRequest = .{ .file_to_generate = .of(&.{"demo/v1/demo.proto"}), .proto_file = .of(&.{ rules, file }) };
    const text = try generated(arena, &request);
    try expect_contains(text, "//! The build gives this file the modules connect_zig.\nconst proto = @import(\"connect_zig\").protobuf;\n");
    try expect_contains(text, "const buf_validate_validate = @import(\"connect_zig\").buf_validate_validate;\n");
    try testing.expect(std.mem.indexOf(u8, text, "@import(\"protobuf\")") == null);
}

test "a file that names google.api.HttpBody names connect-zig's copy through connect_zig" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cover = field("cover", 1, .message, .optional);
    cover.type_name = ".google.api.HttpBody";
    const http_body: pb.FileDescriptorProto = .{ .name = "google/api/httpbody.proto", .package = "google.api", .message_type = .of(&.{.{ .name = "HttpBody" }}), .syntax = "proto3" };
    const file: pb.FileDescriptorProto = .{
        .name = "demo/v1/demo.proto",
        .package = "demo.v1",
        .dependency = .of(&.{"google/api/httpbody.proto"}),
        .message_type = .of(&.{.{ .name = "Holder", .field = .of(&.{cover}) }}),
        .syntax = "proto3",
    };
    const request: pb.CodeGeneratorRequest = .{ .file_to_generate = .of(&.{"demo/v1/demo.proto"}), .proto_file = .of(&.{ http_body, file }) };
    const text = try generated(arena, &request);
    try expect_contains(text, "//! The build gives this file the modules connect_zig.\nconst proto = @import(\"connect_zig\").protobuf;\n");
    try expect_contains(text, "const google_api_httpbody = @import(\"connect_zig\").google_api_httpbody;\n");
    try expect_contains(text, "    cover: ?google_api_httpbody.HttpBody = null,\n");
}

test "connect-zig's own generated code names its other file by module, through protobuf" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var options = field("options", 1, .message, .optional);
    options.type_name = ".google.protobuf.FieldOptions";
    const descriptor: pb.FileDescriptorProto = .{ .name = "google/protobuf/descriptor.proto", .package = "google.protobuf", .message_type = .of(&.{.{ .name = "FieldOptions" }}), .syntax = "proto2" };
    const rules: pb.FileDescriptorProto = .{
        .name = "buf/validate/validate.proto",
        .package = "buf.validate",
        .dependency = .of(&.{"google/protobuf/descriptor.proto"}),
        .message_type = .of(&.{.{ .name = "Holder", .field = .of(&.{options}) }}),
        .syntax = "proto2",
    };
    const request: pb.CodeGeneratorRequest = .{ .file_to_generate = .of(&.{"buf/validate/validate.proto"}), .proto_file = .of(&.{ descriptor, rules }) };
    const files = try generated_files(arena, &request);
    try testing.expectEqual(1, files.len);
    const text = files[0].content.?;
    try expect_contains(text, "//! The build gives this file the modules protobuf, google_protobuf_descriptor.\nconst proto = @import(\"protobuf\");\n");
    try expect_contains(text, "const google_protobuf_descriptor = @import(\"google_protobuf_descriptor\");\n");
}

test "a file whose messages are delimited writes groups, but a map keeps its entries' lengths" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var entry_key = field("key", 1, .string, .optional);
    entry_key.label = .optional;
    var entry_value = field("value", 2, .message, .optional);
    entry_value.type_name = ".demo.v1.Note";
    const entry: pb.DescriptorProto = .{ .name = "NotesEntry", .field = .of(&.{ entry_key, entry_value }), .options = .{ .map_entry = true } };
    var note = field("note", 1, .message, .optional);
    note.type_name = ".demo.v1.Note";
    var notes = field("notes", 2, .message, .repeated);
    notes.type_name = ".demo.v1.Book.NotesEntry";
    var pages = field("pages", 3, .message, .repeated);
    pages.type_name = ".demo.v1.Note";
    const book: pb.DescriptorProto = .{ .name = "Book", .field = .of(&.{ note, notes, pages }), .nested_type = .of(&.{entry}) };
    const file: pb.FileDescriptorProto = .{
        .name = "demo/v1/demo.proto",
        .package = "demo.v1",
        .message_type = .of(&.{ book, .{ .name = "Note" } }),
        .syntax = "editions",
        .edition = pb.edition_proto2 + 2,
        .options = .{ .features = .{ .message_encoding = pb.message_delimited } },
    };
    const request: pb.CodeGeneratorRequest = .{ .file_to_generate = .of(&.{"demo/v1/demo.proto"}), .proto_file = .of(&.{file}) };
    const content = try generated(arena, &request);
    try expect_contains(content, ".name = \"note\", .number = @intFromEnum(@This().FieldNumber.note), .kind = .group");
    try expect_contains(content, ".name = \"notes\", .number = @intFromEnum(@This().FieldNumber.notes), .kind = .message");
    // The entry's value keeps its length too, and its key has no presence.
    try expect_contains(content, ".name = \"value\", .number = @intFromEnum(@This().FieldNumber.value), .kind = .message");
    try expect_contains(content, "key: []const u8 = \"\",\n");
    try expect_contains(content, "    notes: RepeatedBookNotesEntry = .{},\n    pages: RepeatedGroupNote = .{},\n");
}

test "each repeated type is declared once, under a name no other type of the file has" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A.B_C and A_B.C give one name, so the second type takes a number after it.
    var first = field("first", 1, .message, .repeated);
    first.type_name = ".demo.v1.A.B_C";
    var second = field("second", 2, .message, .repeated);
    second.type_name = ".demo.v1.A_B.C";
    var again = field("again", 3, .message, .repeated);
    again.type_name = ".demo.v1.A.B_C";
    // The file declares a message RepeatedColor, a service RepeatedBool and a nested message
    // RepeatedType, so the lists of Color, of bool and of `type` take the next names.
    var colors = field("colors", 4, .@"enum", .repeated);
    colors.type_name = ".demo.v1.Color";
    var kinds = field("kinds", 6, .message, .repeated);
    kinds.type_name = ".demo.v1.type";
    var stamps = field("stamps", 7, .message, .repeated);
    stamps.type_name = ".google.protobuf.Timestamp";
    var hidden = field("hidden", 8, .message, .repeated);
    hidden.type_name = ".demo.v1._private";
    const fields = [_]pb.FieldDescriptorProto{ first, second, again, colors, field("flags", 5, .bool, .repeated), kinds, stamps, hidden };
    const color: pb.EnumDescriptorProto = .{ .name = "Color", .value = .of(&.{.{ .name = "COLOR_UNSPECIFIED", .number = 0 }}) };
    const file: pb.FileDescriptorProto = .{
        .name = "demo/v1/demo.proto",
        .package = "demo.v1",
        .message_type = .of(&.{
            .{ .name = "Lists", .field = .of(&fields) },                  .{ .name = "A", .nested_type = .of(&.{ .{ .name = "B_C" }, .{ .name = "RepeatedType" } }) },
            .{ .name = "A_B", .nested_type = .of(&.{.{ .name = "C" }}) }, .{ .name = "type" },
            .{ .name = "RepeatedColor" },                                 .{ .name = "_private" },
        }),
        .enum_type = .of(&.{color}),
        .service = .of(&.{.{ .name = "RepeatedBool" }}),
        .syntax = "proto3",
    };
    const request: pb.CodeGeneratorRequest = .{ .file_to_generate = .of(&.{"demo/v1/demo.proto"}), .proto_file = .of(&.{file}) };
    const text = try generated(arena, &request);
    try expect_contains(text, "    first: RepeatedABC = .{},\n    second: RepeatedABC2 = .{},\n    again: RepeatedABC = .{},\n" ++
        "    colors: RepeatedColor2 = .{},\n    flags: RepeatedBool2 = .{},\n    kinds: RepeatedType2 = .{},\n    stamps: RepeatedTimestamp = .{},\n" ++
        "    hidden: RepeatedPrivate = .{},\n");
    try expect_contains(text, "const RepeatedABC = proto.Repeated(A.B_C, .message);\nconst RepeatedABC2 = proto.Repeated(A_B.C, .message);\n" ++
        "const RepeatedColor2 = proto.Repeated(Color, .@\"enum\");\nconst RepeatedBool2 = proto.Repeated(bool, .bool);\n" ++
        "const RepeatedType2 = proto.Repeated(@\"type\", .message);\nconst RepeatedTimestamp = proto.Repeated(proto.wkt.Timestamp, .message);\n");
}
