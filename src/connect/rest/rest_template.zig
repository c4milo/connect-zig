//! A path template of a `google.api.http` rule, parsed into its segments, its variables and its
//! verb (http.proto, "Path template syntax"; decision 57):
//!
//!     Template = "/" Segments [ Verb ] ;
//!     Segments = Segment { "/" Segment } ;
//!     Segment  = "*" | "**" | LITERAL | Variable ;
//!     Variable = "{" FieldPath [ "=" Segments ] "}" ;
//!     FieldPath = IDENT { "." IDENT } ;
//!     Verb     = ":" LITERAL ;
//!
//! A variable's segments join the template's own list, and the variable names where they start
//! and how many they are. So what matches a path reads one flat list, and what fills a field
//! joins the segments its variable holds. Each slice points into the template's text.
const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");

pub const Error = error{
    /// The text is no template of the grammar.
    InvalidTemplate,
    /// More segments than `limits.template_segments_max`, or more variables than
    /// `limits.template_variables_max`.
    TemplateTooLong,
};

pub const Segment = union(enum) {
    /// Text the path holds as it is.
    literal: []const u8,
    /// "*": one segment of the path.
    one,
    /// "**": the rest of the path, no segment or more.
    rest,
};

pub const Variable = struct {
    /// The field the variable fills, as a path from the request message: "book.name".
    field_path: []const u8,
    /// The index of the variable's first segment in the template's list.
    first: usize,
    /// How many segments the variable holds.
    count: usize,
};

pub const Template = struct {
    segment_storage: [constants.limits.template_segments_max]Segment = undefined,
    segment_count: usize = 0,
    variable_storage: [constants.limits.template_variables_max]Variable = undefined,
    variable_count: usize = 0,
    /// The verb after the last segment, without its ":", or empty for a template with none.
    verb: []const u8 = "",

    /// Parses `text`, at compile time or as the program runs.
    pub fn parse(text: []const u8) Error!Template {
        var parser: Parser = .{ .text = text };
        // "Path template syntax": Template = "/" Segments [ Verb ].
        if (!parser.take('/')) return error.InvalidTemplate;
        try parser.segments(.template);
        if (parser.take(':')) {
            parser.template.verb = try parser.literal();
        }
        if (parser.at != text.len) return error.InvalidTemplate;
        assert(parser.template.segment_count != 0);
        return parser.template;
    }

    pub fn segments(template: *const Template) []const Segment {
        return template.segment_storage[0..template.segment_count];
    }

    pub fn variables(template: *const Template) []const Variable {
        return template.variable_storage[0..template.variable_count];
    }

    /// The variable that holds the segment at `index`, or null for a segment outside each one.
    pub fn variable_of(template: *const Template, index: usize) ?*const Variable {
        assert(index < template.segment_count);
        for (template.variables()) |*variable| {
            if (index >= variable.first and index < variable.first + variable.count) return variable;
        }
        return null;
    }
};

/// Where a list of segments stands: at the template's top, or inside a variable.
const Place = enum { template, variable };

