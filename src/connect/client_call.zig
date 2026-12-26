//! A client's request in the protocol it chose, and the reading of the response (Connect protocol;
//! PROTOCOL-HTTP2.md; PROTOCOL-WEB.md). Every octet goes into storage the caller owns.
const std = @import("std");
const assert = std.debug.assert;
const Client = @import("client.zig").Client;
const protocol = @import("protocol.zig");
const compression = @import("compression.zig");
const envelope = @import("envelope.zig");
const get = @import("get.zig");
const timeout = @import("timeout.zig");
const message_codec = @import("message_codec.zig");
const method_file = @import("method.zig");
const rpc_error = @import("rpc_error.zig");
const constants = @import("constants.zig");
const Header = rpc_error.Header;
const Protocol = protocol.Protocol;
const Codec = protocol.Codec;
const Coding = compression.Coding;

/// What one call chooses. What the program's calls share is in `Client`.
pub const Options = struct {
    /// Connect, gRPC or gRPC-Web. The package holds no client for HTTP transcoding (decision 57),
    /// so a call that names `.http` is a fault of the program.
    protocol: Protocol = .connect,
    codec: Codec = .proto,
    /// The timeout the server enforces, in nanoseconds.
    timeout_ns: ?u64 = null,
    /// Send a unary call of a NO_SIDE_EFFECTS method as a GET (Connect protocol, "Unary-Get-Request").
    use_get: bool = false,
    /// The coding each request message goes in, which the client's `encoders` must write;
    /// identity sends them as they are.
    request_coding: Coding = .identity,
    /// The shortest request message that goes in `request_coding`; a shorter one goes as it is.
    /// 0 compresses every message, as connect-go does (decision 22).
    compress_len_min: usize = 0,
    /// Headers of the program's own, sent with the request: at most `extra_headers_max`.
    headers: []const Header = &.{},
};

pub const Buffers = struct {
    /// The request's body, or a GET's target.
    body: []u8,
    scratch: message_codec.Scratch,
    /// The values of the headers the client writes: the timeout and the accept list.
    values: []u8,
};

/// The most headers `request` writes.
pub const request_headers_max = protocol_headers_max + extra_headers_max;
/// The headers the protocol needs: content type, version, codings, accept list and timeout.
const protocol_headers_max = 6;
/// The headers a program or its interceptors add to one request, at most. The conformance
/// runner sends seven of its own, and a case's headers after them.
pub const extra_headers_max = 16;

pub const Request = struct {
    /// The protocol, codec and framing the request speaks, which its response is read with.
    wire_format: protocol.WireFormat,
    http_method: []const u8,
    /// The path, and for a GET its query.
    target: []const u8,
    storage: [request_headers_max]Header = undefined,
    count: usize = 0,
    body: []const u8,

    pub fn headers(request_value: *const Request) []const Header {
        return request_value.storage[0..request_value.count];
    }

    /// Adds a header of the program's own, such as a credential, which an interceptor adds too.
    pub fn add_header(request_value: *Request, name: []const u8, value: []const u8) error{TooManyHeaders}!void {
        if (request_value.count == request_headers_max) return error.TooManyHeaders;
        request_value.add(name, value);
    }

    fn add(request_value: *Request, name: []const u8, value: []const u8) void {
        assert(request_value.count < request_headers_max);
        request_value.storage[request_value.count] = .{ .name = name, .value = value };
        request_value.count += 1;
    }
};

pub const Error = message_codec.EncodeError || error{ NoSpaceLeft, TooManyHeaders };

fn wire_format_of(comptime method: method_file.Method, options: Options) protocol.WireFormat {
    const enveloped = options.protocol != .connect or method.stream_type.enveloped();
    return .{ .protocol = options.protocol, .codec = options.codec, .enveloped = enveloped, .stream_type = method.stream_type };
}

