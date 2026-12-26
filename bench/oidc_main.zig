//! The verifier's benchmark: the time `oidc.Verifier.verify` takes for one token of each
//! algorithm the module takes, ReleaseFast (design §8, "Work not done yet"). A server behind
//! `oidc.Interceptor` verifies the token of every call, so this is what each call adds. The row
//! "small, Connect unary call" of `zig build bench` is the time of a whole routed call, in the
//! same build mode, to compare with.
//!
//! Each algorithm times three checks, and their differences split a check into its parts:
//!
//! - `header`: a verifier that holds the key under another "kid" reads the token's header, and
//!   refuses the token as `UnknownKey`.
//! - `signature`: a token with one letter of its signature changed. The verifier reads the
//!   header and checks the signature, and refuses the token as `InvalidSignature`.
//! - `verify`: the token as it was signed. The verifier reads the header, checks the signature,
//!   and reads and checks the claims.
//!
//! ES256 and EdDSA tokens are signed here with Zig's standard library, so chapulin verifies
//! another implementation's signatures, and they carry the claims an ID token commonly holds.
//! The RS256 tokens are OpenSSL's, from src/oidc/rsa_vectors.zig, with keys of 2048 and 4096
//! bits.
//!
//! `zig build bench-oidc -- [--quick]`. `--quick` takes 3 short batches a check instead of 11
//! long ones. This is a program, not the library: it reads the clock.
const std = @import("std");
const oidc = @import("oidc");
const stdx = @import("stdx");
const rsa = @import("oidc_rsa_vectors");
const measure = @import("measure.zig");
const constants = @import("constants.zig");

comptime {
    // Zig 0.16's memset stores one octet at a time on Linux, so the program exports stdx's
    // vector memset in its place (stdx's decision 41 as amended).
    if (stdx.platform.memset_applies) @export(&stdx.platform.memset, .{ .name = "memset" });
}

const full: measure.Settings = .{ .runs = constants.full_runs, .batch_ns = constants.full_batch_ns };
const quick: measure.Settings = .{ .runs = constants.quick_runs, .batch_ns = constants.quick_batch_ns };

/// The verifiers' time: before every token's "exp".
const now_unix_seconds: i64 = 1_700_000_000;
/// The "kid" of each key, and the one a stranger's verifier holds the same key under.
const key_id = "key-1";
const other_key_id = "key-2";
/// The claims of the tokens signed here, as an OpenID provider writes an ID token's.
const claims_text = "{\"iss\":\"" ++ rsa.issuer ++ "\",\"sub\":\"user-1\",\"aud\":\"" ++ rsa.audience ++
    "\",\"exp\":" ++ std.fmt.comptimePrint("{d}", .{rsa.expires_unix_seconds}) ++
    ",\"iat\":1699996400,\"email\":\"ada@example.com\",\"email_verified\":true,\"name\":\"Ada Lovelace\"," ++
    "\"roles\":[\"admin\",\"user\"],\"scope\":\"openid profile email\"}";
/// Octets of a token, and of a JWK Set: space for the longest, RS256 with a key of 4096 bits.
const text_bytes = 2048;
/// The seed of each key pair signed with here: any fixed octet.
const seed_octet = 7;
const seed_bytes = 32;
/// SEC 1 §2.3.3: an uncompressed point is one octet, then X, then Y, of 32 octets each.
const point_x_start = 1;
const point_y_start = point_x_start + coordinate_bytes;
const coordinate_bytes = 32;
/// Octets from a token's end to the letter of its signature that `signature` changes: one in
/// the signature's middle, so the text stays base64url with no padding.
const changed_from_end = 20;

const Ed25519 = std.crypto.sign.Ed25519;
const P256 = std.crypto.sign.ecdsa.EcdsaP256Sha256;

const Kind = enum {
    es256,
    eddsa,
    rs256_2048,
    rs256_4096,

    fn label(kind: Kind) []const u8 {
        return switch (kind) {
            .es256 => "ES256",
            .eddsa => "EdDSA",
            .rs256_2048 => "RS256, 2048 bits",
            .rs256_4096 => "RS256, 4096 bits",
        };
    }
};

