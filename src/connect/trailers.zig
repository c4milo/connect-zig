//! gRPC's status trailers, and gRPC-Web's trailers frame (PROTOCOL-HTTP2.md, "Responses";
//! PROTOCOL-WEB.md, "Protocol differences vs gRPC over HTTP2").
//!
//! - `grpc-status` is the code's decimal number.
//! - `grpc-message` is percent-encoded: octets outside 0x20 to 0x7E, and "%", become "%XX".
//! - `grpc-status-details-bin` is the base64 of a google.rpc.Status; a reader accepts it padded or
//!   not, as every "-bin" header (PROTOCOL-HTTP2.md, "Custom-Metadata").
//! - gRPC-Web carries the same trailers in a body frame flagged 0x80, as HTTP/1.1 header lines.
const std = @import("std");
const assert = std.debug.assert;
const rpc_error = @import("rpc_error.zig");
const platform = @import("stdx").platform;
const base64 = @import("stdx").encoding.base64;
const json_read = @import("json_read.zig");
const envelope = @import("envelope.zig");
const constants = @import("constants.zig");
const protocol = constants.protocol;
const Code = @import("code.zig").Code;
const RpcError = rpc_error.RpcError;
const Header = rpc_error.Header;

/// The trailers `write` returns at most: status, message and details.
pub const trailers_max = 3;

pub const Error = error{ NoSpaceLeft, TooManyDetails } || @import("protobuf").EncodeError;

/// Writes the status trailers of `failure`, or of success when null, into `buffer`.
/// `out` holds at least `trailers_max` headers. The base64 encoder uses the program's CPU
/// features, `cpu_features`.
pub fn write(failure: ?RpcError, buffer: []u8, out: []Header, cpu_features: platform.CpuFeatures) Error![]const Header {
    assert(out.len >= trailers_max);
    const status = failure orelse {
        out[0] = .{ .name = "grpc-status", .value = "0" };
        return out[0..1];
    };
    assert(status.code != .ok);
    var used: usize = 0;
    var count: usize = 0;
    const number = std.fmt.bufPrint(buffer, "{d}", .{@intFromEnum(status.code)}) catch return error.NoSpaceLeft;
    used += number.len;
    count = add(out, count, "grpc-status", number);
    const message = try percent_encode(status.message, buffer[used..]);
    used += message.len;
    count = add(out, count, "grpc-message", message);
    if (status.details.len == 0) return out[0..count];
    // The Status's octets go in the second half of the space, and their base64 in the first.
    const half = (buffer.len - used) / constants.storage_halves;
    const status_bytes = try rpc_error.encode_status(status, buffer[used + half ..], buffer[used..][0..half]);
    // gRPC PROTOCOL-HTTP2.md: a "-bin" value is base64, written without padding.
    var encoder: base64.Encoder = undefined;
    encoder.init(.{ .alphabet = .standard, .padding = false }, cpu_features);
    const details_len = try encoder.encode_all(status_bytes, buffer[used..][0..half]);
    const details = buffer[used..][0..details_len];
    count = add(out, count, "grpc-status-details-bin", details);
    return out[0..count];
}

fn add(out: []Header, count: usize, name: []const u8, value: []const u8) usize {
    assert(count < trailers_max);
    out[count] = .{ .name = name, .value = value };
    return count + 1;
}

/// Percent-encodes a grpc-message value (PROTOCOL-HTTP2.md, "Responses": Status-Message).
pub fn percent_encode(message: []const u8, buffer: []u8) error{NoSpaceLeft}![]const u8 {
    var len: usize = 0;
    for (message) |octet| {
        const plain = octet >= protocol.printable_first and octet <= protocol.printable_last and octet != '%';
        const width: usize = if (plain) 1 else protocol.percent_escape_len;
        if (len + width > buffer.len) return error.NoSpaceLeft;
        if (plain) {
            buffer[len] = octet;
        } else {
            _ = std.fmt.bufPrint(buffer[len..][0..protocol.percent_escape_len], "%{X:0>2}", .{octet}) catch unreachable;
        }
        len += width;
    }
    return buffer[0..len];
}