const Parser = struct {
    text: []const u8,
    at: usize = 0,
    template: Template = .{},

    /// Passes over `octet` when it is the next one.
    fn take(parser: *Parser, octet: u8) bool {
        if (parser.at == parser.text.len or parser.text[parser.at] != octet) return false;
        parser.at += 1;
        return true;
    }

    /// Segments = Segment { "/" Segment }.
    fn segments(parser: *Parser, place: Place) Error!void {
        for (0..constants.limits.template_segments_max + 1) |_| {
            try parser.segment(place);
            if (!parser.take('/')) return;
        }
        return error.TemplateTooLong;
    }

    /// Segment = "*" | "**" | LITERAL | Variable.
    fn segment(parser: *Parser, place: Place) Error!void {
        if (parser.take('{')) {
            // "Path template syntax": a variable template must not contain other variables.
            if (place == .variable) return error.InvalidTemplate;
            return parser.variable();
        }
        if (parser.take('*')) return parser.add(if (parser.take('*')) .rest else .one);
        return parser.add(.{ .literal = try parser.literal() });
    }

    /// Variable = "{" FieldPath [ "=" Segments ] "}", after its "{".
    fn variable(parser: *Parser) Error!void {
        const path = try parser.field_path();
        const first = parser.template.segment_count;
        // "Path template syntax": `{var}` is equivalent to `{var=*}`.
        if (parser.take('=')) try parser.segments(.variable) else try parser.add(.one);
        if (!parser.take('}')) return error.InvalidTemplate;
        const template = &parser.template;
        // http.proto, "Special notes": a variable's field is not repeated, so it holds one
        // value. Two variables of one field give it two, which no request's decode accepts.
        // vanguard-go refuses such a template too.
        for (template.variables()) |held| {
            if (std.mem.eql(u8, held.field_path, path)) return error.InvalidTemplate;
        }
        if (template.variable_count == template.variable_storage.len) return error.TemplateTooLong;
        template.variable_storage[template.variable_count] = .{ .field_path = path, .first = first, .count = template.segment_count - first };
        template.variable_count += 1;
    }

    fn add(parser: *Parser, new: Segment) Error!void {
        const template = &parser.template;
        // "Path template syntax": `**` must be the last part of the path except the Verb.
        if (template.segment_count != 0 and template.segment_storage[template.segment_count - 1] == .rest) return error.InvalidTemplate;
        if (template.segment_count == template.segment_storage.len) return error.TemplateTooLong;
        template.segment_storage[template.segment_count] = new;
        template.segment_count += 1;
    }

    /// FieldPath = IDENT { "." IDENT }.
    fn field_path(parser: *Parser) Error![]const u8 {
        const start = parser.at;
        // Each identifier takes at least one octet, so the text bounds them.
        for (0..parser.text.len + 1) |_| {
            try parser.identifier();
            if (!parser.take('.')) return parser.text[start..parser.at];
        }
        unreachable;
    }

    /// IDENT: a letter or "_", then letters, digits and "_", as a .proto file names a field.
    fn identifier(parser: *Parser) Error!void {
        const start = parser.at;
        for (parser.text[start..]) |octet| {
            const digit = std.ascii.isDigit(octet) and parser.at != start;
            if (!std.ascii.isAlphabetic(octet) and octet != '_' and !digit) break;
            parser.at += 1;
        }
        if (parser.at == start) return error.InvalidTemplate;
    }

    /// LITERAL: one octet or more of a path segment (RFC 3986 §3.3, pchar), without the ":",
    /// the "*" and the "=" that the grammar reads, and with each "%" before two hex digits.
    fn literal(parser: *Parser) Error![]const u8 {
        const start = parser.at;
        for (parser.text[start..]) |octet| {
            if (!is_literal(octet)) break;
            parser.at += 1;
        }
        const text = parser.text[start..parser.at];
        if (text.len == 0 or !escapes_whole(text)) return error.InvalidTemplate;
        return text;
    }
};

fn is_literal(octet: u8) bool {
    if (std.ascii.isAlphanumeric(octet)) return true;
    return std.mem.indexOfScalar(u8, "-._~%!$&'()+,;@", octet) != null;
}

/// Whether each "%" of `text` starts an escape of two hex digits (RFC 3986 §2.1).
fn escapes_whole(text: []const u8) bool {
    for (text, 0..) |octet, index| {
        if (octet != '%') continue;
        if (text.len - index <= hex_digits_per_escape) return false;
        for (text[index + 1 ..][0..hex_digits_per_escape]) |digit| {
            if (!std.ascii.isHex(digit)) return false;
        }
    }
    return true;
}

const hex_digits_per_escape = 2;

const testing = std.testing;

fn expect_segments(template: *const Template, comptime expected: []const []const u8) !void {
    try testing.expectEqual(expected.len, template.segments().len);
    for (expected, template.segments()) |text, segment| {
        switch (segment) {
            .literal => |literal| try testing.expectEqualStrings(text, literal),
            .one => try testing.expectEqualStrings("*", text),
            .rest => try testing.expectEqualStrings("**", text),
        }
    }
}

test "the templates of http.proto's comments parse into segments and variables" {
    // http.proto, "gRPC Transcoding": `get: "/v1/{name=messages/*}"`.
    const named = try Template.parse("/v1/{name=messages/*}");
    try expect_segments(&named, &.{ "v1", "messages", "*" });
    try testing.expectEqual(@as(usize, 1), named.variables().len);
    try testing.expectEqualStrings("name", named.variables()[0].field_path);
    try testing.expectEqual(@as(usize, 1), named.variables()[0].first);
    try testing.expectEqual(@as(usize, 2), named.variables()[0].count);
    try testing.expectEqualStrings("", named.verb);
    // `get:"/v1/messages/{message_id}"`: a variable with no template is one segment.
    const single = try Template.parse("/v1/messages/{message_id}");
    try expect_segments(&single, &.{ "v1", "messages", "*" });
    try testing.expectEqual(@as(usize, 2), single.variables()[0].first);
    try testing.expectEqual(@as(usize, 1), single.variables()[0].count);
    // `get: "/v1/users/{user_id}/messages/{message_id}"`, of `additional_bindings`.
    const two = try Template.parse("/v1/users/{user_id}/messages/{message_id}");
    try expect_segments(&two, &.{ "v1", "users", "*", "messages", "*" });
    try testing.expectEqualStrings("user_id", two.variables()[0].field_path);
    try testing.expectEqualStrings("message_id", two.variables()[1].field_path);
    try testing.expectEqual(@as(usize, 4), two.variables()[1].first);
    // "Using gRPC API Service Configuration": `get: /v1/messages/{message_id}/{sub.subfield}`.
    const nested = try Template.parse("/v1/messages/{message_id}/{sub.subfield}");
    try testing.expectEqualStrings("sub.subfield", nested.variables()[1].field_path);
}

