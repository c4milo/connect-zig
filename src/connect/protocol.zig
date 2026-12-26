//! Which protocol and codec a request speaks, read from its method and Content-Type, and the
//! Content-Type each protocol writes (Connect protocol, "Unary-Content-Type" and
//! "Streaming-Content-Type"; PROTOCOL-HTTP2.md, "Content-Type"; PROTOCOL-WEB.md).
const std = @import("std");
const assert = std.debug.assert;
const StreamType = @import("method.zig").StreamType;

pub const Protocol = enum {
    connect,
    grpc,
    grpc_web,
    /// HTTP transcoding, which http.proto calls gRPC transcoding: a call through a method's
    /// `google.api.http` rule (decision 57). Each protocol runs over HTTP, but `http` names such a
    /// call alone. No Content-Type names it. A route that a rule made knows that its request is
    /// transcoded.
    http,
};

/// What a transcoded request speaks: one JSON message, with no envelope (http.proto, "Rules for
/// HTTP mapping").
pub const http: WireFormat = .{ .protocol = .http, .codec = .json, .enveloped = false };

/// How a message is serialized.
pub const Codec = enum {
    proto,
    json,

    pub fn name(codec: Codec) []const u8 {
        return @tagName(codec);
    }

    /// The codec a media type names, in any case (RFC 9110 §8.3.1).
    pub fn from_name(text: []const u8) ?Codec {
        inline for (comptime std.enums.values(Codec)) |codec| {
            if (std.ascii.eqlIgnoreCase(text, @tagName(codec))) return codec;
        }
        return null;
    }
};

/// The protocol, codec, and framing of a call, as its Content-Type gives them.
pub const WireFormat = struct {
    protocol: Protocol,
    codec: Codec,
    /// Whether the body holds envelopes: every protocol's streams, and every gRPC call.
    enveloped: bool,
    /// The method's stream type, which a client's request names and its response is read with:
    /// a unary or client-stream response then carries exactly one message. Null where it is not
    /// known, as on a server's side.
    stream_type: ?StreamType = null,
};

pub const Error = error{
    /// A Content-Type no protocol here reads: the server answers 415 (Connect protocol,
    /// "Unary-Request"; PROTOCOL-HTTP2.md, "Content-Type").
    UnsupportedMediaType,
};

/// Reads the protocol of a POST from its Content-Type. Parameters after ";" are ignored, as are
/// case differences in the type (RFC 9110 §8.3.1).
pub fn of_content_type(value: []const u8) Error!WireFormat {
    const end = std.mem.indexOfScalar(u8, value, ';') orelse value.len;
    const media = std.mem.trim(u8, value[0..end], " \t");
    const application = "application/";
    if (!std.ascii.startsWithIgnoreCase(media, application)) return error.UnsupportedMediaType;
    return of_subtype(media[application.len..]);
}

fn of_subtype(subtype: []const u8) Error!WireFormat {
    // gRPC: "application/grpc" alone means proto (PROTOCOL-HTTP2.md, "Content-Type").
    if (std.ascii.eqlIgnoreCase(subtype, "grpc")) return .{ .protocol = .grpc, .codec = .proto, .enveloped = true };
    if (std.ascii.eqlIgnoreCase(subtype, "grpc-web")) return .{ .protocol = .grpc_web, .codec = .proto, .enveloped = true };
    if (suffixed(subtype, "grpc-web+")) |codec| return .{ .protocol = .grpc_web, .codec = codec, .enveloped = true };
    if (suffixed(subtype, "grpc+")) |codec| return .{ .protocol = .grpc, .codec = codec, .enveloped = true };
    if (suffixed(subtype, "connect+")) |codec| return .{ .protocol = .connect, .codec = codec, .enveloped = true };
    const codec = Codec.from_name(subtype) orelse return error.UnsupportedMediaType;
    return .{ .protocol = .connect, .codec = codec, .enveloped = false };
}

fn suffixed(subtype: []const u8, prefix: []const u8) ?Codec {
    if (!std.ascii.startsWithIgnoreCase(subtype, prefix)) return null;
    return Codec.from_name(subtype[prefix.len..]);
}

/// Whether each `charset` parameter of the Content-Type `value` names UTF-8, which a value with
/// no such parameter does too. RFC 9110 §8.3.1: a parameter's name compares without case, and
/// its value is a token or a quoted string. §8.3.2: a charset's name compares without case. A
/// quoted value with a backslash in it names no charset this reads.
pub fn charsets_are_utf8(value: []const u8) bool {
    var rest = value[std.mem.indexOfScalar(u8, value, ';') orelse return true ..];
    // Bounded: each pass takes one parameter, with the ";" before it.
    for (0..value.len) |_| {
        if (rest.len == 0) return true;
        const parameter = take_parameter(&rest);
        const equals = std.mem.indexOfScalar(u8, parameter, '=') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, parameter[0..equals], " \t"), "charset")) continue;
        const named = std.mem.trim(u8, parameter[equals + 1 ..], " \t");
        const quoted = named.len > 1 and named[0] == '"' and named[named.len - 1] == '"';
        if (!std.ascii.eqlIgnoreCase(if (quoted) named[1 .. named.len - 1] else named, "utf-8")) return false;
    }
    return true;
}

