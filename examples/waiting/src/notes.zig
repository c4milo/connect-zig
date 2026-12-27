//! The notes of the board, in memory, and the calls that wait for the next one.
const std = @import("std");
const server = @import("connect_zig").colibri.server;
const constants = @import("constants.zig");

pub const Note = struct {
    /// The notes count from 1.
    id: i64 = 0,
    text_octets: [constants.note_text_len_max]u8 = undefined,
    text_len: usize = 0,

    pub fn text(note: *const Note) []const u8 {
        return note.text_octets[0..note.text_len];
    }
};

pub const Board = struct {
    notes: [constants.board_notes]Note = @splat(.{}),
    last_id: i64 = 0,
    /// The tokens of the calls that wait for the next note.
    readers: [constants.waiting_calls]?u64 = @splat(null),
    /// The open streams that wait for the next note, indexed by the entry of the request in the
    /// router. A later stream with the same entry overwrites one that ended.
    followers: [constants.requests]server.RequestHandle = @splat(.none),

    pub fn add(board: *Board, text: []const u8) error{NoteTooLong}!Note {
        if (text.len > constants.note_text_len_max) return error.NoteTooLong;
        board.last_id += 1;
        const note = board.place_of(board.last_id);
        note.* = .{ .id = board.last_id, .text_len = text.len };
        @memcpy(note.text_octets[0..text.len], text);
        return note.*;
    }

    /// Keeps the stream that the next note wakes.
    pub fn follow(board: *Board, stream: server.RequestHandle) void {
        board.followers[stream.entry] = stream;
    }

    fn place_of(board: *Board, id: i64) *Note {
        return &board.notes[@intCast(@mod(id, constants.board_notes))];
    }

    /// The oldest note after `after_id` that the board still has.
    pub fn after(board: *Board, after_id: i64) ?Note {
        const oldest = @max(board.last_id - constants.board_notes + 1, 1);
        const id = @max(after_id +| 1, oldest);
        if (id > board.last_id) return null;
        return board.place_of(id).*;
    }
};

const testing = std.testing;

test "a reader gets the note after its last one, or the oldest that the board keeps" {
    var board: Board = .{};
    try testing.expectEqual(null, board.after(0));
    for (0..constants.board_notes + 1) |_| _ = try board.add("n");
    try testing.expectEqual(2, board.after(0).?.id);
    try testing.expectEqual(constants.board_notes + 1, board.after(constants.board_notes).?.id);
    try testing.expectEqual(null, board.after(constants.board_notes + 1));
    try testing.expectError(error.NoteTooLong, board.add(&@as([constants.note_text_len_max + 1]u8, @splat('n'))));
}
