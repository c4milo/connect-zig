//! The fuzz properties of a rule's path template and of a transcoded request's query (decision 54;
//! decision 57; design §8 step 50). Each holds what a writer writes to what the reader reads:
//!
//! - A template is drawn as a structure, written as http.proto's grammar writes it, and parsed.
//!   The parser must give the structure back. A text of any octets parses or is refused.
//! - A list of fields is written as a query, with each octet escaped or as it is, and read. The
//!   reader must give the fields back. A query of any octets reads or is refused.
const std = @import("std");
const testing = std.testing;
const fuzz_input = @import("stdx").testing.fuzz_input;
const proto = @import("protobuf");
const constants = @import("../constants.zig");
const transcoding_query = @import("transcoding_query.zig");
const transcoding_template = @import("transcoding_template.zig");
const Template = transcoding_template.Template;
const Segment = transcoding_template.Segment;
const FieldText = proto.FieldText;

/// The literals a drawn template holds: plain text, the marks RFC 3986 §3.3 gives a segment,
/// and a percent escape.
const literals = [_][]const u8{ "v1", "shelves", "books", "a.b-c_d~e", "x%20y", "$&'()+,;@!", "0" };
/// The field paths a drawn variable names. A template names a field once, so a drawn template
/// holds at most this many variables.
const field_paths = [_][]const u8{ "name", "book.name", "_a1.b_2.c", "parent", "x" };
/// What a drawn segment is: a literal, `*`, or `**`.
const SegmentKind = enum { literal, one, rest };
/// The items of a drawn template at most, each a segment or a variable.
const items_max = 4;
/// The segments a drawn variable writes after its "=", at most. None writes `{var}`.
const inner_max = 3;
/// Storage for a drawn template's text, and for a text of any octets.
const text_len_max = 256;

/// A template as the grammar's structure, with the text that writes it.
const Drawn = struct {
    text: [text_len_max]u8 = @splat(0),
    text_len: usize = 0,
    segments: [constants.limits.template_segments_max]Segment = undefined,
    segment_count: usize = 0,
    variables: [field_paths.len]transcoding_template.Variable = undefined,
    variable_count: usize = 0,
    verb: []const u8 = "",
    /// Whether the last segment is `**`, after which the grammar takes the verb alone.
    ended: bool = false,

    fn write(drawn: *Drawn, octets: []const u8) void {
        @memcpy(drawn.text[drawn.text_len..][0..octets.len], octets);
        drawn.text_len += octets.len;
    }

    /// Draws one segment and writes it. A `**` ends the template's segments.
    fn segment(drawn: *Drawn, smith: *testing.Smith) void {
        const kind = smith.value(SegmentKind);
        const drawn_segment: Segment = switch (kind) {
            .literal => .{ .literal = literals[smith.index(literals.len)] },
            .one => .one,
            .rest => .rest,
        };
        drawn.write(switch (drawn_segment) {
            .literal => |text| text,
            .one => "*",
            .rest => "**",
        });
        drawn.segments[drawn.segment_count] = drawn_segment;
        drawn.segment_count += 1;
        drawn.ended = kind == .rest;
    }

    /// Draws one variable and writes it: `{path}`, or `{path=segments}`.
    fn variable(drawn: *Drawn, smith: *testing.Smith) void {
        const field_path = field_paths[drawn.variable_count];
        const first = drawn.segment_count;
        drawn.write("{");
        drawn.write(field_path);
        const inner_count = smith.index(inner_max + 1);
        if (inner_count == 0) {
            // "Path template syntax": `{var}` is equivalent to `{var=*}`.
            drawn.segments[drawn.segment_count] = .one;
            drawn.segment_count += 1;
        }
        for (0..inner_count) |index| {
            if (drawn.ended) break;
            drawn.write(if (index == 0) "=" else "/");
            drawn.segment(smith);
        }
        drawn.write("}");
        drawn.variables[drawn.variable_count] = .{ .field_path = field_path, .first = first, .count = drawn.segment_count - first };
        drawn.variable_count += 1;
    }

    /// Draws a whole template: "/", one item or more with "/" between them, and a verb or none.
    fn draw(drawn: *Drawn, smith: *testing.Smith) void {
        const item_count = smith.index(items_max) + 1;
        for (0..item_count) |_| {
            if (drawn.ended) break;
            drawn.write("/");
            if (smith.value(bool) and drawn.variable_count < field_paths.len) drawn.variable(smith) else drawn.segment(smith);
        }
        if (smith.value(bool)) {
            drawn.verb = literals[smith.index(literals.len)];
            drawn.write(":");
            drawn.write(drawn.verb);
        }
    }
};

