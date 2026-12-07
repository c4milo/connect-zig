//! The `google.api.http` rules of a service's methods, compiled into patterns of colibri's router
//! (http.proto, "Path template syntax"; decision 57). All of it runs at compile time, and a rule
//! that no route can serve stops the build.
//!
//! - A literal stays a literal. `*` becomes one parameter, "p0", "p1", and so on. A last `**`
//!   becomes colibri's last "*". A variable's segments are segments like the others, and the
//!   route joins what they matched into the variable's text.
//! - A verb after a literal joins the literal: "/v1/books:search". A verb after `*` or `**` is no
//!   part of colibri's pattern. The rules that share an HTTP method and a pattern are one group,
//!   which one route serves: it reads the verb at the path's end and calls the rule it names.
const std = @import("std");
const assert = std.debug.assert;
const connect = @import("connect");
const proto = @import("protobuf");
const http = @import("colibri").http;
const constants = @import("../constants.zig");

/// One part of a variable's text.
pub const Part = union(enum) {
    /// Text of the template.
    literal: []const u8,
    /// The value of the pattern's parameter "p<index>".
    parameter: usize,
    /// The value of the pattern's last "*": the rest of the path.
    rest,
};

/// A variable of a template: the field it fills, and the parts its text joins with "/".
pub const Variable = struct {
    field_path: []const u8,
    parts: []const Part,
};

/// One rule of one method, as a route serves it.
pub const Binding = struct {
    /// The index of the rule's method in the list `http` took.
    method: usize,
    rule: *const connect.HttpRule,
    /// The HTTP method's token, "GET". A `custom` rule of kind "*" has one binding for each
    /// method of `any_methods`.
    http_method: []const u8,
    /// colibri's pattern, "/v1/shelves/:p0/books/:p1".
    pattern: []const u8,
    /// The verb the route reads at the end of the path, or empty. A verb after a literal is a
    /// part of the pattern, and is empty here.
    verb: []const u8,
    variables: []const Variable,
    /// How many parameters the pattern holds, its "*" not among them.
    parameter_count: usize,
    /// Whether the pattern ends with "*".
    wildcard: bool,

    /// Whether `part` is the path's last segment, whose value ends with ":" and the verb that
    /// the route read there. A rule with a verb of the route's ends with `*` or `**`.
    pub fn ends_at(comptime binding: Binding, comptime part: Part) bool {
        if (binding.verb.len == 0) return false;
        return switch (part) {
            .literal => false,
            .parameter => |index| !binding.wildcard and index + 1 == binding.parameter_count,
            .rest => true,
        };
    }
};

/// The rules that share an HTTP method and a pattern, which one route serves. Each has a verb of
/// its own, and at most one has none.
pub const Group = struct {
    http_method: []const u8,
    pattern: []const u8,
    parameter_count: usize,
    wildcard: bool,
    bindings: []const Binding,
};

/// The HTTP methods a `custom` rule of kind "*" takes (http.proto, HttpRule.custom: "*" leaves
/// the HTTP method unspecified): the five that a rule's other patterns name.
pub const any_methods = [_][]const u8{ "GET", "PUT", "POST", "DELETE", "PATCH" };

/// The groups of the rules of `methods`, a tuple of `.{ method, handler }`, in the order the
/// rules name them. A method with no rule, or a stream, adds none (decision 57).
pub fn groups_of(comptime methods: anytype) []const Group {
    @setEvalBranchQuota((methods.len + 1) * constants.http_eval_branches_per_method);
    var groups: []const Group = &.{};
    for (0..methods.len) |index| {
        const method: connect.Method = methods[index][0];
        if (method.stream_type != .unary) continue;
        for (method.http) |*rule| {
            for (http_methods_of(rule)) |http_method| groups = joined(groups, methods, binding_of(index, method, rule, http_method));
        }
    }
    return groups;
}

fn http_methods_of(comptime rule: *const connect.HttpRule) []const []const u8 {
    // http.proto, HttpRule.custom: the kind "*" matches each HTTP method.
    if (std.mem.eql(u8, rule.method, "*")) return &any_methods;
    return &.{rule.method};
}

