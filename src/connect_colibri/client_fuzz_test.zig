//! A client call on any response (decision 54 as amended). A fuzz input names the call's stream
//! type, protocol, and codec, and the response: its status, headers, trailers, and body, and how
//! its exchange ended. The call reads the response whole, as colibri gives a finished call. The
//! call of a stream reads it a second time in the pieces that the input cuts, as colibri gives a
//! streamed response. The program reads between pieces or not.
//!
//! - Each read ends: `next` gives null or an error within a bound, and the outcome is known.
//! - A unary or client-stream call that succeeds read exactly one message.
//! - When the response arrived, the streamed read gives the first messages of the whole read, in
//!   order. A piece that holds a malformed envelope after a message fails before the program
//!   reads that message, so the streamed read may give fewer.
//! - When the whole read succeeds, the streamed read succeeds with every message.
const std = @import("std");
const testing = std.testing;
const connect = @import("connect");
const client = @import("colibri").client;
const fuzz_input = @import("stdx").testing.fuzz_input;
const support = @import("pull_test_support.zig");
const rpc = @import("connect_colibri.zig");
const limits = @import("constants.zig");
const write_lines = @import("connect_colibri_test.zig").write_lines;
const Note = support.Note;

/// The longest body an input gives, and the most cuts a streamed read makes in it.
const body_len_max = 512;
const cuts_max = 7;
/// The longest value an input draws for a header or a trailer.
const value_len_max = 32;
/// The lines a response's head holds at most: content-type, three coding names, grpc-status, and
/// grpc-message.
const lines_max = 6;
/// The values an input draws at most: the content type, the coding, and the status and message of
/// the head and of the trailers.
const draws_max = 6;
/// The choices a draw names before its fixed values: none, and one the input spells.
const choices_before_fixed = 2;
/// Octets of the buffer of a response's headers, and of its trailers: space for `lines_max` lines
/// of the longest name and value, each with four octets of lengths (colibri decision 152).
const section_bytes = 512;
/// Octets of each buffer of a read's storage and of a request.
const buffer_bytes = 512;
/// The details and the metadata a read keeps at most.
const details_max = 4;
const metadata_max = 8;
/// The messages a read gives at most: one for each envelope's prefix the body holds, or the one
/// bare message of a Connect unary response.
const messages_max = body_len_max / connect.constants.protocol.envelope_prefix_len + 1;
/// The calls of `next` a read makes at most: one for each message, and the one that ends it.
const next_calls_max = messages_max + 1;

/// How the exchange ended: the response arrived whole, or the end colibri reports instead.
const Ending = enum { arrived, refused, reset, closed, malformed, too_large };
/// h2's INTERNAL_ERROR (RFC 9113 §7), a reset code that maps to no code of its own.
const h2_error_internal = 0x2;
/// The reset codes an input draws from (RFC 9113 §7, RFC 9114 §8.1).
const reset_codes = [_]u32{ limits.h2_error_cancel, limits.h2_error_enhance_your_calm, limits.h2_error_inadequate_security, limits.h3_error_excessive_load, limits.h3_error_request_cancelled, h2_error_internal };

/// A response is mostly a 200 that arrived, which the weights say.
const common_weight = 8;
const status_ok = 200;
const status_min = 100;
const status_max = 599;
const status_weights = [_]testing.Smith.Weight{ .value(u16, status_ok, common_weight), .rangeAtMost(u16, status_min, status_max, 1) };
const ending_weights = [_]testing.Smith.Weight{ .value(Ending, .arrived, common_weight), .rangeAtMost(Ending, .refused, .too_large, 1) };

/// The protocols a client call speaks, in the order of `connect.Protocol`: the package holds no
/// client for HTTP transcoding (decision 57).
const client_protocols = [_]connect.Protocol{ .connect, .grpc, .grpc_web };

/// The values a header's draw names after `none` and `drawn`.
const codings = [_][]const u8{ "identity", "gzip", "zstd", "GZIP " };
const statuses = [_][]const u8{ "0", "5", "17" };
const messages = [_][]const u8{ "gone", "50%25 d%C3%A9j%C3%A0" };

/// The gzip decoder of the client, which a response coded in gzip needs. A test runs on one thread.
threadlocal var gzip_decoder: connect.GzipDecoder align(@alignOf(connect.GzipDecoder)) = undefined;

fn method_of(comptime stream_type: connect.StreamType) connect.Method {
    return .{ .service = "test.Svc", .name = @tagName(stream_type), .Request = Note, .Response = Note, .stream_type = stream_type };
}

