//! What a server reads from a request's head before it reads the body: the protocol, the
//! codec, the codings of the request and of the response, the timeout and, for a GET, the query
//! (Connect protocol, "Unary-Request", "Unary-Get-Request" and "Streaming-Request";
//! PROTOCOL-HTTP2.md, "Requests"; PROTOCOL-WEB.md).
const std = @import("std");
const assert = std.debug.assert;
const platform = @import("stdx").platform;
const proto = @import("protobuf");
const protocol = @import("protocol.zig");
const compression = @import("compression.zig");
const method = @import("method.zig");
const timeout = @import("timeout.zig");
const get = @import("get.zig");
const rpc_error = @import("rpc_error.zig");
const constants = @import("constants.zig");
const status = constants.protocol.status;
const WireFormat = protocol.WireFormat;
const Coding = compression.Coding;
const RpcError = rpc_error.RpcError;

/// Finds a request header's value by name, case-insensitively, through the HTTP library's own
/// lookup.
pub const Lookup = struct {
    context: *const anyopaque,
    find_fn: *const fn (context: *const anyopaque, name: []const u8) ?[]const u8,

    pub fn find(lookup: Lookup, name: []const u8) ?[]const u8 {
        return lookup.find_fn(lookup.context, name);
    }
};

/// A transcoded request as its route read it: the rule that matched, and the fields outside the
/// body (http.proto, "Rules for HTTP mapping"; decision 57). The route keeps it for the call:
/// `Messages.next_http` reads the request's message with it, and the reply's `prepare_http` and
/// `write_direct_http` take its rule. `Accepted` holds none of it, so a call of another protocol
/// carries nothing of HTTP transcoding.
pub const HttpRequest = struct {
    /// The rule of the method that the request's HTTP method and path matched.
    rule: *const method.HttpRule,
    /// Each field the path and the query name, at most `protobuf`'s `limits.http_fields_max`.
    /// `connect.http.read_query` reads the query's.
    fields: []const proto.FieldText = &.{},
    /// The request's Content-Type, or "" when it has none, when the rule's body is a
    /// `google.api.HttpBody`. That body is raw, and its `content_type` takes the value
    /// (httpbody.proto; decision 57 as amended on 2026-12-08). Null when the body is JSON, or
    /// when the rule has none. The route sets it, since it knows the method's types.
    raw_content_type: ?[]const u8 = null,
};

pub const Accepted = struct {
    wire_format: WireFormat,
    request_coding: Coding,
    response_coding: Coding,
    /// The timeout the client asked for, in nanoseconds.
    timeout_ns: ?u64,
    /// The query of a unary GET.
    query: ?get.Query = null,
    /// The program's CPU features, from the `Options` that accepted the request. The call's
    /// `Messages` and `Reply` decode, encode and code with them.
    cpu_features: platform.CpuFeatures,
};

/// A request the server answers without calling the handler.
pub const Refused = struct {
    /// The HTTP status. A refusal of the media type or the method has no body (Connect
    /// protocol, "Unary-Request": a server answers 415 with no Connect error).
    http_status: u16,
    /// The error, in the protocol the request speaks, when the protocol is known.
    failure: ?RpcError = null,
    wire_format: ?WireFormat = null,
    /// The program's CPU features, from the `Options` that refused the request. The reply that
    /// carries the error writes it with them.
    cpu_features: platform.CpuFeatures,
};

pub const Decision = union(enum) {
    accepted: Accepted,
    refused: Refused,
};

pub const Options = struct {
    stream_type: method.StreamType,
    idempotency: method.Idempotency = .unknown,
    /// What the server decompresses.
    decoders: compression.Decoders = .{},
    /// The encoders the server compresses responses with, which name the codings it can choose.
    encoders: compression.Encoders = .{},
    /// The CPU features the server reads and writes each message with: the program's, which it
    /// detects once, as it starts, with stdx's `platform.CpuFeatures.detect` (decision 10 as
    /// amended).
    cpu_features: platform.CpuFeatures,
};

