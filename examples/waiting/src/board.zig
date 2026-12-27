//! What the handlers wait for: a board of notes in memory, whose readers wait for the next note.
//! A program with a database has the same parts. A query takes the call's token, the client of
//! the database keeps it, and the program's loop wakes the call when the answer is there.
const server = @import("connect_zig").colibri.server;
const CpuFeatures = @import("connect_zig").CpuFeatures;
const rpc = @import("connect_zig").connect_colibri;
const notes = @import("notes.zig");
pub const constants = @import("constants.zig");
pub const Note = notes.Note;

/// What the routes read.
pub const App = struct {
    /// The CPU features the routes read and write each message with, stdx's type. The program
    /// detects them once, as it starts.
    cpu_features: CpuFeatures,
    /// The calls whose handlers wait. The routes find the pool under this name.
    waiting: rpc.WaitingCalls(.{ .calls = constants.waiting_calls, .call_bytes = constants.waiting_call_bytes }) = .{},
    board: notes.Board = .{},
    /// What serves the routes, whose `wake` runs a call again.
    host: Host,
    /// The calls that wait for a note, which each handler counts.
    readers: u32 = 0,
    /// The calls that had to wait, of all that asked for a note.
    waits: u32 = 0,

    /// Puts a note on the board, and wakes each call that waits for one.
    pub fn publish(app: *App, text: []const u8) error{NoteTooLong}!Note {
        const note = try app.board.add(text);
        for (&app.board.readers) |*reader| {
            const token = reader.* orelse continue;
            reader.* = null;
            // False when the call ended. colibri runs each call later, and not inside `wake`.
            _ = app.waiting.wake(app, app.host, token, 0);
        }
        for (&app.board.followers) |*follower| {
            // The stream's `next` runs again. A handle of a stream that ended wakes nothing.
            _ = app.host.wake(follower.*);
            follower.* = .none;
        }
        return note;
    }
};

/// The next note, as a thing to wait for: a struct with `WaitResult`, `wait_poll` and `wait_stop`.
pub const NextNote = struct {
    app: *App,
    token: u64,
    after_id: i64,
    is_stopped: bool = false,

    pub const WaitResult = error{Stopped}!Note;

    /// Asks for the note, and returns null while it is not there. The first call starts the wait.
    pub fn wait_poll(next: *NextNote) ?WaitResult {
        if (next.is_stopped) return error.Stopped;
        if (next.app.board.after(next.after_id)) |note| return note;
        next.app.waits += 1;
        for (&next.app.board.readers) |*reader| {
            if (reader.* == null or reader.* == next.token) {
                reader.* = next.token;
                return null;
            }
        }
        // The board holds a token for each call of the pool.
        unreachable;
    }

    /// Ends the wait early: the next poll returns `error.Stopped`.
    pub fn wait_stop(next: *NextNote) void {
        next.is_stopped = true;
        for (&next.app.board.readers) |*reader| {
            if (reader.* == next.token) reader.* = null;
        }
    }
};

/// The server that wakes a request, with no type of it: `main.zig` and `serve.zig` each have
/// their own.
pub const Host = struct {
    pointer: *anyopaque,
    wake_fn: *const fn (pointer: *anyopaque, request: server.RequestHandle) bool,

    /// `serving` is a pointer with a `wake` that takes a request's handle.
    pub fn of(serving: anytype) Host {
        const Typed = struct {
            fn wake(pointer: *anyopaque, request: server.RequestHandle) bool {
                const typed: @TypeOf(serving) = @ptrCast(@alignCast(pointer));
                return typed.wake(request);
            }
        };
        return .{ .pointer = serving, .wake_fn = Typed.wake };
    }

    pub fn wake(host: Host, request: server.RequestHandle) bool {
        return host.wake_fn(host.pointer, request);
    }
};