test "a template holds `*`, `**`, a verb, and a variable of several segments" {
    const verb = try Template.parse("/v1/{name=shelves/*/books/*}:publish");
    try expect_segments(&verb, &.{ "v1", "shelves", "*", "books", "*" });
    try testing.expectEqualStrings("publish", verb.verb);
    try testing.expectEqual(@as(usize, 4), verb.variables()[0].count);
    const after_literal = try Template.parse("/v1/books:batchGet");
    try expect_segments(&after_literal, &.{ "v1", "books" });
    try testing.expectEqualStrings("batchGet", after_literal.verb);
    const rest = try Template.parse("/v1/{name=files/**}");
    try expect_segments(&rest, &.{ "v1", "files", "**" });
    const bare = try Template.parse("/*/x/**");
    try expect_segments(&bare, &.{ "*", "x", "**" });
    try testing.expectEqual(@as(usize, 0), bare.variables().len);
    const escaped = try Template.parse("/a%20b/~c.d-e_f");
    try expect_segments(&escaped, &.{ "a%20b", "~c.d-e_f" });
}

test "a segment's variable is found by the segment's index" {
    const template = try Template.parse("/v1/{parent=shelves/*}/books/{book}");
    try testing.expectEqual(@as(?*const Variable, null), template.variable_of(0));
    try testing.expectEqualStrings("parent", template.variable_of(1).?.field_path);
    try testing.expectEqualStrings("parent", template.variable_of(2).?.field_path);
    try testing.expectEqual(@as(?*const Variable, null), template.variable_of(3));
    try testing.expectEqualStrings("book", template.variable_of(4).?.field_path);
}

test "a text the grammar refuses is no template" {
    const refused = [_][]const u8{
        "",             "v1/books",    "/",             "/v1/",       "/v1//books", "/{a={b}}",
        "/{a",          "/{=x}",       "/{a.}",         "/{.a}",      "/{1a}",      "/**/x",
        "/{a=**}/x",    "/v1:",        "/v1:a/b",       "/v1:a:b",    "/a%2",       "/a%zz",
        "/v1/{a=b/}",   "/v1/{a}}",    "/v1/a b",       "/v1/{a=}",   "/v1/a=b",    "/v1/***",
        "/v1/{a b}",    "/v1?x=1",     "/v1#x",         "/v1/{a=*}x", "/x*",        "/{a}{b}",
    };
    for (refused) |text| {
        if (Template.parse(text)) |_| {
            std.debug.print("parsed: {s}\n", .{text});
            return error.TestExpectedError;
        } else |failure| try testing.expectEqual(error.InvalidTemplate, failure);
    }
}

test "a template that names one field in two variables is no template" {
    try testing.expectError(error.InvalidTemplate, Template.parse("/v1/{name}/copies/{name}"));
    try testing.expectError(error.InvalidTemplate, Template.parse("/v1/{book.name=shelves/*}/{book.name}"));
    // Two fields with the same last name are two fields.
    const two = try Template.parse("/v1/{shelf.name}/{book.name}");
    try testing.expectEqual(@as(usize, 2), two.variables().len);
}

test "a template past the limits is too long, and one at them parses" {
    const most = "/a" ** constants.limits.template_segments_max;
    try testing.expectEqual(constants.limits.template_segments_max, (try Template.parse(most)).segments().len);
    try testing.expectError(error.TemplateTooLong, Template.parse(most ++ "/a"));
    // The parser reads the segment after the last one a template may hold, so an empty one
    // there is refused as an empty one anywhere is.
    try testing.expectError(error.InvalidTemplate, Template.parse(most ++ "/"));
    // Each variable names a field of its own: "/{a}/{b}", and so on.
    const variables = comptime text: {
        var text: []const u8 = "";
        for (0..constants.limits.template_variables_max) |index| text = text ++ "/{" ++ [_]u8{'a' + index} ++ "}";
        break :text text;
    };
    try testing.expectEqual(constants.limits.template_variables_max, (try Template.parse(variables)).variables().len);
    try testing.expectError(error.TemplateTooLong, Template.parse(variables ++ "/{z}"));
}

test "a template parses at compile time" {
    const template = comptime Template.parse("/v1/{book.name=shelves/*/books/*}") catch unreachable;
    try testing.expectEqualStrings("book.name", template.variables()[0].field_path);
    try testing.expectEqual(@as(usize, 5), template.segments().len);
}
