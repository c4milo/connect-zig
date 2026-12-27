//! The fixture of the tests that `pull_test_support.zig` serves: it passes a test's events to
//! the router, as colibri's engine does, and reads what the engine took. Test-only.
const std = @import("std");
const assert = std.debug.assert;
const connect = @import("connect");
const server = @import("colibri").server;
const http = @import("colibri").http;
const support = @import("pull_test_support.zig");

const App = support.App;
const Engine = support.Engine;
const Router = support.Router;
const Note = support.Note;
const Notes = support.Notes;
const protobuf_encoder = support.protobuf_encoder;
const stream_len_max = support.stream_len_max;
/// The `writable` events a test reports at most: two for each octet of the longest response.
const rounds_max = rounds_per_octet * stream_len_max;
const rounds_per_octet = 2;

/// A request's header section; it is too large for a test's stack.
threadlocal var test_section: http.FieldSection align(@alignOf(http.FieldSection)) = undefined;

const request_id: server.RequestId = @bitCast(@as(u128, 1));
const h2_major = 2;
const h2_version: server.Version = .{ .major = h2_major, .minor = 0 };
/// Octets of a request's note, which names a count, and of its envelope.
const request_note_len = 16;
const request_envelope_len = request_note_len + connect.constants.protocol.envelope_prefix_len;

/// A router of another route table, which takes a fixture's events in place of its `pool`.
pub const Routed = struct {
    pool: *anyopaque,
    /// Passes an event to the router, and returns whether the router took it.
    handle: *const fn (pool: *anyopaque, app: *App, engine: *Engine, received: *const server.Event) bool,

    pub fn init(comptime Pool: type, pool: *Pool) Routed {
        const Typed = struct {
            fn handle(untyped: *anyopaque, app: *App, engine: *Engine, received: *const server.Event) bool {
                const typed: *Pool = @ptrCast(@alignCast(untyped));
                return typed.handle(app, engine, received) == .taken;
            }
        };
        return .{ .pool = pool, .handle = Typed.handle };
    }
};

