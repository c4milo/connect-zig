//! The interceptor's tests, with a call type of the test's own: the paths it excludes, the
//! refusals it answers and their challenge (RFC 6750 §3), and the claims it leaves.
const std = @import("std");
const testing = std.testing;
const connect = @import("connect");
const interceptor = @import("interceptor.zig");
const verifier_file = @import("verifier.zig");
const support = @import("test_support.zig");

/// The call a test runs: its path, its token and the room for a header. `run` gives the
/// interceptor views of it, as `connect_colibri` gives `Context`, `AnyRequest` and
/// `AnyResponse`.
const Call = struct {
    path: []const u8,
    authorization: ?[]const u8 = null,
    challenge: ?[]const u8 = null,
    /// Whether the call has room for one more header.
    room: bool = true,
    /// The span and the error that `on_call` passed the context's `end_after`, or null.
    time_limit: ?TimeLimit = null,
};

const TimeLimit = struct { span_ns: u64, failure: connect.RpcError };

const App = struct {
    oidc: verifier_file.Verifier,
};

/// The call's values, as a program names them in the route table's `.Values`.
const Values = struct {
    oidc: ?verifier_file.Claims = null,
};

const Context = struct {
    call: *Call,
    values_storage: *Values,

    pub fn path(ctx: *const Context) []const u8 {
        return ctx.call.path;
    }

    pub fn values(ctx: *const Context, comptime T: type) *T {
        comptime std.debug.assert(T == Values);
        return ctx.values_storage;
    }

    /// Keeps the time limit of the call's last run.
    pub fn end_after(ctx: *const Context, span_ns: u64, failure: connect.RpcError) void {
        ctx.call.time_limit = .{ .span_ns = span_ns, .failure = failure };
    }
};

const Request = struct {
    call: *const Call,

    pub fn header(request: *const Request, name: []const u8) ?[]const u8 {
        return if (std.mem.eql(u8, name, "authorization")) request.call.authorization else null;
    }
};

const Response = struct {
    call: *Call,

    pub fn add_header(response: *Response, name: []const u8, value: []const u8) error{TooManyHeaders}!void {
        if (!response.call.room) return error.TooManyHeaders;
        std.debug.assert(std.mem.eql(u8, name, "www-authenticate"));
        response.call.challenge = value;
    }
};

/// Runs `I`'s `on_call` on `call`, whose values are `values`.
fn run(comptime I: type, app: *App, call: *Call, values: *Values) ?connect.RpcError {
    var ctx: Context = .{ .call = call, .values_storage = values };
    const request: Request = .{ .call = call };
    var response: Response = .{ .call = call };
    return I.on_call(app, &ctx, &request, &response);
}

const Auth = interceptor.Interceptor(Values, .{ .exclude = &.{ "/auth.v1.Auth/Login", "/grpc.health.v1.Health/" } });
const Strict = interceptor.Interceptor(Values, .{});

const Bench = struct {
    fixture: support.Fixture,
    app: App,
    header: [support.text_bytes]u8,

    fn init(bench: *Bench) !void {
        try bench.fixture.init(.es256);
        bench.app.oidc = bench.fixture.verifier;
    }

    /// An `Authorization` value with a token of `payload`.
    fn bearer(bench: *Bench, payload: []const u8) []const u8 {
        return std.fmt.bufPrint(&bench.header, "Bearer {s}", .{bench.fixture.token(payload)}) catch unreachable;
    }
};

fn expect_refused(refusal: ?connect.RpcError, call: *const Call, message: []const u8, challenge: []const u8) !void {
    try testing.expectEqual(connect.Code.unauthenticated, refusal.?.code);
    try testing.expectEqualStrings(message, refusal.?.message);
    try testing.expectEqualStrings(challenge, call.challenge.?);
}

const head = "{\"iss\":\"" ++ support.issuer ++ "\",\"aud\":\"";

