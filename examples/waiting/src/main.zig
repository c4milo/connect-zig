//! Example: handlers that wait for something of the program, and answer later on the same event
//! loop (decision 63).
//!
//! BoardService keeps notes in memory. The check sends, over h2 and then over h3:
//!
//! 1. WaitForNote, a unary call that asks for a note that is not there yet, so its handler waits;
//! 2. WatchNotes, a server stream, whose handler waits for each note and for space to send it. One
//!    client reads its response whole at the end, and another reads each note as it arrives
//!    (`watch.zig`);
//! 3. WaitForNote for a note that nobody publishes, with a timeout of 50 ms;
//! 4. FollowNotes, a bidirectional stream, in each protocol: its client sends one message and keeps
//!    the stream open, and the server sends each note later (`follow.zig`);
//! 5. three calls of Publish, whose handler wakes the calls that wait.
//!
//! The first call answers with the first note. Each stream of WatchNotes sends the three, and its
//! timeout ends it. The third call fails with `deadline_exceeded`. Each `defer` of a handler ran, so the board
//! counts no reader at the end.
//!
//! Run it with `zig build run`.
const std = @import("std");
const connect = @import("connect_zig").connect;
const colibri = @import("connect_zig").colibri;
const client = colibri.client;
const harness = @import("harness");
const waiting = @import("waiting");
const board = @import("board");
const Router = @import("routes.zig").Router;
const follow = @import("follow.zig");
const watch = @import("watch.zig");
const platform = @import("stdx").platform;
const constants = board.constants;

comptime {
    // Zig 0.16's memset stores one octet at a time on Linux, so the program exports stdx's
    // vector memset in its place (stdx's decision 41 as amended).
    if (platform.memset_applies) @export(&platform.memset, .{ .name = "memset" });
}

const BoardService = waiting.BoardService;
const Rounds = harness.Rounds(board.App, Router);

pub const Error = error{CallWrong};

/// The protocols that the FollowNotes calls of a round speak, one call each.
const follow_protocols = [_]connect.Protocol{ .connect, .grpc, .grpc_web };

const texts = [constants.watched_notes][]const u8{ "one", "two", "three" };

/// All the program holds, which `main` allocates once (decision 42). colibri reads and writes
/// each call until its round ends, so the calls live here.
const State = struct {
    app: board.App,
    /// What the program's calls share: the CPU features it detected (decision 51).
    client: connect.Client,
    rounds: Rounds,
    first: harness.Call(BoardService.wait_for_note, .{}),
    never: harness.Call(BoardService.wait_for_note, .{}),
    watch: harness.Call(BoardService.watch_notes, .{}),
    watcher: watch.Watcher,
    followers: [follow_protocols.len]follow.Follower,
    publish: [texts.len]harness.Call(BoardService.publish, .{}),

    /// Wakes a request of the in-memory server, as `colibri.Server.wake` does for a real one.
    pub fn wake(state: *State, request: colibri.server.RequestHandle) bool {
        return state.rounds.router.wake(&state.rounds.server.endpoint, request);
    }
};

pub fn main(init: std.process.Init) !void {
    // Not `create`, which fills all of State with the undefined pattern and so makes
    // each of its pages resident at the start (decision 48).
    const state_memory = init.arena.allocator().rawAlloc(@sizeOf(State), .of(State), @returnAddress()) orelse
        return error.OutOfMemory;
    const state: *State = @ptrCast(@alignCast(state_memory));
    // The program detects the CPU's features once, as it starts.
    state.app = .{ .cpu_features = .detect(), .host = .of(state) };
    // One client for every call, with the CPU features the program detected.
    state.client = .{ .cpu_features = state.app.cpu_features };
    try state.rounds.init(&state.app);
    defer state.rounds.deinit();
    try round(state, .{ .h11 = false, .h3 = false }, .h2);
    try round(state, .{ .h11 = false, .h2 = false }, .h3);
    std.debug.print("waiting: every call answered as expected over h2 and h3\n", .{});
}

fn round(state: *State, protocols: client.Protocols, expected: client.Protocol) !void {
    const rounds = &state.rounds;
    // Each round starts with an empty board.
    state.app.board = .{};
    state.app.waits = 0;
    try rounds.begin(protocols);
    try state.first.init(&state.client, {}, &.{ .codec = .json }, &.{.{}});
    try state.watch.init(&state.client, {}, &.{ .protocol = .grpc, .timeout_ns = constants.short_timeout_ns }, &.{.{}});
    try state.never.init(&state.client, {}, &.{ .protocol = .grpc_web, .timeout_ns = constants.short_timeout_ns }, &.{.{ .after_id = texts.len }});
    inline for (.{ "first", "watch", "never" }) |field| {
        const call = &@field(state, field).call;
        try rounds.request(&call.request, &call.response);
    }
    try state.watcher.begin(&state.client, rounds, constants.short_timeout_ns, &texts);
    for (&state.followers, follow_protocols) |*follower, protocol| try follower.begin(&state.client, rounds, protocol, &texts);
    for (&state.publish, texts) |*publish, text| {
        try publish.init(&state.client, {}, &.{}, &.{.{ .text = text }});
        try rounds.request(&publish.call.request, &publish.call.response);
    }
    try rounds.finish(expected);

    try check_first(state);
    try check_watch(state);
    try state.watcher.check();
    for (&state.followers) |*follower| try follower.check();
    var never = state.never.call.read(rounds.storage());
    if (try never.next(waiting.WaitForNoteResponse) != null) return error.CallWrong;
    try expect_late(&never);
    // Each of the four calls waited once at least, and each ended.
    if (state.app.waits < constants.watched_notes or state.app.readers != 0 or state.app.waiting.count() != 0) return error.CallWrong;
    std.debug.print("waiting: over {s}, 4 calls waited for the notes of {d} others\n", .{ @tagName(expected), texts.len });
    std.debug.print("waiting: over {s}, {d} open streams sent each note while their clients sent nothing\n", .{ @tagName(expected), follow_protocols.len });
}

fn check_first(state: *State) !void {
    var response = state.first.call.read(state.rounds.storage());
    const answer = try response.next(waiting.WaitForNoteResponse) orelse return error.CallWrong;
    try expect_note(answer.note, 0);
    try harness.expect_end(&response, waiting.WaitForNoteResponse);
}

/// The stream sent each note, and then its deadline ended it.
fn check_watch(state: *State) !void {
    var response = state.watch.call.read(state.rounds.storage());
    for (0..texts.len) |index| {
        const answer = try response.next(waiting.WatchNotesResponse) orelse return error.CallWrong;
        try expect_note(answer.note, index);
    }
    if (try response.next(waiting.WatchNotesResponse) != null) return error.CallWrong;
    try expect_late(&response);
}

fn expect_note(note: ?waiting.Note, index: usize) Error!void {
    const read = note orelse return error.CallWrong;
    if (read.id != index + 1 or !std.mem.eql(u8, read.text, texts[index])) return error.CallWrong;
}

fn expect_late(response: *const connect.client.Response) Error!void {
    const failure = response.failure orelse return error.CallWrong;
    if (failure.code != .deadline_exceeded) return error.CallWrong;
}