/// Decodes a grpc-message value. A "%" that two hex digits do not follow is kept as it is: the
/// reader must not fail on a malformed value (PROTOCOL-HTTP2.md, "Responses"). A message longer
/// than `buffer` is cut to fit: the value comes from the peer, so its length is not trusted.
pub fn percent_decode(value: []const u8, buffer: []u8) []const u8 {
    var len: usize = 0;
    var index: usize = 0;
    for (0..value.len) |_| {
        if (index >= value.len or len == buffer.len) break;
        const escape_len = protocol.percent_escape_len;
        const decoded = if (value[index] == '%' and index + escape_len <= value.len)
            escaped_octet(value[index + 1 .. index + escape_len])
        else
            null;
        if (decoded) |octet| {
            buffer[len] = octet;
            index += escape_len;
        } else {
            buffer[len] = value[index];
            index += 1;
        }
        len += 1;
    }
    return buffer[0..len];
}

/// The octet of a percent escape's two digits, or null when either is no hexadecimal digit
/// (PROTOCOL-HTTP2.md, "Responses": Percent-Encoded is "%" followed by two hex digits).
/// `std.fmt.parseInt` would also read a sign, as in "%+1".
fn escaped_octet(digits: []const u8) ?u8 {
    assert(digits.len == protocol.percent_escape_len - 1);
    const high = std.fmt.charToDigit(digits[0], protocol.hex_base) catch return null;
    const low = std.fmt.charToDigit(digits[1], protocol.hex_base) catch return null;
    return high * protocol.hex_base + low;
}

/// What a client reads from the trailers: success, or an error.
pub const Storage = struct {
    message: []u8,
    status: []u8,
    details: []rpc_error.Detail,
    /// The program's CPU features, which the base64 decoder uses.
    cpu_features: platform.CpuFeatures,
};

/// Reads the status trailers through `find`, which returns a trailer's value by name. Null means
/// success. A missing or malformed grpc-status reads as `unknown`.
pub fn read(context: anytype, comptime find: fn (@TypeOf(context), []const u8) ?[]const u8, storage: Storage) ?RpcError {
    const status_text = find(context, "grpc-status") orelse return .{ .code = .unknown, .message = "missing grpc-status" };
    const number = status_number(status_text) orelse return .{ .code = .unknown, .message = "malformed grpc-status" };
    const code = Code.from_number(number);
    if (code == .ok) return null;
    var failure: RpcError = .{ .code = code };
    if (find(context, "grpc-message")) |message| {
        failure.message = percent_decode(message, storage.message);
    }
    const details_text = find(context, "grpc-status-details-bin") orelse return failure;
    const bytes = decode_bin(details_text, storage.status, storage.cpu_features) orelse return failure;
    const status = rpc_error.decode_status(bytes, storage.details, storage.cpu_features) catch return failure;
    failure.details = status.details;
    return failure;
}

/// The number a grpc-status value names, or null. PROTOCOL-HTTP2.md, "Responses": Status is
/// 1*DIGIT, so a sign or an underscore, which `std.fmt.parseInt` reads, is malformed.
fn status_number(text: []const u8) ?u32 {
    if (text.len == 0) return null;
    for (text) |octet| {
        if (!std.ascii.isDigit(octet)) return null;
    }
    return std.fmt.parseInt(u32, text, protocol.decimal_base) catch null;
}

fn decode_bin(text: []const u8, buffer: []u8, cpu_features: platform.CpuFeatures) ?[]const u8 {
    return json_read.decode_base64(.standard, text, buffer, cpu_features) catch null;
}

/// Whether a trailer is a header field line: a token for its name (RFC 9110 §5.6.2), and a value
/// without CR, LF or NUL (RFC 9110 §5.5).
pub fn valid_field(field: Header) bool {
    if (field.name.len == 0) return false;
    for (field.name) |octet| {
        if (!is_token_octet(octet)) return false;
    }
    for (field.value) |octet| {
        if (octet == '\r' or octet == '\n' or octet == 0) return false;
    }
    return true;
}

/// RFC 9110 §5.6.2: tchar is "!" / "#" / "$" / "%" / "&" / "'" / "*" / "+" / "-" / "." / "^" /
/// "_" / "`" / "|" / "~" / DIGIT / ALPHA.
fn is_token_octet(octet: u8) bool {
    if (std.ascii.isAlphanumeric(octet)) return true;
    return std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", octet) != null;
}

