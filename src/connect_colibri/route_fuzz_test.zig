//! A route on any request (decision 54 as amended). A fuzz input names the route, the request's
//! headers, query, and body, the pieces its body arrives in, and the octets the engine takes
//! before it blocks. It may also reset the request early, as a peer does.
//!
//! - The router takes each event, and the response ends, or the router cancels its stream.
//! - A response that ended has one head, and the interceptor saw the call start and end once at
//!   most.
//! - connect-zig's own client reads the response in the protocol the request spoke, with no
//!   error: its messages, then one outcome. When the handler ran and no route failed, the outcome
//!   is the one the interceptor saw. A stream gives the messages the call sent, and a method that
//!   answers one message gives it when the call succeeds. A call refused before its handler ran
//!   fails. A request in no protocol gets no 200.
//! - Once the request is over, the next request on the same router gets the response it gets on a
//!   new router: nothing of the first request stays in the router's state.
const std = @import("std");
const testing = std.testing;
const connect = @import("connect");
const server = @import("colibri").server;
const http = @import("colibri").http;
const fuzz_input = @import("stdx").testing.fuzz_input;
const support = @import("pull_test_support.zig");
const routes = @import("route_fuzz_support.zig");

/// The longest query and body an input gives, and the most cuts its body arrives in.
const query_len_max = 128;
const body_len_max = 512;
const cuts_max = 7;
/// The longest value an input draws for a header.
const value_len_max = 32;
/// The header lines of a request at most: content-type, connect-protocol-version, three coding
/// names, three accept names, and two timeouts.
const lines_max = 10;
/// The values an input draws at most: the content type, the version, the coding, the accepted
/// codings, and the timeout.
const draws_max = 5;
/// The choices a draw names before its fixed values: none, and one the input spells.
const choices_before_fixed = 2;
/// The octets the engine takes before it blocks, as an input picks them: the first by default. A
/// wide window takes each response at once, and the others cut it inside an envelope.
const windows = [_]usize{ window_wide, 0, 1, window_odd, window_short };
const window_wide = 4096;
const window_odd = 7;
const window_short = 64;
/// The `writable` events a response takes at most: one for each octet it may hold.
const rounds_max = routes.response_len_max;
/// The details and the metadata a read keeps at most.
const details_max = 4;
const metadata_max = 16;
/// The events of a request beyond its cuts: its head, and its last piece.
const events_beyond_cuts = 2;
/// A request is mostly not reset early, which the weight says.
const common_weight = 8;
const status_ok = 200;
/// Octets of the target of a GET: its path, "?", and its query.
const target_len_max = path_len_max + 1 + query_len_max;
const path_len_max = 64;

const content_types = [_][]const u8{
    "application/proto", "application/json",      "application/connect+proto", "application/connect+json",
    "application/grpc",  "application/grpc+json", "application/grpc-web",      "application/grpc-web+json",
    "text/plain",
};
const versions = [_][]const u8{ "1", "2" };
const codings = [_][]const u8{ "identity", "gzip", "zstd" };
const accepted = [_][]const u8{ "gzip", "identity", "br, gzip;q=0.5", "zstd" };
const timeouts = [_][]const u8{ "1000", "5S", "0" };

/// The route a request names.
const Target = enum { say, say_get, count, gather, chat, count_pull, chat_pull, gather_pull, unknown };

fn method_of(target: Target) ?connect.Method {
    return switch (target) {
        .say, .say_get => routes.say,
        .count => routes.count,
        .gather => routes.gather,
        .chat => routes.chat,
        .count_pull => routes.count_pull,
        .chat_pull => routes.chat_pull,
        .gather_pull => routes.gather_pull,
        .unknown => null,
    };
}

fn stream_type_of(target: Target) ?connect.StreamType {
    return switch (target) {
        .unknown => null,
        inline else => |known| comptime method_of(known).?.stream_type,
    };
}

fn path_of(target: Target) []const u8 {
    return switch (target) {
        .unknown => "/test.Svc/Nope",
        inline else => |known| comptime method_of(known).?.path(),
    };
}