/// Text written into a buffer the case owns.
const Text = struct {
    buffer: []u8,
    len: usize = 0,

    fn raw(text: *Text, octets: []const u8) void {
        @memcpy(text.buffer[text.len..][0..octets.len], octets);
        text.len += octets.len;
    }

    fn base64url(text: *Text, octets: []const u8) void {
        text.len += std.base64.url_safe_no_pad.Encoder.encode(text.buffer[text.len..], octets).len;
    }

    fn written(text: *const Text) []const u8 {
        return text.buffer[0..text.len];
    }
};

/// The tokens and the verifiers of one algorithm.
const Case = struct {
    /// The verifier that holds the key under the token's "kid", and one that holds it under
    /// another.
    known: oidc.Verifier,
    stranger: oidc.Verifier,
    claims: oidc.Claims,
    token: [text_bytes]u8,
    token_len: usize,
    changed: [text_bytes]u8,

    /// Writes the token and the JWK Set of `kind`, with `id` as the key's "kid" in the set.
    fn write(kind: Kind, token_space: []u8, jwks_space: []u8, id: []const u8) struct { []const u8, []const u8 } {
        var jwks: Text = .{ .buffer = jwks_space };
        jwks.raw("{\"keys\":[");
        const token = switch (kind) {
            .es256, .eddsa => signed(kind, token_space, &jwks, id),
            .rs256_2048, .rs256_4096 => openssl(kind, token_space, &jwks, id),
        };
        jwks.raw("]}");
        return .{ token, jwks.written() };
    }

    fn init(case: *Case, kind: Kind, crypto: stdx.crypto.Context) !void {
        const options: oidc.VerifierOptions = .{ .issuer = rsa.issuer, .audience = rsa.audience, .crypto = crypto };
        var jwks_space: [text_bytes]u8 = @splat(0);
        for ([_]struct { *oidc.Verifier, []const u8 }{ .{ &case.known, key_id }, .{ &case.stranger, other_key_id } }) |each| {
            const token, const jwks = write(kind, &case.token, &jwks_space, each[1]);
            try each[0].init(&options);
            try each[0].set_keys(jwks);
            each[0].set_time(now_unix_seconds);
            case.token_len = token.len;
        }
        case.claims = .{};
        @memcpy(case.changed[0..case.token_len], case.token[0..case.token_len]);
        const letter = &case.changed[case.token_len - changed_from_end];
        letter.* = if (letter.* == 'A') 'B' else 'A';
    }
};

/// Signs the token of `kind` with Zig's standard library, and writes its public key as a JWK.
fn signed(kind: Kind, token_space: []u8, jwks: *Text, id: []const u8) []const u8 {
    var token: Text = .{ .buffer = token_space };
    var header_space: [text_bytes]u8 = @splat(0);
    const algorithm = if (kind == .es256) "ES256" else "EdDSA";
    const header = std.fmt.bufPrint(&header_space, "{{\"alg\":\"{s}\",\"typ\":\"JWT\",\"kid\":\"{s}\"}}", .{ algorithm, key_id }) catch unreachable;
    token.base64url(header);
    token.raw(".");
    token.base64url(claims_text);
    const signature = if (kind == .es256) sign_es256(token.written(), jwks) else sign_eddsa(token.written(), jwks);
    jwks.raw("\",\"kid\":\"");
    jwks.raw(id);
    jwks.raw("\"}");
    token.raw(".");
    token.base64url(&signature);
    return token.written();
}

/// RFC 7518 §3.4 and RFC 8037 §3.1: both signatures are R then S, 64 octets.
const signature_bytes = 64;
const seed: [seed_bytes]u8 = @splat(seed_octet);

fn sign_es256(input: []const u8, jwks: *Text) [signature_bytes]u8 {
    const pair = P256.KeyPair.generateDeterministic(seed) catch unreachable;
    const point = pair.public_key.toUncompressedSec1();
    jwks.raw("{\"kty\":\"EC\",\"crv\":\"P-256\",\"x\":\"");
    jwks.base64url(point[point_x_start..point_y_start]);
    jwks.raw("\",\"y\":\"");
    jwks.base64url(point[point_y_start..]);
    return (pair.sign(input, null) catch unreachable).toBytes();
}

fn sign_eddsa(input: []const u8, jwks: *Text) [signature_bytes]u8 {
    const pair = Ed25519.KeyPair.generateDeterministic(seed) catch unreachable;
    jwks.raw("{\"kty\":\"OKP\",\"crv\":\"Ed25519\",\"x\":\"");
    jwks.base64url(&pair.public_key.toBytes());
    return (pair.sign(input, null) catch unreachable).toBytes();
}

