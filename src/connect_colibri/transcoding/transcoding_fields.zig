//! The fields a transcoded route reads in a request's path and query, as the text the request's
//! decode takes (decision 57). A route keeps them in the request's entry of the router pool, since
//! colibri lends a path's values during `on_request` alone.
const std = @import("std");
const assert = std.debug.assert;
const connect = @import("connect");
const proto = @import("protobuf");
const constants = @import("../constants.zig");
const pattern = @import("transcoding_pattern.zig");

/// What a transcoded route keeps of one request's path and query.
pub const Storage = struct {
    /// The index of the rule the request named, among the rules its route serves.
    member: usize,
    /// The rule and the fields of the request, which the call's decode and its reply read.
    request: connect.server.HttpRequest,
    fields: [proto.constants.limits.http_fields_max]proto.FieldText,
    /// The query's names and values, percent-decoded, then the text of each path variable.
    octets: [constants.request_query_bytes + constants.http_path_bytes]u8,
};

pub const Error = connect.http.QueryError;

/// Reads the fields of a request that the rule of `binding` matched, and returns them. `path`
/// is the struct colibri wrote the pattern's parameters into, and `query` the request's query.
///
/// The query's fields come first and the path's last, as decision 57 orders them. The decode
/// gives a singular field one text, so it refuses a query that names a field of the path.
pub fn read(comptime binding: pattern.Binding, path: anytype, query: []const u8, storage: *Storage) Error![]const proto.FieldText {
    comptime assert(binding.variables.len < storage.fields.len);
    const query_storage = storage.fields.len - binding.variables.len;
    var count = (try connect.http.read_query(query, storage.octets[0..constants.request_query_bytes], storage.fields[0..query_storage])).len;
    var used: usize = constants.request_query_bytes;
    inline for (binding.variables) |variable| {
        const text = try join(binding, variable, path, storage.octets[used..]);
        used += text.len;
        storage.fields[count] = .{ .path = variable.field_path, .text = text };
        count += 1;
    }
    assert(used <= storage.octets.len);
    return storage.fields[0..count];
}

/// Writes a variable's text into `out`: what each of its segments matched, joined with "/" as
/// the path held them (http.proto, "Path template syntax").
fn join(comptime binding: pattern.Binding, comptime variable: pattern.Variable, path: anytype, out: []u8) error{NoSpaceLeft}![]const u8 {
    var len: usize = 0;
    inline for (variable.parts, 0..) |part, index| {
        const value = value_of(binding, part, path);
        const separator_len = @intFromBool(index != 0);
        if (value.len + separator_len > out.len - len) return error.NoSpaceLeft;
        if (index != 0) out[len] = '/';
        @memcpy(out[len + separator_len ..][0..value.len], value);
        len += separator_len + value.len;
    }
    return out[0..len];
}

/// The text one part of a variable matched. The verb that a route read at the path's end is no
/// part of it (http.proto, "Path template syntax": Verb = ":" LITERAL).
fn value_of(comptime binding: pattern.Binding, comptime part: pattern.Part, path: anytype) []const u8 {
    const whole = switch (part) {
        .literal => |text| return text,
        .parameter => |index| @field(path, pattern.parameter_name(index)),
        .rest => path.rest,
    };
    if (comptime !binding.ends_at(part)) return whole;
    // The route chose this rule because the path ends with ":" and the rule's verb, after one
    // octet or more (`transcoding.zig`).
    assert(whole.len > binding.verb.len + 1);
    return whole[0 .. whole.len - binding.verb.len - 1];
}

const testing = std.testing;
const support = @import("transcoding_test_support.zig");

test "a variable's text joins what its segments matched, and the query's fields come first" {
    const binding = comptime pattern.groups_of(.{.{ support.get_book, {} }})[0].bindings[0];
    var storage: Storage = undefined;
    const fields = try read(binding, &.{ .p0 = "s 1", .p1 = "b/2" }, "view=FULL&name=x", &storage);
    try testing.expectEqual(@as(usize, 3), fields.len);
    try testing.expectEqualStrings("view", fields[0].path);
    try testing.expectEqualStrings("FULL", fields[0].text);
    try testing.expectEqualStrings("name", fields[1].path);
    // The query names the path's field too. The decode refuses the two, not this read.
    try testing.expectEqualStrings("name", fields[2].path);
    try testing.expectEqualStrings("shelves/s 1/books/b/2", fields[2].text);
}

test "the verb at the path's end is no part of a variable's text" {
    const groups = comptime pattern.groups_of(.{ .{ support.archive_book, {} }, .{ support.read_file, {} } });
    var storage: Storage = undefined;
    const archived = try read(groups[0].bindings[0], &.{ .p0 = "1", .p1 = "2:archive" }, "", &storage);
    try testing.expectEqualStrings("shelves/1/books/2", archived[0].text);
    const file = try read(groups[1].bindings[0], &.{ .rest = "a/b:c:download" }, "", &storage);
    try testing.expectEqualStrings("path", file[0].path);
    try testing.expectEqualStrings("a/b:c", file[0].text);
    // A rule with two variables gives two fields, each with its own text.
    const two = try read(groups[2].bindings[0], &.{ .p0 = "root", .p1 = "f" }, "", &storage);
    try testing.expectEqual(@as(usize, 2), two.len);
    try testing.expectEqualStrings("root", two[0].text);
    try testing.expectEqualStrings("f", two[1].text);
}

test "the verb ends the path's last segment alone, and a rule with no verb keeps each octet" {
    const groups = comptime pattern.groups_of(.{ .{ support.move_file, {} }, .{ support.list_files, {} } });
    var storage: Storage = undefined;
    // The `*` is the pattern's last parameter, and the `**` after it holds the verb.
    const moved = try read(groups[0].bindings[0], &.{ .p0 = "a:move", .rest = "b/c:move" }, "", &storage);
    try testing.expectEqualStrings("a:move", moved[0].text);
    try testing.expectEqualStrings("b/c", moved[1].text);
    const listed = try read(groups[1].bindings[0], &.{ .rest = "b/c:move" }, "", &storage);
    try testing.expectEqualStrings("b/c:move", listed[0].text);
}

test "fields past the storage, a malformed query, and path values past their octets are refused" {
    const binding = comptime pattern.groups_of(.{.{ support.get_book, {} }})[0].bindings[0];
    var storage: Storage = undefined;
    const pair = "a=1&";
    // The storage holds one field for the rule's variable, and the query's in the rest.
    const fits = pair ** (storage.fields.len - 1);
    try testing.expectEqual(storage.fields.len, (try read(binding, &.{ .p0 = "1", .p1 = "2" }, fits, &storage)).len);
    try testing.expectError(error.TooManyFields, read(binding, &.{ .p0 = "1", .p1 = "2" }, fits ++ pair, &storage));
    try testing.expectError(error.InvalidQuery, read(binding, &.{ .p0 = "1", .p1 = "2" }, "a=%zz", &storage));
    const literal_len = "shelves/".len + "/books/".len;
    const long = [_]u8{'s'} ** (constants.http_path_bytes - literal_len - 1);
    try testing.expectEqual(constants.http_path_bytes, (try read(binding, &.{ .p0 = &long, .p1 = "2" }, "", &storage))[0].text.len);
    try testing.expectError(error.NoSpaceLeft, read(binding, &.{ .p0 = &long, .p1 = "22" }, "", &storage));
}
