//! The fuzz property of the transcoded routes (decision 54; decision 57; design §8 step 50). An
//! input names two requests to one router:
//!
//! - A request of any method, path, query, body, and content type. It gets one answer, which
//!   ends. Each call that a route starts also ends, and a 2xx comes from a call alone.
//! - Then a request that a rule takes, written from the rule and from drawn values. It reaches
//!   the rule's handler, which answers with the values it read. So the reply holds them, and
//!   nothing of the first request stays in the router.
const std = @import("std");
const testing = std.testing;
const server = @import("colibri").server;
const fuzz_input = @import("stdx").testing.fuzz_input;
const support = @import("transcoding_test_support.zig");

/// A piece of a drawn path value: its octets in the path, and the text that colibri decodes
/// them into (RFC 3986 §2.1). In a path, "+" is itself, not a space.
const Piece = struct { raw: []const u8, text: []const u8 };

/// The pieces a value starts with. No segment is "." alone, so none is a dot segment (RFC 3986
/// §5.2.4).
const first_pieces = [_]Piece{ .{ .raw = "a", .text = "a" }, .{ .raw = "Z", .text = "Z" }, .{ .raw = "7", .text = "7" } };
/// The pieces a value goes on with. No value spells a literal of a rule, so it takes no other
/// rule. None holds "%2F", which colibri's router matches no segment with (decision 57).
const pieces = first_pieces ++ [_]Piece{
    .{ .raw = "-", .text = "-" },
    .{ .raw = "_", .text = "_" },
    .{ .raw = "~", .text = "~" },
    .{ .raw = ".", .text = "." },
    .{ .raw = "+", .text = "+" },
    .{ .raw = "%2B", .text = "+" },
    .{ .raw = "%20", .text = " " },
    .{ .raw = "%3A", .text = ":" },
    .{ .raw = "%25", .text = "%" },
    .{ .raw = "%C3%A9", .text = "é" },
};

/// The rules a second request is written from, each of a method of `support.methods`.
const Shape = enum { get_book, download_file, read_file, create_book, archive_book, update_book, any_book };

/// The methods of a request of any kind: each method a rule names, HEAD, a method that no rule
/// names, and "*", which a rule of any method names.
const any_methods = [_][]const u8{ "GET", "POST", "PATCH", "DELETE", "PUT", "HEAD", "LOCK", "BREW", "*" };
/// The methods of a request to the rule of any method: the five it takes.
const rule_methods = @import("transcoding_pattern.zig").any_methods;
const json = "application/json";
const content_types = [_]?[]const u8{ null, json, "application/proto", "text/plain", "application/json; charset=utf-8" };
/// The names a query gives the page size: its JSON name and its .proto name.
const query_names = [_][]const u8{ "pageSize", "page_size" };
/// The marks of a path segment and "/" (RFC 3986 §3.3), and of a query (§3.4). A drawn target
/// holds each other octet as "%".
const path_marks = "-._~%!$&'()*+,;=:@/";
const query_marks = path_marks ++ "?";

/// The pieces after the first of a drawn segment, at most, and of a drawn title.
const pieces_max = 4;
const title_pieces_max = 6;
/// The segments of a drawn value of `**`, at most.
const segments_max = 3;
/// A drawn page size is less than this, so a sum of two fits the handler's `i32`.
const pages_max = 1000;
/// Storage for a path, and for a text that a path's value fills.
const path_len_max = 128;
const query_len_max = 64;
const body_len_max = 128;
const reply_len_max = 256;

/// Octets that a drawn request writes, up to `len_max`.
fn Text(comptime len_max: usize) type {
    return struct {
        octets: [len_max]u8 = @splat(0),
        len: usize = 0,

        const Self = @This();

        fn add(text: *Self, octets: []const u8) void {
            @memcpy(text.octets[text.len..][0..octets.len], octets);
            text.len += octets.len;
        }

        fn print(text: *Self, comptime format: []const u8, args: anytype) void {
            text.len += (std.fmt.bufPrint(text.octets[text.len..], format, args) catch unreachable).len;
        }

        fn slice(text: *const Self) []const u8 {
            return text.octets[0..text.len];
        }
    };
}

