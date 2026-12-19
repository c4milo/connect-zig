//! The WebSocket round: Chat as a browser calls it. A browser's `fetch` sends no request stream,
//! so Connect carries a client-streaming or a bidirectional call from a browser over one
//! WebSocket connection (Connect protocol, "WebSocket Streaming RPCs"; decision 60). The service
//! serves it with the handler of its POST route: `Service(App).websocket_routes`.
//!
//! connect-zig's client does not speak WebSocket yet, so this file is the client. It writes the
//! handshake as text, and the frames through colibri's `websocket.Connection`. Each message
//! starts with a marker: `M` holds the call's headers, `B` one message, `C` ends the client's
//! stream, and `S` ends the call with its trailers or its error.
const std = @import("std");
const websocket = @import("connect_zig").colibri.websocket;
const CpuFeatures = @import("connect_zig").CpuFeatures;
const harness = @import("harness");
const streaming = @import("streaming");
const constants = @import("constants.zig");
const app_file = @import("app.zig");

const Rounds = harness.Rounds(app_file.App, app_file.Router);

/// RFC 6455 §1.3's sample key, and the `Sec-WebSocket-Accept` that answers it.
const key = "dGhlIHNhbXBsZSBub25jZQ==";
const accept = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=";
/// The handshake: a GET of the method's path that asks the upgrade. The subprotocol names
/// Connect over WebSocket, version 1, and the JSON codec.
const handshake = "GET " ++ streaming.StreamingService.chat.path() ++ " HTTP/1.1\r\n" ++
    "Host: example.test\r\n" ++
    "Upgrade: websocket\r\n" ++
    "Connection: Upgrade\r\n" ++
    "Sec-WebSocket-Version: 13\r\n" ++
    "Sec-WebSocket-Key: " ++ key ++ "\r\n" ++
    "Sec-WebSocket-Protocol: connectrpc.1+json\r\n" ++
    "\r\n";
/// What the client sends: no header, three lines, and the end of its stream.
const sent = [_][]const u8{ "M[]", "B{\"text\":\"hello\"}", "B{\"text\":\"how are you\"}", "B{\"text\":\"goodbye\"}", "C" };
/// What the server answers: no header, each echo, the goodbye, and the call's trailers.
const answers = [_][]const u8{
    "M[]",
    "B{\"text\":\"echo: hello\"}",
    "B{\"text\":\"echo: how are you\"}",
    "B{\"text\":\"echo: goodbye\"}",
    "B{\"text\":\"bye after 3\"}",
    "S{\"metadata\":{\"chat-turns\":[\"some\"],\"call-received\":[\"3\"],\"call-sent\":[\"4\"]}}",
};
/// RFC 6455 §5.3: a client masks each frame, with a key that a real client draws anew.
const mask_key: websocket.frame.MaskKey = "\x37\xfa\x21\x3d".*;
/// The octets of the frames the client writes at once, and of one message it reads.
const frames_len_max = 256;
const message_len_max = 256;
/// The server's turns the client waits for an answer, at most.
const turns_max = 16;

pub const Error = error{CallWrong};

/// The client's end of the connection and its memory, which the program's `State` holds.
pub const Client = struct {
    connection: websocket.Connection,
    /// The frames the client writes at once.
    frames: [frames_len_max]u8,
    /// One message of the server, copied out of the link's queue.
    kept: [message_len_max]u8,
};

/// Runs one Chat call over a WebSocket connection, and checks each message of the answer.
pub fn round(rounds: *Rounds, client: *Client, cpu_features: CpuFeatures) !void {
    const ended_before = rounds.server.ended();
    try rounds.server.accept();
    try rounds.link.send(.client, handshake);
    try expect_upgrade(rounds);
    client.connection.init(.{ .role = .client, .message_len_max = message_len_max, .cpu_features = cpu_features });
    var len: usize = 0;
    for (sent) |message| {
        const written = try client.connection.write_data(client.frames[len..], message, .{ .kind = .text, .mask_key = mask_key });
        if (!written.ended) return error.CallWrong;
        len += written.written;
    }
    try rounds.link.send(.client, client.frames[0..len]);
    for (answers) |answer| try expect_message(rounds, client, answer);
    try expect_close(rounds, client);
    // The Close frame that answers the server's, and then the client closes its socket.
    try rounds.link.send(.client, client.frames[0..client.connection.write_pending(&client.frames, mask_key)]);
    try rounds.server.turn();
    rounds.server.peer_closed();
    try rounds.server.turn();
    if (rounds.server.ended() != ended_before + 1) return error.CallWrong;
}

/// Reads the server's 101, whose `Sec-WebSocket-Accept` proves it read the key (RFC 6455
/// §4.2.2), and whose subprotocol is the one the client offered.
fn expect_upgrade(rounds: *Rounds) !void {
    const head_end = "\r\n\r\n";
    for (0..turns_max) |_| {
        try rounds.server.turn();
        const octets = try rounds.link.receive(.client);
        const end = std.mem.indexOf(u8, octets, head_end) orelse continue;
        const head = octets[0 .. end + head_end.len];
        if (!std.mem.startsWith(u8, head, "HTTP/1.1 101 ")) return error.CallWrong;
        if (std.ascii.indexOfIgnoreCase(head, "sec-websocket-accept: " ++ accept ++ "\r\n") == null) return error.CallWrong;
        if (std.ascii.indexOfIgnoreCase(head, "sec-websocket-protocol: connectrpc.1+json\r\n") == null) return error.CallWrong;
        rounds.link.consume(.client, head.len);
        return;
    }
    return error.CallWrong;
}

/// Reads the server's next event, once the frames that hold it arrived. A message's octets are
/// copied into `client.kept`: the event points into the link's queue, which `consume` moves.
fn next_event(rounds: *Rounds, client: *Client) !websocket.Connection.Event {
    for (0..turns_max) |_| {
        const octets = try rounds.link.receive(.client);
        const received = try client.connection.receive(octets, &client.kept);
        const event = if (received.event) |found| try keep(found, &client.kept) else null;
        rounds.link.consume(.client, received.consumed);
        if (event) |found| return found;
        if (received.consumed == 0) try rounds.server.turn();
    }
    return error.CallWrong;
}

fn keep(event: websocket.Connection.Event, kept: []u8) !websocket.Connection.Event {
    const bytes = switch (event) {
        .data => |bytes| bytes,
        else => return event,
    };
    if (bytes.len > kept.len) return error.CallWrong;
    @memmove(kept[0..bytes.len], bytes);
    return .{ .data = kept[0..bytes.len] };
}

/// Requires the server's next message to be the text `expected`, in one frame.
fn expect_message(rounds: *Rounds, client: *Client, expected: []const u8) !void {
    const start = try next_event(rounds, client);
    if (start != .message or start.message != .text) return error.CallWrong;
    const data = try next_event(rounds, client);
    if (data != .data or !std.mem.eql(u8, data.data, expected)) return error.CallWrong;
    if (try next_event(rounds, client) != .end) return error.CallWrong;
}

/// Requires the server's Close frame, with the status code of a call that ended in order
/// (Connect protocol, "Connection Closure").
fn expect_close(rounds: *Rounds, client: *Client) !void {
    const close = try next_event(rounds, client);
    if (close != .close or close.close.code != .normal) return error.CallWrong;
}
