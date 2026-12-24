//! The verifier's tests for the tokens of a SPIFFE trust domain, and for an audience that changes.
const std = @import("std");
const testing = std.testing;
const constants = @import("constants.zig");
const support = @import("test_support.zig");
const verifier_file = @import("verifier.zig");

const Verifier = verifier_file.Verifier;

const options: verifier_file.VerifierOptions = .{ .audience = support.audience, .tokens = .jwt_svid, .cpu_features = support.cpu_features };
const spiffe_id = "spiffe://example.org/ns/shop/sa/deploy";
/// What SPIRE writes when its operator set no issuer: "sub", "aud", "exp", and "iat".
const claims_without_issuer = "{\"sub\":\"" ++ spiffe_id ++ "\",\"aud\":[\"" ++ support.audience ++ "\"],\"exp\":1700003600,\"iat\":1699999999}";
/// The key of a certificate comes from another seed than the signer's.
const certificate_seed = 2;
const certificate_key = ",\"use\":\"x509-svid\"";
const token_key = ",\"use\":\"jwt-svid\"";

/// A verifier of `kind` tokens, and the signer whose key it was given with the members `extra`.
const Fixture = struct {
    verifier: Verifier,
    claims: verifier_file.Claims,
    signer: support.Signer,
    buffer: [support.text_bytes]u8,

    fn init(fixture: *Fixture, verifier_options: *const verifier_file.VerifierOptions) !void {
        fixture.signer = .init(.es256, 1);
        fixture.claims = .{};
        try fixture.verifier.init(verifier_options);
        fixture.verifier.set_time(support.now);
    }

    /// Gives the verifier a bundle: the key of a certificate, and the signer's key.
    fn set_bundle(fixture: *Fixture, extra: []const u8) Verifier.KeysError!void {
        var text: support.Text = .{ .buffer = &fixture.buffer };
        text.raw("{\"spiffe_sequence\":7,\"spiffe_refresh_hint\":300,\"keys\":[");
        const other: support.Signer = .init(.es256, certificate_seed);
        other.jwk(&text, null, certificate_key);
        text.raw(",");
        fixture.signer.jwk(&text, support.key_id, extra);
        text.raw("]}");
        return fixture.verifier.set_keys(text.written());
    }

    fn verify(fixture: *Fixture, payload: []const u8) verifier_file.Error!void {
        var text: support.Text = .{ .buffer = &fixture.buffer };
        const token = support.mint(&text, &fixture.signer, "{\"alg\":\"ES256\",\"kid\":\"" ++ support.key_id ++ "\",\"typ\":\"JWT\"}", payload);
        return fixture.verifier.verify(token, &fixture.claims);
    }
};

threadlocal var shared: Fixture align(@alignOf(Fixture)) = undefined;

test "JWT-SVID §3: a token of a trust domain needs no issuer, and its subject is the SPIFFE ID" {
    try shared.init(&options);
    try shared.set_bundle(token_key);
    try testing.expectEqual(1, shared.verifier.sets[shared.verifier.active].count);
    try shared.verify(claims_without_issuer);
    try testing.expectEqualStrings(spiffe_id, shared.claims.subject());
    try testing.expectEqualStrings("", shared.claims.issuer);
    // An issuer that the token names decides nothing.
    try shared.verify(support.good_claims);
    try testing.expectError(error.WrongAudience, shared.verify("{\"sub\":\"" ++ spiffe_id ++ "\",\"aud\":\"other\",\"exp\":1700003600}"));
    // §4: a token without "aud" or "exp" is refused.
    try testing.expectError(error.WrongAudience, shared.verify("{\"sub\":\"" ++ spiffe_id ++ "\",\"exp\":1700003600}"));
    try testing.expectError(error.Malformed, shared.verify("{\"sub\":\"" ++ spiffe_id ++ "\",\"aud\":\"" ++ support.audience ++ "\"}"));
    try testing.expectError(error.Malformed, shared.verify("{\"iss\":7,\"sub\":\"a\",\"aud\":\"" ++ support.audience ++ "\",\"exp\":1700003600}"));
}

test "SPIFFE Bundle §4.2.2: a bundle's key for certificates, or for no stated use, verifies no token" {
    try shared.init(&options);
    for ([_][]const u8{ certificate_key, ",\"use\":\"sig\"", "" }) |extra| {
        try testing.expectError(error.NoKeys, shared.set_bundle(extra));
    }
}

test "a verifier of an OpenID provider takes no key of a trust domain, and still needs the issuer" {
    try shared.init(&.{ .issuer = support.issuer, .audience = support.audience, .cpu_features = support.cpu_features });
    try testing.expectError(error.NoKeys, shared.set_bundle(token_key));
    try shared.set_bundle(",\"use\":\"sig\"");
    try testing.expectError(error.WrongIssuer, shared.verify(claims_without_issuer));
}

test "a verifier of a trust domain takes no issuer" {
    var with_issuer = options;
    with_issuer.issuer = support.issuer;
    try testing.expectError(error.IssuerInvalid, shared.init(&with_issuer));
}

test "RFC 7519 §4.1.3: a new audience takes the place of the last one, and the keys stay" {
    try shared.init(&options);
    try shared.set_bundle(token_key);
    try shared.verifier.set_audience("other");
    try testing.expectError(error.WrongAudience, shared.verify(claims_without_issuer));
    try shared.verify("{\"sub\":\"a\",\"aud\":\"other\",\"exp\":1700003600}");
    for ([_][]const u8{ "", "a" ** (constants.audience_bytes_max + 1) }) |bad| {
        try testing.expectError(error.AudienceInvalid, shared.verifier.set_audience(bad));
    }
    try shared.verify("{\"sub\":\"a\",\"aud\":\"other\",\"exp\":1700003600}");
    try shared.verifier.set_audience(support.audience);
    try shared.verify(claims_without_issuer);
}
