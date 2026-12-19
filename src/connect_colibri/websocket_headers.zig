//! The request headers of a call over WebSocket (Connect protocol, "Request Metadata and Allow
//! List"): the handshake's headers but those of the upgrade and of the protocol, and then the
//! client's M message, whose each key replaces the handshake's lines of that name. A handler and
//! an interceptor read the result as they read a POST's headers.
const std = @import("std");
const assert = std.debug.assert;
const connect = @import("connect");
const server = @import("colibri").server;
const http = @import("colibri").http;
const call_file = @import("call.zig");

/// statuscodes.md, RESOURCE_EXHAUSTED: the M message holds more entries than the route keeps.
pub const too_many: connect.RpcError = .{ .code = .resource_exhausted, .message = "request metadata larger than the server keeps" };

/// Copies each header of the handshake but Connection, Upgrade, and those that begin with
/// "Sec-WebSocket-" or "Connect-", with its name in lower case.
pub fn copy(headers: *call_file.RequestHeaders, from: server.Headers) error{HeadersTooLarge}!void {
    headers.count = 0;
    var used: usize = 0;
    var lines = from.iterator();
    // Bounded by the request's header lines.
    for (0..from.len()) |_| {
        const line = lines.next() orelse break;
        // Connect protocol, "Request Metadata and Allow List": these headers are excluded, so a
        // deadline travels in the query alone.
        if (!connect.websocket.metadata.handshake_header_kept(line.name)) continue;
        if (headers.count == headers.entries.len) return error.HeadersTooLarge;
        const len = line.name.len + line.value.len;
        if (len > headers.octets.len - used) return error.HeadersTooLarge;
        // Connect protocol, "Request Metadata and Allow List": header names are lower-cased.
        const name = std.ascii.lowerString(headers.octets[used..][0..line.name.len], line.name);
        const value = headers.octets[used + name.len ..][0..line.value.len];
        @memcpy(value, line.value);
        used += len;
        headers.entries[headers.count] = .{ .name = name, .value = value };
        headers.count += 1;
    }
    assert(headers.count <= headers.entries.len);
}

/// Applies the client's M message. `metadata` holds one entry for each value, and lasts as long
/// as the call: the headers point into it.
pub fn merge(headers: *call_file.RequestHeaders, metadata: []const connect.Header) error{HeadersTooLarge}!void {
    assert(headers.count <= headers.entries.len);
    var kept: usize = 0;
    for (headers.entries[0..headers.count]) |entry| {
        // Connect protocol, "Request Metadata and Allow List": each accepted key in a client's M
        // message replaces any value the handshake carried for that key.
        if (names(metadata, entry.name)) continue;
        headers.entries[kept] = entry;
        kept += 1;
    }
    headers.count = kept;
    if (metadata.len > headers.entries.len - kept) return error.HeadersTooLarge;
    @memcpy(headers.entries[kept..][0..metadata.len], metadata);
    headers.count = kept + metadata.len;
}

/// Whether an entry of `metadata` has the key `name`. Both are in lower case: the protocol
/// refuses another key in an M message, and `copy` lowers each name of the handshake.
fn names(metadata: []const connect.Header, name: []const u8) bool {
    for (metadata) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return true;
    }
    return false;
}

const testing = std.testing;

/// A section the tests fill; it is too large for a test's stack.
threadlocal var test_section: http.FieldSection align(@alignOf(http.FieldSection)) = undefined;

test "Request Metadata and Allow List: the handshake's upgrade and protocol headers are no request headers" {
    test_section.init();
    try test_section.append("Host", "example.test");
    try test_section.append("Upgrade", "websocket");
    try test_section.append("Connection", "Upgrade");
    try test_section.append("Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ==");
    try test_section.append("Sec-WebSocket-Protocol", "connectrpc.1+json");
    try test_section.append("Connect-Timeout-Ms", "1");
    try test_section.append("Authorization", "Bearer Ada");
    try test_section.append("X-Trace", "7");
    var headers: call_file.RequestHeaders = .{};
    try copy(&headers, .init(&test_section.slice()));
    try testing.expectEqual(@as(usize, 3), headers.count);
    // Each name is in lower case, and each value is as it arrived.
    try testing.expectEqualStrings("host", headers.entries[0].name);
    try testing.expectEqualStrings("authorization", headers.entries[1].name);
    try testing.expectEqualStrings("Bearer Ada", headers.entries[1].value);
    try testing.expectEqualStrings("x-trace", headers.entries[2].name);
    try testing.expectEqual(@as(?[]const u8, null), headers.find("connect-timeout-ms"));
    try testing.expectEqual(@as(?[]const u8, null), headers.find("upgrade"));
}

test "Request Metadata and Allow List: the copy refuses more headers, or more octets, than the call keeps" {
    test_section.init();
    for (0..call_file.RequestHeaders.entries_max) |_| try test_section.append("a", "b");
    var headers: call_file.RequestHeaders = .{};
    try copy(&headers, .init(&test_section.slice()));
    // An excluded header takes no entry.
    try test_section.append("upgrade", "websocket");
    try copy(&headers, .init(&test_section.slice()));
    try test_section.append("a", "b");
    try testing.expectError(error.HeadersTooLarge, copy(&headers, .init(&test_section.slice())));
    test_section.init();
    const value = [_]u8{'v'} ** (call_file.RequestHeaders.octets_max / 2);
    try test_section.append("a", &value);
    try copy(&headers, .init(&test_section.slice()));
    try test_section.append("b", &value);
    try testing.expectError(error.HeadersTooLarge, copy(&headers, .init(&test_section.slice())));
}

test "Request Metadata and Allow List: a key of M replaces the handshake's lines of that name" {
    test_section.init();
    try test_section.append("X-Tenant", "from-handshake");
    try test_section.append("Authorization", "Bearer Ada");
    try test_section.append("x-tenant", "again");
    var headers: call_file.RequestHeaders = .{};
    try copy(&headers, .init(&test_section.slice()));
    const metadata = [_]connect.Header{ .{ .name = "x-tenant", .value = "t-1" }, .{ .name = "x-tenant", .value = "t-2" }, .{ .name = "x-new", .value = "n" } };
    try merge(&headers, &metadata);
    try testing.expectEqual(@as(usize, 4), headers.count);
    try testing.expectEqualStrings("authorization", headers.entries[0].name);
    try testing.expectEqualStrings("t-1", headers.entries[1].value);
    try testing.expectEqualStrings("t-2", headers.entries[2].value);
    try testing.expectEqualStrings("n", headers.find("X-New").?);
    // M with no entry changes nothing.
    try merge(&headers, &.{});
    try testing.expectEqual(@as(usize, 4), headers.count);
}

test "Request Metadata and Allow List: M with more entries than the call keeps is refused" {
    var headers: call_file.RequestHeaders = .{};
    headers.entries[0] = .{ .name = "host", .value = "example.test" };
    headers.count = 1;
    const one: connect.Header = .{ .name = "x-a", .value = "1" };
    const fits = [_]connect.Header{one} ** (call_file.RequestHeaders.entries_max - 1);
    try merge(&headers, &fits);
    try testing.expectEqual(call_file.RequestHeaders.entries_max, headers.count);
    headers.count = 1;
    const over = [_]connect.Header{one} ** call_file.RequestHeaders.entries_max;
    try testing.expectError(error.HeadersTooLarge, merge(&headers, &over));
}
