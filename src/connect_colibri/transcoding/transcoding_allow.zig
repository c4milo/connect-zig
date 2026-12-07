//! The `Allow` header of a transcoded route's 405 (RFC 9110 §15.5.6; decision 57; design §8 step
//! 46).
//!
//! colibri's router answers 405 itself when no route of the request's method has a pattern that
//! takes the path. A transcoded route reads the verb at the path's end, which the router does not
//! read. So the router can give a route a path that none of the route's rules takes. Then the route
//! looks at the routes of the other HTTP methods with its pattern. When a rule of theirs takes
//! the path, the route answers 405 and names their methods in `Allow`, as colibri writes them.
const std = @import("std");
const assert = std.debug.assert;
const http = @import("colibri").http;
const constants = @import("../constants.zig");
const pattern = @import("transcoding_pattern.zig");

/// RFC 9110 §10.2.1 makes `Allow` a list, and RFC 9110 §5.6.1.1 writes a list's elements with
/// "," between them, and optional whitespace.
const separator = ", ";
const get_token = "GET";
const head_token = "HEAD";

/// The groups of `groups` with the pattern of `group` and another HTTP method. They are in the
/// order of colibri's `Allow` value (colibri decision 122 ruling 11): RFC 9110 §9.1's methods in
/// its order, then each other token by its bytes.
pub fn others_of(comptime groups: []const pattern.Group, comptime group: pattern.Group) []const pattern.Group {
    @setEvalBranchQuota((groups.len + 1) * constants.http_eval_branches_per_method);
    var others: []const pattern.Group = &.{};
    for (groups) |other| {
        if (!std.mem.eql(u8, other.pattern, group.pattern)) continue;
        if (std.mem.eql(u8, other.http_method, group.http_method)) continue;
        others = inserted(others, other);
    }
    return others;
}

/// `others` with `other` before the first group that colibri writes after it.
fn inserted(comptime others: []const pattern.Group, comptime other: pattern.Group) []const pattern.Group {
    for (others, 0..) |held, index| {
        if (comes_before(other.http_method, held.http_method)) return others[0..index] ++ .{other} ++ others[index..];
    }
    return others ++ .{other};
}

/// Whether colibri writes the token `left` before `right` in an `Allow` value.
fn comes_before(comptime left: []const u8, comptime right: []const u8) bool {
    if (rank_of(left) != rank_of(right)) return rank_of(left) < rank_of(right);
    return std.mem.lessThan(u8, left, right);
}

/// The place of `token` among RFC 9110 §9.1's methods, or their count for each other token.
fn rank_of(comptime token: []const u8) usize {
    const standard = http.method.standard(token) orelse return @typeInfo(http.method.Standard).@"enum".fields.len;
    return @intFromEnum(standard);
}

/// Whether GET's route serves a HEAD request of the pattern. colibri's router gives a HEAD
/// request to GET's route when no route of the pattern names HEAD (RFC 9110 §9.3.2).
fn get_serves_head(comptime others: []const pattern.Group, comptime group: pattern.Group) bool {
    if (std.mem.eql(u8, group.http_method, head_token)) return false;
    for (others) |other| {
        if (std.mem.eql(u8, other.http_method, head_token)) return false;
    }
    return true;
}

/// The octets of the longest `Allow` value of `others`: each token and "HEAD", with a separator
/// for each.
pub fn value_len_max(comptime others: []const pattern.Group) usize {
    var len: usize = separator.len + head_token.len;
    for (others) |other| len += separator.len + other.http_method.len;
    return len;
}

/// Writes into `buffer` the `Allow` value of a route of `group`, and returns it. The value names
/// each group of `others` that `taken` marks: a rule of the group takes the request's path. It is
/// empty when `taken` marks none.
pub fn value_of(comptime others: []const pattern.Group, comptime group: pattern.Group, taken: *const [others.len]bool, buffer: *[value_len_max(others)]u8) []const u8 {
    const adds_head = comptime get_serves_head(others, group);
    var len: usize = 0;
    inline for (others, taken) |other, is_taken| {
        if (is_taken) {
            len = appended(buffer, len, other.http_method);
            // RFC 9110 §9.3.2: a resource that takes GET takes HEAD, which GET's route serves.
            if (comptime adds_head and std.mem.eql(u8, other.http_method, get_token)) len = appended(buffer, len, head_token);
        }
    }
    return buffer[0..len];
}