const PathText = Text(path_len_max);

/// A drawn request, and the book its handler answers with: the name and the title it read, and
/// the sum of the page sizes.
const Drawn = struct {
    method: []const u8 = "GET",
    path: PathText = .{},
    query: Text(query_len_max) = .{},
    has_query: bool = false,
    body: Text(body_len_max) = .{},
    content_type: ?[]const u8 = null,
    name: PathText = .{},
    title: PathText = .{},
    pages: usize = 0,

    fn call(drawn: *const Drawn) support.Call {
        const query = if (drawn.has_query) drawn.query.slice() else null;
        return .{ .method = drawn.method, .path = drawn.path.slice(), .query = query, .content_type = drawn.content_type, .body = drawn.body.slice() };
    }
};

/// Draws a request of any method, path, query, body, and content type.
fn draw_any(smith: *testing.Smith, drawn: *Drawn) void {
    drawn.method = any_methods[smith.index(any_methods.len)];
    drawn.path.add("/");
    drawn.path.len += target_part(smith, drawn.path.octets[1..], path_marks);
    drawn.has_query = smith.value(bool);
    if (drawn.has_query) drawn.query.len = target_part(smith, &drawn.query.octets, query_marks);
    drawn.body.len = smith.slice(&drawn.body.octets);
    drawn.content_type = content_types[smith.index(content_types.len)];
}

/// Draws octets into `octets`, each one that is not alphanumeric and not of `marks` as "%".
fn target_part(smith: *testing.Smith, octets: []u8, marks: []const u8) usize {
    const len = smith.slice(octets);
    for (octets[0..len]) |*octet| {
        if (!std.ascii.isAlphanumeric(octet.*) and std.mem.indexOfScalar(u8, marks, octet.*) == null) octet.* = '%';
    }
    return len;
}

/// Draws a rule and the request written from it. The title the handler reads is the drawn one,
/// or else the label that the rule's handler gives.
fn draw_rule(smith: *testing.Smith, drawn: *Drawn) void {
    const label: []const u8 = switch (smith.value(Shape)) {
        .get_book => label: {
            book_path(smith, drawn);
            break :label "GetBook";
        },
        .download_file => label: {
            drawn.path.add("/v1/files/");
            many_segments(smith, drawn, smith.index(segments_max) + 1);
            drawn.path.add(":download");
            break :label "ReadFile";
        },
        .read_file => label: {
            drawn.path.add("/v1/");
            segment(smith, drawn, &drawn.title);
            drawn.path.add("/files/");
            segment(smith, drawn, &drawn.name);
            break :label "ReadFile";
        },
        .create_book => label: {
            drawn.method = "POST";
            drawn.path.add("/v1/");
            both(drawn, "shelves/");
            segment(smith, drawn, &drawn.name);
            drawn.path.add("/books");
            book_body(smith, drawn);
            break :label "CreateBook";
        },
        .archive_book => return archived(smith, drawn),
        .update_book => label: {
            drawn.method = "PATCH";
            book_path(smith, drawn);
            book_body(smith, drawn);
            break :label "UpdateBook";
        },
        .any_book => label: {
            drawn.method = rule_methods[smith.index(rule_methods.len)];
            drawn.path.add("/v1/any/");
            segment(smith, drawn, &drawn.name);
            break :label "AnyBook";
        },
    };
    draw_query(smith, drawn);
    if (drawn.title.len == 0) drawn.title.add(label);
}

/// Draws a request of the rule whose body is the message, which takes no query (http.proto,
/// "Rules for HTTP mapping": no field is left for one).
fn archived(smith: *testing.Smith, drawn: *Drawn) void {
    drawn.method = "POST";
    book_path(smith, drawn);
    drawn.path.add(":archive");
    drawn.content_type = json;
    drawn.title.add("ArchiveBook");
    if (!smith.value(bool)) return drawn.body.add("{}");
    const pages = smith.index(pages_max);
    drawn.body.print("{{\"pageSize\":{d}}}", .{pages});
    drawn.pages += pages;
}