/// Takes the parameter that follows the ";" at the start of `rest`: the octets before the next
/// ";" that is outside a quoted string (RFC 9110 §5.6.4).
fn take_parameter(rest: *[]const u8) []const u8 {
    const text = rest.*;
    assert(text[0] == ';');
    var quoted = false;
    var escaped = false;
    var end = text.len;
    for (text[1..], 1..) |octet, index| {
        if (escaped) {
            escaped = false;
        } else if (quoted and octet == '\\') {
            // RFC 9110 §5.6.4: a backslash in a quoted string quotes the octet after it.
            escaped = true;
        } else if (octet == '"') {
            quoted = !quoted;
        } else if (octet == ';' and !quoted) {
            end = index;
            break;
        }
    }
    rest.* = text[end..];
    return text[1..end];
}

/// The Content-Type a protocol writes for a codec. A switch, not a table: the scan of a table of
/// nine entries cost a small routed gRPC call 34 instructions more (design §8 step 49).
pub fn content_type(wire_format: WireFormat) []const u8 {
    const json = wire_format.codec == .json;
    return switch (wire_format.protocol) {
        .connect => if (wire_format.enveloped)
            (if (json) "application/connect+json" else "application/connect+proto")
        else if (json) "application/json" else "application/proto",
        // gRPC: "application/grpc" alone means proto (PROTOCOL-HTTP2.md, "Content-Type").
        .grpc => if (json) "application/grpc+json" else "application/grpc",
        .grpc_web => if (json) "application/grpc-web+json" else "application/grpc-web+proto",
        // A transcoded body is one JSON message (decision 57).
        .http => "application/json",
    };
}

const testing = std.testing;

test "each protocol's content types are read, with parameters and case ignored" {
    const cases = [_]struct { []const u8, Protocol, Codec, bool }{
        .{ "application/proto", .connect, .proto, false },
        .{ "application/json; charset=utf-8", .connect, .json, false },
        .{ "application/connect+json", .connect, .json, true },
        .{ "application/grpc", .grpc, .proto, true },
        .{ "Application/GRPC+json", .grpc, .json, true },
        .{ "application/grpc-web", .grpc_web, .proto, true },
        .{ "application/grpc-web+proto", .grpc_web, .proto, true },
    };
    for (cases) |case| {
        const wire_format = try of_content_type(case[0]);
        try testing.expectEqual(case[1], wire_format.protocol);
        try testing.expectEqual(case[2], wire_format.codec);
        try testing.expectEqual(case[3], wire_format.enveloped);
    }
    try testing.expectError(error.UnsupportedMediaType, of_content_type("application/grpc-web-text"));
    try testing.expectError(error.UnsupportedMediaType, of_content_type("text/plain"));
    try testing.expectError(error.UnsupportedMediaType, of_content_type("application/xml"));
}

test "each protocol writes the content type it reads, for each codec" {
    const cases = [_]struct { WireFormat, []const u8 }{
        .{ .{ .protocol = .connect, .codec = .proto, .enveloped = false }, "application/proto" },
        .{ .{ .protocol = .connect, .codec = .json, .enveloped = false }, "application/json" },
        .{ .{ .protocol = .connect, .codec = .proto, .enveloped = true }, "application/connect+proto" },
        .{ .{ .protocol = .connect, .codec = .json, .enveloped = true }, "application/connect+json" },
        .{ .{ .protocol = .grpc, .codec = .proto, .enveloped = true }, "application/grpc" },
        .{ .{ .protocol = .grpc, .codec = .json, .enveloped = true }, "application/grpc+json" },
        .{ .{ .protocol = .grpc_web, .codec = .proto, .enveloped = true }, "application/grpc-web+proto" },
        .{ .{ .protocol = .grpc_web, .codec = .json, .enveloped = true }, "application/grpc-web+json" },
    };
    for (cases) |case| {
        try testing.expectEqualStrings(case[1], content_type(case[0]));
        try testing.expectEqual(case[0], try of_content_type(case[1]));
    }
}

test "http writes JSON's content type, which reads as Connect's unary JSON" {
    try testing.expectEqualStrings("application/json", content_type(http));
    // No Content-Type names HTTP transcoding: the route of a rule knows that its request is
    // transcoded.
    try testing.expectEqual(Protocol.connect, (try of_content_type(content_type(http))).protocol);
}

test "RFC 9110 §8.3.1: each charset parameter is read by its name in any case, as a token or a quoted string" {
    const utf8 = [_][]const u8{
        "application/json",
        "application/json;",
        "application/json; charset=utf-8",
        "application/json;CHARSET=UTF-8",
        "application/json; charset=\"utf-8\"",
        "application/json; charset = utf-8 ; foo=bar",
        "application/json; foo=bar; charset=utf-8",
        "application/json; foo; charset=utf-8",
        // A ";" and a quote inside a quoted string end no parameter.
        "application/json; foo=\"a; charset=latin1\"",
        "application/json; foo=\"a\\\"; charset=latin1\"; charset=utf-8",
        // The name is the whole name.
        "application/json; xcharset=latin1",
    };
    for (utf8) |value| try testing.expect(charsets_are_utf8(value));
    const others = [_][]const u8{
        "application/json; charset=iso-8859-1",
        "application/json; foo=bar; charset=iso-8859-1",
        "application/json; charset=utf-8; charset=latin1",
        "application/json; charset=",
        "application/json; charset=utf-80",
        "application/json; charset=\"utf-8",
        "application/json; charset=\"",
        "application/json; foo=\"a\"; charset=latin1",
        "application/json; CHARSET=latin1",
        "application/json; foo; charset=latin1",
        // A quote at one end alone opens no quoted string.
        "application/json; charset=\"utf-8x",
        "application/json; charset=xutf-8\"",
        // A backslash outside a quoted string quotes nothing.
        "application/json; foo=a\\; charset=latin1",
    };
    for (others) |value| try testing.expect(!charsets_are_utf8(value));
}
