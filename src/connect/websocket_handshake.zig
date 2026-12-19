//! The handshake of Connect over WebSocket (Connect protocol, "WebSocket-Request" and
//! "WebSocket-Response"): the subprotocol that names the codec, the check of the Origin, and the
//! deadline in the query.
//!
//! The handshake is an HTTP/1.1 GET with an upgrade (RFC 6455 §4), which the caller's HTTP
//! library reads and answers. This file reads the values that library passes, and decides: a
//! status with no upgrade, an upgrade, or an upgrade with an error that the server reports in
//! its S message.
const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const timeout = @import("timeout.zig");
const websocket = @import("websocket.zig");
const Codec = @import("protocol.zig").Codec;
const StreamType = @import("method.zig").StreamType;
const RpcError = @import("rpc_error.zig").RpcError;

const fixed = constants.protocol.websocket;
const status = constants.protocol.status;

/// The space and the tab that surround a member of a list (RFC 9110 §5.6.1).
const list_padding = " \t";

/// What separates two tokens of an offer (Connect protocol, "WebSocket-Request").
const offer_separator = ", ";

/// The codecs a server serves over WebSocket, or a client offers.
pub const Codecs = struct {
    proto: bool = true,
    json: bool = true,

    pub fn has(codecs: Codecs, codec: Codec) bool {
        return switch (codec) {
            .proto => codecs.proto,
            .json => codecs.json,
        };
    }
};

/// The subprotocol token of `codec`: "connectrpc.1+proto" or "connectrpc.1+json" (Connect
/// protocol, "WebSocket-Request").
pub fn token(codec: Codec) []const u8 {
    return switch (codec) {
        inline else => |tag| fixed.subprotocol_prefix ++ @tagName(tag),
    };
}

/// The codec a token names, or null. Tokens match case-sensitively (Connect protocol,
/// "WebSocket-Response").
fn codec_of(text: []const u8) ?Codec {
    inline for (comptime std.enums.values(Codec)) |codec| {
        if (std.mem.eql(u8, text, token(codec))) return codec;
    }
    return null;
}

/// The codec of the first token that the client offered and the server serves, or null. `values`
/// holds the value of each Sec-WebSocket-Protocol line, in order: several lines are one list
/// (RFC 6455 §11.3.4). A server echoes `token` of the result.
pub fn select(values: []const []const u8, codecs: Codecs) ?Codec {
    for (values) |value| {
        var members = std.mem.splitScalar(u8, value, ',');
        // Bounded: a value of n bytes holds at most n + 1 members.
        for (0..value.len + 1) |_| {
            const member = std.mem.trim(u8, members.next() orelse break, list_padding);
            // Connect protocol, "WebSocket-Response": a server ignores unrecognized tokens, and
            // selects the first offered token whose codec it supports.
            const codec = codec_of(member) orelse continue;
            if (codecs.has(codec)) return codec;
        }
    }
    return null;
}

/// Writes a client's Sec-WebSocket-Protocol value for `codecs`, the most preferred first.
pub fn offer(codecs: []const Codec, buffer: []u8) error{NoSpaceLeft}![]const u8 {
    // Connect protocol, "WebSocket-Request": a client offers one token or more, and no token
    // twice.
    assert(codecs.len > 0);
    var len: usize = 0;
    for (codecs, 0..) |codec, index| {
        for (codecs[0..index]) |earlier| assert(earlier != codec);
        const separator: []const u8 = if (index == 0) "" else offer_separator;
        const text = token(codec);
        if (separator.len + text.len > buffer.len - len) return error.NoSpaceLeft;
        @memcpy(buffer[len..][0..separator.len], separator);
        @memcpy(buffer[len + separator.len ..][0..text.len], text);
        len += separator.len + text.len;
    }
    return buffer[0..len];
}

/// The codec of the token that a server echoed, or null when the handshake failed: the server
/// echoed no token, or one that the client did not offer (Connect protocol, "WebSocket-Response").
pub fn selected(echoed: ?[]const u8, offered: []const Codec) ?Codec {
    const codec = codec_of(echoed orelse return null) orelse return null;
    for (offered) |candidate| {
        if (candidate == codec) return codec;
    }
    return null;
}

