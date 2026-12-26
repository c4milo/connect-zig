//! The fields a transcoded request's query names (http.proto, "Rules for HTTP mapping": a field
//! that the path does not bind, and the body does not hold, is a parameter of the query; decision
//! 57). A parameter's name is the field's path, as "book.name", and its value is the field's
//! text. A repeated field's parameter occurs once for each element.
const std = @import("std");
const assert = std.debug.assert;
const proto = @import("protobuf");
const get = @import("../get.zig");
const FieldText = proto.FieldText;

pub const Error = get.PercentError || error{
    /// The query holds more parameters than the caller's fields.
    TooManyFields,
};

/// Reads each parameter of `query`, the text after a path's "?", as one field into `out`, in
/// the query's order. Each name and each value is percent-decoded into `octets`, where the
/// fields point. A decoded text is never longer than its encoded one, so `octets` of the
/// query's length hold every query.
///
/// The read knows no message. A name that is no field of the request fails the decode of the
/// message, which reads the fields (`protobuf.FieldText`).
pub fn read_query(query: []const u8, octets: []u8, out: []FieldText) Error![]const FieldText {
    var count: usize = 0;
    var used: usize = 0;
    var pairs = std.mem.splitScalar(u8, query, '&');
    // Bounded: each pair but the last ends at one "&" of the query.
    for (0..query.len + 1) |_| {
        const pair = pairs.next() orelse break;
        // WHATWG URL, "application/x-www-form-urlencoded parsing": an empty sequence is no pair.
        if (pair.len == 0) continue;
        if (count == out.len) return error.TooManyFields;
        // The same section: the name ends at the first "=", and a pair with none has no value.
        const equals = std.mem.indexOfScalar(u8, pair, '=') orelse pair.len;
        const path = try get.percent_decode(pair[0..equals], octets[used..]);
        used += path.len;
        const text = try get.percent_decode(pair[@min(equals + 1, pair.len)..], octets[used..]);
        used += text.len;
        out[count] = .{ .path = path, .text = text };
        count += 1;
    }
    assert(used <= octets.len);
    return out[0..count];
}

const testing = std.testing;
const test_octets_len = 64;
const test_fields_max = 4;

test "a query's parameters are fields, in order, percent-decoded" {
    var octets: [test_octets_len]u8 = undefined;
    var out: [test_fields_max]FieldText = undefined;
    const fields = try read_query("book.name=a%20b&page_size=10&tags=x&tags=y+z", &octets, &out);
    try testing.expectEqual(@as(usize, 4), fields.len);
    try testing.expectEqualStrings("book.name", fields[0].path);
    try testing.expectEqualStrings("a b", fields[0].text);
    try testing.expectEqualStrings("page_size", fields[1].path);
    try testing.expectEqualStrings("10", fields[1].text);
    // A repeated field's parameter occurs once for each element, and "+" is a space.
    try testing.expectEqualStrings("tags", fields[2].path);
    try testing.expectEqualStrings("x", fields[2].text);
    try testing.expectEqualStrings("y z", fields[3].text);
    // A name may hold an escape too, and a decoded "&" or "=" splits nothing.
    const escaped = try read_query("a%2Eb=1%262%3D3", &octets, &out);
    try testing.expectEqualStrings("a.b", escaped[0].path);
    try testing.expectEqualStrings("1&2=3", escaped[0].text);
}

test "an empty pair is skipped, and a pair with no '=' has an empty value" {
    var octets: [test_octets_len]u8 = undefined;
    var out: [test_fields_max]FieldText = undefined;
    try testing.expectEqual(@as(usize, 0), (try read_query("", &octets, &out)).len);
    try testing.expectEqual(@as(usize, 0), (try read_query("&&", &octets, &out)).len);
    const fields = try read_query("&flag&name=&=x&a=b=c&", &octets, &out);
    try testing.expectEqual(@as(usize, 4), fields.len);
    try testing.expectEqualStrings("flag", fields[0].path);
    try testing.expectEqualStrings("", fields[0].text);
    try testing.expectEqualStrings("name", fields[1].path);
    try testing.expectEqualStrings("", fields[1].text);
    try testing.expectEqualStrings("", fields[2].path);
    try testing.expectEqualStrings("x", fields[2].text);
    // The value keeps each "=" after the first.
    try testing.expectEqualStrings("a", fields[3].path);
    try testing.expectEqualStrings("b=c", fields[3].text);
}

test "a bad escape, a parameter too many and octets too many are refused" {
    var octets: [test_octets_len]u8 = undefined;
    var out: [test_fields_max]FieldText = undefined;
    try testing.expectError(error.InvalidQuery, read_query("a=%zz", &octets, &out));
    try testing.expectError(error.InvalidQuery, read_query("a%2=1", &octets, &out));
    try testing.expectError(error.InvalidQuery, read_query("a=%", &octets, &out));
    try testing.expectEqual(@as(usize, test_fields_max), (try read_query("a=1&b=2&c=3&d=4", &octets, &out)).len);
    try testing.expectError(error.TooManyFields, read_query("a=1&b=2&c=3&d=4&e=5", &octets, &out));
    // The names and the values share the octets: "ab" and "cd" fill four, and one more has no space.
    var four: [4]u8 = undefined;
    try testing.expectEqualStrings("cd", (try read_query("ab=cd", &four, &out))[0].text);
    try testing.expectError(error.NoSpaceLeft, read_query("ab=cde", &four, &out));
    try testing.expectError(error.NoSpaceLeft, read_query("abcde", &four, &out));
}