/// A request: what an input drew, or the plain request the property sends next.
const Call = struct {
    target: Target = .say,
    lines: [lines_max]connect.Header = @splat(.{ .name = "", .value = "" }),
    lines_len: usize = 0,
    values: [draws_max][value_len_max]u8 = @splat(@splat(0)),
    values_len: usize = 0,
    query: [query_len_max]u8 = @splat(0),
    query_len: usize = 0,
    body: [body_len_max]u8 = @splat(0),
    body_len: usize = 0,
    cuts: [cuts_max]usize = @splat(0),
    cuts_len: usize = 0,
    window: usize = window_wide,
    /// The event after which the peer resets the request, or null.
    reset_at: ?usize = null,

    fn add(call: *Call, name: []const u8, value: []const u8) void {
        call.lines[call.lines_len] = .{ .name = name, .value = value };
        call.lines_len += 1;
    }

    /// Draws a value under each of `names`: none, one the input spells, or one of `fixed`.
    fn pick(call: *Call, smith: *testing.Smith, names: []const []const u8, fixed: []const []const u8) void {
        const choice = smith.index(fixed.len + choices_before_fixed);
        if (choice == 0) return;
        var value: []const u8 = undefined;
        if (choice >= choices_before_fixed) value = fixed[choice - choices_before_fixed] else {
            const space = &call.values[call.values_len];
            call.values_len += 1;
            value = space[0..smith.slice(space)];
        }
        for (names) |name| call.add(name, value);
    }

    fn draw(call: *Call, smith: *testing.Smith) void {
        call.target = smith.value(Target);
        call.pick(smith, &.{"content-type"}, &content_types);
        call.pick(smith, &.{"connect-protocol-version"}, &versions);
        call.pick(smith, &.{ "content-encoding", "connect-content-encoding", "grpc-encoding" }, &codings);
        call.pick(smith, &.{ "accept-encoding", "connect-accept-encoding", "grpc-accept-encoding" }, &accepted);
        call.pick(smith, &.{ "connect-timeout-ms", "grpc-timeout" }, &timeouts);
        call.query_len = smith.slice(&call.query);
        call.body_len = smith.slice(&call.body);
        call.cuts_len = smith.index(cuts_max + 1);
        var rest = call.body_len;
        for (call.cuts[0..call.cuts_len]) |*cut| {
            cut.* = smith.index(rest + 1);
            rest -= cut.*;
        }
        call.window = windows[smith.index(windows.len)];
        if (smith.boolWeighted(common_weight, 1)) call.reset_at = smith.index(call.cuts_len + events_beyond_cuts);
    }

    fn is_get(call: *const Call) bool {
        return call.target == .say_get;
    }
};

/// A request's header section, too large for a test's stack. A test runs on one thread.
threadlocal var request_section: http.FieldSection align(@alignOf(http.FieldSection)) = undefined;
/// The router a request goes to, and a new router for the request after it.
threadlocal var drawn_fixture: Fixture align(@alignOf(Fixture)) = undefined;
threadlocal var fresh_fixture: Fixture align(@alignOf(Fixture)) = undefined;
/// The gzip coder of the routes and of the client that reads their responses.
threadlocal var gzip_encoder: connect.GzipEncoder align(@alignOf(connect.GzipEncoder)) = undefined;
threadlocal var gzip_decoder: connect.GzipDecoder align(@alignOf(connect.GzipDecoder)) = undefined;

const h2_major = 2;
const first_number = 1;
const first_id: server.RequestId = @bitCast(@as(u128, first_number));
const next_id: server.RequestId = @bitCast(@as(u128, first_number + 1));