/// Whether a handshake with this Origin passes (Connect protocol, "Origin Validation").
/// `permitted` holds the origins a deployment permits beside its own, as a browser writes
/// them: "https://app.example.com".
pub fn origin_permitted(origin: ?[]const u8, host: ?[]const u8, permitted: []const []const u8) bool {
    // Connect protocol, "Origin Validation": a handshake with no Origin header is not from a
    // browser, and MUST NOT be rejected on origin grounds.
    const value = origin orelse return true;
    for (permitted) |candidate| {
        if (std.ascii.eqlIgnoreCase(candidate, value)) return true;
    }
    // Connect protocol, "Origin Validation": same-origin means the host and port of the Origin,
    // as written, match the Host header case-insensitively. The scheme is not compared, and a
    // default port is not removed. "null" holds no host, so it matches none.
    const scheme_end = std.mem.indexOf(u8, value, fixed.origin_scheme_end) orelse return false;
    const authority = value[scheme_end + fixed.origin_scheme_end.len ..];
    return std.ascii.eqlIgnoreCase(authority, host orelse return false);
}

/// The deadline a handshake's query names (Connect protocol, "Deadlines and Keepalive").
pub const Deadline = union(enum) {
    /// The query holds no `connect-timeout-ms`.
    none,
    /// The server reports `invalid_argument` in its S message.
    invalid,
    /// The value is 0: the server reports `deadline_exceeded` in its S message.
    expired,
    /// The time the whole call may take, in nanoseconds.
    nanos: u64,
};

/// Reads `connect-timeout-ms` from the query of the handshake's target, the text after "?". A
/// server ignores each other parameter.
pub fn deadline_of_query(query: ?[]const u8) Deadline {
    const text = query orelse return .none;
    var found: ?[]const u8 = null;
    var pairs = std.mem.splitScalar(u8, text, '&');
    // Bounded: a query of n bytes holds at most n + 1 pairs.
    for (0..text.len + 1) |_| {
        const value = timeout_value(pairs.next() orelse break) orelse continue;
        // Connect protocol, "Deadlines and Keepalive": the parameter appearing more than once
        // is invalid.
        if (found != null) return .invalid;
        found = value;
    }
    // Connect protocol, "Deadlines and Keepalive": an empty value, a character that is no
    // digit, and more than 10 digits are invalid.
    const nanos = timeout.parse_connect(found orelse return .none) catch return .invalid;
    // Connect protocol, "Deadlines and Keepalive": a value of 0 means the handler is not
    // dispatched.
    return if (nanos == 0) .expired else .{ .nanos = nanos };
}

/// The value of one pair of the query when its name is `connect-timeout-ms`, which Timeout-Query
/// matches as written. A pair with the name and no "=" has the empty value.
fn timeout_value(pair: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, pair, fixed.timeout_query)) return null;
    const rest = pair[fixed.timeout_query.len..];
    if (rest.len == 0) return rest;
    return if (rest[0] == '=') rest[1..] else null;
}

/// What a server reads of a handshake request.
pub const Request = struct {
    /// The value of each Sec-WebSocket-Protocol line, in order.
    protocols: []const []const u8,
    /// The Origin header, or null with none.
    origin: ?[]const u8 = null,
    /// The Host header.
    host: ?[]const u8 = null,
    /// The query of the target, the text after "?", or null with none.
    query: ?[]const u8 = null,
};

/// What a server serves on one procedure.
pub const Options = struct {
    stream_type: StreamType,
    codecs: Codecs = .{},
    /// The origins the deployment permits beside its own (Connect protocol, "Origin
    /// Validation").
    origins: []const []const u8 = &.{},
};

/// A handshake that the server answers with 101.
pub const Accepted = struct {
    /// The codec of the token the server echoes with `token`.
    codec: Codec,
    /// The time the whole call may take, from the moment the server accepts the handshake.
    timeout_ns: ?u64 = null,
    /// An error the server reports in-band (Connect protocol, "Handshake Failures and In-Band
    /// Rejections"): it sends `M[]` and an S message with this error, closes with 1000, and
    /// dispatches no handler.
    rejection: ?RpcError = null,
};

pub const Decision = union(enum) {
    accepted: Accepted,
    /// The HTTP status of a handshake the server refuses with no upgrade, so that a page of
    /// another origin reads no error in-band (Connect protocol, "WebSocket-Response").
    refused: u16,
};