/// Reads the head of a request for a method of `options.stream_type`.
pub fn accept(http_method: []const u8, query: ?[]const u8, headers: Lookup, options: *const Options) Decision {
    if (std.mem.eql(u8, http_method, "GET")) return accept_get(query orelse "", headers, options);
    // Connect protocol, "Unary-Request": a request is a POST, or a GET of a NO_SIDE_EFFECTS method.
    if (!std.mem.eql(u8, http_method, "POST")) return refuse_status(status.method_not_allowed, options);
    const content_type = headers.find("content-type") orelse return refuse_status(status.unsupported_media_type, options);
    const wire_format = protocol.of_content_type(content_type) catch return refuse_status(status.unsupported_media_type, options);
    // Connect protocol: a unary method takes a unary content type, and a stream an enveloped one.
    if (wire_format.protocol == .connect and wire_format.enveloped != options.stream_type.enveloped()) {
        return refuse_status(status.unsupported_media_type, options);
    }
    // Connect protocol, "Unary-Request" and "Streaming-Request": with the JSON codec, a charset
    // parameter other than utf-8 gets 415. The parameter is ignored for each other codec.
    if (wire_format.protocol == .connect and wire_format.codec == .json and !protocol.charsets_are_utf8(content_type)) {
        return refuse_status(status.unsupported_media_type, options);
    }
    return accept_post(wire_format, headers, options);
}

/// Reads the head of a transcoded request that a route matched to `transcoded.rule` (decision 57).
/// The route chose the method, so the head names no protocol: the request is transcoded. Its body
/// is JSON, or raw when `transcoded.raw_content_type` is set, in the coding `Content-Encoding`
/// names. `Accept-Encoding` names the codings of the response (RFC 9110 §8.4 and §12.5.3). A
/// transcoded request names no timeout. The route then reads the message with
/// `Messages.next_http`, and answers with the reply's `prepare_http`.
pub fn accept_http(headers: Lookup, transcoded: *const HttpRequest, options: *const Options) Decision {
    // Decision 57: a transcoded call is unary.
    assert(options.stream_type == .unary);
    assert(transcoded.fields.len <= proto.constants.limits.http_fields_max);
    // http.proto, HttpRule.body: a rule with no body takes a request with none, so only a rule
    // with one requires the body's type. "Rules for HTTP mapping": the body is JSON. httpbody.proto:
    // a raw body takes each content type. The JSON test goes first, so a JSON request never reads
    // `raw_content_type`.
    if (transcoded.rule.body.len != 0 and !names_json(headers.find("content-type")) and transcoded.raw_content_type == null) return refuse_status(status.unsupported_media_type, options);
    const request_coding = coding_of(headers.find("content-encoding")) orelse return refuse(protocol.http, .unimplemented, "unknown request compression", options);
    if (!options.decoders.accepts(request_coding)) return refuse(protocol.http, .unimplemented, "unsupported request compression", options);
    const response_coding = compression.choose(headers.find("accept-encoding") orelse "", &options.encoders);
    return .{ .accepted = .{ .wire_format = protocol.http, .request_coding = request_coding, .response_coding = response_coding, .timeout_ns = null, .cpu_features = options.cpu_features } };
}

/// Whether a Content-Type names JSON, with any parameters and in any case (RFC 9110 §8.3.1).
fn names_json(content_type: ?[]const u8) bool {
    const wire_format = protocol.of_content_type(content_type orelse return false) catch return false;
    // Only "application/json" names JSON with no envelope: Connect's unary type.
    return wire_format.codec == .json and !wire_format.enveloped;
}

const Names = struct { encoding: []const u8, accept: []const u8, timeout: []const u8 };

fn names_of(wire_format: WireFormat) Names {
    return switch (wire_format.protocol) {
        // Connect protocol: a unary request names its coding in Content-Encoding, and a stream in
        // Connect-Content-Encoding.
        .connect => if (wire_format.enveloped)
            .{ .encoding = "connect-content-encoding", .accept = "connect-accept-encoding", .timeout = "connect-timeout-ms" }
        else
            .{ .encoding = "content-encoding", .accept = "accept-encoding", .timeout = "connect-timeout-ms" },
        .grpc, .grpc_web => .{ .encoding = "grpc-encoding", .accept = "grpc-accept-encoding", .timeout = "grpc-timeout" },
        // No Content-Type names HTTP transcoding, so no POST that `accept` reads is transcoded.
        .http => unreachable,
    };
}

