//! `zig build waiting-check` (decision 63): each route whose handler cannot wait as it is written
//! fails to compile, with the message that says what is wrong.
//!
//! The step compiles `tools/fixtures/waiting_refused.zig` once for each case, with the build
//! option `case` set to its name. The case `accepted` is a control: its compile must succeed, so
//! each failure comes from its case's route.
const std = @import("std");

const Graph = @import("graph.zig").Graph;

/// One compile of the fixture: the name of its route and the error the compiler must write, or
/// none for a compile that must succeed.
const Case = struct {
    name: []const u8,
    message: ?[]const u8,
};

const wrong_stream = "connect_colibri: only the call of a unary method or a server stream waits yet (decision 63)";

const cases = [_]Case{
    .{ .name = "accepted", .message = null },
    .{ .name = "no_pool", .message = "connect_colibri: a handler waits, so the context needs a field `waiting`, a `WaitingCalls` (decision 63)" },
    .{ .name = "pool_too_small", .message = "octets, more than `call_bytes` of the context's `waiting`" },
    .{ .name = "client_stream", .message = wrong_stream },
    .{ .name = "bidi_stream", .message = wrong_stream },
    .{ .name = "websocket", .message = wrong_stream },
    .{ .name = "type_handler", .message = "connect_colibri: a type handler does not wait yet, and no interceptor of its route does (decision 63)" },
};

pub fn add(b: *std.Build, graph: Graph) *std.Build.Step {
    const step = b.step("waiting-check", "Require each route whose handler cannot wait to fail to compile");
    for (cases) |case| {
        const options = b.addOptions();
        options.addOption([]const u8, "case", case.name);
        const module = b.createModule(.{
            .root_source_file = b.path("tools/fixtures/waiting_refused.zig"),
            .target = graph.target,
            .optimize = graph.optimize,
        });
        module.addImport("protobuf", graph.protobuf);
        module.addImport("connect", graph.connect);
        module.addImport("connect_colibri", graph.connect_colibri);
        module.addImport("stdx", graph.stdx);
        module.addOptions("waiting_case", options);
        const compile = b.addObject(.{ .name = b.fmt("waiting_{s}", .{case.name}), .root_module = module });
        // Zig fails the step when the compile succeeds, or when no error line holds the message.
        // With no message, the step fails when the compile fails.
        if (case.message) |message| compile.expect_errors = .{ .contains = message };
        step.dependOn(&compile.step);
    }
    return step;
}
