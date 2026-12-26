//! The verifier on any text. A token no key signed is refused. So is a signed token cut short,
//! or with octets changed anywhere but its last letter, since a JWS signs the text of its first
//! two parts (RFC 7515 §5.1). The last letter of the signature holds bits the signature's octets
//! do not (RFC 7515 §2, base64url with no padding), so a change there may decode to the same
//! signature. A refusal leaves the claims empty.
const std = @import("std");
const testing = std.testing;
const fuzz_input = @import("stdx").testing.fuzz_input;
const constants = @import("constants.zig");
const support = @import("test_support.zig");
const Fixture = support.Fixture;

/// The octets of a signed token one input changes at most.
const edits_max = 4;

fn expect_refused(fixture: *Fixture, token: []const u8) !void {
    try testing.expect(std.meta.isError(fixture.verify(token)));
    try testing.expectEqualStrings("", fixture.claims.subject());
    try testing.expectEqualStrings("", fixture.claims.payload());
    try testing.expectEqual(@as(i64, 0), fixture.claims.expires_unix_seconds);
}

/// Changes up to `edits_max` octets of `space`'s first `len` octets, none of them the last.
fn change_octets(smith: *testing.Smith, space: []u8, len: usize) void {
    for (0..smith.index(edits_max) + 1) |_| {
        space[smith.index(len - 1)] = smith.value(u8);
    }
}

const kinds = [_]support.Kind{ .es256, .eddsa };

/// The start of a fuzz input: the fixture of `kind`, then `text` (`fuzz_input`).
fn seed(comptime kind: support.Kind, comptime text: []const u8) []const u8 {
    const index = comptime std.mem.indexOfScalar(support.Kind, &kinds, kind).?;
    return fuzz_input.value(index) ++ fuzz_input.slice(text);
}

/// A fixture of each kind and the token its key signed, made on the first run: a fixture reads
/// its keys and signs, which each run would otherwise repeat. A test runs on one thread.
threadlocal var fixtures: [kinds.len]Fixture align(@alignOf(Fixture)) = undefined;
threadlocal var signed: [kinds.len][constants.token_bytes_max]u8 = undefined;
threadlocal var signed_len: [kinds.len]usize = @splat(0);

fn prepared(index: usize) !struct { fixture: *Fixture, token: []const u8 } {
    if (signed_len[index] == 0) {
        try fixtures[index].init(kinds[index]);
        const token = fixtures[index].token(support.good_claims);
        @memcpy(signed[index][0..token.len], token);
        signed_len[index] = token.len;
    }
    return .{ .fixture = &fixtures[index], .token = signed[index][0..signed_len[index]] };
}

fn fuzz_tokens(_: void, smith: *testing.Smith) anyerror!void {
    const ready = try prepared(smith.index(kinds.len));
    const fixture = ready.fixture;
    const token = ready.token;
    var input: [constants.token_bytes_max]u8 = @splat(0);
    try expect_refused(fixture, input[0..smith.slice(&input)]);
    // The token the key signed verifies, so the refusals after it must empty what it wrote.
    _ = try fixture.verify(token);
    try expect_refused(fixture, token[0..smith.index(token.len)]);
    var space: [constants.token_bytes_max]u8 = @splat(0);
    @memcpy(space[0..token.len], token);
    change_octets(smith, &space, token.len);
    if (std.mem.eql(u8, space[0..token.len], token)) return;
    try expect_refused(fixture, space[0..token.len]);
}

test "fuzz: no text verifies but the token the key signed, whole and as it was" {
    try testing.fuzz({}, fuzz_tokens, .{
        .corpus = &.{
            seed(.es256, "eyJhbGciOiJFUzI1NiIsImtpZCI6ImtleS0xIn0.eyJpc3MiOiJodHRwczovL2lzc3Vlci5leGFtcGxlIn0.c2ln"),
            seed(.es256, ".."),
            seed(.eddsa, "eyJhbGciOiJub25lIn0.e30."),
            // The signed token cut after 10 octets, and its octet 5 changed to "x".
            comptime (seed(.eddsa, "") ++ fuzz_input.value(10) ++ fuzz_input.value(0) ++ fuzz_input.value(5) ++ fuzz_input.value('x')),
        },
    });
}