/// Builds the request of a call of `method` that sends `messages`: one for a unary or a server
/// stream, any number for a client or bidirectional stream (decision 12). `Client.request` is
/// this function.
pub fn request(client: *const Client, comptime method: method_file.Method, options: *const Options, messages: []const method.Request, buffers: *const Buffers) Error!Request {
    const single = method.stream_type == .unary or method.stream_type == .server_stream;
    assert(!single or messages.len == 1);
    assert(client.encoders.writes(options.request_coding));
    // Decision 57: the package holds no client for HTTP transcoding.
    assert(options.protocol != .http);
    const wire_format = wire_format_of(method, options.*);
    const get_allowed = method.stream_type == .unary and method.idempotency == .no_side_effects;
    if (options.use_get and options.protocol == .connect and get_allowed) return request_get(client, method, options.*, &messages[0], buffers.*);
    var result: Request = .{ .wire_format = wire_format, .http_method = "POST", .target = comptime method.path(), .body = "" };
    var compressed_any = false;
    var len: usize = 0;
    for (messages) |*message| {
        const placed = try place(client, method.Request, wire_format, options.*, message, buffers.body[len..], buffers.scratch.work);
        compressed_any = compressed_any or placed.compressed;
        len += placed.len;
    }
    result.body = buffers.body[0..len];
    result.add("content-type", protocol.content_type(wire_format));
    try add_protocol_headers(&result, wire_format, client, options.*, compressed_any, buffers.values);
    try add_extra_headers(&result, options.headers);
    return result;
}

/// Writes one message of a streamed request into `space`, in its envelope, and returns its octets
/// (Connect protocol, "Streaming-Request"; PROTOCOL-HTTP2.md, "Length-Prefixed-Message"). The
/// request `request` built with no message holds the headers; each message then goes out as it
/// is written. gzip compresses through `work`. `Client.write_message` is this function.
pub fn write_message(client: *const Client, comptime T: type, built: *const Request, options: *const Options, message: *const T, space: []u8, work: []u8) Error!usize {
    assert(built.wire_format.enveloped);
    assert(built.body.len == 0);
    const placed = try place(client, T, built.wire_format, options.*, message, space, work);
    return placed.len;
}

fn add_extra_headers(result: *Request, headers: []const Header) error{TooManyHeaders}!void {
    if (headers.len > extra_headers_max) return error.TooManyHeaders;
    for (headers) |header| try result.add_header(header.name, header.value);
}

/// Writes one message into the body: bare for Connect unary, else in an envelope. It is encoded
/// in place, after space for its prefix, so it is not copied from scratch storage; a compressed
/// message goes into `work` and is copied back.
fn place(client: *const Client, comptime T: type, wire_format: protocol.WireFormat, options: Options, message: *const T, space: []u8, work: []u8) Error!struct { len: usize, compressed: bool } {
    const prefix_len: usize = if (wire_format.enveloped) flag_prefix_len else 0;
    if (space.len < prefix_len) return error.NoSpaceLeft;
    const encoded = try message_codec.encode(T, options.codec, message, space[prefix_len..], client.cpu_features);
    const result = try message_codec.compress_request(options.request_coding, &client.encoders, encoded, work, options.compress_len_min, client.cpu_features);
    // A coding that cannot shrink the message makes it longer than the space it was encoded in.
    if (result.octets.len > space.len - prefix_len) return error.NoSpaceLeft;
    if (result.compressed) @memcpy(space[prefix_len..][0..result.octets.len], result.octets);
    if (wire_format.enveloped) envelope.write_prefix(.{ .compressed = result.compressed }, result.octets.len, space[0..flag_prefix_len]);
    return .{ .len = prefix_len + result.octets.len, .compressed = result.compressed };
}

/// The octets of an envelope's prefix: its flags and its length.
const flag_prefix_len = constants.protocol.envelope_prefix_len;

fn add_protocol_headers(result: *Request, wire_format: protocol.WireFormat, client: *const Client, options: Options, compressed: bool, values: []u8) error{NoSpaceLeft}!void {
    if (values.len < compression.accept_list_len_max + constants.protocol.connect_timeout_digits_max) return error.NoSpaceLeft;
    const accept = client.decoders.accept_list(values[0..compression.accept_list_len_max]);
    const timeout_space = values[compression.accept_list_len_max..][0..constants.protocol.connect_timeout_digits_max];
    switch (wire_format.protocol) {
        .connect => add_connect_headers(result, wire_format, options, compressed, accept, timeout_space),
        .grpc, .grpc_web => add_grpc_headers(result, wire_format, options, accept, timeout_space),
        // `request` builds no transcoded call (decision 57).
        .http => unreachable,
    }
}