/// Writes gRPC-Web's trailers frame: the 0x80 envelope of the trailers as header lines.
pub fn write_web_frame(trailers: []const Header, buffer: []u8) error{ NoSpaceLeft, InvalidTrailer }![]const u8 {
    const prefix_len = constants.protocol.envelope_prefix_len;
    if (buffer.len < prefix_len) return error.NoSpaceLeft;
    var len: usize = prefix_len;
    for (trailers) |trailer| {
        // A line break in a name or value would forge further trailer lines, which no HTTP layer
        // checks here, since the frame rides in the body (RFC 9110 §5.1, §5.5).
        if (!valid_field(trailer)) return error.InvalidTrailer;
        // PROTOCOL-WEB.md: the frame holds HTTP/1.1 header lines with lowercase names.
        const line = std.fmt.bufPrint(buffer[len..], "{s}: {s}\r\n", .{ trailer.name, trailer.value }) catch return error.NoSpaceLeft;
        for (line[0..trailer.name.len]) |*octet| octet.* = std.ascii.toLower(octet.*);
        len += line.len;
    }
    envelope.write_prefix(.{ .trailers = true }, len - prefix_len, buffer[0..prefix_len]);
    return buffer[0..len];
}

/// Reads the header lines of a trailers frame's payload.
pub fn read_web_frame(payload: []const u8, out: []Header) error{ MalformedTrailers, TooManyMetadata }![]const Header {
    var lines = std.mem.splitSequence(u8, payload, "\r\n");
    var count: usize = 0;
    for (0..constants.limits.metadata_max + 1) |_| {
        const line = lines.next() orelse return out[0..count];
        if (line.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.MalformedTrailers;
        if (count == out.len) return error.TooManyMetadata;
        const field: Header = .{ .name = line[0..colon], .value = std.mem.trim(u8, line[colon + 1 ..], " \t") };
        // RFC 9112 §5: a field line is a token, ":", and the value, as the writer checks.
        if (!valid_field(field)) return error.MalformedTrailers;
        out[count] = field;
        count += 1;
    }
    return error.TooManyMetadata;
}

const testing = std.testing;
const fuzz_input = @import("stdx").testing.fuzz_input;
const test_cpu_features = @import("codec_test_support.zig").cpu_features;

test "grpc-message is percent-encoded, and malformed escapes are kept" {
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("50%25 d%C3%A9j%C3%A0", try percent_encode("50% déjà", &buffer));
    var decoded: [64]u8 = undefined;
    try testing.expectEqualStrings("50% déjà", percent_decode("50%25 d%C3%A9j%C3%A0", &decoded));
    try testing.expectEqualStrings("%zz%4", percent_decode("%zz%4", &decoded));
    // A message longer than the client's buffer is cut to fit, never written past its end.
    var short: [4]u8 = undefined;
    try testing.expectEqualStrings("50% ", percent_decode("50%25 d%C3%A9j%C3%A0", &short));
    try testing.expectEqualStrings("aaaa", percent_decode("aaaaaaaaaaaaaaaaaaaaaaaaaaaaa", &short));
}

test "status trailers round-trip, details included" {
    var buffer: [256]u8 = undefined;
    var out: [trailers_max]Header = undefined;
    // A detail whose Status takes no multiple of 3 octets, so its base64 would end in padding.
    const failure: RpcError = .{ .code = .permission_denied, .message = "no", .details = &.{.{ .type_name = "a.B", .value = "xy" }} };
    const written = try write(failure, &buffer, &out, test_cpu_features);
    try testing.expectEqualStrings("7", written[0].value);
    // PROTOCOL-HTTP2.md, "Custom-Metadata": a "-bin" value goes out without padding.
    var status_octets: [64]u8 = undefined;
    const details_bin = written[2].value;
    const status_len = (try json_read.decode_base64(.standard, details_bin, &status_octets, test_cpu_features)).len;
    try testing.expect(status_len % 3 != 0);
    try testing.expectEqual(base64.Encoder.encoded_len(status_len, false), details_bin.len);
    var message: [16]u8 = undefined;
    var status: [64]u8 = undefined;
    var details: [2]rpc_error.Detail = undefined;
    const back = read(written, rpc_error.find_header, .{ .message = &message, .status = &status, .details = &details, .cpu_features = test_cpu_features }).?;
    try testing.expectEqual(Code.permission_denied, back.code);
    try testing.expectEqualStrings("no", back.message);
    try testing.expectEqualStrings("a.B", back.details[0].type_name);
    const ok = try write(null, &buffer, &out, test_cpu_features);
    try testing.expectEqual(@as(?RpcError, null), read(ok, rpc_error.find_header, .{ .message = &message, .status = &status, .details = &details, .cpu_features = test_cpu_features }));
}

test "a -bin value is read padded or not, in the standard alphabet alone" {
    var buffer: [4]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{0xff}, decode_bin("/w", &buffer, test_cpu_features).?);
    try testing.expectEqualSlices(u8, &.{0xff}, decode_bin("/w==", &buffer, test_cpu_features).?);
    // PROTOCOL-HTTP2.md, "Custom-Metadata": base64 as RFC 4648 §4 gives it, not the URL-safe form.
    try testing.expectEqual(@as(?[]const u8, null), decode_bin("_w", &buffer, test_cpu_features));
}