fn expect_same_segment(want: Segment, got: Segment) !void {
    try testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(got));
    if (want == .literal) try testing.expectEqualStrings(want.literal, got.literal);
}

/// Requires `template` to hold the segments, the variables, and the verb of `drawn`.
fn expect_drawn(drawn: *const Drawn, template: *const Template) !void {
    try testing.expectEqual(drawn.segment_count, template.segments().len);
    for (drawn.segments[0..drawn.segment_count], template.segments()) |want, got| try expect_same_segment(want, got);
    try testing.expectEqual(drawn.variable_count, template.variables().len);
    for (drawn.variables[0..drawn.variable_count], template.variables()) |want, got| {
        try testing.expectEqualStrings(want.field_path, got.field_path);
        try testing.expectEqual(want.first, got.first);
        try testing.expectEqual(want.count, got.count);
    }
    try testing.expectEqualStrings(drawn.verb, template.verb);
}

/// What the grammar gives each template that parses, whatever its text.
fn expect_well_formed(template: *const Template) !void {
    const segments = template.segments();
    try testing.expect(segments.len != 0);
    for (segments, 0..) |each, index| {
        // "Path template syntax": `**` is the last part of the path except the Verb.
        if (each == .rest) try testing.expectEqual(segments.len - 1, index);
        if (each == .literal) try testing.expect(each.literal.len != 0);
    }
    var next: usize = 0;
    for (template.variables()) |variable| {
        // A variable holds a segment or more, after the variables before it.
        try testing.expect(variable.count != 0 and variable.first >= next);
        try testing.expect(variable.field_path.len != 0);
        next = variable.first + variable.count;
    }
    try testing.expect(next <= segments.len);
}

fn fuzz_template(_: void, smith: *testing.Smith) anyerror!void {
    var drawn: Drawn = .{};
    drawn.draw(smith);
    const template = try Template.parse(drawn.text[0..drawn.text_len]);
    try expect_drawn(&drawn, &template);
    try expect_well_formed(&template);
    // A text of any octets parses into a template of the grammar, or is refused.
    var input: [text_len_max]u8 = @splat(0);
    const any = Template.parse(input[0..smith.slice(&input)]) catch |failure| {
        try testing.expect(failure == error.InvalidTemplate or failure == error.TemplateTooLong);
        return;
    };
    try expect_well_formed(&any);
}

/// A seed of the template property: the draws of `Drawn.draw`, the template they write, and a
/// text of any octets.
const TemplateSeed = struct { draws: []const u64, template: []const u8, text: []const u8 };

/// The corpus entry of `seed`: one draw for each choice of `Drawn.draw`, then the text.
fn template_seed(comptime seed: TemplateSeed) []const u8 {
    return comptime entry: {
        var entry: []const u8 = "";
        for (seed.draws) |draw| entry = entry ++ fuzz_input.value(draw);
        break :entry entry ++ fuzz_input.slice(seed.text);
    };
}

/// Requires `seed` to draw its template, then its text, and to hold no more: a seed whose draws
/// do not match `Drawn.draw` gives the fuzzer another template and another text.
fn expect_seed(comptime seed: TemplateSeed) !void {
    var smith: testing.Smith = .{ .in = template_seed(seed) };
    var drawn: Drawn = .{};
    drawn.draw(&smith);
    try testing.expectEqualStrings(seed.template, drawn.text[0..drawn.text_len]);
    var input: [text_len_max]u8 = @splat(0);
    try testing.expectEqualStrings(seed.text, input[0..smith.slice(&input)]);
    try testing.expectEqual(@as(usize, 0), smith.in.?.len);
}

