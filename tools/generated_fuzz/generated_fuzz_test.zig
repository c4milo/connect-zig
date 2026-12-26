//! Fuzz properties of the code the plugin writes, on any input, and of protovalidate's rules on
//! the messages it decodes (decision 54). This is a test of its own, `zig build
//! test-generated-fuzz`, since a fuzz build compiles each test of its module in ReleaseSafe, and
//! the message of 1,200 fields of `test-generated` takes most of a host's memory there.
//!
//! - `kitchen.Tree` holds every shape the plugin writes: oneofs, maps, recursion, enums, and
//!   well-known types. Its encoding, decoded and encoded again, is the same bytes, and the
//!   message that a binary round trip gives writes the same JSON as the message it came from. A
//!   message whose lazy field holds bytes that do not decode has no JSON, and its JSON legs stop.
//! - `Small`, `Medium`, and `Rules`, the schema of the validation benchmark, hold the rules an API
//!   states: lengths, ranges, a pattern, formats, enums, lists, maps, a required message, and
//!   CEL. A message gives the same verdict, and the same violations in order, before and after a
//!   binary round trip: a rule reads the message's values, never the form its bytes took.
const std = @import("std");
const testing = std.testing;
const connect_zig = @import("connect_zig");
const proto = connect_zig.protobuf;
const protovalidate = connect_zig.protovalidate;
const kitchen = @import("kitchen");
const rules = @import("bench_validate_v1");
const fuzz_input = @import("stdx").testing.fuzz_input;

/// The properties decode and encode with the build target's CPU features.
const protobuf_decoder: proto.Decoder = .init(.target());
const protobuf_encoder: proto.Encoder = .init(.target());

/// The longest input a property decodes.
const input_len_max = 1024;
/// Storage for what a property writes. An unpacked list writes a tag for each element of a packed
/// input, and JSON writes up to six octets for one.
const written_len_max = 8192;
/// Storage for a JSON decode's binary form and its token.
const tokens_len_max = 1024;

fn decoded(comptime T: type, bytes: []const u8) proto.Error!T {
    return protobuf_decoder.decode(T, bytes, .{ .format = .binary, .storage = null, .storage_usage = null });
}

/// Encodes `message`, decodes the bytes, and requires the decoded message to encode to the same
/// bytes, which it returns in `first`.
fn binary_round_trip(comptime T: type, message: *const T, first: []u8, second: []u8) ![]const u8 {
    const bytes = try protobuf_encoder.encode(T, message, first, .{ .format = .binary });
    const back = try decoded(T, bytes);
    try testing.expectEqualSlices(u8, bytes, try protobuf_encoder.encode(T, &back, second, .{ .format = .binary }));
    return bytes;
}

/// Storage for one JSON leg: the text, the decode's binary form and token, and the text again.
const JsonStorage = struct {
    text: [written_len_max]u8 = @splat(0),
    binary: [written_len_max]u8 = @splat(0),
    tokens: [tokens_len_max]u8 = @splat(0),
    again: [written_len_max]u8 = @splat(0),
};

/// The JSON of `message`, or null when a lazy field holds bytes that do not decode.
fn json_of(comptime T: type, message: *const T, storage: []u8) ?[]const u8 {
    return protobuf_encoder.encode(T, message, storage, .{ .format = .json, .any_types = &.{} }) catch null;
}

/// Requires the JSON of `message` to decode to a message whose JSON is the same text, and returns
/// the text, or null when the message has no JSON.
fn json_round_trip(comptime T: type, message: *const T, storage: *JsonStorage) !?[]const u8 {
    const text = json_of(T, message, &storage.text) orelse return null;
    const back = try protobuf_decoder.decode(T, text, .{ .format = .json, .json = .{ .binary = &storage.binary, .tokens = &storage.tokens }, .storage = null, .storage_usage = null, .any_types = &.{} });
    try testing.expectEqualStrings(text, try protobuf_encoder.encode(T, &back, &storage.again, .{ .format = .json, .any_types = &.{} }));
    return text;
}

fn check_tree(bytes: []const u8) !void {
    const tree = decoded(kitchen.Tree, bytes) catch return;
    var first: [written_len_max]u8 = @splat(0);
    var second: [written_len_max]u8 = @splat(0);
    const encoded = try binary_round_trip(kitchen.Tree, &tree, &first, &second);
    var storage: JsonStorage = .{};
    const text = try json_round_trip(kitchen.Tree, &tree, &storage) orelse return;
    // The binary round trip keeps every value, so its message writes the same JSON.
    const back = try decoded(kitchen.Tree, encoded);
    var again: [written_len_max]u8 = @splat(0);
    try testing.expectEqualStrings(text, json_of(kitchen.Tree, &back, &again) orelse return error.JsonLost);
}

/// A report, the storage it writes its violations into, and the outcome of its validation: the
/// error it returned, or null.
const Checked = struct {
    storage: [protovalidate.constants.report_bytes_default]u8 align(@alignOf(protovalidate.Violation)) = @splat(0),
    report: protovalidate.Report = undefined,
    outcome: ?anyerror = null,

    fn run(checked: *Checked, comptime T: type, message: *const T) void {
        checked.report = .init(&checked.storage);
        protovalidate.validate(T, message, .{ .cpu_features = .target() }, &checked.report) catch |failure| {
            checked.outcome = failure;
        };
    }
};

