//! The rules of a metadata key and of its values in an M message, and the names a peer may not
//! send (Connect protocol, "WebSocket-Metadata", "Request Metadata and Allow List" and "Response
//! Metadata").
const std = @import("std");
const constants = @import("constants.zig");
const Header = @import("rpc_error.zig").Header;

/// The prefix of the names the protocol controls (Connect protocol, "Response Metadata").
const protocol_prefix = "connect-";

/// The names a client's M never holds: the Fetch standard's forbidden request-header names, and
/// the names the protocol controls (Connect protocol, "Request Metadata and Allow List").
const reserved_names = [_][]const u8{
    "accept-charset",                "accept-encoding",        "access-control-request-headers",
    "access-control-request-method", "connection",             "content-length",
    "cookie",                        "cookie2",                "date",
    "dnt",                           "expect",                 "host",
    "keep-alive",                    "origin",                 "referer",
    "set-cookie",                    "te",                     "trailer",
    "transfer-encoding",             "upgrade",                "via",
    "x-http-method",                 "x-http-method-override", "x-method-override",
    "content-type",                  "content-encoding",
};

/// The prefixes of the names a client's M never holds.
const reserved_prefixes = [_][]const u8{ "proxy-", "sec-", protocol_prefix };

/// The headers of the handshake request that are no part of the call's request headers, and
/// the prefixes of such headers (Connect protocol, "Request Metadata and Allow List").
const handshake_names = [_][]const u8{ "connection", "upgrade" };
const handshake_prefixes = [_][]const u8{ "sec-websocket-", protocol_prefix };

/// WS-Metadata-Key: one byte or more of a lower-case HTTP token (RFC 9110 §5.6.2).
pub fn valid_key(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |octet| {
        if (!is_key_octet(octet)) return false;
    }
    return true;
}

/// WS-Metadata-Key: %x21 / %x23-27 / %x2A-2B / %x2D-2E / %x30-39 / %x5E-7A / %x7C / %x7E.
pub fn is_key_octet(octet: u8) bool {
    return switch (octet) {
        '!', '#'...'\'', '*', '+', '-', '.', '0'...'9', '^'...'z', '|', '~' => true,
        else => false,
    };
}

/// WS-Metadata-Value: *(%x09 / %x20-7E). The empty value is valid.
pub fn valid_value(value: []const u8) bool {
    for (value) |octet| {
        if (octet != '\t' and !std.ascii.isPrint(octet)) return false;
    }
    return true;
}

/// Whether the values of `key` are base64 (Connect protocol, "WebSocket-Metadata").
pub fn is_binary(key: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(key, constants.protocol.websocket.binary_suffix);
}

/// Whether a client's M never holds `key` (Connect protocol, "Request Metadata and Allow
/// List"), whatever the allow list names.
pub fn reserved(key: []const u8) bool {
    for (reserved_prefixes) |prefix| {
        if (std.ascii.startsWithIgnoreCase(key, prefix)) return true;
    }
    for (reserved_names) |name| {
        if (std.ascii.eqlIgnoreCase(key, name)) return true;
    }
    return false;
}

/// Whether `key` begins with "connect-", which a server sends in no M and no S (Connect
/// protocol, "Response Metadata").
pub fn is_protocol_key(key: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(key, protocol_prefix);
}

/// Whether a header of the handshake request is one of the call's request headers (Connect
/// protocol, "Request Metadata and Allow List"): each one but Connection, Upgrade, and those
/// that begin with "Sec-WebSocket-" or "Connect-".
pub fn handshake_header_kept(name: []const u8) bool {
    for (handshake_prefixes) |prefix| {
        if (std.ascii.startsWithIgnoreCase(name, prefix)) return false;
    }
    for (handshake_names) |excluded| {
        if (std.ascii.eqlIgnoreCase(name, excluded)) return false;
    }
    return true;
}

/// A key of a client's M that the server refuses, which is a protocol error.
pub const Refusal = struct {
    key: []const u8,
    reason: Reason,

    pub const Reason = enum { reserved, not_allowed };

    /// The error's message, which names the key and says why (Connect protocol, "Request
    /// Metadata and Allow List"). A buffer too short for the key gives the reason alone.
    pub fn describe(refusal: Refusal, buffer: []u8) []const u8 {
        const reason = switch (refusal.reason) {
            .reserved => "is a reserved name",
            .not_allowed => "is not on the allow list",
        };
        return std.fmt.bufPrint(buffer, "metadata key \"{s}\" {s}", .{ refusal.key, reason }) catch switch (refusal.reason) {
            .reserved => "a metadata key is a reserved name",
            .not_allowed => "a metadata key is not on the allow list",
        };
    }
};