test "a gRPC-Web trailers frame is an 0x80 envelope of lowercase header lines" {
    var buffer: [64]u8 = undefined;
    const frame = try write_web_frame(&.{.{ .name = "Grpc-Status", .value = "0" }}, &buffer);
    try testing.expectEqualSlices(u8, &.{ 0x80, 0, 0, 0, 16 }, frame[0..5]);
    try testing.expectEqualStrings("grpc-status: 0\r\n", frame[5..]);
    var out: [4]Header = undefined;
    const read_back = try read_web_frame(frame[5..], &out);
    try testing.expectEqualStrings("0", read_back[0].value);
    // A line break in a trailer would forge the lines after it, so the frame refuses it.
    try testing.expectError(error.InvalidTrailer, write_web_frame(&.{.{ .name = "x-id", .value = "1\r\ngrpc-status: 0" }}, &buffer));
    try testing.expectError(error.InvalidTrailer, write_web_frame(&.{.{ .name = "x id", .value = "1" }}, &buffer));
    try testing.expectError(error.InvalidTrailer, write_web_frame(&.{.{ .name = "", .value = "1" }}, &buffer));
}

/// A find over one grpc-status value and no other trailer.
fn status_only(text: []const u8, name: []const u8) ?[]const u8 {
    return if (std.mem.eql(u8, name, "grpc-status")) text else null;
}

/// Storage for a read of a status alone.
const status_space_len = 16;

fn read_status(text: []const u8) ?RpcError {
    var message: [status_space_len]u8 = @splat(0);
    var status: [status_space_len]u8 = @splat(0);
    var details: [1]rpc_error.Detail = .{.{ .type_name = "", .value = "" }};
    return read(text, status_only, .{ .message = &message, .status = &status, .details = &details, .cpu_features = test_cpu_features });
}

test "a percent escape takes two hexadecimal digits, and grpc-status digits alone" {
    var decoded: [16]u8 = undefined;
    // std.fmt.parseInt reads "+1" as 1, "-0" as 0, and "+f" as 15: no escape writes them.
    try testing.expectEqualStrings("%+1%-0%+f", percent_decode("%+1%-0%+f", &decoded));
    try testing.expectEqualStrings("\x01\xff\xab", percent_decode("%01%fF%Ab", &decoded));
    for ([_][]const u8{ "+5", "-0", "1_0", "", " 5", "5 ", "99999999999" }) |text| {
        const failure = read_status(text).?;
        try testing.expectEqual(Code.unknown, failure.code);
        try testing.expectEqualStrings("malformed grpc-status", failure.message);
    }
    try testing.expectEqual(@as(?RpcError, null), read_status("0"));
    try testing.expectEqual(Code.not_found, read_status("05").?.code);
}

test "a trailers frame refuses a line whose name is no token, or whose value holds a line feed" {
    var out: [4]Header = undefined;
    try testing.expectError(error.MalformedTrailers, read_web_frame("grpc status: 0\r\n", &out));
    try testing.expectError(error.MalformedTrailers, read_web_frame(": 0\r\n", &out));
    try testing.expectError(error.MalformedTrailers, read_web_frame("grpc-message: a\nb\r\n", &out));
    try testing.expectEqualStrings("a b", (try read_web_frame("grpc-message: a b \r\n", &out))[0].value);
}