/// `groups` with `binding` in the group of its HTTP method and pattern, or in a new one.
fn joined(comptime groups: []const Group, comptime methods: anytype, comptime binding: Binding) []const Group {
    for (groups, 0..) |group, index| {
        if (!std.mem.eql(u8, group.http_method, binding.http_method) or !std.mem.eql(u8, group.pattern, binding.pattern)) continue;
        for (group.bindings) |held| {
            // Two rules with one method, one pattern and one verb match the same requests.
            if (std.mem.eql(u8, held.verb, binding.verb)) refuse(methods[binding.method][0], binding.rule, "matches the requests that the rule of " ++ methods[held.method][0].name ++ " matches");
        }
        var changed = groups[0..groups.len].*;
        changed[index].bindings = group.bindings ++ .{binding};
        const result = changed;
        return &result;
    }
    return groups ++ .{Group{ .http_method = binding.http_method, .pattern = binding.pattern, .parameter_count = binding.parameter_count, .wildcard = binding.wildcard, .bindings = &.{binding} }};
}

/// Compiles one rule for one HTTP method.
fn binding_of(comptime index: usize, comptime method: connect.Method, comptime rule: *const connect.HttpRule, comptime http_method: []const u8) Binding {
    const template = connect.http.Template.parse(rule.path) catch |failure| refuse(method, rule, switch (failure) {
        error.InvalidTemplate => "is no path template (http.proto, \"Path template syntax\"), or names one field in two variables",
        error.TemplateTooLong => "holds more segments or variables than connect.constants.limits allows",
    });
    check_fields(method, rule, &template);
    const segments = template.segments();
    const last = segments[segments.len - 1];
    return .{
        .method = index,
        .rule = rule,
        .http_method = http_method,
        .pattern = pattern_of(method, rule, &template),
        // A verb after a literal is a part of the pattern, so the route reads none.
        .verb = if (last == .literal) "" else checked(method, rule, template.verb),
        .variables = variables_of(&template),
        .parameter_count = parameter_count_of(segments),
        .wildcard = last == .rest,
    };
}

/// colibri's pattern for a template: each literal as it is, a parameter for each `*`, and "*"
/// for a last `**`.
fn pattern_of(comptime method: connect.Method, comptime rule: *const connect.HttpRule, comptime template: *const connect.http.Template) []const u8 {
    const segments = template.segments();
    var pattern: []const u8 = "";
    for (segments, 0..) |segment, at| {
        pattern = pattern ++ "/" ++ switch (segment) {
            // A verb after a literal is a part of the path's last segment, as the literal is.
            .literal => |text| checked(method, rule, if (at + 1 == segments.len and template.verb.len != 0) text ++ ":" ++ template.verb else text),
            .one => ":" ++ parameter_name(parameter_count_of(segments[0..at])),
            .rest => "*",
        };
    }
    return pattern;
}

/// Each variable of a template, with the parts of its text.
fn variables_of(comptime template: *const connect.http.Template) []const Variable {
    const segments = template.segments();
    var variables: []const Variable = &.{};
    for (template.variables()) |variable| {
        var parts: []const Part = &.{};
        for (segments[variable.first..][0..variable.count], variable.first..) |segment, at| {
            parts = parts ++ .{switch (segment) {
                .literal => |text| Part{ .literal = text },
                .one => Part{ .parameter = parameter_count_of(segments[0..at]) },
                .rest => Part.rest,
            }};
        }
        variables = variables ++ .{Variable{ .field_path = variable.field_path, .parts = parts }};
    }
    return variables;
}

/// How many of `segments` are `*`: the parameters of their pattern.
fn parameter_count_of(comptime segments: []const connect.http.Segment) usize {
    var count: usize = 0;
    for (segments) |segment| count += @intFromBool(segment == .one);
    return count;
}

