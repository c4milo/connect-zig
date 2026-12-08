//! connect-zig's module (decision 52): the one module a program and its generated code import.
//! It names the library's modules, the type of the CPU features a program detects, and the
//! generated code of validate.proto, descriptor.proto and httpbody.proto.
//!
//! By default it also names colibri, and `connect_colibri` and `oidc` over it, so a
//! program serves and calls RPCs on colibri. A program that passes `.colibri = false` to
//! connect-zig gets the module without them: it codes and checks messages, or runs the protocol
//! on an HTTP library of its own, and links no chapulin.
const options = @import("connect_zig_options");

pub const protobuf = @import("protobuf");
pub const connect = @import("connect");
pub const protovalidate = @import("protovalidate");
/// The CPU features a program detects once, as it starts, and passes to each call that codes or
/// checks a message. stdx's type: connect-zig exports no other part of stdx.
pub const CpuFeatures = @import("stdx").platform.CpuFeatures;
pub const buf_validate_validate = @import("buf_validate_validate");
pub const google_protobuf_descriptor = @import("google_protobuf_descriptor");
/// `google.api.HttpBody`, whose body a transcoded route reads and writes raw (decision 57 as
/// amended on 2026-12-08). The plugin names this module for a file that imports
/// google/api/httpbody.proto.
pub const google_api_httpbody = @import("google_api_httpbody");
pub const connect_colibri = if (options.colibri) @import("connect_colibri") else without_colibri("connect_colibri");
/// chapulin builds the `jws` calls of `oidc`, which stdx gives as `crypto.jws`, for a host target
/// alone (decision 34).
pub const oidc = if (options.oidc) @import("oidc") else @compileError("oidc needs stdx.crypto, which connect-zig asks for with colibri, on an arm64 target with NEON or an x86-64 target with SSE2 (decisions 34 and 52)");
pub const colibri = if (options.colibri) @import("colibri") else without_colibri("colibri");

comptime {
    // With colibri, the module links chapulin's objects through stdx's `crypto`, and stdx's root
    // keeps their hook, `ch_assert_fail`, when Zig reads that root (stdx's decision 87 as
    // amended). This reference reads it whenever a program reaches this module, even a test that
    // names no stdx or colibri type (decision 34 as amended).
    _ = @import("stdx");
}

fn without_colibri(comptime name: []const u8) noreturn {
    @compileError(name ++ " is colibri's: pass .colibri = true to connect-zig's dependency (decision 52)");
}

test "the root exports the names a program calls" {
    try @import("public_names").expect(@This(), &.{
        "protobuf",            "connect",         "protovalidate", "CpuFeatures", "buf_validate_validate", "google_protobuf_descriptor",
        "google_api_httpbody", "connect_colibri", "oidc",          "colibri",
    });
}

test "with colibri, each name of colibri is the module, not the refusal" {
    // Each name is evaluated here, so one that `without_colibri` gives stops the build.
    if (!options.colibri) return;
    const std = @import("std");
    try std.testing.expect(@hasDecl(connect_colibri, "Route"));
    try std.testing.expect(@hasDecl(colibri, "Server"));
    if (options.oidc) try std.testing.expect(@hasDecl(oidc, "Verifier"));
}
