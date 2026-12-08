//! `zig build options-check` (decision 53): each set of options that `call_options` refuses fails
//! to compile, with the message that names what is wrong.
//!
//! The step compiles `tools/fixtures/protobuf_options_refused.zig` once for each case, with the
//! build option `case` set to its name. The fixture compiles that case's call alone, and the step
//! requires the compile to fail with the case's message. The case `accepted` is a control: it
//! writes every form the options take, and its compile must succeed, so each failure comes from
//! its case's options.
const std = @import("std");

const Graph = @import("graph.zig").Graph;

/// One compile of the fixture: the name of its call and the error the compiler must write, or
/// none for a compile that must succeed. Zig matches the message against the end of each error
/// line, so each message is whole.
const Case = struct {
    name: []const u8,
    message: ?[]const u8,
};

const decode = "protobuf: Decoder.decode: ";
const encode = "protobuf: Encoder.encode: ";
const each_option = ": write each option at the call site";

const cases = [_]Case{
    .{ .name = "accepted", .message = null },
    .{ .name = "not_struct", .message = decode ++ "the options are a struct literal, such as `.{ .format = .binary, ... }`" },
    .{ .name = "lacks_format", .message = decode ++ "the options lack `.format`" ++ each_option },
    .{ .name = "format_at_run_time", .message = decode ++ "`.format` is known at compile time: write `.binary`, `.json` or `.http`" },
    .{ .name = "format_unknown", .message = decode ++ "`.format` is `.binary`, `.json` or `.http`" },
    .{ .name = "lacks_storage_usage", .message = decode ++ "the options of a binary call lack `.storage_usage`" ++ each_option },
    .{ .name = "unknown_option", .message = decode ++ "`.storgae` is no option of a binary call" },
    .{ .name = "json_option_on_binary", .message = decode ++ "`.json` is no option of a binary call" },
    .{ .name = "any_types_on_binary", .message = decode ++ "`.any_types` is no option of a binary call" },
    .{ .name = "json_lacks_buffers", .message = decode ++ "the options of a json call lack `.json`" ++ each_option },
    .{ .name = "json_buffers_wrong", .message = decode ++ "`.json` is `.{ .binary = buffer, .tokens = buffer }`" },
    .{ .name = "usage_without_storage", .message = decode ++ "`.storage_usage` reports what `.storage` took, so `.storage = null` takes `.storage_usage = null`" },
    .{ .name = "any_types_at_run_time", .message = decode ++ "`.any_types` is known at compile time: write `&.{}` or `&.{ A, B }`" },
    .{ .name = "encode_lacks_any_types", .message = encode ++ "the options of a json call lack `.any_types`" ++ each_option },
    .{ .name = "encode_any_types_on_binary", .message = encode ++ "`.any_types` is no option of a binary call" },
    .{ .name = "http_lacks_request", .message = decode ++ "the options of an http call lack `.http`" ++ each_option },
    .{ .name = "http_request_wrong", .message = decode ++ "`.http` is `.{ .binary = buffer, .tokens = buffer, .body = name, .content_type = value, .fields = fields }`" },
    .{ .name = "http_request_extra", .message = decode ++ "`.http` is `.{ .binary = buffer, .tokens = buffer, .body = name, .content_type = value, .fields = fields }`" },
    .{ .name = "json_option_on_http", .message = decode ++ "`.json` is no option of an http call" },
    .{ .name = "encode_http_lacks_response", .message = encode ++ "the options of an http call lack `.http`" ++ each_option },
    .{ .name = "encode_http_response_wrong", .message = encode ++ "`.http` is `.{ .response_body = name }`" },
};

pub fn add(b: *std.Build, graph: Graph) *std.Build.Step {
    const step = b.step("options-check", "Require each malformed set of decode or encode options to fail to compile");
    for (cases) |case| {
        const options = b.addOptions();
        options.addOption([]const u8, "case", case.name);
        const module = b.createModule(.{
            .root_source_file = b.path("tools/fixtures/protobuf_options_refused.zig"),
            .target = graph.target,
            .optimize = graph.optimize,
        });
        module.addImport("protobuf", graph.protobuf);
        module.addOptions("options_case", options);
        const compile = b.addObject(.{ .name = b.fmt("options_{s}", .{case.name}), .root_module = module });
        // Zig fails the step when the compile succeeds, or when no error line holds the message.
        // With no message, the step fails when the compile fails.
        if (case.message) |message| compile.expect_errors = .{ .contains = message };
        step.dependOn(&compile.step);
    }
    return step;
}