pub const Fixture = struct {
    app: App = .{},
    engine: Engine,
    pool: Router = .{},
    /// The router that takes the events in place of `pool`, when a test names one.
    routed: ?Routed = null,
    /// The envelope of the note that `send` sends.
    envelope: [request_envelope_len]u8 = undefined,
    /// The value of the request's grpc-timeout header, or null for none.
    timeout: ?[]const u8 = null,

    /// Sends a request to `path` whose first note names `total`, and ends the request when `end`.
    pub fn call(fixture: *Fixture, path: []const u8, content_type: []const u8, total: u32, end: bool) void {
        fixture.open(path, content_type);
        var digits: [request_note_len]u8 = undefined;
        fixture.send(std.fmt.bufPrint(&digits, "{d}", .{total}) catch unreachable, end);
    }

    /// Sends the head of a request to `path`, with no note yet.
    pub fn open(fixture: *Fixture, path: []const u8, content_type: []const u8) void {
        fixture.open_coded(path, content_type, null);
    }

    /// `open`, for a request whose messages are in `coding` when it is not null.
    pub fn open_coded(fixture: *Fixture, path: []const u8, content_type: []const u8, coding: ?[]const u8) void {
        test_section.init();
        test_section.append("content-type", content_type) catch unreachable;
        if (fixture.timeout) |value| test_section.append("grpc-timeout", value) catch unreachable;
        if (coding) |name| test_section.append("grpc-encoding", name) catch unreachable;
        // colibri's `Headers` reads the lines through this slice while the router handles the head.
        const lines = test_section.slice();
        // The route reads its body through `on_data`, so the head's reader holds no octet.
        var head_body: std.Io.Reader = .fixed(&.{});
        fixture.handle(.{ .request = .{
            .id = request_id,
            .method = "POST",
            .version = h2_version,
            .target = path,
            .scheme = "https",
            .authority = "example.com",
            .path = path,
            .query = null,
            .headers = .init(&lines),
            .body = &head_body,
            .end = false,
        } });
    }

    /// Sends one more note of a request that `call` left open, and ends the request when `end`.
    pub fn send(fixture: *Fixture, text: []const u8, end: bool) void {
        var payload: [request_note_len]u8 = undefined;
        const encoded = protobuf_encoder.encode(Note, &.{ .text = text }, &payload, .{ .format = .binary }) catch unreachable;
        const bytes = connect.envelope.write(.{}, encoded, &fixture.envelope) catch unreachable;
        fixture.handle(.{ .body = .{ .id = request_id, .user_data = fixture.engine.user_data, .bytes = bytes, .end = end } });
    }

    /// Sends the octets of one envelope a test built, and ends the request when `end`.
    pub fn send_octets(fixture: *Fixture, bytes: []const u8, end: bool) void {
        fixture.handle(.{ .body = .{ .id = request_id, .user_data = fixture.engine.user_data, .bytes = bytes, .end = end } });
    }

    /// Ends a request that `call` left open.
    pub fn end_request(fixture: *Fixture) void {
        fixture.handle(.{ .body = .{ .id = request_id, .user_data = fixture.engine.user_data, .bytes = "", .end = true } });
    }

    /// Reports the `writable` that the engine still has to report, as a program passes it to the router.
    pub fn writable(fixture: *Fixture) void {
        fixture.engine.pending = false;
        fixture.handle(.{ .writable = .{ .id = request_id, .user_data = fixture.engine.user_data } });
    }

    /// Reports the wake that the program or the router asked for (colibri decision 199).
    pub fn wake(fixture: *Fixture) void {
        assert(fixture.engine.woken);
        fixture.engine.woken = false;
        fixture.handle(.{ .wake = .{ .id = request_id, .user_data = fixture.engine.user_data } });
    }

    /// Reports that the request's timer passed, as colibri does once, at the timer's instant
    /// or later (colibri decision 192).
    pub fn pass_timer(fixture: *Fixture) void {
        assert(fixture.engine.timer_ns != null);
        fixture.engine.timer_ns = null;
        fixture.handle(.{ .timer = .{ .id = request_id, .user_data = fixture.engine.user_data } });
    }

    /// Ends the request as the engine does once the response is whole, or once the stream
    /// closed.
    pub fn finish(fixture: *Fixture, result: server.Result) void {
        fixture.handle(.{ .finished = .{ .id = request_id, .user_data = fixture.engine.user_data, .result = result } });
    }

    fn handle(fixture: *Fixture, received: server.Event) void {
        const taken = if (fixture.routed) |routed| routed.handle(routed.pool, &fixture.app, &fixture.engine, &received) else fixture.pool.handle(&fixture.app, &fixture.engine, &received) == .taken;
        assert(taken);
    }

    /// Opens the engine's window by `window` octets and reports a `writable`, until the response
    /// ends.
    pub fn drain(fixture: *Fixture, window: usize) !void {
        // Bounded: each round takes one octet at least, or the response ended.
        for (0..rounds_max) |_| {
            if (fixture.engine.ended) return;
            if (!fixture.engine.pending) return error.TestExpectedWritable;
            fixture.engine.window = window;
            fixture.writable();
        }
        return error.TestExpectedEnd;
    }

    /// Acknowledges all of the oldest run but its last octet, then that octet, with a `writable`
    /// after each, as an h3 peer's late acknowledgments free runs, until the response ends.
    pub fn acknowledge_late(fixture: *Fixture) !void {
        // Bounded: each round acknowledges one octet at least, or the response ended.
        for (0..rounds_max) |_| {
            if (fixture.engine.ended) return;
            const oldest = fixture.engine.oldest_len();
            if (oldest == 0) return error.TestExpectedHeldRun;
            fixture.engine.acknowledge(oldest - 1);
            if (fixture.engine.pending) fixture.writable();
            fixture.engine.acknowledge(1);
            if (fixture.engine.pending) fixture.writable();
        }
        return error.TestExpectedEnd;
    }

    /// The notes of the body the engine took so far.
    pub fn notes(fixture: *const Fixture) Notes {
        return .{ .reader = .{ .body = fixture.engine.stream[0..fixture.engine.taken], .payload_len_max = stream_len_max } };
    }
};