/// The first key of a client's M that a server with the allow list `allowed` refuses, or null
/// when it accepts each one. The allow list holds header names, compared in any case.
pub fn check_request(metadata: []const Header, allowed: []const []const u8) ?Refusal {
    for (metadata) |header| {
        // Connect protocol, "Request Metadata and Allow List": a reserved name is rejected even
        // if the allow list names it.
        if (reserved(header.name)) return .{ .key = header.name, .reason = .reserved };
        // Connect protocol, "Request Metadata and Allow List": a key not on the allow list is a
        // protocol error.
        if (!listed(allowed, header.name)) return .{ .key = header.name, .reason = .not_allowed };
    }
    return null;
}

fn listed(allowed: []const []const u8, key: []const u8) bool {
    for (allowed) |name| {
        if (std.ascii.eqlIgnoreCase(name, key)) return true;
    }
    return false;
}

const testing = std.testing;

test "Request Metadata and Allow List: a reserved name is refused, whatever the allow list holds" {
    const names = [_][]const u8{
        "accept-charset", "accept-encoding",    "access-control-request-headers", "access-control-request-method",
        "connection",     "content-length",     "cookie",                         "cookie2",
        "date",           "dnt",                "expect",                         "host",
        "keep-alive",     "origin",             "referer",                        "set-cookie",
        "te",             "trailer",            "transfer-encoding",              "upgrade",
        "via",            "x-http-method",      "x-http-method-override",         "x-method-override",
        "content-type",   "content-encoding",   "proxy-authorization",            "sec-websocket-protocol",
        "sec-fetch-mode", "connect-timeout-ms", "connect-protocol-version",       "Connect-Anything",
        "COOKIE",         "Proxy-",
    };
    for (names) |name| {
        try testing.expect(reserved(name));
        const refusal = check_request(&.{.{ .name = name, .value = "v" }}, &.{name}).?;
        try testing.expectEqual(Refusal.Reason.reserved, refusal.reason);
    }
    for ([_][]const u8{ "forwarded", "x-forwarded-host", "x-real-ip", "authorization", "second", "connected", "x-cookie", "tea" }) |name| {
        try testing.expect(!reserved(name));
    }
}

test "Request Metadata and Allow List: a key is accepted only from the allow list, and the error names it" {
    const allowed = [_][]const u8{ "acme-tenant", "X-Test-Bin" };
    const accepted = [_]Header{ .{ .name = "acme-tenant", .value = "a" }, .{ .name = "x-test-bin", .value = "b" } };
    try testing.expectEqual(null, check_request(&accepted, &allowed));
    try testing.expectEqual(null, check_request(&.{}, &.{}));
    const refused = [_]Header{ .{ .name = "acme-tenant", .value = "a" }, .{ .name = "x-other", .value = "b" } };
    const refusal = check_request(&refused, &allowed).?;
    try testing.expectEqualStrings("x-other", refusal.key);
    try testing.expectEqual(Refusal.Reason.not_allowed, refusal.reason);
    // The allow list is empty by default, so each key is refused.
    try testing.expectEqual(Refusal.Reason.not_allowed, check_request(accepted[0..1], &.{}).?.reason);
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("metadata key \"x-other\" is not on the allow list", refusal.describe(&buffer));
    try testing.expectEqualStrings("a metadata key is not on the allow list", refusal.describe(buffer[0..8]));
    const reserved_refusal: Refusal = .{ .key = "cookie", .reason = .reserved };
    try testing.expectEqualStrings("metadata key \"cookie\" is a reserved name", reserved_refusal.describe(&buffer));
    try testing.expectEqualStrings("a metadata key is a reserved name", reserved_refusal.describe(buffer[0..8]));
}

test "Request Metadata and Allow List: the handshake's own headers are no request headers" {
    for ([_][]const u8{ "Connection", "upgrade", "Sec-WebSocket-Key", "sec-websocket-protocol", "Connect-Timeout-Ms", "connect-protocol-version" }) |name| {
        try testing.expect(!handshake_header_kept(name));
    }
    for ([_][]const u8{ "host", "origin", "cookie", "authorization", "x-from-handshake", "sec-fetch-mode", "user-agent", "upgrade-insecure-requests" }) |name| {
        try testing.expect(handshake_header_kept(name));
    }
}

test "Response Metadata: a key that begins with connect- is the protocol's, in any case" {
    try testing.expect(is_protocol_key("connect-foo") and is_protocol_key("Connect-Timeout-Ms"));
    try testing.expect(!is_protocol_key("connected") and !is_protocol_key("x-connect-foo"));
    try testing.expect(is_binary("x-test-bin") and is_binary("X-Test-BIN") and !is_binary("x-test-binary"));
}