fn accept_post(wire_format: WireFormat, headers: Lookup, options: *const Options) Decision {
    const names = names_of(wire_format);
    if (wire_format.protocol == .connect and !wire_format.enveloped) {
        if (headers.find("connect-protocol-version")) |version| {
            // Connect protocol, "Unary-Request": the only version is 1.
            if (!std.mem.eql(u8, version, constants.protocol.connect_protocol_version)) {
                return refuse(wire_format, .invalid_argument, "connect-protocol-version must be 1", options);
            }
        }
    }
    const request_coding = coding_of(headers.find(names.encoding)) orelse return refuse(wire_format, .unimplemented, "unknown request compression", options);
    if (!options.decoders.accepts(request_coding)) return refuse(wire_format, .unimplemented, "unsupported request compression", options);
    const timeout_ns = read_timeout(wire_format, headers.find(names.timeout)) catch return refuse(wire_format, .invalid_argument, "malformed timeout", options);
    if (wire_format.protocol == .connect and timeout_ns == 0) return refuse_expired(wire_format, options);
    const response_coding = compression.choose(headers.find(names.accept) orelse "", &options.encoders);
    return .{ .accepted = .{ .wire_format = wire_format, .request_coding = request_coding, .response_coding = response_coding, .timeout_ns = timeout_ns, .cpu_features = options.cpu_features } };
}

fn accept_get(query: []const u8, headers: Lookup, options: *const Options) Decision {
    // Connect protocol, "Unary-Get-Request": only methods with no side effects take a GET.
    if (options.stream_type != .unary or options.idempotency != .no_side_effects) return refuse_status(status.method_not_allowed, options);
    const read = get.read_query(query) catch return refuse_status(status.bad_request, options);
    const wire_format: WireFormat = .{ .protocol = .connect, .codec = read.codec, .enveloped = false };
    if (!options.decoders.accepts(read.coding)) return refuse(wire_format, .unimplemented, "unsupported request compression", options);
    const timeout_ns = read_timeout(wire_format, headers.find("connect-timeout-ms")) catch return refuse(wire_format, .invalid_argument, "malformed timeout", options);
    if (timeout_ns == 0) return refuse_expired(wire_format, options);
    const response_coding = compression.choose(headers.find("accept-encoding") orelse "", &options.encoders);
    return .{ .accepted = .{ .wire_format = wire_format, .request_coding = read.coding, .response_coding = response_coding, .timeout_ns = timeout_ns, .query = read, .cpu_features = options.cpu_features } };
}

fn coding_of(value: ?[]const u8) ?Coding {
    return Coding.from_name(value orelse return .identity);
}

fn read_timeout(wire_format: WireFormat, value: ?[]const u8) timeout.Error!?u64 {
    const text = value orelse return null;
    return switch (wire_format.protocol) {
        .connect => try timeout.parse_connect(text),
        .grpc, .grpc_web => try timeout.parse_grpc(text),
        // `accept_http` reads a transcoded head, which names no timeout (decision 57).
        .http => unreachable,
    };
}

/// Connect protocol, "Unary-Request", "Unary-Get-Request" and "Streaming-Request": with a
/// timeout of zero the handler is not run, and the server returns `deadline_exceeded`.
fn refuse_expired(wire_format: WireFormat, options: *const Options) Decision {
    return refuse(wire_format, .deadline_exceeded, "the timeout is zero", options);
}

/// A refusal with no body, in no protocol.
fn refuse_status(http_status: u16, options: *const Options) Decision {
    return .{ .refused = .{ .http_status = http_status, .cpu_features = options.cpu_features } };
}

fn refuse(wire_format: WireFormat, code: @import("code.zig").Code, message: []const u8, options: *const Options) Decision {
    assert(code != .ok);
    const http_status: u16 = switch (wire_format.protocol) {
        // google/rpc/code.proto names each code's HTTP status, which is the Connect protocol's.
        .connect, .http => code.http_status(),
        .grpc, .grpc_web => status.ok,
    };
    return .{ .refused = .{ .http_status = http_status, .failure = .{ .code = code, .message = message }, .wire_format = wire_format, .cpu_features = options.cpu_features } };
}

const testing = std.testing;
const test_cpu_features = @import("codec_test_support.zig").cpu_features;

const TestHeaders = struct {
    entries: []const rpc_error.Header,

    fn find(context: *const anyopaque, name: []const u8) ?[]const u8 {
        const self: *const TestHeaders = @ptrCast(@alignCast(context));
        return rpc_error.find_header(self.entries, name);
    }

    fn lookup(self: *const TestHeaders) Lookup {
        return .{ .context = self, .find_fn = find };
    }
};