/// What a fuzz input of the trailers' property holds at most.
const fuzz_input_len_max = 256;
/// How much longer than its input a trailers frame is at most: the writer puts ": " and "\r\n"
/// around each field, which the input may have left out.
const frame_growth = 2;
const fuzz_frame_len_max = frame_growth * fuzz_input_len_max + constants.protocol.envelope_prefix_len;

/// "%" and two hexadecimal digits decode to their octet, and every other octet stays as it is,
/// until `buffer` is full (PROTOCOL-HTTP2.md, "Responses"): the rule, written apart from the code.
fn reference_decode(value: []const u8, buffer: []u8) []const u8 {
    var len: usize = 0;
    var index: usize = 0;
    for (0..value.len) |_| {
        if (index == value.len or len == buffer.len) break;
        const escaped = reference_escape(value[index..]);
        buffer[len] = escaped orelse value[index];
        index += if (escaped == null) 1 else protocol.percent_escape_len;
        len += 1;
    }
    return buffer[0..len];
}

/// The octet of the escape `rest` starts with, or null when it starts with none.
fn reference_escape(rest: []const u8) ?u8 {
    if (rest.len < protocol.percent_escape_len or rest[0] != '%') return null;
    const digits = rest[1..protocol.percent_escape_len];
    if (!std.ascii.isHex(digits[0]) or !std.ascii.isHex(digits[1])) return null;
    return std.fmt.parseInt(u8, digits, protocol.hex_base) catch unreachable;
}

/// The code a grpc-status value names, or null when it is no 1*DIGIT that a u32 holds.
fn reference_code(text: []const u8) ?Code {
    if (text.len == 0) return null;
    var number: u64 = 0;
    for (text) |octet| {
        if (octet < '0' or octet > '9') return null;
        number = number * protocol.decimal_base + (octet - '0');
        if (number > std.math.maxInt(u32)) return null;
    }
    return Code.from_number(@intCast(number));
}

fn check_percent(value: []const u8, space: usize) !void {
    var want: [fuzz_input_len_max]u8 = @splat(0);
    var got: [fuzz_input_len_max]u8 = @splat(0);
    try testing.expectEqualSlices(u8, reference_decode(value, want[0..space]), percent_decode(value, got[0..space]));
    var encoded: [fuzz_input_len_max * protocol.percent_escape_len]u8 = @splat(0);
    try testing.expectEqualSlices(u8, value, percent_decode(try percent_encode(value, &encoded), &got));
}

fn check_status(text: []const u8) !void {
    const failure = read_status(text);
    const code = reference_code(text) orelse {
        try testing.expectEqualStrings("malformed grpc-status", failure.?.message);
        return;
    };
    if (code == .ok) return testing.expectEqual(@as(?RpcError, null), failure);
    try testing.expectEqual(code, failure.?.code);
}

fn check_web_frame(payload: []const u8) !void {
    var fields: [constants.limits.metadata_max]Header = undefined;
    const read_fields = read_web_frame(payload, &fields) catch return;
    var frame: [fuzz_frame_len_max]u8 = @splat(0);
    const written = try write_web_frame(read_fields, &frame);
    var again: [constants.limits.metadata_max]Header = undefined;
    const read_again = try read_web_frame(written[constants.protocol.envelope_prefix_len..], &again);
    try testing.expectEqual(read_fields.len, read_again.len);
    for (read_fields, read_again) |field, back| {
        try testing.expect(valid_field(field));
        try testing.expect(std.ascii.eqlIgnoreCase(field.name, back.name));
        try testing.expectEqualStrings(field.value, back.value);
    }
}

fn fuzz_trailers(_: void, smith: *testing.Smith) anyerror!void {
    var input: [fuzz_input_len_max]u8 = @splat(0);
    const value = input[0..smith.slice(&input)];
    try check_percent(value, smith.index(value.len + 1));
    try check_status(value);
    try check_web_frame(value);
}

test "fuzz: grpc-message and grpc-status read as their rules say, and a trailers frame round-trips" {
    try testing.fuzz({}, fuzz_trailers, .{ .corpus = fuzz_input.slices(&.{
        "50%25 d%C3%A9j%C3%A0",
        "%+1%-0%zz%4",
        "14",
        "+5",
        "grpc-status: 0\r\ngrpc-message: no\r\n",
        "grpc status: 0\r\n",
    }) });
}