/// Writes `token` after the `len` octets that `buffer` holds, with a separator before it when
/// it is not the first. Returns how many octets `buffer` holds then.
fn appended(buffer: []u8, len: usize, token: []const u8) usize {
    const start = if (len == 0) 0 else len + separator.len;
    assert(token.len != 0);
    assert(start + token.len <= buffer.len);
    if (len != 0) @memcpy(buffer[len..start], separator);
    @memcpy(buffer[start..][0..token.len], token);
    return start + token.len;
}

const testing = std.testing;
const support = @import("transcoding_test_support.zig");

/// The groups of the rules of one pattern under GET, POST, PATCH, DELETE and LOCK, which the
/// list names in another order than colibri's.
const book_groups = pattern.groups_of(.{
    .{ support.update_book, {} }, .{ support.lock_book, {} },    .{ support.archive_book, {} },
    .{ support.drop_book, {} },   .{ support.search_books, {} }, .{ support.get_book, {} },
});

fn group_of(comptime groups: []const pattern.Group, comptime http_method: []const u8) pattern.Group {
    for (groups) |group| {
        if (std.mem.eql(u8, group.http_method, http_method) and std.mem.eql(u8, group.pattern, "/v1/shelves/:p0/books/:p1")) return group;
    }
    unreachable;
}

/// The `Allow` value of a route of `group` when the groups that `taken` marks take the path.
fn expect_value(comptime groups: []const pattern.Group, comptime http_method: []const u8, taken: []const bool, value: []const u8) !void {
    const group = comptime group_of(groups, http_method);
    const others = comptime others_of(groups, group);
    var buffer: [value_len_max(others)]u8 = undefined;
    try testing.expectEqualStrings(value, value_of(others, group, taken[0..others.len], &buffer));
}

test "the others of a group have its pattern and another method, in the order of colibri's Allow" {
    const others = comptime others_of(book_groups, group_of(book_groups, "POST"));
    // The GET rule of "/v1/books:search" has another pattern, and POST is the group's own method.
    try testing.expectEqual(@as(usize, 4), others.len);
    // RFC 9110 §9.1's methods come first, in its order. LOCK and PATCH follow, by their bytes.
    for ([_][]const u8{ "GET", "DELETE", "LOCK", "PATCH" }, others) |token, other| {
        try testing.expectEqualStrings(token, other.http_method);
        try testing.expectEqualStrings("/v1/shelves/:p0/books/:p1", other.pattern);
    }
    // A pattern with rules of one method has no others.
    const search = comptime pattern.groups_of(.{ .{ support.search_books, {} }, .{ support.get_book, {} } });
    try testing.expectEqual(@as(usize, 0), comptime others_of(search, search[0]).len);
}

test "an Allow value names each group that takes the path, and HEAD after GET" {
    try expect_value(book_groups, "POST", &.{ true, true, true, true }, "GET, HEAD, DELETE, LOCK, PATCH");
    try expect_value(book_groups, "POST", &.{ true, false, false, false }, "GET, HEAD");
    try expect_value(book_groups, "POST", &.{ false, true, false, true }, "DELETE, PATCH");
    try expect_value(book_groups, "POST", &.{ false, false, true, false }, "LOCK");
    try expect_value(book_groups, "POST", &.{ false, false, false, false }, "");
    // The others of GET's own route hold no GET, so no value of theirs names HEAD.
    try expect_value(book_groups, "GET", &.{ true, true, true, true }, "POST, DELETE, LOCK, PATCH");
}

test "an Allow value names HEAD by a HEAD rule alone when the pattern has one" {
    const groups = comptime pattern.groups_of(.{ .{ support.archive_book, {} }, .{ support.get_book, {} }, .{ support.peek_book, {} } });
    // A HEAD request goes to the HEAD rule's route, so GET's route does not serve it.
    try expect_value(groups, "POST", &.{ true, false }, "GET");
    try expect_value(groups, "POST", &.{ true, true }, "GET, HEAD");
    try expect_value(groups, "POST", &.{ false, true }, "HEAD");
    // The route of the HEAD rule refused the request, so its value names no HEAD.
    try expect_value(groups, "HEAD", &.{ true, true }, "GET, POST");
}