test "a Connect unary POST is accepted with its codings and timeout" {
    const headers: TestHeaders = .{ .entries = &.{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Accept-Encoding", .value = "gzip" },
        .{ .name = "Connect-Timeout-Ms", .value = "250" },
    } };
    var encoder: compression.GzipEncoder = undefined;
    const decision = accept("POST", null, headers.lookup(), &.{ .stream_type = .unary, .encoders = .{ .gzip = &encoder }, .cpu_features = program_features });
    const accepted = decision.accepted;
    try testing.expectEqual(protocol.Codec.json, accepted.wire_format.codec);
    try testing.expectEqual(Coding.gzip, accepted.response_coding);
    try testing.expectEqual(@as(?u64, 250_000_000), accepted.timeout_ns);
    // The accepted request carries the server's CPU features, which its messages and reply read.
    try testing.expectEqual(program_features, accepted.cpu_features);
}

/// CPU features that differ from the tests' own and from none, as a program's may.
const program_features: platform.CpuFeatures = .{ .ssse3 = true, .bmi2 = true };

test "a stream with a unary content type, an unknown type and a GET of a mutation are refused" {
    const unary_type: TestHeaders = .{ .entries = &.{.{ .name = "content-type", .value = "application/proto" }} };
    const mismatched = accept("POST", null, unary_type.lookup(), &.{ .stream_type = .server_stream, .cpu_features = program_features }).refused;
    try testing.expectEqual(@as(u16, 415), mismatched.http_status);
    try testing.expectEqual(program_features, mismatched.cpu_features);
    const unknown: TestHeaders = .{ .entries = &.{.{ .name = "content-type", .value = "text/html" }} };
    try testing.expectEqual(@as(u16, 415), accept("POST", null, unknown.lookup(), &.{ .stream_type = .unary, .cpu_features = test_cpu_features }).refused.http_status);
    try testing.expectEqual(@as(u16, 405), accept("GET", "encoding=proto&message=", unary_type.lookup(), &.{ .stream_type = .unary, .cpu_features = test_cpu_features }).refused.http_status);
    try testing.expectEqual(@as(u16, 405), accept("PUT", null, unary_type.lookup(), &.{ .stream_type = .unary, .cpu_features = test_cpu_features }).refused.http_status);
}

test "an unsupported coding is unimplemented, in the request's own protocol" {
    const headers: TestHeaders = .{ .entries = &.{
        .{ .name = "content-type", .value = "application/grpc" },
        .{ .name = "grpc-encoding", .value = "snappy" },
    } };
    const refused = accept("POST", null, headers.lookup(), &.{ .stream_type = .unary, .cpu_features = program_features }).refused;
    // A refusal carries the server's CPU features, which the reply of its error writes with.
    try testing.expectEqual(program_features, refused.cpu_features);
    try testing.expectEqual(@as(u16, 200), refused.http_status);
    try testing.expectEqual(@import("code.zig").Code.unimplemented, refused.failure.?.code);
    const gzipped: TestHeaders = .{ .entries = &.{
        .{ .name = "content-type", .value = "application/proto" },
        .{ .name = "content-encoding", .value = "gzip" },
    } };
    try testing.expectEqual(@as(u16, 501), accept("POST", null, gzipped.lookup(), &.{ .stream_type = .unary, .cpu_features = test_cpu_features }).refused.http_status);
}

test "a GET of a method with no side effects is accepted with its query" {
    const headers: TestHeaders = .{ .entries = &.{} };
    const decision = accept("GET", "encoding=json&message=e30", headers.lookup(), &.{ .stream_type = .unary, .idempotency = .no_side_effects, .cpu_features = test_cpu_features });
    try testing.expectEqual(protocol.Codec.json, decision.accepted.query.?.codec);
    try testing.expectEqual(Coding.identity, decision.accepted.response_coding);
    // Connect protocol, "Unary-Get-Request": Accept-Encoding names the response's codings, as it
    // does for a POST.
    const accepting: TestHeaders = .{ .entries = &.{.{ .name = "accept-encoding", .value = "gzip" }} };
    var encoder: compression.GzipEncoder = undefined;
    const options: Options = .{ .stream_type = .unary, .idempotency = .no_side_effects, .encoders = .{ .gzip = &encoder }, .cpu_features = program_features };
    const accepted = accept("GET", "encoding=json&message=e30", accepting.lookup(), &options).accepted;
    try testing.expectEqual(Coding.gzip, accepted.response_coding);
    try testing.expectEqual(program_features, accepted.cpu_features);
}