fn add_connect_headers(result: *Request, wire_format: protocol.WireFormat, options: Options, compressed: bool, accept: []const u8, timeout_space: *[constants.protocol.connect_timeout_digits_max]u8) void {
    // Connect protocol: Connect-Protocol-Version names the version on every POST.
    result.add("connect-protocol-version", constants.protocol.connect_protocol_version);
    const encoding_name = if (wire_format.enveloped) "connect-content-encoding" else "content-encoding";
    const accept_name = if (wire_format.enveloped) "connect-accept-encoding" else "accept-encoding";
    const announced = compressed or (wire_format.enveloped and options.request_coding != .identity);
    if (announced) result.add(encoding_name, options.request_coding.name());
    if (accept.len != 0) result.add(accept_name, accept);
    if (options.timeout_ns) |nanos| result.add("connect-timeout-ms", timeout.format_connect(nanos, timeout_space));
}

fn add_grpc_headers(result: *Request, wire_format: protocol.WireFormat, options: Options, accept: []const u8, timeout_space: *[constants.protocol.connect_timeout_digits_max]u8) void {
    // PROTOCOL-HTTP2.md: a gRPC client sends "te: trailers"; PROTOCOL-WEB.md names x-grpc-web
    // for a gRPC-Web client.
    if (wire_format.protocol == .grpc) result.add("te", "trailers") else result.add("x-grpc-web", "1");
    if (options.request_coding != .identity) result.add("grpc-encoding", options.request_coding.name());
    if (accept.len != 0) result.add("grpc-accept-encoding", accept);
    const grpc_space = timeout_space[0 .. constants.protocol.grpc_timeout_digits_max + 1];
    if (options.timeout_ns) |nanos| result.add("grpc-timeout", timeout.format_grpc(nanos, grpc_space));
}

fn request_get(client: *const Client, comptime method: method_file.Method, options: Options, message: *const method.Request, buffers: Buffers) Error!Request {
    const encoded = try message_codec.encode(method.Request, options.codec, message, buffers.scratch.message, client.cpu_features);
    const packed_message = try message_codec.compress_request(options.request_coding, &client.encoders, encoded, buffers.scratch.work, options.compress_len_min, client.cpu_features);
    const path = comptime method.path();
    if (buffers.body.len < path.len + 1) return error.NoSpaceLeft;
    @memcpy(buffers.body[0..path.len], path);
    buffers.body[path.len] = '?';
    const coding: Coding = if (packed_message.compressed) options.request_coding else .identity;
    const query = try get.write_query(options.codec, coding, packed_message.octets, buffers.body[path.len + 1 ..], client.cpu_features);
    var result: Request = .{ .wire_format = wire_format_of(method, options), .http_method = "GET", .target = buffers.body[0 .. path.len + 1 + query.len], .body = "" };
    if (buffers.values.len < compression.accept_list_len_max) return error.NoSpaceLeft;
    const accept = client.decoders.accept_list(buffers.values[0..compression.accept_list_len_max]);
    if (accept.len != 0) result.add("accept-encoding", accept);
    try add_extra_headers(&result, options.headers);
    return result;
}

const testing = std.testing;
const test_cpu_features = @import("codec_test_support.zig").cpu_features;
/// A client with no codec, as most tests need.
const test_client: Client = .{ .cpu_features = test_cpu_features };
const proto = @import("protobuf");

const Note = struct {
    text: []const u8 = "",
    pub const FieldNumber = enum(u29) { text = 1 };
    pub const protobuf: proto.Descriptor = .{ .full_name = "test.Note", .fields = &.{
        proto.field_of(FieldNumber.text, .string, .{}),
    } };
};

const say: method_file.Method = .{ .service = "test.Svc", .name = "Say", .Request = Note, .Response = Note, .stream_type = .unary, .idempotency = .no_side_effects };
const upload: method_file.Method = .{ .service = "test.Svc", .name = "Upload", .Request = Note, .Response = Note, .stream_type = .client_stream };

const find = @import("rpc_error.zig").find_header;

test "a Connect unary request is the bare message with the protocol's headers" {
    var buffers: [4][128]u8 = undefined;
    const call = try request(&test_client, say, &.{ .timeout_ns = 1_500_000 }, &.{.{ .text = "hi" }}, &.{
        .body = &buffers[0],
        .scratch = .{ .message = &buffers[1], .work = &buffers[2], .tokens = &.{} },
        .values = &buffers[3],
    });
    try testing.expectEqualStrings("/test.Svc/Say", call.target);
    // The response is read knowing it answers with one message.
    try testing.expectEqual(@as(?method_file.StreamType, .unary), call.wire_format.stream_type);
    try testing.expectEqualSlices(u8, &.{ 0x0a, 2, 'h', 'i' }, call.body);
    try testing.expectEqualStrings("application/proto", find(call.headers(), "content-type").?);
    try testing.expectEqualStrings("2", find(call.headers(), "connect-timeout-ms").?);
    const with_token = try request(&test_client, say, &.{ .headers = &.{.{ .name = "authorization", .value = "Bearer t" }} }, &.{.{}}, &.{
        .body = &buffers[0],
        .scratch = .{ .message = &buffers[1], .work = &buffers[2], .tokens = &.{} },
        .values = &buffers[3],
    });
    try testing.expectEqualStrings("Bearer t", find(with_token.headers(), "authorization").?);
}