/// `text`, a literal or a verb of a template, which colibri's router matches as it is.
fn checked(comptime method: connect.Method, comptime rule: *const connect.HttpRule, comptime text: []const u8) []const u8 {
    // http.proto, "Path template syntax", lets a LITERAL hold a percent escape. colibri decodes
    // each segment of a path before it matches, and refuses a pattern that holds "%".
    if (std.mem.indexOfScalar(u8, text, '%') != null) refuse(method, rule, "holds a percent escape, which colibri's router matches no path with");
    return text;
}

/// Stops the build when the rule names a field its messages cannot give.
fn check_fields(comptime method: connect.Method, comptime rule: *const connect.HttpRule, comptime template: *const connect.http.Template) void {
    for (template.variables()) |variable| {
        // http.proto, "Special notes": a path variable must not refer to a repeated field or a
        // map, and its value is one text.
        if (proto.field_text_refusal(method.Request, variable.field_path)) |refusal| {
            refuse(method, rule, "has the variable {" ++ variable.field_path ++ "}, " ++ switch (refusal) {
                .unknown => "which names no field of the request",
                .not_message => "whose path goes through a field that is no message",
                .repeated => "which names a repeated field or a map (http.proto, \"Special notes\")",
                .no_text => "which names a message that no text fills",
            });
        }
    }
    // http.proto, HttpRule.body: "*", or a field at the top level of the request message.
    const is_wildcard = std.mem.eql(u8, rule.body, "*");
    if (rule.body.len != 0 and !is_wildcard and !names_field(method.Request, rule.body)) refuse(method, rule, "has the body \"" ++ rule.body ++ "\", which names no field at the top of the request");
    // http.proto, HttpRule.response_body: omitted, or a field at the top level of the response.
    if (rule.response_body.len != 0 and !names_field(method.Response, rule.response_body)) refuse(method, rule, "has the response_body \"" ++ rule.response_body ++ "\", which names no field at the top of the response");
}

/// Whether `name` is the .proto name of a field of `T`.
fn names_field(comptime T: type, comptime name: []const u8) bool {
    for (T.protobuf.fields) |field| {
        if (std.mem.eql(u8, field.proto_name, name)) return true;
    }
    return false;
}

fn refuse(comptime method: connect.Method, comptime rule: *const connect.HttpRule, comptime reason: []const u8) noreturn {
    @compileError("connect_colibri.http: the rule " ++ rule.method ++ " " ++ rule.path ++ " of " ++ method.service ++ "/" ++ method.name ++ " " ++ reason);
}

/// The method of a router entry for an HTTP method's token: the member of RFC 9110's eight, or
/// the token, as colibri's router takes each.
pub fn RouterMethod(comptime token: []const u8) type {
    return if (http.method.standard(token) == null) []const u8 else http.method.Standard;
}

pub fn router_method(comptime token: []const u8) RouterMethod(token) {
    return if (comptime http.method.standard(token)) |standard| standard else token;
}

/// The name of a pattern's parameter: "p0", "p1", and so on.
pub fn parameter_name(comptime index: usize) []const u8 {
    return std.fmt.comptimePrint("p{d}", .{index});
}

/// The struct colibri's router writes a pattern's parameters into: a field for each "p<index>",
/// and `rest` for the last "*".
pub fn Path(comptime parameter_count: usize, comptime wildcard: bool) type {
    var names: []const []const u8 = &.{};
    for (0..parameter_count) |index| names = names ++ .{parameter_name(index)};
    if (wildcard) names = names ++ .{"rest"};
    const field_names = names[0..names.len].*;
    return @Struct(.auto, null, &field_names, &@as([names.len]type, @splat([]const u8)), &@splat(.{}));
}

const testing = std.testing;
const support = @import("transcoding_test_support.zig");

test "a template's segments become a pattern, and its variables the parts of their text" {
    const groups = comptime groups_of(.{.{ support.get_book, {} }});
    try testing.expectEqual(@as(usize, 1), groups.len);
    try testing.expectEqualStrings("GET", groups[0].http_method);
    try testing.expectEqualStrings("/v1/shelves/:p0/books/:p1", groups[0].pattern);
    try testing.expectEqual(@as(usize, 2), groups[0].parameter_count);
    try testing.expect(!groups[0].wildcard);
    const binding = groups[0].bindings[0];
    try testing.expectEqualStrings("", binding.verb);
    try testing.expectEqualStrings("name", binding.variables[0].field_path);
    const parts = binding.variables[0].parts;
    try testing.expectEqual(@as(usize, 4), parts.len);
    try testing.expectEqualStrings("shelves", parts[0].literal);
    try testing.expectEqual(@as(usize, 0), parts[1].parameter);
    try testing.expectEqualStrings("books", parts[2].literal);
    try testing.expectEqual(@as(usize, 1), parts[3].parameter);
}

