//! protoc-gen-connect-zig: the protoc plugin `buf generate` runs. It reads a CodeGeneratorRequest
//! from stdin and writes a CodeGeneratorResponse to stdout, with one `<file>.pb.zig` for each file
//! to generate (design §8 step 6). It is a program, not the library, so it reads stdio and
//! allocates from the arena `std.process.Init` gives it (decision 4).
const std = @import("std");
const Allocator = std.mem.Allocator;
const proto = @import("protobuf");
const pb = @import("descriptor_pb.zig");
const names = @import("names.zig");
const index_file = @import("index.zig");
const generate = @import("generate.zig");

const constants = @import("constants.zig");
const platform = @import("stdx").platform;

comptime {
    // Zig 0.16's memset stores one octet at a time on Linux, so the program exports stdx's
    // vector memset in its place (stdx's decision 41 as amended).
    if (platform.memset_applies) @export(&platform.memset, .{ .name = "memset" });
}
const request_len_max = constants.request_len_max;
const io_buffer_len = constants.io_buffer_len;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const input_buffer = try arena.alloc(u8, io_buffer_len);
    var stdin = std.Io.File.stdin().reader(init.io, input_buffer);
    const request_bytes = try stdin.interface.allocRemaining(arena, .limited(request_len_max));
    // The plugin detects the CPU's features once, as it starts, and decodes and encodes with them.
    const decoder: proto.Decoder = .init(.detect());
    const encoder: proto.Encoder = .init(decoder.cpu_features);
    const response = try respond(arena, &decoder, request_bytes);
    const len = try proto.encoded_len(pb.CodeGeneratorResponse, &response);
    const encoded = try encoder.encode(pb.CodeGeneratorResponse, &response, try arena.alloc(u8, len), .{ .format = .binary });
    const output_buffer = try arena.alloc(u8, io_buffer_len);
    var stdout = std.Io.File.stdout().writerStreaming(init.io, output_buffer);
    try stdout.interface.writeAll(encoded);
    try stdout.interface.flush();
}

/// proto3 `optional`, and edition files with their features resolved (decision 23).
const supported_features = pb.feature_proto3_optional | pb.feature_supports_editions;

/// The response to a request: the generated files, or the error that stopped the generation,
/// which protoc prints.
pub fn respond(arena: Allocator, decoder: *const proto.Decoder, request_bytes: []const u8) Allocator.Error!pb.CodeGeneratorResponse {
    const files = generate_all(arena, decoder, request_bytes) catch |failure| switch (failure) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{
            .@"error" = try std.fmt.allocPrint(arena, "protoc-gen-connect-zig: {s}", .{@errorName(failure)}),
            .supported_features = supported_features,
        },
    };
    return .{ .supported_features = supported_features, .minimum_edition = pb.edition_proto2, .maximum_edition = pb.edition_2024, .file = .of(files) };
}

fn generate_all(arena: Allocator, decoder: *const proto.Decoder, request_bytes: []const u8) (generate.Error || error{MissingFile})![]const pb.GeneratedFile {
    const request = try decoder.decode(pb.CodeGeneratorRequest, request_bytes, .{ .format = .binary, .storage = null, .storage_usage = null });
    var descriptors: std.ArrayList(pb.FileDescriptorProto) = .empty;
    var proto_files = request.proto_file.iterator();
    while (try proto_files.next()) |descriptor| try descriptors.append(arena, descriptor.*);
    const index = try index_file.Index.build(arena, descriptors.items);
    var outputs: std.ArrayList(pb.GeneratedFile) = .empty;
    var wanted = request.file_to_generate.iterator();
    while (try wanted.next()) |path| {
        const descriptor = find(descriptors.items, path) orelse return error.MissingFile;
        for (try generate.file(arena, &index, descriptor)) |output| {
            try outputs.append(arena, .{ .name = output.name, .content = output.content });
        }
    }
    return outputs.items;
}

fn find(descriptors: []const pb.FileDescriptorProto, path: []const u8) ?pb.FileDescriptorProto {
    for (descriptors) |descriptor| {
        if (std.mem.eql(u8, descriptor.name orelse "", path)) return descriptor;
    }
    return null;
}

test {
    _ = names;
    _ = @import("rules_literal.zig");
    _ = @import("main_test.zig");
    _ = @import("rules_test.zig");
    _ = @import("http_test.zig");
    _ = @import("rules_predefined_test.zig");
}
