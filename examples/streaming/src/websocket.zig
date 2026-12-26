//! The WebSocket round: Chat over one WebSocket connection, which the GET of the method's path
//! opens on HTTP/1.1 (Connect protocol, "WebSocket Streaming RPCs"). A browser's `fetch` sends no
//! request stream, so Connect carries a client-streaming or a bidirectional call from a browser
//! this way. A program whose network carries HTTP/1.1 alone gets a full-duplex stream the same
//! way. The service serves the call with the handler of its POST route:
//! `Service(App).websocket_routes` (decision 60).
//!
//! The client is `rpc.ClientWebSocketCall` (decision 61). The program drives it as it drives a
//! streamed `ClientCall`: it passes each event of the exchange on, sends each line with the
//! call's `Sender` once the `headers` event arrived, and reads each answer as its piece arrives,
//! with `on_read` after it read. Over h11 this stream is full-duplex: the client reads the answer
//! to each line before it sends the next one, which a POST over h11 cannot do.
const std = @import("std");
const connect = @import("connect_zig").connect;
const client = @import("connect_zig").colibri.client;
const rpc = @import("connect_zig").connect_colibri;
const harness = @import("harness");
const streaming = @import("streaming");
const service = @import("streaming_service");
const constants = @import("constants.zig");
const program = @import("main.zig");
const lines = program.lines;
const echoes = program.echoes;

const Call = rpc.ClientWebSocketCall(streaming.StreamingService.chat, .{});
/// The passes of `read_answers` for each answer: the read, and a piece that the call held.
const reads_per_answer = 2;

/// One Chat call over WebSocket and what it saw. The program keeps it in its state, so the call
/// and its buffers stay in place until the round ends.
pub const Chat = struct {
    call: Call,
    /// The source of the handshake's nonce and of each frame's masking key (RFC 6455 §10.3),
    /// which the program seeds from the system once.
    csprng: std.Random.DefaultCsprng,
    request_frames: [constants.websocket_buffer_len]u8,
    request_message: [constants.websocket_buffer_len]u8,
    request_work: [constants.websocket_buffer_len]u8,
    target: [constants.websocket_buffer_len]u8,
    response_headers: [constants.websocket_buffer_len]u8,
    response_messages: [constants.websocket_buffer_len]u8,
    piece: [constants.websocket_piece_len]u8,
    metadata: [constants.websocket_buffer_len]u8,
    metadata_entries: [constants.websocket_entries_max]connect.Header,
    reading: harness.ReadBuffers,
    sent: u32,
    answered: u32,
    answered_at_send: [lines.len]u32,
    closed: bool,
    ended: bool,

    /// Starts the call on the round's pool, whose protocols are h11 alone. The handshake's GET
    /// leaves at once, and the first line waits for its answer.
    pub fn begin(chat: *Chat, shared: *const connect.Client, rounds: *program.Rounds) !void {
        chat.sent = 0;
        chat.answered = 0;
        chat.closed = false;
        chat.ended = false;
        const random: rpc.ClientWebSocketRandom = .{ .context = chat, .fill_fn = fill_random };
        try chat.call.init(shared, {}, &.{ .codec = .json }, &.{}, random, &.{
            .request = .{
                .body = &chat.request_frames,
                .scratch = .{ .message = &chat.request_message, .work = &chat.request_work, .tokens = &.{} },
                .values = &chat.target,
            },
            .headers = &chat.response_headers,
            .body = &chat.response_messages,
            .piece = &chat.piece,
            .metadata = &chat.metadata,
            .metadata_entries = &chat.metadata_entries,
        });
        try chat.call.start(rounds.pool());
        try rounds.listen(.{ .id = chat.call.id, .context = chat, .on_event = on_event });
    }

    fn fill_random(context: *anyopaque, octets: []u8) void {
        const chat: *Chat = @ptrCast(@alignCast(context));
        chat.csprng.random().bytes(octets);
    }

    fn on_event(context: *anyopaque, event: client.Event) anyerror!void {
        const chat: *Chat = @ptrCast(@alignCast(context));
        switch (event) {
            // The server's 101 arrived, so the tunnel is open: the first line goes.
            .headers => {
                chat.call.on_headers(chat.reading.storage());
                try chat.send_next();
            },
            .body_taken => try chat.call.on_body_taken(),
            .body => |piece| {
                chat.call.on_body(piece.len);
                try chat.read_answers();
            },
            .finished => chat.ended = true,
            else => return error.CallWrong,
        }
    }

    /// Sends the next line, or ends the client's stream once every line went.
    fn send_next(chat: *Chat) !void {
        var sender = chat.call.sender();
        if (chat.sent == lines.len) {
            try sender.close_send();
            chat.closed = true;
            return;
        }
        try sender.send(&lines[chat.sent]);
        chat.answered_at_send[chat.sent] = chat.answered;
        chat.sent += 1;
    }

    /// Reads each answer that arrived whole. Each one lets the next line go. Once it read them,
    /// the call takes a piece that it held while its response buffer had no space (decision 61).
    fn read_answers(chat: *Chat) !void {
        // Bounded: each pass reads an answer, or the call takes a piece it held, once for each
        // answer at most.
        for (0..reads_per_answer * (echoes.len + 1)) |_| {
            const answer = try chat.call.reader.next(streaming.ChatMessage) orelse {
                if (chat.call.on_read()) continue;
                return;
            };
            if (chat.answered == echoes.len) return error.CallWrong;
            if (!std.mem.eql(u8, answer.text, echoes[chat.answered])) return error.CallWrong;
            chat.answered += 1;
            if (!chat.closed) try chat.send_next();
        }
        return error.CallWrong;
    }

    /// Checks what the call read, once the round finished.
    pub fn check(chat: *Chat) !void {
        if (!chat.ended or chat.answered != echoes.len) return error.CallWrong;
        // Full-duplex: the answer to each line came before the next line went.
        for (chat.answered_at_send, 0..) |answered, index| {
            if (answered != index) return error.CallWrong;
        }
        var response = chat.call.read(chat.reading.storage());
        try harness.expect_end(&response, streaming.ChatMessage);
        // The call's trailers arrive in the server's last message.
        try harness.expect_trailer(response.metadata, service.turns_trailer, "some");
        try harness.expect_trailer(response.metadata, service.received_trailer, "3");
        try harness.expect_trailer(response.metadata, service.sent_trailer, "4");
    }
};