/// Writes "/v1/shelves/*/books/*" with a drawn value for each `*`, and names the book with it.
fn book_path(smith: *testing.Smith, drawn: *Drawn) void {
    drawn.path.add("/v1/");
    both(drawn, "shelves/");
    segment(smith, drawn, &drawn.name);
    both(drawn, "/books/");
    segment(smith, drawn, &drawn.name);
}

/// Writes `count` drawn segments, with "/" between them, as one value of `**`.
fn many_segments(smith: *testing.Smith, drawn: *Drawn, count: usize) void {
    for (0..count) |index| {
        if (index != 0) both(drawn, "/");
        segment(smith, drawn, &drawn.name);
    }
}

/// Draws a value of one segment, writes it in the path, and adds its text to `text`.
fn segment(smith: *testing.Smith, drawn: *Drawn, text: *PathText) void {
    add(drawn, text, first_pieces[smith.index(first_pieces.len)]);
    for (0..smith.index(pieces_max)) |_| add(drawn, text, pieces[smith.index(pieces.len)]);
}

fn add(drawn: *Drawn, text: *PathText, piece: Piece) void {
    drawn.path.add(piece.raw);
    text.add(piece.text);
}

/// Writes a literal that the path and the name hold both.
fn both(drawn: *Drawn, literal: []const u8) void {
    drawn.path.add(literal);
    drawn.name.add(literal);
}

/// Draws the query: none, or a page size under one of its names.
fn draw_query(smith: *testing.Smith, drawn: *Drawn) void {
    const form = smith.index(query_names.len + 1);
    if (form == 0) return;
    const pages = smith.index(pages_max);
    drawn.query.print("{s}={d}", .{ query_names[form - 1], pages });
    drawn.has_query = true;
    drawn.pages += pages;
}

/// Draws a JSON body of a book: its title, its page count, both, or neither.
fn book_body(smith: *testing.Smith, drawn: *Drawn) void {
    drawn.content_type = json;
    drawn.body.add("{");
    if (smith.value(bool)) {
        drawn.body.add("\"title\":\"");
        for (0..smith.index(title_pieces_max + 1)) |_| {
            const text = pieces[smith.index(pieces.len)].text;
            drawn.body.add(text);
            drawn.title.add(text);
        }
        drawn.body.add("\"");
    }
    if (smith.value(bool)) {
        const pages = smith.index(pages_max);
        drawn.body.print("{s}\"pages\":{d}", .{ if (drawn.body.len == 1) "" else ",", pages });
        drawn.pages += pages;
    }
    drawn.body.add("}");
}

/// The reply of JSON that the handler writes for `drawn`. proto3 JSON leaves a page count of
/// 0 out ("JSON Mapping").
fn reply_of(drawn: *const Drawn, reply: *Text(reply_len_max)) []const u8 {
    reply.print("{{\"name\":\"{s}\",\"title\":\"{s}\"", .{ drawn.name.slice(), drawn.title.slice() });
    if (drawn.pages != 0) reply.print(",\"pages\":{d}", .{drawn.pages});
    reply.add("}");
    return reply.slice();
}

/// Requires the answer to a request of any kind: one status, a call that ended for each one
/// that started, and a 2xx from a call alone.
fn expect_answered(fixture: *const support.Fixture, calls_before: usize) !void {
    try testing.expect(fixture.engine.status != null);
    const calls = fixture.app.calls - calls_before;
    try testing.expect(calls <= 1);
    try testing.expectEqual(fixture.app.calls, fixture.app.finishes);
    if (fixture.engine.status.?.class() == .successful) try testing.expectEqual(@as(usize, 1), calls);
}

