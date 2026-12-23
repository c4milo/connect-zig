//! The handlers of waiting.v1.BoardService. The generator oruga reads this file, and writes the
//! one that the program builds: there, each function with an `await` returns a state machine that
//! connect-zig runs. A function with no `await` stays as it is.
const connect = @import("connect_zig").connect;
const rpc = @import("connect_zig").connect_colibri;
const waiting = @import("waiting");
const board = @import("board");
const await = @import("oruga").await;
const App = board.App;

/// It never waits, so it returns its error as each handler does.
pub fn publish(app: *App, _: *rpc.Context, request: *const rpc.Request(waiting.PublishRequest), response: *rpc.Response(waiting.PublishResponse)) ?connect.RpcError {
    const note = app.publish(request.message.text) catch return .{ .code = .invalid_argument, .message = "the text is too long" };
    response.message = .{ .note = .{ .id = note.id, .text = request.message.text } };
    return null;
}

/// A unary call that answers once a note is there. At its deadline, or when its client leaves,
/// the `await` ends with `error.Stopped`, and the `defer` runs.
pub fn wait_for_note(app: *App, ctx: *rpc.Context, request: *const rpc.Request(waiting.WaitForNoteRequest), response: *rpc.Response(waiting.WaitForNoteResponse)) !void {
    if (request.message.after_id < 0) return ctx.fail(.{ .code = .invalid_argument, .message = "after_id is negative" });
    app.readers += 1;
    defer app.readers -= 1;
    const note = try await(board.NextNote{ .app = app, .token = ctx.wait_token(), .after_id = request.message.after_id });
    response.message = .{ .note = .{ .id = note.id, .text = try ctx.copy(note.text()) } };
}

/// A server stream. A client that reads slowly holds back the `send`, and so the handler.
pub fn watch_notes(app: *App, ctx: *rpc.Context, request: *const rpc.Request(waiting.WatchNotesRequest), stream: *rpc.WaitingResponseStream(waiting.WatchNotesResponse)) !void {
    app.readers += 1;
    defer app.readers -= 1;
    var after_id = request.message.after_id;
    // Bounded: the call ends at its deadline long before the last pass.
    for (0..board.constants.watched_notes_max) |_| {
        const note = try await(board.NextNote{ .app = app, .token = ctx.wait_token(), .after_id = after_id });
        const message: waiting.WatchNotesResponse = .{ .note = .{ .id = note.id, .text = note.text() } };
        try await(stream.send(&message));
        after_id = note.id;
    }
}
