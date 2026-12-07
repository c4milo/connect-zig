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
pub const http: Speaks = .{ .protocol = .http, .codec = .json, .enveloped = false };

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

/// What a request's head says about the protocol it speaks.
pub const Speaks = struct {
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
pub fn of_content_type(value: []const u8) Error!Speaks {
    const end = std.mem.indexOfScalar(u8, value, ';') orelse value.len;
    const media = std.mem.trim(u8, value[0..end], " \t");
    const application = "application/";
    if (!std.ascii.startsWithIgnoreCase(media, application)) return error.UnsupportedMediaType;
    return of_subtype(media[application.len..]);
}

fn of_subtype(subtype: []const u8) Error!Speaks {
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

/// The Content-Type a protocol writes for a codec. A switch, not a table: the scan of a table of
/// nine entries cost a small routed gRPC call 34 instructions more (design §8 step 49).
pub fn content_type(speaks: Speaks) []const u8 {
    const json = speaks.codec == .json;
    return switch (speaks.protocol) {
        .connect => if (speaks.enveloped)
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
        const speaks = try of_content_type(case[0]);
        try testing.expectEqual(case[1], speaks.protocol);
        try testing.expectEqual(case[2], speaks.codec);
        try testing.expectEqual(case[3], speaks.enveloped);
    }
    try testing.expectError(error.UnsupportedMediaType, of_content_type("application/grpc-web-text"));
    try testing.expectError(error.UnsupportedMediaType, of_content_type("text/plain"));
    try testing.expectError(error.UnsupportedMediaType, of_content_type("application/xml"));
}

test "each protocol writes the content type it reads, for each codec" {
    const cases = [_]struct { Speaks, []const u8 }{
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