fn fuzz_routes(_: void, smith: *testing.Smith) anyerror!void {
    var fixture: support.Fixture = .{};
    var any: Drawn = .{};
    draw_any(smith, &any);
    fixture.send(any.call());
    try expect_answered(&fixture, 0);
    var drawn: Drawn = .{};
    draw_rule(smith, &drawn);
    const calls = fixture.app.calls;
    fixture.send(drawn.call());
    try testing.expectEqual(@as(?server.Status, .ok), fixture.engine.status);
    try testing.expectEqualStrings(json, fixture.engine.content_type());
    var reply: Text(reply_len_max) = .{};
    try testing.expectEqualStrings(reply_of(&drawn, &reply), fixture.engine.text());
    try testing.expectEqual(calls + 1, fixture.app.calls);
    try testing.expectEqual(fixture.app.calls, fixture.app.finishes);
}

/// One draw of a seed: a number, or a slice's octets.
const Draw = union(enum) { value: u64, slice: []const u8 };
/// What a seed's request names.
const Want = struct { method: []const u8, path: []const u8, query: ?[]const u8 = null, body: []const u8 = "" };
/// A seed: its draws, its two requests, and the reply to the second.
const Seed = struct { draws: []const Draw, any: Want, rule: Want, reply: []const u8 };

fn seed_input(comptime seed: Seed) []const u8 {
    comptime var input: []const u8 = "";
    inline for (seed.draws) |draw| input = input ++ comptime switch (draw) {
        .value => |number| fuzz_input.value(number),
        .slice => |octets| fuzz_input.slice(octets),
    };
    return input;
}

fn expect_want(want: Want, drawn: *const Drawn) !void {
    const call = drawn.call();
    try testing.expectEqualStrings(want.method, call.method);
    try testing.expectEqualStrings(want.path, call.path);
    try testing.expectEqualDeep(want.query, call.query);
    try testing.expectEqualStrings(want.body, call.body);
}

/// Draws `seed`, and requires the requests and the reply it names, and no draw more.
fn expect_seed(comptime seed: Seed) !void {
    var smith: testing.Smith = .{ .in = seed_input(seed) };
    var any: Drawn = .{};
    draw_any(&smith, &any);
    try expect_want(seed.any, &any);
    var drawn: Drawn = .{};
    draw_rule(&smith, &drawn);
    try expect_want(seed.rule, &drawn);
    try testing.expectEqual(@as(usize, 0), smith.in.?.len);
    var reply: Text(reply_len_max) = .{};
    try testing.expectEqualStrings(seed.reply, reply_of(&drawn, &reply));
}

/// The draws of `numbers`, for a seed.
fn values(comptime numbers: anytype) [numbers.len]Draw {
    var draws: [numbers.len]Draw = undefined;
    inline for (numbers, &draws) |number, *draw| draw.* = .{ .value = number };
    return draws;
}

/// The draw of a slice, for a seed.
fn slice(comptime octets: []const u8) [1]Draw {
    return .{.{ .slice = octets }};
}