/// Decides a handshake that reached a procedure of `options.stream_type`.
pub fn accept(request: *const Request, options: *const Options) Decision {
    // Connect protocol, "Origin Validation": a server MUST reject a cross-origin handshake
    // with 403 Forbidden unless configured to permit that origin.
    if (!origin_permitted(request.origin, request.host, options.origins)) return .{ .refused = status.forbidden };
    // Connect protocol, "WebSocket-Response": with no Sec-WebSocket-Protocol, or no token the
    // server supports, the server MUST reject the handshake with 400 Bad Request.
    const codec = select(request.protocols, options.codecs) orelse return .{ .refused = status.bad_request };
    return .{ .accepted = .{
        .codec = codec,
        .timeout_ns = switch (deadline_of_query(request.query)) {
            .nanos => |nanos| nanos,
            .none, .invalid, .expired => null,
        },
        .rejection = rejection_of(request, options),
    } };
}

/// The error of a handshake whose connection-level checks passed, or null (Connect protocol,
/// "Handshake Failures and In-Band Rejections").
fn rejection_of(request: *const Request, options: *const Options) ?RpcError {
    // A unary or server-streaming procedure is reported as `unimplemented`.
    if (!websocket.carries(options.stream_type)) {
        return .{ .code = .unimplemented, .message = "websocket carries client-streaming and bidirectional calls alone" };
    }
    return switch (deadline_of_query(request.query)) {
        .none, .nanos => null,
        // An invalid `connect-timeout-ms` is reported as `invalid_argument`.
        .invalid => .{ .code = .invalid_argument, .message = "connect-timeout-ms is not a count of milliseconds in 1 to 10 digits, given once" },
        // A value of 0 is reported as `deadline_exceeded`.
        .expired => .{ .code = .deadline_exceeded, .message = "connect-timeout-ms is 0" },
    };
}

const testing = std.testing;

test "WebSocket-Request: each codec has its token, and a client's offer lists them in order" {
    try testing.expectEqualStrings("connectrpc.1+proto", token(.proto));
    try testing.expectEqualStrings("connectrpc.1+json", token(.json));
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("connectrpc.1+proto, connectrpc.1+json", try offer(&.{ .proto, .json }, &buffer));
    try testing.expectEqualStrings("connectrpc.1+json", try offer(&.{.json}, &buffer));
    try testing.expectError(error.NoSpaceLeft, offer(&.{ .proto, .json }, buffer[0.."connectrpc.1+proto, connectrpc.1+jso".len]));
    try testing.expectError(error.NoSpaceLeft, offer(&.{.json}, buffer[0..0]));
}

test "WebSocket-Response: a server selects the first offered token whose codec it serves" {
    const both: Codecs = .{};
    try testing.expectEqual(Codec.proto, select(&.{"connectrpc.1+proto, connectrpc.1+json"}, both).?);
    try testing.expectEqual(Codec.json, select(&.{"connectrpc.1+json,connectrpc.1+proto"}, both).?);
    try testing.expectEqual(Codec.json, select(&.{"connectrpc.1+proto, connectrpc.1+json"}, .{ .proto = false }).?);
    // Unrecognized tokens are ignored, and several lines are one list (RFC 6455 §11.3.4).
    try testing.expectEqual(Codec.json, select(&.{ "graphql-ws,\tconnectrpc.2+json , connectrpc.1+yaml", "", " connectrpc.1+json" }, both).?);
    try testing.expectEqual(Codec.proto, select(&.{ "connectrpc.1+proto", "connectrpc.1+json" }, both).?);
}

test "WebSocket-Response: no line, no token the server serves, or a token in another case selects none" {
    const both: Codecs = .{};
    try testing.expectEqual(null, select(&.{}, both));
    try testing.expectEqual(null, select(&.{""}, both));
    try testing.expectEqual(null, select(&.{"connectrpc.2+json, graphql-ws"}, both));
    try testing.expectEqual(null, select(&.{ "ConnectRPC.1+json", "connectrpc.1+JSON", "connectrpc.1+json2", "connectrpc.1+" }, both));
    try testing.expectEqual(null, select(&.{"connectrpc.1+json"}, .{ .json = false }));
    try testing.expectEqual(null, select(&.{"connectrpc.1+proto connectrpc.1+json"}, both));
}

