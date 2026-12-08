//! What the generator writes one output file into, and how that file names a type: by its path
//! in the same file, by `proto.wkt` for a well-known type, or through the module of another
//! generated file. Each output records the names it uses, so its imports list exactly those.
const std = @import("std");
const Features = @import("features.zig").Features;
const Allocator = std.mem.Allocator;
const names = @import("names.zig");
const index_file = @import("index.zig");
const Index = index_file.Index;

pub const Error = index_file.Error || error{
    NameCollision,
    /// A `google.api.http` rule with no pattern, with an empty method or path, or whose
    /// `additional_bindings` hold bindings of their own (http.proto, HttpRule).
    InvalidHttpRule,
};

/// The .proto files whose generated code connect-zig builds and `connect_zig` exports, under
/// the module names the plugin gives them: protovalidate's (decision 47), and
/// `google.api.HttpBody`, whose body a transcoded route reads and writes raw (decision 57 as
/// amended on 2026-12-08).
const library_files = [_]struct { file: []const u8, module: []const u8 }{
    .{ .file = "buf/validate/validate.proto", .module = "buf_validate_validate" },
    .{ .file = "google/protobuf/descriptor.proto", .module = "google_protobuf_descriptor" },
    .{ .file = "google/api/httpbody.proto", .module = "google_api_httpbody" },
};