test "a call with a valid token passes, and its values hold the claims" {
    var bench: Bench = undefined;
    try bench.init();
    var call: Call = .{ .path = "/demo.v1.Demo/Add", .authorization = bench.bearer(support.good_claims) };
    var values: Values = .{};
    try testing.expectEqual(@as(?connect.RpcError, null), run(Auth, &bench.app, &call, &values));
    try testing.expectEqual(@as(?[]const u8, null), call.challenge);
    try testing.expectEqualStrings("user-1", values.oidc.?.subject());
    try testing.expectEqualStrings(support.good_claims, values.oidc.?.payload());
}

test "two calls keep their own claims, whatever the order of their callbacks" {
    var bench: Bench = undefined;
    try bench.init();
    var first_call: Call = .{ .path = "/demo.v1.Demo/Chat", .authorization = bench.bearer(support.good_claims) };
    var first: Values = .{};
    try testing.expectEqual(@as(?connect.RpcError, null), run(Auth, &bench.app, &first_call, &first));
    const later = head ++ support.audience ++ "\",\"sub\":\"user-2\",\"exp\":1700003600}";
    var second_call: Call = .{ .path = "/demo.v1.Demo/Chat", .authorization = bench.bearer(later) };
    var second: Values = .{};
    try testing.expectEqual(@as(?connect.RpcError, null), run(Auth, &bench.app, &second_call, &second));
    // A third call that the verifier refuses leaves the first two as they were.
    var third_call: Call = .{ .path = "/demo.v1.Demo/Chat", .authorization = "Bearer a.b.c" };
    var third: Values = .{};
    try testing.expect(run(Auth, &bench.app, &third_call, &third) != null);
    try testing.expectEqualStrings("user-1", first.oidc.?.subject());
    try testing.expectEqualStrings("user-2", second.oidc.?.subject());
    try testing.expectEqual(@as(?verifier_file.Claims, null), third.oidc);
}

/// The nanoseconds of one second, in a test's expectations.
const ns_per_s = 1_000_000_000;

test "decision 34 as amended: a call ends at its token's exp, with unauthenticated" {
    var bench: Bench = undefined;
    try bench.init();
    var call: Call = .{ .path = "/demo.v1.Demo/Chat", .authorization = bench.bearer(support.good_claims) };
    var values: Values = .{};
    try testing.expectEqual(@as(?connect.RpcError, null), run(Auth, &bench.app, &call, &values));
    const limit = call.time_limit.?;
    try testing.expectEqual(@as(u64, (support.good_expires - support.now) * ns_per_s), limit.span_ns);
    try testing.expectEqual(connect.Code.unauthenticated, limit.failure.code);
    try testing.expectEqualStrings("token expired during the call", limit.failure.message);
    // A token that expires in a second leaves a call a second.
    const soon = head ++ support.audience ++ "\",\"exp\":1700000001}";
    var short: Call = .{ .path = "/demo.v1.Demo/Chat", .authorization = bench.bearer(soon) };
    try testing.expectEqual(@as(?connect.RpcError, null), run(Auth, &bench.app, &short, &values));
    try testing.expectEqual(@as(u64, ns_per_s), short.time_limit.?.span_ns);
    // The span of a date far ahead stays at a u64's largest.
    const far = head ++ support.audience ++ "\",\"exp\":999999999999}";
    var long: Call = .{ .path = "/demo.v1.Demo/Chat", .authorization = bench.bearer(far) };
    try testing.expectEqual(@as(?connect.RpcError, null), run(Auth, &bench.app, &long, &values));
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), long.time_limit.?.span_ns);
}