test "Connect protocol, \"Unary-Request\": a timeout of zero is deadline_exceeded, on a POST, a stream and a GET" {
    const code_file = @import("code.zig");
    const unary: TestHeaders = .{ .entries = &.{ .{ .name = "content-type", .value = "application/proto" }, .{ .name = "connect-timeout-ms", .value = "0" } } };
    const refused = accept("POST", null, unary.lookup(), &.{ .stream_type = .unary, .cpu_features = test_cpu_features }).refused;
    try testing.expectEqual(code_file.Code.deadline_exceeded, refused.failure.?.code);
    // google/rpc/code.proto: DEADLINE_EXCEEDED is 504 Gateway Timeout.
    try testing.expectEqual(@as(u16, 504), refused.http_status);
    const stream: TestHeaders = .{ .entries = &.{ .{ .name = "content-type", .value = "application/connect+proto" }, .{ .name = "connect-timeout-ms", .value = "0" } } };
    try testing.expectEqual(code_file.Code.deadline_exceeded, accept("POST", null, stream.lookup(), &.{ .stream_type = .server_stream, .cpu_features = test_cpu_features }).refused.failure.?.code);
    const get_headers: TestHeaders = .{ .entries = &.{.{ .name = "connect-timeout-ms", .value = "0" }} };
    const get_options: Options = .{ .stream_type = .unary, .idempotency = .no_side_effects, .cpu_features = test_cpu_features };
    try testing.expectEqual(code_file.Code.deadline_exceeded, accept("GET", "encoding=json&message=e30", get_headers.lookup(), &get_options).refused.failure.?.code);
    // The least timeout above zero is accepted, and so is a request that names none.
    const one: TestHeaders = .{ .entries = &.{ .{ .name = "content-type", .value = "application/proto" }, .{ .name = "connect-timeout-ms", .value = "1" } } };
    try testing.expectEqual(@as(?u64, 1_000_000), accept("POST", null, one.lookup(), &.{ .stream_type = .unary, .cpu_features = test_cpu_features }).accepted.timeout_ns);
    const none: TestHeaders = .{ .entries = &.{.{ .name = "content-type", .value = "application/proto" }} };
    try testing.expectEqual(@as(?u64, null), accept("POST", null, none.lookup(), &.{ .stream_type = .unary, .cpu_features = test_cpu_features }).accepted.timeout_ns);
}

test "gRPC names no rule for a timeout of zero, so the request is accepted with it" {
    const headers: TestHeaders = .{ .entries = &.{ .{ .name = "content-type", .value = "application/grpc" }, .{ .name = "grpc-timeout", .value = "0S" } } };
    try testing.expectEqual(@as(?u64, 0), accept("POST", null, headers.lookup(), &.{ .stream_type = .unary, .cpu_features = test_cpu_features }).accepted.timeout_ns);
}

test "Connect protocol, \"Unary-Request\": a JSON request whose charset is not utf-8 gets 415, and another codec ignores it" {
    const options: Options = .{ .stream_type = .unary, .cpu_features = test_cpu_features };
    const latin: TestHeaders = .{ .entries = &.{.{ .name = "content-type", .value = "application/json; foo=bar; charset=iso-8859-1" }} };
    const refused = accept("POST", null, latin.lookup(), &options).refused;
    try testing.expectEqual(@as(u16, 415), refused.http_status);
    try testing.expectEqual(@as(?RpcError, null), refused.failure);
    const utf8: TestHeaders = .{ .entries = &.{.{ .name = "content-type", .value = "application/json; charset=\"UTF-8\"" }} };
    try testing.expectEqual(protocol.Codec.json, accept("POST", null, utf8.lookup(), &options).accepted.wire_format.codec);
    const binary: TestHeaders = .{ .entries = &.{.{ .name = "content-type", .value = "application/proto; charset=iso-8859-1" }} };
    try testing.expectEqual(protocol.Codec.proto, accept("POST", null, binary.lookup(), &options).accepted.wire_format.codec);
    const stream: TestHeaders = .{ .entries = &.{.{ .name = "content-type", .value = "application/connect+json; charset=iso-8859-1" }} };
    try testing.expectEqual(@as(u16, 415), accept("POST", null, stream.lookup(), &.{ .stream_type = .server_stream, .cpu_features = test_cpu_features }).refused.http_status);
    // The rule is Connect's: gRPC's JSON content type keeps its parameters unread.
    const grpc: TestHeaders = .{ .entries = &.{.{ .name = "content-type", .value = "application/grpc+json; charset=iso-8859-1" }} };
    try testing.expectEqual(protocol.Protocol.grpc, accept("POST", null, grpc.lookup(), &options).accepted.wire_format.protocol);
}