const Fixture = struct {
    app: routes.App = .{},
    engine: routes.Engine = .{},
    pool: routes.Router = .{},

    fn init(fixture: *Fixture) void {
        fixture.* = .{};
        fixture.app.codings = .{ .decoders = .{ .gzip = &gzip_decoder }, .encoders = .{ .gzip = &gzip_encoder } };
    }

    fn handle(fixture: *Fixture, received: server.Event) !void {
        try testing.expect(fixture.pool.handle(&fixture.app, &fixture.engine, &received) == .taken);
    }

    /// Reports the `writable` that the engine still has to report, with `window` more octets, unless it takes none.
    fn writable(fixture: *Fixture, id: server.RequestId, window: usize) !void {
        if (!fixture.engine.pending or window == 0) return;
        fixture.engine.pending = false;
        fixture.engine.window = window;
        try fixture.handle(.{ .writable = .{ .id = id, .user_data = fixture.engine.user_data } });
    }

    /// Sends the head of `call`, and returns whether it ends the request.
    fn send_head(fixture: *Fixture, call: *const Call, id: server.RequestId) !bool {
        request_section.init();
        for (call.lines[0..call.lines_len]) |line| {
            // colibri refuses a request whose field value breaks RFC 9110 §5.5, before a route.
            http.field.validate_value(line.value) catch continue;
            request_section.append(line.name, line.value) catch continue;
        }
        const lines = request_section.slice();
        var head_body: std.Io.Reader = .fixed(&.{});
        var target_space: [target_len_max]u8 = @splat(0);
        const path = path_of(call.target);
        const query: ?[]const u8 = if (call.is_get()) call.query[0..call.query_len] else null;
        const target = if (query) |text| std.fmt.bufPrint(&target_space, "{s}?{s}", .{ path, text }) catch unreachable else path;
        const ends = call.is_get() or call.body_len == 0;
        try fixture.handle(.{ .request = .{
            .id = id,
            .method = if (call.is_get()) "GET" else "POST",
            .version = .{ .major = h2_major, .minor = 0 },
            .target = target,
            .scheme = "https",
            .authority = "example.com",
            .path = path,
            .query = query,
            .headers = .init(&lines),
            .body = &head_body,
            .end = ends,
        } });
        return ends;
    }

    /// Sends `call` in its pieces, and returns whether the peer reset it.
    fn send(fixture: *Fixture, call: *const Call, id: server.RequestId) !bool {
        const ends = try fixture.send_head(call, id);
        if (try fixture.after_event(call, id, 0)) return true;
        if (ends) return false;
        var start: usize = 0;
        for (0..call.cuts_len + 1) |index| {
            const end = if (index < call.cuts_len) start + call.cuts[index] else call.body_len;
            try fixture.handle(.{ .body = .{ .id = id, .user_data = fixture.engine.user_data, .bytes = call.body[start..end], .end = index == call.cuts_len } });
            start = end;
            if (try fixture.after_event(call, id, index + 1)) return true;
        }
        return false;
    }

    /// Resets the request when `call` names this event, or reports a `writable` that the engine still has to report.
    fn after_event(fixture: *Fixture, call: *const Call, id: server.RequestId, event_index: usize) !bool {
        if (call.reset_at == event_index and !fixture.engine.ended) {
            try fixture.handle(.{ .finished = .{ .id = id, .user_data = fixture.engine.user_data, .result = .{ .cancelled = .peer_reset } } });
            return true;
        }
        try fixture.writable(id, call.window);
        return false;
    }

    /// Takes the rest of the response, until it ends or the router cancels its stream.
    fn drain(fixture: *Fixture, id: server.RequestId) !void {
        for (0..rounds_max) |_| {
            if (fixture.engine.ended or fixture.engine.cancelled > 0) return;
            if (!fixture.engine.pending) return error.TestResponseStalled;
            try fixture.writable(id, window_wide);
        }
        return error.TestResponseDidNotEnd;
    }

    /// Reports the request over, as colibri does once its response is sent or its stream ended.
    fn finish(fixture: *Fixture, id: server.RequestId) !void {
        const result: server.Result = if (fixture.engine.cancelled > 0) .{ .cancelled = .program } else .sent;
        try fixture.handle(.{ .finished = .{ .id = id, .user_data = fixture.engine.user_data, .result = result } });
    }
};

/// The protocol the request spoke, as the client reads its response, or null for none. A GET's
/// codec is in its query, which the response's content type repeats.
fn wire_format_of(call: *const Call, engine: *const routes.Engine) ?connect.WireFormat {
    const stream_type = stream_type_of(call.target);
    if (call.is_get()) {
        const json = std.mem.eql(u8, engine.headers.lookup().find("content-type") orelse "", "application/json");
        return .{ .protocol = .connect, .codec = if (json) .json else .proto, .enveloped = false, .stream_type = stream_type };
    }
    for (call.lines[0..call.lines_len]) |line| {
        if (!std.mem.eql(u8, line.name, "content-type")) continue;
        var wire_format = connect.protocol.of_content_type(line.value) catch return null;
        wire_format.stream_type = stream_type;
        return wire_format;
    }
    return null;
}

/// The buffers of the client's read.
const ReadMemory = struct {
    message: [routes.response_len_max]u8 = @splat(0),
    work: [routes.response_len_max]u8 = @splat(0),
    tokens: [routes.response_len_max]u8 = @splat(0),
    octets: [routes.response_len_max]u8 = @splat(0),
    details: [details_max]connect.Detail = @splat(.{ .type_name = "", .value = "" }),
    metadata: [metadata_max]connect.Header = @splat(.{ .name = "", .value = "" }),

    fn storage(memory: *ReadMemory) connect.client.Storage {
        return .{
            .scratch = .{ .message = &memory.message, .work = &memory.work, .tokens = &memory.tokens },
            .octets = &memory.octets,
            .details = &memory.details,
            .metadata = &memory.metadata,
        };
    }
};
/// `read_memory` holds values, so it is the one thread-local of the test program in the section
/// `__thread_data`. On macOS a thread's block starts where that section starts, and Zig 0.16's
/// linker aligns the section to its own variables alone. With 8 there, each thread-local of
/// alignment 16 after it, such as `Fixture`, can land 8 octets off. So `read_memory` takes the
/// larger alignment.
threadlocal var read_memory: ReadMemory align(@max(@alignOf(ReadMemory), @alignOf(Fixture))) = .{};