test "fuzz: a template of the grammar parses into its structure, and any text parses or is refused" {
    const seeds = [_]TemplateSeed{
        // One item, a literal, and no verb.
        .{ .draws = &.{ 0, 0, 0, 0, 0 }, .template = "/v1", .text = "/v1/{name=shelves/*}:archive" },
        // A variable with no segments, then `**`, and a verb.
        .{ .draws = &.{ 1, 1, 0, 0, 2, 1, 0 }, .template = "/{name}/**:v1", .text = "/v1/{a={b}}" },
        // A variable of three segments that ends with `**`.
        .{ .draws = &.{ 0, 1, 3, 0, 1, 1, 2, 0 }, .template = "/{name=shelves/*/**}", .text = "/**/x" },
        // Four items, two variables, and a verb.
        .{ .draws = &.{ 3, 0, 1, 1, 2, 0, 0, 1, 0, 0, 1, 1, 0, 1, 3 }, .template = "/*/{name=v1/*}/shelves/{book.name}:a.b-c_d~e", .text = "/a%2" },
        // A literal with an escape, a literal of marks, and a verb after a literal.
        .{ .draws = &.{ 1, 0, 0, 4, 0, 0, 5, 1, 2 }, .template = "/x%20y/$&'()+,;@!:books", .text = "/a:b:c" },
    };
    inline for (seeds) |seed| try expect_seed(seed);
    try testing.fuzz({}, fuzz_template, .{ .corpus = &.{
        template_seed(seeds[0]),
        template_seed(seeds[1]),
        template_seed(seeds[2]),
        template_seed(seeds[3]),
        template_seed(seeds[4]),
    } });
}

/// The fields a drawn query holds at most.
const fields_max = 4;
/// The octets of a drawn name or value at most.
const part_len_max = 12;
/// The parts of a field: its name and its value.
const parts_of_field = 2;
/// The marks a field adds to a query: "=" and "&".
const marks_len = "=&".len;
const escape_len = "%00".len;
/// Storage for a query: each octet of each part as an escape, with the marks of each field.
const query_len_max = fields_max * (parts_of_field * part_len_max * escape_len + marks_len);

/// The marks that a query holds as they are (RFC 3986 §3.4), and that the reader takes as
/// themselves: each sub-delim but "&", "=" and "+", and ":", "@", "/" and "?".
const name_marks = "!$'()*,;:@/?";
/// A value holds "=" as it is too: a name ends at the first "=" of its pair.
const value_marks = name_marks ++ "=";

/// Writes `part` after the `len` octets of `query`: an unreserved octet or an octet of `marks`
/// as it is, a space as "+" when `plus` says so, and each other octet as an escape (RFC 3986
/// §2.1).
fn write_part(query: []u8, len: usize, part: []const u8, plus: bool, marks: []const u8) usize {
    var at = len;
    for (part) |octet| {
        if (std.ascii.isAlphanumeric(octet) or std.mem.indexOfScalar(u8, "-._~", octet) != null or std.mem.indexOfScalar(u8, marks, octet) != null) {
            query[at] = octet;
            at += 1;
        } else if (octet == ' ' and plus) {
            query[at] = '+';
            at += 1;
        } else {
            _ = std.fmt.bufPrint(query[at..][0..escape_len], "%{X:0>2}", .{octet}) catch unreachable;
            at += escape_len;
        }
    }
    return at;
}

/// A drawn list of fields, and the query that writes them. Its fields point into its own parts,
/// so it stays where it was drawn.
const DrawnQuery = struct {
    parts: [fields_max][parts_of_field][part_len_max]u8 = @splat(@splat(@splat(0))),
    fields: [fields_max]FieldText = undefined,
    count: usize = 0,
    query: [query_len_max]u8 = @splat(0),
    len: usize = 0,

    /// Draws the fields: for each, its name, its value, whether a space is "+", and whether the
    /// marks a query holds are written as they are.
    fn draw(drawn: *DrawnQuery, smith: *testing.Smith) void {
        drawn.count = smith.index(fields_max + 1);
        for (drawn.fields[0..drawn.count], drawn.parts[0..drawn.count], 0..) |*field, *part, index| {
            field.* = .{ .path = part[0][0..smith.slice(&part[0])], .text = part[1][0..smith.slice(&part[1])] };
            if (index != 0) {
                drawn.query[drawn.len] = '&';
                drawn.len += 1;
            }
            const plus = smith.value(bool);
            const bare = smith.value(bool);
            drawn.len = write_part(&drawn.query, drawn.len, field.path, plus, if (bare) name_marks else "");
            drawn.query[drawn.len] = '=';
            drawn.len = write_part(&drawn.query, drawn.len + 1, field.text, plus, if (bare) value_marks else "");
        }
    }
};

