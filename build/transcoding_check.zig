//! `zig build transcoding-check` (decision 57): each `google.api.http` rule that no transcoded
//! route serves fails to compile, with the message that names the rule and what is wrong.
//!
//! The step compiles `tools/fixtures/transcoding_rules_refused.zig` once for each case, with the
//! build option `case` set to its name. The fixture compiles that case's routes alone, and the step
//! requires the compile to fail with the case's message. The case `accepted` is a control: it
//! holds rules of each kind, and its compile must succeed, so each failure comes from its
//! case's rule.
const std = @import("std");

const Graph = @import("graph.zig").Graph;

/// One compile of the fixture: the name of its rules and the error the compiler must write, or
/// none for a compile that must succeed.
const Case = struct {
    name: []const u8,
    message: ?[]const u8,
};

const no_template = "is no path template (http.proto, \"Path template syntax\"), or names one field in two variables";
const escaped = "holds a percent escape, which colibri's router matches no path with";

const cases = [_]Case{
    .{ .name = "accepted", .message = null },
    .{ .name = "template_malformed", .message = "connect_colibri.http: the rule GET /v1/{name of test.Books/First " ++ no_template },
    .{ .name = "field_twice", .message = "the rule GET /v1/{name}/{name} of test.Books/First " ++ no_template },
    .{ .name = "template_too_long", .message = "holds more segments or variables than connect.constants.limits allows" },
    .{ .name = "literal_escaped", .message = "the rule GET /v1/a%20b/{name} of test.Books/First " ++ escaped },
    .{ .name = "verb_escaped", .message = "the rule GET /v1/{name}:a%20b of test.Books/First " ++ escaped },
    .{ .name = "rules_same", .message = "the rule GET /v1/other/{name} of test.Books/Second matches the requests that the rule of First matches" },
    .{ .name = "verbs_same", .message = "the rule POST /v1/{name}:archive of test.Books/Second matches the requests that the rule of First matches" },
    .{ .name = "variable_unknown", .message = "has the variable {missing}, which names no field of the request" },
    .{ .name = "variable_not_message", .message = "has the variable {name.first}, whose path goes through a field that is no message" },
    .{ .name = "variable_repeated", .message = "has the variable {tags}, which names a repeated field or a map (http.proto, \"Special notes\")" },
    .{ .name = "variable_no_text", .message = "has the variable {book}, which names a message that no text fills" },
    .{ .name = "body_unknown", .message = "has the body \"missing\", which names no field at the top of the request" },
    .{ .name = "body_json_name", .message = "has the body \"volume\", which names no field at the top of the request" },
    .{ .name = "body_field_path", .message = "has the body \"book.title\", which names no field at the top of the request" },
    .{ .name = "response_body_unknown", .message = "has the response_body \"missing\", which names no field at the top of the response" },
    .{ .name = "response_body_json_name", .message = "has the response_body \"heading\", which names no field at the top of the response" },
    .{ .name = "handler_type", .message = "a unary method takes a function handler" },
};

pub fn add(b: *std.Build, graph: Graph) *std.Build.Step {
    const step = b.step("transcoding-check", "Require each google.api.http rule that no transcoded route serves to fail to compile");
    for (cases) |case| {
        const options = b.addOptions();
        options.addOption([]const u8, "case", case.name);
        const module = b.createModule(.{
            .root_source_file = b.path("tools/fixtures/transcoding_rules_refused.zig"),
            .target = graph.target,
            .optimize = graph.optimize,
        });
        module.addImport("protobuf", graph.protobuf);
        module.addImport("connect", graph.connect);
        module.addImport("connect_colibri", graph.connect_colibri);
        module.addOptions("transcoding_case", options);
        const compile = b.addObject(.{ .name = b.fmt("transcoding_{s}", .{case.name}), .root_module = module });
        // Zig fails the step when the compile succeeds, or when no error line holds the message.
        // With no message, the step fails when the compile fails.
        if (case.message) |message| compile.expect_errors = .{ .contains = message };
        step.dependOn(&compile.step);
    }
    return step;
}
