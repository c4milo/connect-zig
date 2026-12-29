//! `zig build lint` and `zig build lint-commits`, from pepegrillo, which is lazy and requested only
//! when connect-zig is the root build (docs/decisions.md entry 15).
const std = @import("std");

/// CLAUDE.md, Conventions: the cognitive-complexity threshold. Never raised.
const cognitive_complexity_max = "15";

/// The directories the complexity score and the lint rules read.
const source_directories = [_][]const u8{ "src", "tools", "build", "examples", "bench", "conformance" };

/// The Markdown files at the root, which the markdown rule reads beside `docs/`.
const root_documents = [_][]const u8{ "README.md", "CLAUDE.md", "CHANGELOG.md", "CONTRIBUTING.md", "REVIEW.md", "SECURITY.md" };

const commit_lint_range = "origin/main..HEAD";

/// The directory `zig build hooks` points a clone's core.hooksPath at, and the pre-push hook: a
/// copy of pepegrillo's, which `zig build test` compares byte for byte, as colibri does.
const hooks_directory = ".githooks";
const pre_push_hook = hooks_directory ++ "/pre-push";

/// Adds the lint steps and returns `lint`, or null while pepegrillo is not fetched yet. `asking` is
/// the struct of build.zig, by which Zig finds the package that names pepegrillo. With another
/// one, Zig reads the root project's manifest, which may name a pepegrillo of its own.
pub fn add(b: *std.Build, comptime asking: type) ?*std.Build.Step {
    const dependency = b.lazyDependency("pepegrillo", .{}) orelse return null;
    const pepegrillo = dependency.module("pepegrillo");

    const complexity = b.addExecutable(.{ .name = "cognitive_complexity", .root_module = tool(b, pepegrillo, "tools/cognitive_complexity.zig") });
    const complexity_run = b.addRunArtifact(complexity);
    complexity_run.addArgs(&.{ "--max", cognitive_complexity_max });
    complexity_run.addFileArg(b.path("build.zig"));
    for (source_directories) |directory| complexity_run.addDirectoryArg(b.path(directory));

    const rules = b.addExecutable(.{ .name = "lint", .root_module = tool(b, pepegrillo, "tools/lint/main.zig") });
    const rules_run = b.addRunArtifact(rules);
    rules_run.addArg("build.zig");
    for (source_directories) |directory| rules_run.addArg(directory);
    rules_run.addArg("docs");
    for (root_documents) |document| rules_run.addArg(document);
    rules_run.setCwd(b.path("."));
    rules_run.has_side_effects = true;
    rules_run.step.dependOn(&complexity_run.step);

    const tool_tests = b.addRunArtifact(b.addTest(.{ .name = "lint-rules", .root_module = tool(b, pepegrillo, "tools/lint/main.zig") }));
    const step = b.step("lint", "Score cognitive complexity, then run the lint rules");
    step.dependOn(&rules_run.step);
    step.dependOn(&tool_tests.step);

    const commits = b.addExecutable(.{ .name = "commit_lint", .root_module = tool(b, pepegrillo, "tools/commit_lint.zig") });
    // The pre-push hook runs zig-out/bin/commit_lint, which this step installs alone.
    const install_commits = b.addInstallArtifact(commits, .{});
    b.step("install-commit-lint", "Install the commit-message linter the pre-push hook runs").dependOn(&install_commits.step);
    const hooks = b.addSystemCommand(&.{ "git", "config", "core.hooksPath", hooks_directory });
    b.step("hooks", "Point this clone's core.hooksPath at " ++ hooks_directory).dependOn(&hooks.step);
    const compare = b.addSystemCommand(&.{"cmp"});
    compare.addFileArg(dependency.path("hooks/pre-push"));
    compare.addFileArg(b.path(pre_push_hook));
    const hook_check = b.step("hook-check", "Require " ++ pre_push_hook ++ " to equal pepegrillo's hooks/pre-push");
    hook_check.dependOn(&compare.step);
    step.dependOn(hook_check);
    add_pre_push(b, step);
    const commits_run = b.addRunArtifact(commits);
    commits_run.addArgs(&.{ "--range", commit_lint_range });
    commits_run.setCwd(b.path("."));
    commits_run.has_side_effects = true;
    b.step("lint-commits", "Check the commit messages of " ++ commit_lint_range).dependOn(&commits_run.step);
    // `zig build guide` installs pepegrillo's performance method and API guide to zig-out/docs,
    // at the commit build.zig.zon pins (docs/performance.md).
    const pepegrillo_build = b.lazyImport(asking, "pepegrillo") orelse return step;
    pepegrillo_build.add_guide_step(b, dependency);
    return step;
}

/// Adds `zig build pre-push`, which the pre-push hook runs: the format check of `tools/ci.sh` and
/// the lint.
fn add_pre_push(b: *std.Build, lint_step: *std.Build.Step) void {
    const fmt = b.addFmt(.{ .paths = &(.{"build.zig"} ++ source_directories), .check = true });
    const step = b.step("pre-push", "Run the quick checks that " ++ pre_push_hook ++ " runs");
    step.dependOn(&fmt.step);
    step.dependOn(lint_step);
}

fn tool(b: *std.Build, pepegrillo: *std.Build.Module, path: []const u8) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path(path),
        .target = b.graph.host,
        .optimize = .Debug,
        .imports = &.{.{ .name = "pepegrillo", .module = pepegrillo }},
    });
}