/// Reads the response that `fixture` took with connect-zig's client, and holds it to what the
/// interceptor saw.
fn check_read(call: *const Call, fixture: *const Fixture) !void {
    const engine = &fixture.engine;
    const wire_format = wire_format_of(call, engine) orelse return testing.expect(engine.status != status_ok);
    const shared: connect.Client = .{ .cpu_features = support.cpu_features, .decoders = .{ .gzip = &gzip_decoder } };
    const incoming: connect.client.Incoming = .{
        .status = engine.status,
        .headers = engine.headers.lookup(),
        .body = engine.body[0..engine.body_len],
        .trailers = if (wire_format.protocol == .grpc) engine.trailers.lookup() else null,
    };
    var response = shared.response(wire_format, &incoming, &read_memory.storage());
    var read: u32 = 0;
    const outcome = for (0..routes.response_len_max) |_| {
        const note = try response.next(support.Note) orelse break if (response.failure) |failure| failure.code else null;
        _ = note;
        read += 1;
    } else return error.TestReadDidNotEnd;
    try testing.expect(response.done);
    if (fixture.app.finishes == 0) return testing.expect(outcome != null);
    try testing.expectEqual(fixture.app.outcome, outcome);
    // A method that answers one message writes it after `on_finish`, which may still fail the call.
    const single = wire_format.stream_type == .unary or wire_format.stream_type == .client_stream;
    const sent: u64 = if (!single) fixture.app.sent else if (outcome == null) 1 else 0;
    try testing.expectEqual(sent, read);
}

/// The request the property sends after the drawn one: a call of the same route, as a Connect
/// client writes it.
fn plain_call(target: Target) Call {
    var call: Call = .{ .target = target };
    const note = "\x0a\x02hi";
    const envelope = "\x00\x00\x00\x00\x04" ++ note;
    const stream = target != .say and target != .say_get;
    call.add("content-type", if (stream) "application/connect+proto" else "application/proto");
    call.add("connect-protocol-version", "1");
    const body = if (stream) envelope else if (call.is_get()) "" else note;
    @memcpy(call.body[0..body.len], body);
    call.body_len = body.len;
    const query = "encoding=proto&message=CgJoaQ&base64=1&connect=v1";
    @memcpy(call.query[0..query.len], query);
    call.query_len = query.len;
    return call;
}

/// Sends the plain request of `target` to the router of the drawn request and to a new router,
/// and requires the same response of both.
fn check_next(fixture: *Fixture, target: Target) !void {
    const call = plain_call(target);
    const fresh = &fresh_fixture;
    fresh.init();
    fixture.engine = .{};
    fixture.app.calls = 0;
    fixture.app.finishes = 0;
    for ([_]*Fixture{ fixture, fresh }) |each| {
        try testing.expect(!try each.send(&call, next_id));
        try each.drain(next_id);
    }
    try testing.expect(fresh.engine.same(&fixture.engine));
    try testing.expectEqual(fresh.app.outcome, fixture.app.outcome);
    try testing.expectEqual(fresh.app.finishes, fixture.app.finishes);
}

/// Sends `call` to a new router, and holds its response to the properties.
fn check_first(call: *const Call) !void {
    const fixture = &drawn_fixture;
    fixture.init();
    if (try fixture.send(call, first_id)) return;
    try fixture.drain(first_id);
    const engine = &fixture.engine;
    try testing.expect(!engine.overflow and !engine.headers.full and !engine.trailers.full);
    if (engine.ended) try testing.expectEqual(@as(u32, 1), engine.heads);
    try testing.expect(fixture.app.calls <= 1 and fixture.app.finishes <= 1);
    if (engine.ended and engine.cancelled == 0 and fixture.app.errors == 0) try check_read(call, fixture);
    try fixture.finish(first_id);
}

fn check(call: *const Call) !void {
    try check_first(call);
    try check_next(&drawn_fixture, call.target);
}

