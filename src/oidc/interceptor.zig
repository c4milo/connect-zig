//! The server interceptor that refuses a call with no valid bearer token (decision 34), and the
//! reader of the `Authorization` header it shares with a program.
const std = @import("std");
const assert = std.debug.assert;
const connect = @import("connect");
const constants = @import("constants.zig");
const verifier_file = @import("verifier.zig");
const Verifier = verifier_file.Verifier;
const Claims = verifier_file.Claims;

pub const InterceptorOptions = struct {
    /// The calls the interceptor lets through with no check: a method's path, as
    /// "/package.Service/Method", or each method of a service, as "/package.Service/". A
    /// generated `Routes` gives one interceptor list to a whole service, so a login method or a
    /// health check is named here.
    exclude: []const []const u8 = &.{},
};

const scheme = "Bearer";
const space = ' ';
const path_separator = '/';
/// A path holds two separators: before the service and before the method.
const path_separators = 2;

/// The token of an `Authorization` header's value, or null when the value holds no bearer
/// credentials. RFC 6750 §2.1: credentials = "Bearer" 1*SP b64token. RFC 9110 §11.1: the
/// scheme's name is case-insensitive.
pub fn bearer_token(authorization: []const u8) ?[]const u8 {
    if (authorization.len < scheme.len) return null;
    if (!std.ascii.eqlIgnoreCase(authorization[0..scheme.len], scheme)) return null;
    const rest = authorization[scheme.len..];
    const token = std.mem.trimStart(u8, rest, &.{space});
    // One space at least follows the scheme, and a b64token holds none.
    if (token.len == rest.len or token.len == 0) return null;
    if (std.mem.indexOfScalar(u8, token, space) != null) return null;
    assert(token.len < authorization.len);
    return token;
}

/// A server interceptor for `RouteOptions.interceptors`. Its `on_call` verifies the call's
/// bearer token with the `Verifier` in the program's `App`, field `oidc`, into the call's
/// values, field `oidc`, a `?oidc.Claims` (decisions 35 and 36). `Values` is the type the
/// route table names as `.Values`. It refuses the call with `unauthenticated` when the
/// token is missing or not valid. A handler reads `ctx.values(Values).oidc` at any callback of
/// its call, and finds null on an excluded path.
///
/// A call that its token lets in ends when the token expires: `on_call` passes the context's
/// `end_after` the time from the verifier's clock to the token's "exp", with the verifier's
/// leeway, and `unauthenticated` (decision 34 as amended on 2026-12-20). A call on an excluded
/// path has no such end.
///
/// `on_call` takes any context with `path`, `values` and `end_after`, any request with `header`,
/// and any response with `add_header`, as `connect_colibri`'s have them, so the module names no
/// transport.
pub fn Interceptor(comptime Values: type, comptime options: InterceptorOptions) type {
    comptime check(options);
    comptime check_values(Values);
    return struct {
        pub fn on_call(app: anytype, ctx: anytype, request: anytype, response: anytype) ?connect.RpcError {
            comptime check_app(@TypeOf(app.*));
            const values = ctx.values(Values);
            values.oidc = null;
            if (excluded(options.exclude, ctx.path())) return null;
            const authorization = request.header("authorization") orelse return refuse(response, .missing);
            const token = bearer_token(authorization) orelse return refuse(response, .missing);
            values.oidc = .{};
            app.oidc.verify(token, &values.oidc.?) catch |failure| {
                values.oidc = null;
                return refuse(response, if (failure == error.Expired) .expired else .invalid);
            };
            // RFC 7519 §4.1.4: a token is not accepted on or after its expiration time, so a
            // call outlives its token no more than a new call could.
            ctx.end_after(time_left_ns(&app.oidc, &values.oidc.?), expired_during_call);
            return null;
        }
    };
}

/// The error of a call whose token expired while it ran. Connect writes no header once the call
/// answered, so it carries no challenge.
const expired_during_call: connect.RpcError = .{ .code = .unauthenticated, .message = "token expired during the call" };

/// The nanoseconds from the verifier's time to the end of the token that it took: its "exp",
/// with the leeway the verifier takes past it (RFC 7519 §4.1.4). "exp"'s whole seconds count, so
/// a call whose "exp" holds a fraction ends one second early at most. A span past a u64 of
/// nanoseconds, near 585 years, stays at its largest.
fn time_left_ns(verifier: *const Verifier, claims: *const Claims) u64 {
    const end = claims.expires_unix_seconds + verifier.leeway_s;
    // `verify` took the token while the time was before the ceiling of "exp" and the leeway.
    assert(verifier.now_unix_seconds <= end);
    const left_s: u64 = @intCast(end - verifier.now_unix_seconds);
    return left_s *| constants.ns_per_s;
}

/// The program's `App` holds the verifier.
fn check_app(comptime App: type) void {
    if (!@hasField(App, "oidc") or @FieldType(App, "oidc") != Verifier) @compileError("oidc.Interceptor: the App needs a field `oidc: oidc.Verifier`");
}

/// The call's values hold a slot for the claims.
fn check_values(comptime Values: type) void {
    if (!@hasField(Values, "oidc") or @FieldType(Values, "oidc") != ?Claims) @compileError("oidc.Interceptor: the route table's .Values needs a field `oidc: ?oidc.Claims = null`");
}

/// An entry names a service and may name a method. An entry that named neither would exclude
/// every call.
fn check(comptime options: InterceptorOptions) void {
    if (options.exclude.len > constants.excluded_paths_max) @compileError("oidc.Interceptor: more excluded paths than constants.excluded_paths_max");
    for (options.exclude) |entry| {
        const service_start = 1;
        const shortest = "/s/";
        if (entry.len < shortest.len or entry[0] != path_separator or entry[service_start] == path_separator or std.mem.count(u8, entry, &.{path_separator}) != path_separators) {
            @compileError("oidc.Interceptor: an excluded path is \"/package.Service/Method\" or \"/package.Service/\", not \"" ++ entry ++ "\"");
        }
    }
}

fn excluded(comptime entries: []const []const u8, path: []const u8) bool {
    inline for (entries) |entry| {
        if (comptime entry[entry.len - 1] == path_separator) {
            if (std.mem.startsWith(u8, path, entry)) return true;
        } else if (std.mem.eql(u8, path, entry)) return true;
    }
    return false;
}

const Refusal = enum { missing, expired, invalid };

/// Answers `unauthenticated`, which Connect writes as HTTP 401 (Connect protocol, "Error
/// Codes"), with RFC 6750 §3's challenge. §3.1: a request with no credentials gets no error
/// code, and one whose token is expired, malformed or invalid for another reason gets
/// "invalid_token".
fn refuse(response: anytype, refusal: Refusal) connect.RpcError {
    const challenge = if (refusal == .missing) scheme else scheme ++ " error=\"invalid_token\"";
    // The refusal goes out without the challenge when the call has no space for a header.
    response.add_header("www-authenticate", challenge) catch {};
    return .{
        .code = .unauthenticated,
        .message = switch (refusal) {
            .missing => "missing bearer token",
            .expired => "token expired",
            .invalid => "invalid token",
        },
    };
}