test "a verb after a literal joins the pattern, and one after a variable stays the route's" {
    const groups = comptime groups_of(.{ .{ support.search_books, {} }, .{ support.archive_book, {} }, .{ support.rename_book, {} } });
    try testing.expectEqual(@as(usize, 2), groups.len);
    try testing.expectEqualStrings("/v1/books:search", groups[0].pattern);
    try testing.expectEqualStrings("", groups[0].bindings[0].verb);
    // Two rules that differ by their verb alone share a group.
    try testing.expectEqualStrings("POST", groups[1].http_method);
    try testing.expectEqualStrings("/v1/shelves/:p0/books/:p1", groups[1].pattern);
    try testing.expectEqual(@as(usize, 2), groups[1].bindings.len);
    try testing.expectEqualStrings("archive", groups[1].bindings[0].verb);
    try testing.expectEqual(@as(usize, 1), groups[1].bindings[0].method);
    try testing.expectEqualStrings("rename", groups[1].bindings[1].verb);
    try testing.expectEqual(@as(usize, 2), groups[1].bindings[1].method);
}

test "a last `**` is the pattern's wildcard, each binding of a rule is a group, and a stream has none" {
    const groups = comptime groups_of(.{ .{ support.read_file, {} }, .{ support.watch_books, {} }, .{ support.plain, {} } });
    // `read_file` has a rule and one additional binding; the stream and the method with no rule add none.
    try testing.expectEqual(@as(usize, 2), groups.len);
    try testing.expectEqualStrings("/v1/files/*", groups[0].pattern);
    try testing.expect(groups[0].wildcard);
    try testing.expectEqual(@as(usize, 0), groups[0].parameter_count);
    try testing.expectEqualStrings("download", groups[0].bindings[0].verb);
    const parts = groups[0].bindings[0].variables[0].parts;
    try testing.expectEqual(@as(usize, 1), parts.len);
    try testing.expect(parts[0] == .rest);
    try testing.expectEqualStrings("/v1/:p0/files/:p1", groups[1].pattern);
    try testing.expectEqual(@as(usize, 2), groups[1].bindings[0].variables.len);
}

test "a custom rule of kind `*` takes each HTTP method, and another kind is its own token" {
    const groups = comptime groups_of(.{ .{ support.any_book, {} }, .{ support.head_book, {} } });
    try testing.expectEqual(any_methods.len + 1, groups.len);
    for (any_methods, groups[0..any_methods.len]) |token, group| {
        try testing.expectEqualStrings(token, group.http_method);
        try testing.expectEqualStrings("/v1/any/:p0", group.pattern);
    }
    try testing.expectEqualStrings("HEAD", groups[any_methods.len].http_method);
    // RFC 9110's eight are members of colibri's enum, and each other method is its token.
    try testing.expectEqual(http.method.Standard.delete, comptime router_method("DELETE"));
    try testing.expectEqual(http.method.Standard.head, comptime router_method("HEAD"));
    try testing.expectEqualStrings("PATCH", comptime router_method("PATCH"));
}

test "a pattern's path struct holds a field for each parameter, and rest for the wildcard" {
    const Both = Path(2, true);
    try testing.expectEqual(@as(usize, 3), @typeInfo(Both).@"struct".fields.len);
    try testing.expect(@hasField(Both, "p0") and @hasField(Both, "p1") and @hasField(Both, "rest"));
    try testing.expectEqual(@as(usize, 0), @typeInfo(Path(0, false)).@"struct".fields.len);
    try testing.expect(!@hasField(Path(1, false), "rest"));
}