/// What an input drew: the call and its response.
const Exchange = struct {
    stream_type: connect.StreamType = .unary,
    protocol: connect.Protocol = .connect,
    codec: connect.Codec = .proto,
    status: u16 = status_ok,
    headers: [lines_max]connect.Header = @splat(.{ .name = "", .value = "" }),
    headers_len: usize = 0,
    trailers: [lines_max]connect.Header = @splat(.{ .name = "", .value = "" }),
    trailers_len: usize = 0,
    /// The drawn values, which `headers` and `trailers` point into.
    values: [draws_max][value_len_max]u8 = @splat(@splat(0)),
    values_len: usize = 0,
    body: [body_len_max]u8 = @splat(0),
    body_len: usize = 0,
    ending: Ending = .arrived,
    error_code: u32 = 0,
    cuts: [cuts_max]usize = @splat(0),
    cuts_len: usize = 0,
    reads_between: bool = false,

    /// Draws one value: none, one the input spells, or one of `fixed`.
    fn pick(exchange: *Exchange, smith: *testing.Smith, fixed: []const []const u8) ?[]const u8 {
        const choice = smith.index(fixed.len + choices_before_fixed);
        if (choice >= choices_before_fixed) return fixed[choice - choices_before_fixed];
        if (choice == 0) return null;
        const space = &exchange.values[exchange.values_len];
        exchange.values_len += 1;
        return space[0..smith.slice(space)];
    }

    fn add(lines: []connect.Header, len: *usize, name: []const u8, value: ?[]const u8) void {
        lines[len.*] = .{ .name = name, .value = value orelse return };
        len.* += 1;
    }

    /// Draws the head and the trailers, in the order `seed` writes them.
    fn draw_sections(exchange: *Exchange, smith: *testing.Smith) void {
        const wire_format: connect.WireFormat = .{ .protocol = exchange.protocol, .codec = exchange.codec, .enveloped = exchange.protocol != .connect or exchange.stream_type != .unary };
        const content_types = [_][]const u8{ connect.protocol.content_type(wire_format), "application/proto", "application/json", "application/connect+proto", "application/grpc", "application/grpc-web+json", "text/plain" };
        add(&exchange.headers, &exchange.headers_len, "content-type", exchange.pick(smith, &content_types));
        const coding = exchange.pick(smith, &codings);
        for ([_][]const u8{ "content-encoding", "connect-content-encoding", "grpc-encoding" }) |name| add(&exchange.headers, &exchange.headers_len, name, coding);
        add(&exchange.headers, &exchange.headers_len, "grpc-status", exchange.pick(smith, &statuses));
        add(&exchange.headers, &exchange.headers_len, "grpc-message", exchange.pick(smith, &messages));
        add(&exchange.trailers, &exchange.trailers_len, "grpc-status", exchange.pick(smith, &statuses));
        add(&exchange.trailers, &exchange.trailers_len, "grpc-message", exchange.pick(smith, &messages));
    }

    /// Draws how the exchange ended and where a streamed read cuts the body.
    fn draw_ending(exchange: *Exchange, smith: *testing.Smith) void {
        exchange.ending = smith.valueWeighted(Ending, &ending_weights);
        if (exchange.ending == .reset) exchange.error_code = reset_codes[smith.index(reset_codes.len)];
        exchange.cuts_len = smith.index(cuts_max + 1);
        var rest = exchange.body_len;
        for (exchange.cuts[0..exchange.cuts_len]) |*cut| {
            cut.* = smith.index(rest + 1);
            rest -= cut.*;
        }
        exchange.reads_between = smith.value(bool);
    }

    fn draw(exchange: *Exchange, smith: *testing.Smith) void {
        exchange.stream_type = smith.value(connect.StreamType);
        exchange.protocol = client_protocols[smith.index(client_protocols.len)];
        exchange.codec = smith.value(connect.Codec);
        exchange.status = smith.valueWeighted(u16, &status_weights);
        exchange.draw_sections(smith);
        exchange.body_len = smith.slice(&exchange.body);
        exchange.draw_ending(smith);
    }
};