/// Copies the OpenSSL token of `kind`, and writes its key as a JWK. The token's header names
/// the key's "kid" of src/oidc/rsa_vectors.zig, which the known verifier holds it under.
fn openssl(kind: Kind, token_space: []u8, jwks: *Text, id: []const u8) []const u8 {
    const Vector = struct { []const u8, []const u8, []const u8 };
    const vector: Vector = if (kind == .rs256_2048)
        .{ rsa.rsa_2048_token, rsa.rsa_2048_modulus, "rsa-2048" }
    else
        .{ rsa.rsa_4096_token, rsa.rsa_4096_modulus, "rsa-4096" };
    const token, const modulus, const vector_id = vector;
    @memcpy(token_space[0..token.len], token);
    jwks.raw("{\"kty\":\"RSA\",\"alg\":\"RS256\",\"use\":\"sig\",\"kid\":\"");
    jwks.raw(if (std.mem.eql(u8, id, key_id)) vector_id else id);
    jwks.raw("\",\"n\":\"");
    jwks.raw(modulus);
    jwks.raw("\",\"e\":\"");
    jwks.raw(rsa.exponent);
    jwks.raw("\"}");
    return token_space[0..token.len];
}

/// One check, which `measure.median_ns` repeats: `verify` of `token`, which refuses it with
/// `refusal`, or takes it when `refusal` is null.
const Check = struct {
    verifier: *oidc.Verifier,
    claims: *oidc.Claims,
    token: []const u8,
    refusal: ?oidc.Error,

    pub fn run(check: *const Check, iterations: u64) !void {
        for (0..iterations) |_| {
            check.verifier.verify(check.token, check.claims) catch |failure| {
                const refusal = check.refusal orelse return failure;
                if (refusal != failure) return failure;
                continue;
            };
            if (check.refusal != null) return error.TokenTaken;
        }
    }
};

/// All the program holds, which `main` allocates once before the first check (decision 42).
const State = struct {
    cases: [std.enums.values(Kind).len]Case,
    output: [constants.output_len]u8 align(constants.buffer_align),
};

pub fn main(init: std.process.Init) !void {
    // Not `create`, which fills all of State with the undefined pattern (decision 48).
    const state_memory = init.arena.allocator().rawAlloc(@sizeOf(State), .of(State), @returnAddress()) orelse
        return error.OutOfMemory;
    const state: *State = @ptrCast(@alignCast(state_memory));
    const settings = try parse(init.minimal.args);
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &state.output);
    const writer = &stdout.interface;
    // A check of a signature draws nothing, so the source needs no secure entropy.
    var no_draws: std.Random.DefaultPrng = .init(0);
    const cpu_features: stdx.platform.CpuFeatures = .detect();
    _ = stdx.platform.set_data_independent_timing(cpu_features, true);
    const crypto = stdx.crypto.init(cpu_features, no_draws.random());
    try writer.print("| token | operation | bytes | ns/op |\n| --- | --- | ---: | ---: |\n", .{});
    for (std.enums.values(Kind), &state.cases) |kind, *case| {
        try case.init(kind, crypto);
        try time_case(init.io, settings, writer, kind, case);
        try writer.flush();
    }
}

fn time_case(io: std.Io, settings: measure.Settings, writer: *std.Io.Writer, kind: Kind, case: *Case) !void {
    const token = case.token[0..case.token_len];
    const checks = [_]struct { []const u8, Check }{
        .{ "header", .{ .verifier = &case.stranger, .claims = &case.claims, .token = token, .refusal = error.UnknownKey } },
        .{ "signature", .{ .verifier = &case.known, .claims = &case.claims, .token = case.changed[0..case.token_len], .refusal = error.InvalidSignature } },
        .{ "verify", .{ .verifier = &case.known, .claims = &case.claims, .token = token, .refusal = null } },
    };
    for (checks) |each| {
        const ns = try measure.median_ns(io, settings, &each[1]);
        try writer.print("| {s} | {s} | {d} | {d:.1} |\n", .{ kind.label(), each[0], token.len, ns });
    }
}

fn parse(args: std.process.Args) !measure.Settings {
    var arguments = args.iterate();
    _ = arguments.skip();
    const argument = arguments.next() orelse return full;
    if (std.mem.eql(u8, argument, "--quick") and arguments.next() == null) return quick;
    std.debug.print("usage: bench-oidc [--quick]\n", .{});
    return error.UnknownArgument;
}
