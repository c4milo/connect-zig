//! The check of FollowNotes: a client that names its last note once, and then sends nothing. The
//! server sends it each note when another call publishes it. The client ends its stream once it
//! read the last one, so the round ends only when the server sent all of them on an open stream.
const std = @import("std");
const connect = @import("connect_zig").connect;
const client = @import("connect_zig").colibri.client;
const harness = @import("harness");
const waiting = @import("waiting");

const Call = harness.Call(waiting.BoardService.follow_notes, .{});

pub const Follower = struct {
    call: Call,
    reading: harness.ReadBuffers,
    texts: []const []const u8,
    read_count: usize,
    has_ended: bool,

    /// Starts the call over `protocol`. It expects a note with each of `texts`, in order.
    pub fn begin(follower: *Follower, shared: *const connect.Client, rounds: anytype, protocol: connect.Protocol, texts: []const []const u8) !void {
        follower.texts = texts;
        follower.read_count = 0;
        follower.has_ended = false;
        const call = &follower.call.call;
        try follower.call.init_stream(shared, {}, &.{ .protocol = protocol });
        try call.start(rounds.pool());
        try rounds.listen(.{ .id = call.id, .context = follower, .on_event = on_event });
        var sender = call.sender();
        try sender.send(&.{ .after_id = 0 });
    }

    fn on_event(context: *anyopaque, event: client.Event) anyerror!void {
        const follower: *Follower = @ptrCast(@alignCast(context));
        const call = &follower.call.call;
        switch (event) {
            .headers => call.on_headers(follower.reading.storage()),
            .body_taken => try call.on_body_taken(),
            .body => |piece| {
                call.on_body(piece.len);
                try follower.read_notes();
            },
            .finished => follower.has_ended = true,
            else => return error.CallWrong,
        }
    }

    fn read_notes(follower: *Follower) !void {
        const call = &follower.call.call;
        for (0..follower.texts.len + 1) |_| {
            const answer = try call.reader.next(waiting.FollowNotesResponse) orelse return;
            const note = answer.note orelse return error.CallWrong;
            if (follower.read_count == follower.texts.len) return error.CallWrong;
            if (!std.mem.eql(u8, note.text, follower.texts[follower.read_count])) return error.CallWrong;
            follower.read_count += 1;
            if (follower.read_count < follower.texts.len) continue;
            var sender = call.sender();
            try sender.close_send();
        }
        return error.CallWrong;
    }

    pub fn check(follower: *Follower) !void {
        if (!follower.has_ended or follower.read_count != follower.texts.len) return error.CallWrong;
        var response = follower.call.call.read(follower.reading.storage());
        try harness.expect_end(&response, waiting.FollowNotesResponse);
    }
};