test "WebSocket-Response: a client takes the echoed token only when it offered it" {
    try testing.expectEqual(Codec.json, selected("connectrpc.1+json", &.{ .proto, .json }).?);
    try testing.expectEqual(null, selected("connectrpc.1+json", &.{.proto}));
    try testing.expectEqual(null, selected(null, &.{ .proto, .json }));
    for ([_][]const u8{ "", "connectrpc.1+JSON", " connectrpc.1+json", "connectrpc.1+json, connectrpc.1+proto", "graphql-ws" }) |echoed| {
        try testing.expectEqual(null, selected(echoed, &.{ .proto, .json }));
    }
}

test "Origin Validation: no Origin passes, and the same host and port pass in any case" {
    try testing.expect(origin_permitted(null, "demo.example.com", &.{}));
    try testing.expect(origin_permitted(null, null, &.{}));
    try testing.expect(origin_permitted("https://demo.example.com", "demo.example.com", &.{}));
    try testing.expect(origin_permitted("https://Demo.Example.com:8443", "demo.example.COM:8443", &.{}));
    // The scheme is not compared: a proxy that ends TLS forwards "https://" over cleartext.
    try testing.expect(origin_permitted("http://demo.example.com", "demo.example.com", &.{}));
}

test "Origin Validation: another host, another port, a default port and null are refused" {
    const host = "demo.example.com";
    try testing.expect(!origin_permitted("https://attacker.example", host, &.{}));
    try testing.expect(!origin_permitted("https://demo.example.com:8443", host, &.{}));
    try testing.expect(!origin_permitted("https://demo.example.com", "demo.example.com:443", &.{}));
    try testing.expect(!origin_permitted("https://demo.example.com.attacker.example", host, &.{}));
    try testing.expect(!origin_permitted("null", host, &.{}));
    try testing.expect(!origin_permitted("null", "null", &.{}));
    try testing.expect(!origin_permitted("demo.example.com", host, &.{}));
    try testing.expect(!origin_permitted("https://demo.example.com", null, &.{}));
    try testing.expect(!origin_permitted("", host, &.{}));
}

test "Origin Validation: a deployment permits an origin by its whole text" {
    const permitted = [_][]const u8{ "https://app.example.com", "null" };
    try testing.expect(origin_permitted("https://app.example.com", "api.example.com", &permitted));
    try testing.expect(origin_permitted("HTTPS://APP.example.com", "api.example.com", &permitted));
    try testing.expect(origin_permitted("null", "api.example.com", &permitted));
    try testing.expect(!origin_permitted("http://app.example.com", "api.example.com", &permitted));
    try testing.expect(!origin_permitted("https://app.example.com:8443", "api.example.com", &permitted));
}

test "Deadlines and Keepalive: the query's deadline is a count of milliseconds in 1 to 10 digits" {
    const nanos_per_milli = constants.protocol.nanos_per_milli;
    try testing.expectEqual(Deadline.none, deadline_of_query(null));
    try testing.expectEqual(Deadline.none, deadline_of_query(""));
    try testing.expectEqual(Deadline.none, deadline_of_query("a=b&connect-timeout-msx=5&xconnect-timeout-ms=5&Connect-Timeout-Ms=5"));
    try testing.expectEqual(Deadline{ .nanos = 30000 * nanos_per_milli }, deadline_of_query("connect-timeout-ms=30000"));
    try testing.expectEqual(Deadline{ .nanos = 1 * nanos_per_milli }, deadline_of_query("a=b&connect-timeout-ms=1&c"));
    try testing.expectEqual(Deadline{ .nanos = 9999999999 * nanos_per_milli }, deadline_of_query("connect-timeout-ms=9999999999"));
    try testing.expectEqual(Deadline.expired, deadline_of_query("connect-timeout-ms=0"));
    try testing.expectEqual(Deadline.expired, deadline_of_query("x=1&connect-timeout-ms=000"));
}