/// What a read gave: each message's text, by its hash, and the outcome.
const Record = struct {
    hashes: [messages_max]u64 = @splat(0),
    count: usize = 0,
    /// The read ended: `next` gave an error, or null with the outcome known.
    ended: bool = false,
    /// The failure's code, or null for a success.
    outcome: ?connect.Code = null,

    /// Reads the messages `response` holds now, and its outcome once it has one.
    fn read(record: *Record, response: *connect.client.Response) !void {
        for (0..next_calls_max) |_| {
            const next = response.next(Note) catch |failure| return record.end(connect.client.failure_of(failure));
            const note = next orelse {
                if (response.done) record.end(response.failure);
                return;
            };
            if (record.count == messages_max) return error.TestTooManyMessages;
            record.hashes[record.count] = std.hash.Wyhash.hash(0, note.text);
            record.count += 1;
        }
        return error.TestReadDidNotEnd;
    }

    fn end(record: *Record, failure: ?connect.RpcError) void {
        record.ended = true;
        record.outcome = if (failure) |rpc_failure| rpc_failure.code else null;
    }
};

/// The buffers of a call and of its reads.
const Memory = struct {
    request_body: [buffer_bytes]u8 = @splat(0),
    request_message: [buffer_bytes]u8 = @splat(0),
    request_work: [buffer_bytes]u8 = @splat(0),
    request_values: [buffer_bytes]u8 = @splat(0),
    headers: [section_bytes]u8 = @splat(0),
    trailers: [section_bytes]u8 = @splat(0),
    body: [body_len_max]u8 = @splat(0),
    piece: [body_len_max]u8 = @splat(0),
    read_message: [buffer_bytes]u8 = @splat(0),
    read_work: [buffer_bytes]u8 = @splat(0),
    read_tokens: [buffer_bytes]u8 = @splat(0),
    read_octets: [buffer_bytes]u8 = @splat(0),
    details: [details_max]connect.Detail = @splat(.{ .type_name = "", .value = "" }),
    metadata: [metadata_max]connect.Header = @splat(.{ .name = "", .value = "" }),

    fn buffers(memory: *Memory, streamed: bool) rpc.ClientCallBuffers {
        return .{
            .request = .{ .body = &memory.request_body, .scratch = .{ .message = &memory.request_message, .work = &memory.request_work, .tokens = &.{} }, .values = &memory.request_values },
            .headers = &memory.headers,
            .trailers = &memory.trailers,
            .body = &memory.body,
            .piece = if (streamed) &memory.piece else &.{},
        };
    }

    fn storage(memory: *Memory) connect.client.Storage {
        return .{
            .scratch = .{ .message = &memory.read_message, .work = &memory.read_work, .tokens = &memory.read_tokens },
            .octets = &memory.read_octets,
            .details = &memory.details,
            .metadata = &memory.metadata,
        };
    }
};

/// A pool that takes the streamed call and hands it nothing: the test gives the response itself.
const Pool = struct {
    pub fn request(_: *Pool, _: *const client.Request, _: *client.Response) client.RequestError!client.RequestId {
        return @enumFromInt(1);
    }

    pub fn write_body(_: *Pool, _: client.RequestId, _: []const u8, _: client.PieceEnd) client.WriteBodyError!void {}

    pub fn release_body(_: *Pool, _: client.RequestId) void {}
};

fn shared_client() connect.Client {
    return .{ .cpu_features = support.cpu_features, .decoders = .{ .gzip = &gzip_decoder } };
}

/// Writes the exchange's head and trailers into colibri's response, and how it ended.
fn fill_head(response: *client.Response, exchange: *const Exchange) void {
    response.status = @enumFromInt(exchange.status);
    write_lines(&response.headers, exchange.headers[0..exchange.headers_len]);
    write_lines(&response.trailers, exchange.trailers[0..exchange.trailers_len]);
}

fn fill_end(response: *client.Response, exchange: *const Exchange) void {
    response.result = switch (exchange.ending) {
        .arrived => .response,
        inline else => |ending| @field(client.Result, @tagName(ending)),
    };
    response.error_code = exchange.error_code;
}

/// Reads the response whole, as colibri gives a finished call.
fn read_whole(comptime method: connect.Method, exchange: *const Exchange, record: *Record) !void {
    var memory: Memory = .{};
    var call: rpc.ClientCall(method, .{}) = undefined;
    const shared = shared_client();
    try call.init(&shared, {}, &.{ .protocol = exchange.protocol, .codec = exchange.codec }, &.{.{}}, &memory.buffers(false));
    fill_head(&call.response, exchange);
    @memcpy(call.response.body[0..exchange.body_len], exchange.body[0..exchange.body_len]);
    call.response.body_len = exchange.body_len;
    fill_end(&call.response, exchange);
    var response = call.read(memory.storage());
    try record.read(&response);
    try testing.expect(record.ended);
}