pub const Out = struct {
    arena: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    index: *const Index,
    /// The .proto file whose declarations this output holds.
    file: []const u8,
    /// The features of the fields being written: the file's, then each enclosing message's.
    features: Features,
    /// The modules of other generated files this output names.
    used_modules: std.StringArrayHashMapUnmanaged(void) = .empty,
    /// Whether the output declares a service, which names `connect.Method`.
    uses_connect: bool = false,
    /// Whether the output declares a table of rules, which names `protovalidate.Rules`
    /// (decision 47).
    uses_protovalidate: bool = false,
    /// Each repeated type the file uses, as its `proto.Repeated(...)` call, and the name the
    /// file declares it under.
    repeated_types: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    /// The names a repeated type must not take: the file's own types and services, and the names
    /// already given to repeated types.
    taken_names: std.StringHashMapUnmanaged(void) = .empty,

    pub fn print(out: *Out, comptime format: []const u8, args: anytype) Allocator.Error!void {
        try out.bytes.print(out.arena, format, args);
    }

    pub fn indent(out: *Out, depth: usize) Allocator.Error!void {
        for (0..depth) |_| try out.bytes.appendSlice(out.arena, "    ");
    }

    /// The Zig expression this output names the type `type_name` with.
    pub fn reference(out: *Out, type_name: []const u8) Error![]const u8 {
        if (index_file.wkt_reference(type_name)) |short| return std.fmt.allocPrint(out.arena, "proto.wkt.{s}", .{short});
        const entry = try out.index.get(type_name);
        if (std.mem.eql(u8, entry.file, out.file)) {
            return entry.zig_path;
        }
        const module = try names.import_name(out.arena, entry.file);
        try out.used_modules.put(out.arena, module, {});
        return std.fmt.allocPrint(out.arena, "{s}.{s}", .{ module, entry.zig_path });
    }

    /// Marks `name` as one the file declares, so that no repeated type takes it.
    pub fn reserve(out: *Out, name: []const u8) Allocator.Error!void {
        try out.taken_names.put(out.arena, name, {});
    }

    /// The name a field uses for the repeated type `call`. Zig counts every function call in a
    /// struct's field types against one branch quota of 1,000, and nothing inside the struct can
    /// raise it. So the file declares each repeated type once, under `name`, and each field uses
    /// that name. If `name` is taken, the type gets the first free one of `name2`, `name3` and
    /// so on.
    pub fn repeated(out: *Out, call: []const u8, name: []const u8) Allocator.Error![]const u8 {
        const entry = try out.repeated_types.getOrPut(out.arena, call);
        if (!entry.found_existing) entry.value_ptr.* = try out.free_name(name);
        return entry.value_ptr.*;
    }

    fn free_name(out: *Out, name: []const u8) Allocator.Error![]const u8 {
        var candidate = name;
        var number: usize = 1;
        // At most `count` names are taken, so one of the first `count + 1` candidates is free.
        for (0..out.taken_names.count() + 1) |_| {
            if (!out.taken_names.contains(candidate)) break;
            number += 1;
            candidate = try std.fmt.allocPrint(out.arena, "{s}{d}", .{ name, number });
        }
        std.debug.assert(!out.taken_names.contains(candidate));
        try out.taken_names.put(out.arena, candidate, {});
        return candidate;
    }

    /// The file's text: its header, the imports its body uses, then the body.
    pub fn assemble(out: *const Out) Allocator.Error![]const u8 {
        var text: std.ArrayList(u8) = .empty;
        const arena = out.arena;
        try text.print(arena, "//! Code generated by protoc-gen-connect-zig. DO NOT EDIT.\n//! source: {s}\n", .{out.file});
        if (out.imports_connect_zig()) {
            try out.write_connect_zig_imports(&text);
        } else {
            try out.write_protobuf_imports(&text);
        }
        try out.write_repeated(&text);
        try text.appendSlice(arena, out.bytes.items);
        return text.items;
    }

    /// Whether the file imports the module `connect_zig` (decision 52). Every file does, but
    /// the two files of connect-zig's own generated code: the library builds them, below
    /// `connect_zig`, so they import `protobuf` and name each other by module.
    fn imports_connect_zig(out: *const Out) bool {
        for (library_files) |library_file| {
            if (std.mem.eql(u8, out.file, library_file.file)) return false;
        }
        return true;
    }

    /// Whether `module` is generated code that `connect_zig` names, from a file outside it.
    fn library_module(out: *const Out, module: []const u8) bool {
        if (!out.imports_connect_zig()) return false;
        for (library_files) |library_file| {
            if (std.mem.eql(u8, module, library_file.module)) return true;
        }
        return false;
    }

    fn write_protobuf_imports(out: *const Out, text: *std.ArrayList(u8)) Allocator.Error!void {
        const arena = out.arena;
        std.debug.assert(!out.uses_connect and !out.uses_protovalidate);
        try text.appendSlice(arena, "//! The build gives this file the modules protobuf");
        for (out.used_modules.keys()) |module| try text.print(arena, ", {s}", .{module});
        try text.appendSlice(arena, ".\nconst proto = @import(\"protobuf\");\n");
        for (out.used_modules.keys()) |module| try text.print(arena, "const {s} = @import(\"{s}\");\n", .{ module, module });
    }

    fn write_connect_zig_imports(out: *const Out, text: *std.ArrayList(u8)) Allocator.Error!void {
        const arena = out.arena;
        try text.appendSlice(arena, "//! The build gives this file the modules connect_zig");
        for (out.used_modules.keys()) |module| {
            if (!out.library_module(module)) try text.print(arena, ", {s}", .{module});
        }
        try text.appendSlice(arena, ".\nconst proto = @import(\"connect_zig\").protobuf;\n");
        if (out.uses_connect) try text.appendSlice(arena, "const connect = @import(\"connect_zig\").connect;\n");
        if (out.uses_protovalidate) try text.appendSlice(arena, "const validate = @import(\"connect_zig\").protovalidate;\n");
        for (out.used_modules.keys()) |module| {
            if (out.library_module(module)) {
                try text.print(arena, "const {s} = @import(\"connect_zig\").{s};\n", .{ module, module });
            } else {
                try text.print(arena, "const {s} = @import(\"{s}\");\n", .{ module, module });
            }
        }
    }

    /// Declares each repeated type the file uses, once, after the imports.
    fn write_repeated(out: *const Out, text: *std.ArrayList(u8)) Allocator.Error!void {
        if (out.repeated_types.count() == 0) return;
        const arena = out.arena;
        try text.appendSlice(arena,
            \\
            \\// Each repeated field's type, declared once. Zig counts every function call in a struct's
            \\// field types against one branch quota, so a message with more than about 1,000 repeated
            \\// fields would not compile if each field called `proto.Repeated` itself.
            \\
        );
        var calls = out.repeated_types.iterator();
        while (calls.next()) |entry| try text.print(arena, "const {s} = {s};\n", .{ entry.value_ptr.*, entry.key_ptr.* });
    }
};

/// A Zig name without its `@"..."` quoting.
pub fn unescaped(name: []const u8) []const u8 {
    const quote = "@\"";
    if (std.mem.startsWith(u8, name, quote)) return name[quote.len .. name.len - 1];
    return name;
}

pub fn full_name(arena: Allocator, scope: []const u8, name: []const u8) Allocator.Error![]const u8 {
    if (scope.len == 0) return name;
    return std.fmt.allocPrint(arena, "{s}.{s}", .{ scope, name });
}
