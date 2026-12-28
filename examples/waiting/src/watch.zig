//! The check of WatchNotes read note by note: a client that sends one request, and reads each note as
//! another call publishes it. The deadline of the call ends the stream after the last note, so the
//! client must have read all of them before then.
const std = @import("std");
const connect = @import("connect_zig").connect;
const client = @import("connect_zig").colibri.client;
const harness = @import("harness");
const waiting = @import("waiting");

const Call = harness.Call(waiting.BoardService.watch_notes, .{});

pub const Watcher = struct {
    call: Call,
    reading: harness.ReadBuffers,
    texts: []const []const u8,
    read_count: usize,
    has_ended: bool,

    /// Starts the call, which ends after `timeout_ns`. It expects a note with each of `texts`, in order.
    pub fn begin(watcher: *Watcher, shared: *const connect.Client, rounds: anytype, timeout_ns: u64, texts: []const []const u8) !void {
        watcher.texts = texts;
        watcher.read_count = 0;
        watcher.has_ended = false;
        const call = &watcher.call.call;
        try watcher.call.init_server_stream(shared, {}, &.{ .protocol = .grpc, .timeout_ns = timeout_ns }, &.{});
        try call.start(rounds.pool());
        try rounds.listen(.{ .id = call.id, .context = watcher, .on_event = on_event });
    }

    fn on_event(context: *anyopaque, event: client.Event) anyerror!void {
        const watcher: *Watcher = @ptrCast(@alignCast(context));
        const call = &watcher.call.call;
        switch (event) {
            .headers => call.on_headers(watcher.reading.storage()),
            .body => |piece| {
                call.on_body(piece.len);
                try watcher.read_notes();
            },
            .finished => watcher.has_ended = true,
            else => return error.CallWrong,
        }
    }

    fn read_notes(watcher: *Watcher) !void {
        for (0..watcher.texts.len + 1) |_| {
            const answer = try watcher.call.call.reader.next(waiting.WatchNotesResponse) orelse return;
            const note = answer.note orelse return error.CallWrong;
            if (watcher.has_ended or watcher.read_count == watcher.texts.len) return error.CallWrong;
            if (!std.mem.eql(u8, note.text, watcher.texts[watcher.read_count])) return error.CallWrong;
            watcher.read_count += 1;
        }
        return error.CallWrong;
    }

    /// Checks that each note arrived while the stream was open, and that its deadline ended it.
    pub fn check(watcher: *Watcher) !void {
        if (!watcher.has_ended or watcher.read_count != watcher.texts.len) return error.CallWrong;
        var response = watcher.call.call.read(watcher.reading.storage());
        if (try response.next(waiting.WatchNotesResponse) != null) return error.CallWrong;
        const failure = response.failure orelse return error.CallWrong;
        if (failure.code != .deadline_exceeded) return error.CallWrong;
    }
};