test "a client stream over gRPC-Web is envelopes, and a GET carries its message in the query" {
    var buffers: [4][128]u8 = undefined;
    const scratch: message_codec.Scratch = .{ .message = &buffers[1], .work = &buffers[2], .tokens = &.{} };
    const stream = try request(&test_client, upload, &.{ .protocol = .grpc_web }, &.{ .{ .text = "a" }, .{} }, &.{ .body = &buffers[0], .scratch = scratch, .values = &buffers[3] });
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 3, 0x0a, 1, 'a', 0, 0, 0, 0, 0 }, stream.body);
    try testing.expectEqualStrings("1", find(stream.headers(), "x-grpc-web").?);
    const fetch = try request(&test_client, say, &.{ .use_get = true, .codec = .json }, &.{.{ .text = "x" }}, &.{ .body = &buffers[0], .scratch = scratch, .values = &buffers[3] });
    try testing.expectEqualStrings("GET", fetch.http_method);
    try testing.expectEqualStrings("/test.Svc/Say?connect=v1&base64=1&encoding=json&message=eyJ0ZXh0IjoieCJ9", fetch.target);
}

test "a request carries the conformance runner's seven headers and a case's beside them" {
    var buffers: [4][128]u8 = undefined;
    const extra = [_]Header{
        .{ .name = "x-test-case-name", .value = "a" },        .{ .name = "x-expect-http-version", .value = "2" },
        .{ .name = "x-expect-http-method", .value = "POST" }, .{ .name = "x-expect-protocol", .value = "1" },
        .{ .name = "x-expect-codec", .value = "1" },          .{ .name = "x-expect-compression", .value = "1" },
        .{ .name = "x-expect-tls", .value = "false" },        .{ .name = "x-conformance-test", .value = "Value1" },
        .{ .name = "x-conformance-test", .value = "Value2" },
    };
    const call = try request(&test_client, say, &.{ .headers = &extra }, &.{.{}}, &.{
        .body = &buffers[0],
        .scratch = .{ .message = &buffers[1], .work = &buffers[2], .tokens = &.{} },
        .values = &buffers[3],
    });
    try testing.expectEqualStrings("Value2", call.headers()[call.headers().len - 1].value);
}

/// The codecs the tests below place: too large for a test's stack.
const codecs = @import("codec_test_support.zig");

test "a client asked for a coding compresses even a short message, and names the coding" {
    var buffers: [4][128]u8 = undefined;
    const gzip_client: Client = .{ .cpu_features = test_cpu_features, .encoders = .{ .gzip = &codecs.gzip_encoder } };
    const call_buffers: Buffers = .{
        .body = &buffers[0],
        .scratch = .{ .message = &buffers[1], .work = &buffers[2], .tokens = &.{} },
        .values = &buffers[3],
    };
    const unary = try request(&gzip_client, say, &.{ .request_coding = .gzip }, &.{.{ .text = "hi" }}, &call_buffers);
    try testing.expectEqualStrings("gzip", find(unary.headers(), "content-encoding").?);
    // RFC 1952 §2.3.1: a gzip member starts with ID1 and ID2.
    try testing.expectEqualSlices(u8, &.{ 0x1f, 0x8b }, unary.body[0..2]);
    const stream = try request(&gzip_client, upload, &.{ .protocol = .grpc, .request_coding = .gzip }, &.{.{ .text = "hi" }}, &call_buffers);
    try testing.expectEqual(@as(u8, 1), stream.body[0]);
    // Below the program's floor the message goes as it is, and a Connect unary names no coding.
    const floored = try request(&gzip_client, say, &.{ .request_coding = .gzip, .compress_len_min = 5 }, &.{.{ .text = "hi" }}, &call_buffers);
    try testing.expectEqual(@as(?[]const u8, null), find(floored.headers(), "content-encoding"));
    try testing.expectEqualSlices(u8, &.{ 0x0a, 2, 'h', 'i' }, floored.body);
    // Connect protocol, "Unary-Get-Request": a GET names its message's coding in its query.
    const fetch = try request(&gzip_client, say, &.{ .use_get = true, .request_coding = .gzip }, &.{.{ .text = "hi" }}, &call_buffers);
    try testing.expect(std.mem.indexOf(u8, fetch.target, "compression=gzip") != null);
    // gzip makes the message longer than the body's space, which then refuses it.
    const short_space: Buffers = .{ .body = buffers[0][0..8], .scratch = call_buffers.scratch, .values = &buffers[3] };
    try testing.expectError(error.NoSpaceLeft, request(&gzip_client, say, &.{ .request_coding = .gzip }, &.{.{ .text = "hi" }}, &short_space));
}