/// Reads the response in the pieces the exchange cuts, as colibri gives a streamed response.
fn read_streamed(comptime method: connect.Method, exchange: *const Exchange, record: *Record) !void {
    var memory: Memory = .{};
    var pool: Pool = .{};
    var call: rpc.ClientCall(method, .{ .pool = Pool }) = undefined;
    const shared = shared_client();
    const options: connect.client.Options = .{ .protocol = exchange.protocol, .codec = exchange.codec };
    if (comptime method.stream_type == .server_stream) {
        try call.init_server_stream(&shared, {}, &options, &.{}, &memory.buffers(true));
    } else {
        try call.init_stream(&shared, {}, &options, &memory.buffers(true));
    }
    try call.start(&pool);
    fill_head(&call.response, exchange);
    call.on_headers(memory.storage());
    var start: usize = 0;
    for (0..exchange.cuts_len + 1) |index| {
        const end = if (index < exchange.cuts_len) start + exchange.cuts[index] else exchange.body_len;
        @memcpy(call.response.body[0 .. end - start], exchange.body[start..end]);
        call.on_body(end - start);
        start = end;
        if (exchange.reads_between) try record.read(&call.reader);
        if (record.ended) return;
    }
    fill_end(&call.response, exchange);
    var response = call.read(memory.storage());
    try record.read(&response);
    try testing.expect(record.ended);
}

/// Whether the method answers with exactly one message.
fn single(stream_type: connect.StreamType) bool {
    return stream_type == .unary or stream_type == .client_stream;
}

fn check(comptime stream_type: connect.StreamType, exchange: *const Exchange) !void {
    const method = comptime method_of(stream_type);
    var whole: Record = .{};
    try read_whole(method, exchange, &whole);
    if (whole.outcome == null and single(stream_type)) try testing.expectEqual(@as(usize, 1), whole.count);
    if (comptime stream_type == .unary) return;
    var streamed: Record = .{};
    try read_streamed(method, exchange, &streamed);
    if (exchange.ending != .arrived) return;
    try testing.expect(streamed.count <= whole.count);
    try testing.expectEqualSlices(u64, whole.hashes[0..streamed.count], streamed.hashes[0..streamed.count]);
    if (whole.outcome != null) return;
    try testing.expectEqual(@as(?connect.Code, null), streamed.outcome);
    try testing.expectEqual(whole.count, streamed.count);
}

fn fuzz_client(_: void, smith: *testing.Smith) anyerror!void {
    var exchange: Exchange = .{};
    exchange.draw(smith);
    switch (exchange.stream_type) {
        inline else => |stream_type| try check(stream_type, &exchange),
    }
}

/// A fuzz input of a call of `stream_type` in `protocol` and `codec`, whose 200 response with the
/// right content type and no coding holds `body`, and whose trailers hold the grpc-status of
/// `trailer_status`, an index into `statuses`, or none. The exchange ends as it arrived, in one
/// piece.
fn seed(comptime stream_type: connect.StreamType, comptime protocol: connect.Protocol, comptime codec: connect.Codec, comptime trailer_status: ?usize, comptime body: []const u8) []const u8 {
    const none = comptime fuzz_input.value(0);
    const right_content_type = comptime fuzz_input.value(choices_before_fixed);
    const status = comptime if (trailer_status) |index| fuzz_input.value(index + choices_before_fixed) else none;
    const protocol_index = comptime std.mem.indexOfScalar(connect.Protocol, &client_protocols, protocol).?;
    return comptime fuzz_input.value(@intFromEnum(stream_type)) ++ fuzz_input.value(protocol_index) ++
        fuzz_input.value(@intFromEnum(codec)) ++ fuzz_input.value(status_ok) ++ right_content_type ++ none ++ none ++ none ++
        status ++ none ++ fuzz_input.slice(body);
}

/// A note's envelope: "hi" in binary, and in JSON.
const note_binary = "\x00\x00\x00\x00\x04\x0a\x02hi";
const note_json = "\x00\x00\x00\x00\x0d{\"text\":\"hi\"}";
/// The end of a Connect stream that succeeded, and gRPC-Web's trailers frame of status 0.
const connect_end = "\x02\x00\x00\x00\x02{}";
const web_end = "\x80\x00\x00\x00\x10grpc-status: 0\r\n";
/// A Connect stream's end that names the error not_found.
const connect_not_found = "\x02\x00\x00\x00\x1e{\"error\":{\"code\":\"not_found\"}}";
/// Octets of the second note before a cut: inside its envelope's prefix.
const note_cut_len = 3;
/// The notes of a stream that the tests read in pieces.
const note_count = 2;