/// Requires two validations to give the same outcome, and the same violations in order.
fn expect_same_verdict(first: *const Checked, second: *const Checked) !void {
    try testing.expectEqual(first.outcome, second.outcome);
    const before = first.report.violations();
    const after = second.report.violations();
    try testing.expectEqual(before.len, after.len);
    for (before, after) |a, b| {
        try testing.expectEqualStrings(a.rule_id orelse "", b.rule_id orelse "");
        try testing.expectEqualStrings(a.message orelse "", b.message orelse "");
    }
}

fn check_rules(comptime T: type, bytes: []const u8) !void {
    const message = decoded(T, bytes) catch return;
    var first: [written_len_max]u8 = @splat(0);
    var second: [written_len_max]u8 = @splat(0);
    const back = try decoded(T, try binary_round_trip(T, &message, &first, &second));
    var before: Checked = .{};
    before.run(T, &message);
    var after: Checked = .{};
    after.run(T, &back);
    try expect_same_verdict(&before, &after);
}

/// The messages a fuzz input decodes as, which the input's first choice picks.
const Target = enum { tree, small, medium, rules };

/// A fuzz input that decodes `bytes` as the message of `target` (`fuzz_input`).
fn seed(comptime target: Target, comptime bytes: []const u8) []const u8 {
    return fuzz_input.value(@intFromEnum(target)) ++ fuzz_input.slice(bytes);
}

fn fuzz_generated(_: void, smith: *testing.Smith) anyerror!void {
    const target = smith.value(Target);
    var input: [input_len_max]u8 = @splat(0);
    const bytes = input[0..smith.slice(&input)];
    switch (target) {
        .tree => try check_tree(bytes),
        .small => try check_rules(rules.Small, bytes),
        .medium => try check_rules(rules.Medium, bytes),
        .rules => try check_rules(rules.Rules, bytes),
    }
}

/// `Medium` with two tags whose lengths are written in three octets each where one serves: the
/// same message as the six octets its encoding writes.
const overlong_tags = "\x5a\x81\x80\x00a\x5a\x81\x80\x00b";

test "fuzz: a generated message keeps its values through a round trip, and its rules one verdict" {
    try testing.fuzz({}, fuzz_generated, .{
        .corpus = &.{
            // kitchen.Tree: a name; a parent; a child; a label; the scalars of the oneof, with a
            // zigzag sint64, `maybe`, and a packed list of the unpacked field; a timestamp; and an
            // unknown field 100.
            seed(.tree, "\x0a\x04leaf"),
            seed(.tree, "\x12\x06\x0a\x04root"),
            seed(.tree, "\x1a\x02\x0a\x00"),
            seed(.tree, "\x2a\x07\x08\x07\x12\x03one"),
            seed(.tree, "\x3a\x05\x78\x11\x80\x01\x00"),
            seed(.tree, "\x3a\x05\x92\x01\x02\x01\x02"),
            seed(.tree, "\x52\x04\x08\x01\x10\x05"),
            seed(.tree, "\xa0\x06\x01"),
            // Small: a valid person, and an age past its range.
            seed(.small, "\x0a\x03Ada\x10\x24\x1a\x0fada@example.com"),
            seed(.small, "\x10\xc8\x01"),
            // Medium: an IPv4 and an IPv6 address; two equal tags; an empty required address; the
            // pro plan with a quota under its CEL rule; a limit under zero; and tags written long.
            seed(.medium, "\x32\x09127.0.0.1"),
            seed(.medium, "\x32\x03::1"),
            seed(.medium, "\x5a\x01a\x5a\x01a"),
            seed(.medium, "\x6a\x00"),
            seed(.medium, "\x50\x02\x40\x01"),
            seed(.medium, "\x62\x0e\x0a\x01k\x10\xff\xff\xff\xff\xff\xff\xff\xff\xff\x01"),
            seed(.medium, overlong_tags),
            // Rules: two values, written unpacked, and a low over its high.
            seed(.rules, "\x08\x01\x08\x02"),
            seed(.rules, "\x20\x05\x28\x01"),
        },
    });
}

test "the seeds decode as their messages, and give the verdicts the property compares" {
    // The properties first, so a mutation shows which of them catches it.
    try check_tree("\x3a\x05\x78\x11\x80\x01\x00");
    try check_tree("\x3a\x05\x92\x01\x02\x01\x02");
    try check_rules(rules.Medium, overlong_tags);
    try check_rules(rules.Small, "\x10\xc8\x01");
    try check_rules(rules.Rules, "\x20\x05\x28\x01");
    const tags = try decoded(rules.Medium, overlong_tags);
    try testing.expectEqual(@as(usize, 2), try tags.tags.count());
    var checked: Checked = .{};
    checked.run(rules.Medium, &tags);
    try testing.expectEqual(@as(?anyerror, error.Invalid), checked.outcome);
}