const platform = @import("stdx").platform;

/// Features that differ from `cpu_features`. An encoder that starts with them shows, by its
/// path, whether a request started it again.
fn other_than(cpu_features: platform.CpuFeatures) platform.CpuFeatures {
    return if (std.meta.eql(cpu_features, platform.CpuFeatures.none())) test_cpu_features else .none();
}

test "a client writes each request with its own CPU features" {
    var buffers: [4][128]u8 = undefined;
    const call_buffers: Buffers = .{
        .body = &buffers[0],
        .scratch = .{ .message = &buffers[1], .work = &buffers[2], .tokens = &.{} },
        .values = &buffers[3],
    };
    var reference: compression.GzipDecoder = undefined;
    // The CRC-32 path the gzip encoder took shows the features it ran with. Where the build
    // target holds a carry-less multiply, the two clients take two paths.
    for ([_]platform.CpuFeatures{ .none(), test_cpu_features }) |cpu_features| {
        const client: Client = .{ .cpu_features = cpu_features, .encoders = .{ .gzip = &codecs.gzip_encoder } };
        reference.init(cpu_features);
        // A POST, then a GET, then a streamed message.
        for ([_]Options{ .{ .request_coding = .gzip }, .{ .request_coding = .gzip, .use_get = true } }) |options| {
            codecs.gzip_encoder.init(other_than(cpu_features));
            _ = try client.request(say, &options, &.{.{ .text = "hi" }}, &call_buffers);
            try testing.expectEqual(reference.crc32_path, codecs.gzip_encoder.crc32_path);
        }
        const streamed: Options = .{ .protocol = .grpc, .request_coding = .gzip };
        const stream = try client.request(upload, &streamed, &.{}, &call_buffers);
        codecs.gzip_encoder.init(other_than(cpu_features));
        _ = try client.write_message(Note, &stream, &streamed, &.{ .text = "hi" }, &buffers[1], &buffers[2]);
        try testing.expectEqual(reference.crc32_path, codecs.gzip_encoder.crc32_path);
    }
}

test "a request names the codings its client's decoders read, and a client with none names none" {
    var buffers: [4][128]u8 = undefined;
    const call_buffers: Buffers = .{
        .body = &buffers[0],
        .scratch = .{ .message = &buffers[1], .work = &buffers[2], .tokens = &.{} },
        .values = &buffers[3],
    };
    const reads_gzip: Client = .{ .cpu_features = test_cpu_features, .decoders = .{ .gzip = &codecs.gzip_decoder } };
    const post = try reads_gzip.request(say, &.{}, &.{.{}}, &call_buffers);
    try testing.expectEqualStrings("gzip", find(post.headers(), "accept-encoding").?);
    // Connect protocol, "Unary-Get-Request": a GET names them as a POST does.
    const fetch = try reads_gzip.request(say, &.{ .use_get = true }, &.{.{}}, &call_buffers);
    try testing.expectEqualStrings("GET", fetch.http_method);
    try testing.expectEqualStrings("gzip", find(fetch.headers(), "accept-encoding").?);
    // PROTOCOL-HTTP2.md, "Message-Accept-Encoding": gRPC names them in its own header.
    const grpc = try reads_gzip.request(say, &.{ .protocol = .grpc }, &.{.{}}, &call_buffers);
    try testing.expectEqualStrings("gzip", find(grpc.headers(), "grpc-accept-encoding").?);
    for ([_]Options{ .{}, .{ .use_get = true } }) |options| {
        const plain = try test_client.request(say, &options, &.{.{}}, &call_buffers);
        try testing.expectEqual(@as(?[]const u8, null), find(plain.headers(), "accept-encoding"));
    }
}