test "Deadlines and Keepalive: an empty value, a sign, a point, 11 digits and a second value are invalid" {
    for ([_][]const u8{
        "connect-timeout-ms=",                          "connect-timeout-ms",                      "connect-timeout-ms=abc",
        "connect-timeout-ms=-1",                        "connect-timeout-ms=+5",                   "connect-timeout-ms=1.5",
        "connect-timeout-ms=1 ",                        "connect-timeout-ms=10000000000",          "connect-timeout-ms=5&connect-timeout-ms=5",
        "connect-timeout-ms=5&a=b&connect-timeout-ms=", "connect-timeout-ms&connect-timeout-ms=5",
    }) |query| {
        try testing.expectEqual(Deadline.invalid, deadline_of_query(query));
    }
}

fn accept_test(request: Request, options: Options) Decision {
    return accept(&request, &options);
}

test "WebSocket-Response: an origin and a subprotocol that pass give the upgrade and its codec" {
    const offered = [_][]const u8{"connectrpc.1+proto, connectrpc.1+json"};
    const plain = accept_test(.{ .protocols = &offered, .origin = "https://a.example", .host = "a.example", .query = "connect-timeout-ms=250" }, .{ .stream_type = .bidi_stream }).accepted;
    try testing.expectEqual(Codec.proto, plain.codec);
    try testing.expectEqual(250 * constants.protocol.nanos_per_milli, plain.timeout_ns.?);
    try testing.expectEqual(null, plain.rejection);
    const json_only = accept_test(.{ .protocols = &offered }, .{ .stream_type = .client_stream, .codecs = .{ .proto = false } }).accepted;
    try testing.expectEqual(Codec.json, json_only.codec);
    try testing.expectEqual(null, json_only.timeout_ns);
    try testing.expectEqual(null, json_only.rejection);
}

test "WebSocket-Response: a cross-origin handshake gets 403 and an unserved subprotocol 400, with no upgrade" {
    const offered = [_][]const u8{"connectrpc.1+json"};
    const forbidden = constants.protocol.status.forbidden;
    const bad_request = constants.protocol.status.bad_request;
    try testing.expectEqual(forbidden, accept_test(.{ .protocols = &offered, .origin = "https://attacker.example", .host = "a.example" }, .{ .stream_type = .bidi_stream }).refused);
    // The origin is judged before the procedure and before the subprotocol.
    try testing.expectEqual(forbidden, accept_test(.{ .protocols = &offered, .origin = "null", .host = "a.example" }, .{ .stream_type = .unary }).refused);
    try testing.expectEqual(forbidden, accept_test(.{ .protocols = &.{}, .origin = "null", .host = "a.example" }, .{ .stream_type = .bidi_stream }).refused);
    try testing.expectEqual(bad_request, accept_test(.{ .protocols = &.{} }, .{ .stream_type = .bidi_stream }).refused);
    try testing.expectEqual(bad_request, accept_test(.{ .protocols = &.{"connectrpc.2+json"} }, .{ .stream_type = .bidi_stream }).refused);
    const permitted = [_][]const u8{"https://app.example"};
    const allowed = accept_test(.{ .protocols = &offered, .origin = "https://app.example", .host = "a.example" }, .{ .stream_type = .bidi_stream, .origins = &permitted });
    try testing.expectEqual(Codec.json, allowed.accepted.codec);
}

test "Handshake Failures and In-Band Rejections: the upgrade completes, and S carries the error" {
    const offered = [_][]const u8{"connectrpc.1+json"};
    for ([_]StreamType{ .unary, .server_stream }) |stream_type| {
        const accepted = accept_test(.{ .protocols = &offered, .query = "connect-timeout-ms=0" }, .{ .stream_type = stream_type }).accepted;
        try testing.expectEqual(.unimplemented, accepted.rejection.?.code);
        try testing.expectEqual(Codec.json, accepted.codec);
    }
    const invalid = accept_test(.{ .protocols = &offered, .query = "connect-timeout-ms=1.5" }, .{ .stream_type = .client_stream }).accepted;
    try testing.expectEqual(.invalid_argument, invalid.rejection.?.code);
    try testing.expectEqual(null, invalid.timeout_ns);
    const expired = accept_test(.{ .protocols = &offered, .query = "connect-timeout-ms=0" }, .{ .stream_type = .bidi_stream }).accepted;
    try testing.expectEqual(.deadline_exceeded, expired.rejection.?.code);
    try testing.expectEqual(null, expired.timeout_ns);
}