fn fuzz_route(_: void, smith: *testing.Smith) anyerror!void {
    var call: Call = .{};
    call.draw(smith);
    try check(&call);
}

/// A fuzz input of a request to `target` whose content type is `content_type`, one of
/// `content_types`, or none, with version 1 and no coding, accept list, or timeout.
fn seed(comptime target: Target, comptime content_type: ?[]const u8, comptime query: []const u8, comptime body: []const u8) []const u8 {
    const none = comptime fuzz_input.value(0);
    const type_choice = comptime if (content_type) |name| fuzz_input.value(index_of(name) + choices_before_fixed) else none;
    return comptime fuzz_input.value(@intFromEnum(target)) ++ type_choice ++ fuzz_input.value(choices_before_fixed) ++
        none ++ none ++ none ++ fuzz_input.slice(query) ++ fuzz_input.slice(body);
}

fn index_of(comptime content_type: []const u8) usize {
    for (content_types, 0..) |each, index| {
        if (std.mem.eql(u8, each, content_type)) return index;
    }
    unreachable;
}

/// A note's envelope, "hi", in binary and in JSON, and the notes of a stream in pieces.
const note_text = "hi";
const note_count = 2;
/// Octets of a stream's first piece: inside its first envelope's prefix.
const note_cut_len = 3;
const note_binary = "\x00\x00\x00\x00\x04\x0a\x02hi";
const note_json = "\x00\x00\x00\x00\x0d{\"text\":\"hi\"}";

test "fuzz: a route answers any request in its protocol, and keeps nothing for the next one" {
    try testing.fuzz({}, fuzz_route, .{ .corpus = &.{
        seed(.say, "application/proto", "", "\x0a\x02hi"),
        seed(.say, "application/json", "", "{\"text\":\"hi\"}"),
        seed(.say_get, null, "encoding=proto&message=CgJoaQ&base64=1&connect=v1", ""),
        seed(.say_get, null, "encoding=json&message=%7B%22text%22%3A%22hi%22%7D&connect=v1", ""),
        seed(.count, "application/connect+proto", "", note_binary),
        seed(.gather, "application/grpc", "", note_binary ++ note_binary),
        seed(.chat, "application/grpc-web", "", note_binary ++ note_binary),
        seed(.count_pull, "application/grpc-web+json", "", note_json),
        seed(.chat_pull, "application/connect+json", "", note_json ++ note_json),
        seed(.gather_pull, "application/grpc+json", "", note_json),
        seed(.chat, "application/connect+proto", "", note_binary ++ "\x00\x00\x00"),
        seed(.unknown, "application/proto", "", "\x0a\x02hi"),
    } });
}

/// Requires the request that `check_first` sent to have succeeded with `sent` messages.
fn expect_success(sent: u64) !void {
    const app = &drawn_fixture.app;
    try testing.expectEqual(@as(?connect.Code, null), app.outcome);
    try testing.expectEqual(@as(u32, 1), app.finishes);
    try testing.expectEqual(sent, app.sent);
}

test "each plain request succeeds, on a new router and after a request" {
    for (std.enums.values(Target)) |target| {
        const call = plain_call(target);
        try check_first(&call);
        if (target == .unknown) continue;
        try expect_success(drawn_fixture.app.sent);
        try check_next(&drawn_fixture, target);
    }
}

test "a stream's body in pieces, and a window of one octet, change nothing of its answer" {
    // Two notes, cut inside the first one's prefix and inside the second one's payload; a server
    // stream reads one note, cut inside its prefix.
    const notes = note_binary ** note_count;
    const cuts = [_]usize{ note_cut_len, note_binary.len };
    const cases = [_]struct { Target, []const u8, []const usize, u32 }{
        // A chat echoes each note; one with `next` then sends a note for each it read.
        .{ .chat, notes, &cuts, note_count },
        .{ .chat_pull, notes, &cuts, note_count + note_count },
        .{ .gather, notes, &cuts, 0 },
        .{ .gather_pull, notes, &cuts, 0 },
        // A server stream with `next` sends a note for each octet of its request's text.
        .{ .count_pull, note_binary, cuts[0..1], note_text.len },
    };
    for (cases) |case| {
        var call = plain_call(case[0]);
        @memcpy(call.body[0..case[1].len], case[1]);
        call.body_len = case[1].len;
        @memcpy(call.cuts[0..case[2].len], case[2]);
        call.cuts_len = case[2].len;
        call.window = 1;
        try check_first(&call);
        try expect_success(case[3]);
        try check_next(&drawn_fixture, case[0]);
    }
}