fn fuzz_query(_: void, smith: *testing.Smith) anyerror!void {
    var drawn: DrawnQuery = .{};
    drawn.draw(smith);
    var octets: [query_len_max]u8 = @splat(0);
    var out: [fields_max]FieldText = undefined;
    const got = try transcoding_query.read_query(drawn.query[0..drawn.len], &octets, &out);
    try testing.expectEqual(drawn.count, got.len);
    for (drawn.fields[0..drawn.count], got) |field, read| {
        try testing.expectEqualStrings(field.path, read.path);
        try testing.expectEqualStrings(field.text, read.text);
    }
    // A query of any octets reads into the caller's space, or is refused.
    var input: [query_len_max]u8 = @splat(0);
    const any = transcoding_query.read_query(input[0..smith.slice(&input)], &octets, &out) catch return;
    try testing.expect(any.len <= out.len);
}

/// One field of a query seed: its name, its value, whether a space is "+", and whether the
/// marks a query holds are written as they are.
const SeedField = struct { name: []const u8, value: []const u8, plus: bool, bare: bool = false };
/// A seed of the query property: its fields, the query they write, and a text of any octets.
const QuerySeed = struct { fields: []const SeedField, query: []const u8, text: []const u8 };

/// The corpus entry of `seed`: the count of its fields, the draws of each, then the text.
fn query_seed(comptime seed: QuerySeed) []const u8 {
    return comptime entry: {
        var entry: []const u8 = fuzz_input.value(seed.fields.len);
        for (seed.fields) |field| {
            entry = entry ++ fuzz_input.slice(field.name) ++ fuzz_input.slice(field.value) ++
                fuzz_input.value(@intFromBool(field.plus)) ++ fuzz_input.value(@intFromBool(field.bare));
        }
        break :entry entry ++ fuzz_input.slice(seed.text);
    };
}

/// Requires `seed` to draw its query, then its text, and to hold no more.
fn expect_query_seed(comptime seed: QuerySeed) !void {
    var smith: testing.Smith = .{ .in = query_seed(seed) };
    var drawn: DrawnQuery = .{};
    drawn.draw(&smith);
    try testing.expectEqualStrings(seed.query, drawn.query[0..drawn.len]);
    var input: [query_len_max]u8 = @splat(0);
    try testing.expectEqualStrings(seed.text, input[0..smith.slice(&input)]);
    try testing.expectEqual(@as(usize, 0), smith.in.?.len);
}

test "fuzz: fields written as a query read back as the fields, and any query reads or is refused" {
    const seeds = [_]QuerySeed{
        // A space as "+", an "&" as an escape, and an "=" as it is in a value.
        .{ .fields = &.{.{ .name = "book.name", .value = "a b&c=d", .plus = true, .bare = true }}, .query = "book.name=a+b%26c=d", .text = "a=%zz" },
        // One name twice, a space as an escape, and a "+" and a "%" in a value.
        .{
            .fields = &.{ .{ .name = "tags", .value = "x", .plus = false }, .{ .name = "tags", .value = "y z+%", .plus = false } },
            .query = "tags=x&tags=y%20z%2B%25",
            .text = "&&a&=b&c=d=e",
        },
        // No field, and a text of more fields than the space holds.
        .{ .fields = &.{}, .query = "", .text = "a=1&b=2&c=3&d=4&e=5" },
        // The most fields, empty names and values, octets that are not UTF-8, and the marks of a URI.
        .{
            .fields = &.{
                .{ .name = "", .value = "", .plus = true },
                .{ .name = "\x00\xff", .value = "/?#", .plus = true, .bare = true },
                .{ .name = "a", .value = "", .plus = false },
                .{ .name = "", .value = "b", .plus = false },
            },
            .query = "=&%00%FF=/?%23&a=&=b",
            .text = "",
        },
    };
    inline for (seeds) |seed| try expect_query_seed(seed);
    try testing.fuzz({}, fuzz_query, .{ .corpus = &.{
        query_seed(seeds[0]),
        query_seed(seeds[1]),
        query_seed(seeds[2]),
        query_seed(seeds[3]),
    } });
}