test "decision 34 as amended: a call's end counts the verifier's leeway past exp" {
    const leeway_s = 60;
    var fixture: support.Fixture = undefined;
    try fixture.init_with(.es256, &.{ .issuer = support.issuer, .audience = support.audience, .cpu_features = support.cpu_features, .leeway_s = leeway_s });
    var app: App = .{ .oidc = fixture.verifier };
    var header: [support.text_bytes]u8 = undefined;
    // RFC 7519 §4.1.4: the verifier takes a token whose exp passed less than the leeway ago.
    const late = head ++ support.audience ++ "\",\"exp\":1699999990}";
    const bearer = std.fmt.bufPrint(&header, "Bearer {s}", .{fixture.token(late)}) catch unreachable;
    var call: Call = .{ .path = "/demo.v1.Demo/Chat", .authorization = bearer };
    var values: Values = .{};
    try testing.expectEqual(@as(?connect.RpcError, null), run(Strict, &app, &call, &values));
    const late_expires = 1_699_999_990;
    try testing.expectEqual(@as(u64, (late_expires + leeway_s - support.now) * ns_per_s), call.time_limit.?.span_ns);
}

test "decision 34 as amended: a refused call and an excluded path set no end" {
    var bench: Bench = undefined;
    try bench.init();
    var refused: Call = .{ .path = "/demo.v1.Demo/Chat", .authorization = "Bearer a.b.c" };
    var values: Values = .{};
    try testing.expect(run(Auth, &bench.app, &refused, &values) != null);
    try testing.expectEqual(@as(?TimeLimit, null), refused.time_limit);
    var excluded: Call = .{ .path = "/auth.v1.Auth/Login", .authorization = bench.bearer(support.good_claims) };
    try testing.expectEqual(@as(?connect.RpcError, null), run(Auth, &bench.app, &excluded, &values));
    try testing.expectEqual(@as(?TimeLimit, null), excluded.time_limit);
}

test "a call with no bearer credentials is refused with a bare challenge" {
    var bench: Bench = undefined;
    try bench.init();
    // RFC 6750 §3.1: a request with no authentication information gets no error code.
    const authorizations = [_]?[]const u8{ null, "", "Basic dXNlcjpwYXNz", "Bearer", "Bearer ", "Token abc" };
    for (authorizations) |value| {
        var call: Call = .{ .path = "/demo.v1.Demo/Add", .authorization = value };
        var values: Values = .{};
        try expect_refused(run(Auth, &bench.app, &call, &values), &call, "missing bearer token", "Bearer");
        try testing.expectEqual(@as(?verifier_file.Claims, null), values.oidc);
    }
}

test "a call whose token the verifier refuses is refused with invalid_token" {
    var bench: Bench = undefined;
    try bench.init();
    // RFC 6750 §3.1: an expired, malformed or otherwise invalid token.
    const cases = [_]struct { []const u8, []const u8 }{
        .{ head ++ support.audience ++ "\",\"exp\":1700000000}", "token expired" },
        .{ head ++ support.audience ++ "\",\"exp\":1800000000,\"nbf\":1750000000}", "invalid token" },
        .{ head ++ "other\",\"exp\":1800000000}", "invalid token" },
        .{ head ++ support.audience ++ "\"}", "invalid token" },
    };
    for (cases) |case| {
        var call: Call = .{ .path = "/demo.v1.Demo/Add", .authorization = bench.bearer(case[0]) };
        var values: Values = .{};
        try expect_refused(run(Auth, &bench.app, &call, &values), &call, case[1], "Bearer error=\"invalid_token\"");
        try testing.expectEqual(@as(?verifier_file.Claims, null), values.oidc);
    }
    var call: Call = .{ .path = "/demo.v1.Demo/Add", .authorization = "Bearer not-a-token" };
    var values: Values = .{};
    try expect_refused(run(Auth, &bench.app, &call, &values), &call, "invalid token", "Bearer error=\"invalid_token\"");
}

test "a call with no room for a header is still refused" {
    var bench: Bench = undefined;
    try bench.init();
    var call: Call = .{ .path = "/demo.v1.Demo/Add", .room = false };
    var values: Values = .{};
    try testing.expectEqual(connect.Code.unauthenticated, run(Auth, &bench.app, &call, &values).?.code);
    try testing.expectEqual(@as(?[]const u8, null), call.challenge);
}