test "fuzz: a request of any kind gets an answer, then a request a rule takes reaches its handler" {
    // The indexes of `pieces`: "a" 0, "Z" 1, "7" 2, "~" 5, "." 6, "+" 7, "%2B" 8, "%20" 9,
    // "%3A" 10, and "%C3%A9" 12.
    const seeds = comptime [_]Seed{
        .{
            .draws = &(values(.{0}) ++ slice("v1/files/a:nope") ++ values(.{0}) ++ slice("") ++ values(.{0}) ++ // no rule's verb
                values(.{ 0, 0, 0, 1, 2, 9, 12, 1, 5 })), // GetBook: "a", "Z é", pageSize
            .any = .{ .method = "GET", .path = "/v1/files/a:nope" },
            .rule = .{ .method = "GET", .path = "/v1/shelves/a/books/Z%20%C3%A9", .query = "pageSize=5" },
            .reply = "{\"name\":\"shelves/a/books/Z é\",\"title\":\"GetBook\",\"pages\":5}",
        },
        .{
            .draws = &(values(.{4}) ++ slice("v1/any/a") ++ values(.{1}) ++ slice("pageSize=7") ++ slice("") ++ values(.{0}) ++ // a call
                values(.{ 1, 1, 2, 1, 7, 0, 1, 8, 2, 0 })), // ReadFile: "7+/a+", page_size of 0
            .any = .{ .method = "PUT", .path = "/v1/any/a", .query = "pageSize=7" },
            .rule = .{ .method = "GET", .path = "/v1/files/7+/a%2B:download", .query = "page_size=0" },
            .reply = "{\"name\":\"7+/a+\",\"title\":\"ReadFile\"}",
        },
        .{
            .draws = &(values(.{1}) ++ slice("v1/shelves/a/books/a:archive") ++ values(.{0}) ++ slice("{") ++ values(.{1}) ++ // bad JSON
                values(.{ 2, 1, 1, 5, 0, 1, 6, 0 })), // ReadFile: root "Z~", path "a."
            .any = .{ .method = "POST", .path = "/v1/shelves/a/books/a:archive", .body = "{" },
            .rule = .{ .method = "GET", .path = "/v1/Z~/files/a." },
            .reply = "{\"name\":\"a.\",\"title\":\"Z~\"}",
        },
        .{
            .draws = &(values(.{2}) ++ slice("v1/shelves/%2F/books/a") ++ values(.{0}) ++ slice("x") ++ values(.{3}) ++ // %2F
                values(.{ 3, 2, 0, 1, 2, 12, 9, 1, 12, 1, 30 })), // CreateBook: title "é ", pages 12 + 30
            .any = .{ .method = "PATCH", .path = "/v1/shelves/%2F/books/a", .body = "x" },
            .rule = .{ .method = "POST", .path = "/v1/shelves/7/books", .query = "pageSize=30", .body = "{\"title\":\"é \",\"pages\":12}" },
            .reply = "{\"name\":\"shelves/7\",\"title\":\"é \",\"pages\":42}",
        },
        .{
            .draws = &(values(.{5}) ++ slice("v1/heads/a") ++ values(.{0}) ++ slice("") ++ values(.{0}) ++ // HEAD
                values(.{ 4, 0, 0, 0, 1, 10, 1, 9 })), // ArchiveBook: "a", "a:", pageSize in the body
            .any = .{ .method = "HEAD", .path = "/v1/heads/a" },
            .rule = .{ .method = "POST", .path = "/v1/shelves/a/books/a%3A:archive", .body = "{\"pageSize\":9}" },
            .reply = "{\"name\":\"shelves/a/books/a:\",\"title\":\"ArchiveBook\",\"pages\":9}",
        },
        .{
            .draws = &(values(.{3}) ++ slice("v1/shelves/a/books/a:drop") ++ values(.{1}) ++ slice("a=%zz&&=") ++ slice("") ++ values(.{0}) ++
                values(.{ 5, 1, 0, 2, 0, 0, 0, 0 })), // UpdateBook: "Z", "7", an empty body
            .any = .{ .method = "DELETE", .path = "/v1/shelves/a/books/a:drop", .query = "a=%zz&&=" },
            .rule = .{ .method = "PATCH", .path = "/v1/shelves/Z/books/7", .body = "{}" },
            .reply = "{\"name\":\"shelves/Z/books/7\",\"title\":\"UpdateBook\"}",
        },
        .{
            .draws = &(values(.{8}) ++ slice("v1/any/\x00a") ++ values(.{0}) ++ slice("\xff\x00") ++ values(.{4}) ++ // octets as "%"
                values(.{ 6, 1, 0, 0, 2, 999 })), // AnyBook: PUT, "a", page_size
            .any = .{ .method = "*", .path = "/v1/any/%a", .body = "\xff\x00" },
            .rule = .{ .method = "PUT", .path = "/v1/any/a", .query = "page_size=999" },
            .reply = "{\"name\":\"a\",\"title\":\"AnyBook\",\"pages\":999}",
        },
    };
    inline for (seeds) |seed| try expect_seed(seed);
    try testing.fuzz({}, fuzz_routes, .{ .corpus = &.{
        seed_input(seeds[0]),
        seed_input(seeds[1]),
        seed_input(seeds[2]),
        seed_input(seeds[3]),
        seed_input(seeds[4]),
        seed_input(seeds[5]),
        seed_input(seeds[6]),
    } });
}