test "fuzz: a client call reads any response as messages and one outcome, whole or in pieces" {
    try testing.fuzz({}, fuzz_client, .{ .corpus = &.{
        seed(.unary, .connect, .proto, null, "\x0a\x02hi"),
        seed(.unary, .connect, .json, null, "{\"text\":\"hi\"}"),
        seed(.server_stream, .connect, .proto, null, note_binary ++ note_binary ++ connect_end),
        seed(.bidi_stream, .connect, .json, null, note_json ++ connect_end),
        seed(.bidi_stream, .grpc_web, .proto, null, note_binary ++ note_binary ++ web_end),
        seed(.client_stream, .grpc, .proto, 0, note_binary),
        seed(.bidi_stream, .grpc, .proto, 1, note_binary ++ note_binary),
        seed(.bidi_stream, .connect, .proto, null, note_binary ++ connect_not_found),
    } });
}

/// The rest of a fuzz input after a seed: the exchange arrived, its body comes in the pieces that
/// `cuts` name, and the program reads between pieces when `reads_between` holds.
fn pieces(comptime cuts: []const usize, comptime reads_between: bool) []const u8 {
    comptime var input: []const u8 = fuzz_input.value(@intFromEnum(Ending.arrived)) ++ fuzz_input.value(cuts.len);
    inline for (cuts) |cut| input = input ++ fuzz_input.value(cut);
    return comptime input ++ fuzz_input.value(@intFromBool(reads_between));
}

/// Reads the exchange that `input` names whole and in pieces, and requires each read to give
/// `count` messages and `outcome`.
fn expect_reads(comptime stream_type: connect.StreamType, input: []const u8, count: usize, outcome: ?connect.Code) !void {
    var smith: testing.Smith = .{ .in = input };
    var exchange: Exchange = .{};
    exchange.draw(&smith);
    try testing.expectEqual(stream_type, exchange.stream_type);
    var whole: Record = .{};
    try read_whole(comptime method_of(stream_type), &exchange, &whole);
    var streamed: Record = .{};
    try read_streamed(comptime method_of(stream_type), &exchange, &streamed);
    for ([_]*const Record{ &whole, &streamed }) |record| {
        try testing.expectEqual(count, record.count);
        try testing.expectEqual(outcome, record.outcome);
    }
}

test "a response reads the same whole and in pieces, whether the program reads between them or not" {
    const two_notes = note_binary ** note_count;
    const web = comptime seed(.bidi_stream, .grpc_web, .proto, null, two_notes ++ web_end);
    const connect_stream = comptime seed(.bidi_stream, .connect, .proto, null, two_notes ++ connect_end);
    // Cut inside the second note's prefix, and inside the first note's payload and at its end.
    inline for (.{ false, true }) |reads_between| {
        try expect_reads(.bidi_stream, web ++ comptime pieces(&.{note_binary.len + note_cut_len}, reads_between), note_count, null);
        try expect_reads(.bidi_stream, connect_stream ++ comptime pieces(&.{ 1, note_binary.len - 1 }, reads_between), note_count, null);
    }
}

test "a client stream that answers two messages fails, whole and in pieces" {
    // statuscodes.md, UNIMPLEMENTED: a response cardinality violation, read at the client.
    const input = comptime seed(.client_stream, .grpc, .proto, 0, note_binary ** note_count) ++ pieces(&.{note_cut_len}, true);
    try expect_reads(.client_stream, input, 1, .unimplemented);
}

test "a seed's gRPC trailers name its status, and a Connect stream's end its error" {
    var failed: Exchange = .{};
    var smith: testing.Smith = .{ .in = seed(.bidi_stream, .grpc, .proto, 1, note_binary) };
    failed.draw(&smith);
    var record: Record = .{};
    try read_whole(comptime method_of(.bidi_stream), &failed, &record);
    try testing.expectEqual(@as(?connect.Code, .not_found), record.outcome);
    var ended: Exchange = .{};
    smith = .{ .in = seed(.bidi_stream, .connect, .proto, null, note_binary ++ connect_not_found) };
    ended.draw(&smith);
    record = .{};
    try read_whole(comptime method_of(.bidi_stream), &ended, &record);
    try testing.expectEqual(@as(usize, 1), record.count);
    try testing.expectEqual(@as(?connect.Code, .not_found), record.outcome);
}