test "an excluded path passes with no token and no claims, and each other path is checked" {
    var bench: Bench = undefined;
    try bench.init();
    const excluded = [_][]const u8{ "/auth.v1.Auth/Login", "/grpc.health.v1.Health/Check", "/grpc.health.v1.Health/Watch", "/grpc.health.v1.Health/" };
    for (excluded) |path| {
        // A token on an excluded path is not read: the claims stay null.
        var call: Call = .{ .path = path, .authorization = bench.bearer(support.good_claims) };
        var values: Values = .{};
        try testing.expectEqual(@as(?connect.RpcError, null), run(Auth, &bench.app, &call, &values));
        try testing.expectEqual(@as(?verifier_file.Claims, null), values.oidc);
        // With no list, the same path is checked.
        var bare: Call = .{ .path = path };
        try testing.expectEqual(connect.Code.unauthenticated, run(Strict, &bench.app, &bare, &values).?.code);
    }
    // A method beside the excluded one, a path the entry is a prefix of, and a service whose
    // name the excluded service's starts.
    const checked = [_][]const u8{
        "/auth.v1.Auth/Logout",              "/auth.v1.Auth/LoginAdmin", "/auth.v1.Auth/Logi",    "/auth.v1.Auth/",
        "/grpc.health.v1.HealthAdmin/Check", "/grpc.health.v1.Health",   "/grpc.health.v1/Check", "/x/grpc.health.v1.Health/Check",
        "/Auth.v1.Auth/Login",               "",
    };
    for (checked) |path| {
        var call: Call = .{ .path = path };
        var values: Values = .{};
        try testing.expectEqual(connect.Code.unauthenticated, run(Auth, &bench.app, &call, &values).?.code);
    }
}

test "the interceptor clears values that held claims" {
    var bench: Bench = undefined;
    try bench.init();
    var call: Call = .{ .path = "/demo.v1.Demo/Add", .authorization = bench.bearer(support.good_claims) };
    var values: Values = .{};
    try testing.expectEqual(@as(?connect.RpcError, null), run(Auth, &bench.app, &call, &values));
    var login: Call = .{ .path = "/auth.v1.Auth/Login" };
    try testing.expectEqual(@as(?connect.RpcError, null), run(Auth, &bench.app, &login, &values));
    try testing.expectEqual(@as(?verifier_file.Claims, null), values.oidc);
    try testing.expectEqual(@as(?connect.RpcError, null), run(Auth, &bench.app, &call, &values));
    var bare: Call = .{ .path = "/demo.v1.Demo/Add" };
    try testing.expect(run(Auth, &bench.app, &bare, &values) != null);
    try testing.expectEqual(@as(?verifier_file.Claims, null), values.oidc);
}

test "bearer_token reads the credentials RFC 6750 writes" {
    const read = [_]struct { []const u8, []const u8 }{
        .{ "Bearer abc", "abc" },
        // RFC 9110 §11.1: the scheme's name is case-insensitive.
        .{ "bearer abc", "abc" },
        .{ "BEARER abc", "abc" },
        // RFC 6750 §2.1: one space or more.
        .{ "Bearer   a.b-c_d~e+f/g==", "a.b-c_d~e+f/g==" },
        .{ "Bearer x", "x" },
    };
    for (read) |case| try testing.expectEqualStrings(case[1], interceptor.bearer_token(case[0]).?);
    const refused = [_][]const u8{ "", "B", "Bearer", "Bearer ", "Bearer    ", "Bearerabc", "Bearer\tabc", "Basic abc", "Bearex abc", " Bearer abc", "Bearer a b", "Bearer abc ", "abc" };
    for (refused) |value| try testing.expectEqual(@as(?[]const u8, null), interceptor.bearer_token(value));
}
