//! A client call over one WebSocket connection of colibri's `client.ConnectionPool` (decision
//! 61; Connect protocol, "WebSocket Streaming RPCs"). A program on infrastructure that carries
//! HTTP/1.1 alone runs a client or a bidirectional stream this way, full-duplex, as a browser
//! does.
//!
//! The call asks the upgrade with colibri's `Request.websocket` (colibri decision 191), which a
//! pool carries while its protocols are h11 alone. The 101 opens the tunnel, and colibri's
//! `websocket.Connection` reads and writes its frames. A connection carries one call.
//!
//! The program drives the call as it drives a streamed `ClientCall`. It hands the call to the
//! pool with `start`, and passes each event of the exchange on: `headers` to `on_headers`,
//! `body` to `on_body`, and `body_taken` to `on_body_taken`. From the `headers` event on it
//! writes each message with the call's `Sender`, and reads each answer with `reader.next`. Once
//! it read, it calls `on_read`: a message that the response buffer had no room for then arrives.
//! The response's headers are in `metadata` once the server's M message arrived. After the
//! `finished` event, `read` gives the outcome.
const std = @import("std");
const assert = std.debug.assert;
const connect = @import("connect");
const client = @import("colibri").client;
const http = @import("colibri").http;
const websocket = @import("colibri").websocket;
const client_call = @import("client_call.zig");
const client_stream = @import("client_stream.zig");
const send_file = @import("client_websocket_send.zig");
const receive_file = @import("client_websocket_receive.zig");
const room_file = @import("client_websocket_room.zig");
const constants = @import("constants.zig");

/// The source of a call's random octets: the nonce of its handshake (RFC 6455 §4.1) and the
/// masking key of each frame it writes (§5.3). The program gives a cryptographically secure
/// one, since §10.3 asks for keys that the peer's data cannot predict. The module reads no
/// random source itself (CLAUDE.md, non-negotiable 4).
pub const Random = struct {
    context: *anyopaque,
    fill_fn: *const fn (context: *anyopaque, octets: []u8) void,

    /// Writes random octets over `octets`.
    pub fn fill(random: Random, octets: []u8) void {
        random.fill_fn(random.context, octets);
    }
};

pub const Buffers = struct {
    /// What the call writes. `body` holds the frames that wait for the pool: a frame's header and
    /// one octet at least, and a message longer than it leaves as fragments. `scratch.message`
    /// holds the message being written: the M message, then each B message. `values` holds the
    /// handshake's target.
    request: connect.client.Buffers,
    /// The header section of the handshake's response, each line's name and value and four
    /// octets (colibri decision 152).
    headers: []u8,
    /// The response's messages that the program has not read, each in an envelope, and the body
    /// of a response that refused the handshake. It holds the longest message the call reads
    /// and an envelope's prefix. A message that arrives while the program's unread messages
    /// leave it too little room waits until the program read.
    body: []u8,
    /// Where colibri writes each piece of the tunnel, which the call reads and gives back at
    /// once.
    piece: []u8,
    /// The names and the values of the response's headers, from the server's M message.
    metadata: []u8,
    /// One entry for each value of the response's headers.
    metadata_entries: []connect.Header,
};

/// What `init` returns: a request that does not build, or headers that an M message does not
/// hold (Connect protocol, "WebSocket-Metadata" and "Request Metadata and Allow List").
pub const InitError = connect.client.RequestError || connect.websocket.metadata.EncodeError;

/// Where a call stands in its tunnel.
pub const Phase = enum {
    /// The handshake's response has not arrived.
    handshake,
    /// The 101 arrived, and the call runs.
    open,
    /// A Close frame is owed or left, or the call hung up. The piece that holds the Close
    /// frame ends the request body, and colibri then closes the connection. The call reads no
    /// frame more.
    closing,
    /// The response was no 101, and `read` reads its status and its body.
    refused,
};

/// What a call keeps of its tunnel beside colibri's connection.
pub const Tunnel = struct {
    phase: Phase = .handshake,
    /// Where the server's messages stand (Connect protocol, "Message Ordering and
    /// Cardinality").
    order: connect.websocket.ClientState = .awaiting_metadata,
    /// The message that waits for room in the request buffer: the octets of it that no frame
    /// took yet, a slice of the call's scratch. Null once its last frame is written.
    unsent: ?[]const u8 = null,
    unsent_type: connect.websocket.FrameType = .text,
    /// `close_send` ran, and the C message waits behind the message before it.
    end_owed: bool = false,
    end_sent: bool = false,
    /// The status code and the reason of this side's own Close frame, from the tunnel's close
    /// on.
    close_code: ?connect.websocket.CloseCode = null,
    close_reason: []const u8 = "",
    /// The program canceled the call before the handshake's response.
    canceled: bool = false,
    /// The call's outcome where the server's S message does not decide it: the first failure
    /// of the tunnel. The reader gives the outcome of an S message that arrived whole, whatever
    /// this names.
    failure: ?connect.RpcError = null,
    /// The B messages of the response that arrived.
    bodies: u64 = 0,
    /// The `headers` event arrived, and the reader exists.
    headers_seen: bool = false,
    /// The interceptors' `on_response` ran.
    response_seen: bool = false,
    /// The octets of the tunnel that wait for the rest of a frame's header or of a control
    /// frame, or for room in the response buffer.
    input: [constants.websocket_input_bytes]u8 = undefined,
    input_len: usize = 0,
    /// The piece that the call holds while it waits for room in the response buffer.
    hold: room_file.Hold = .{},
};

/// The header lines of the handshake that the call writes: its version, its key and its
/// subprotocol (Connect protocol, "WebSocket-Request"). colibri writes Upgrade and Connection.
const handshake_fields_len = 3;

/// statuscodes.md, UNAVAILABLE; Connect protocol, "Connection Closure": a client MUST treat a
/// connection closing without S as a failed RPC, and MUST report `unavailable`.
const closed_without_end: connect.RpcError = .{ .code = .unavailable, .message = "the connection ended before the end of the stream" };

/// One call of `method` over WebSocket. The program keeps it in place from `init` until
/// colibri's `finished` event for its request, since colibri reads `request` and writes
/// `response` until then.
pub fn ClientWebSocketCall(comptime method: connect.Method, comptime call_options: client_call.Options) type {
    // Connect protocol, "WebSocket Streaming RPCs": clients MUST NOT open a WebSocket connection
    // for unary or server-streaming RPCs.
    comptime assert(connect.websocket.carries(method.stream_type));
    const interceptors = call_options.interceptors;
    return struct {
        const Self = @This();
        pub const rpc_method = method;

        /// A copy of the program's client: its CPU features and its codecs.
        client: connect.Client,
        options: connect.client.Options,
        /// What the interceptors' hooks get first, from `init` until the call ends.
        context: call_options.Context,
        /// The handshake as an interceptor's `on_request` sees it: the GET's target, and the
        /// headers that the M message carries.
        call: connect.client.Request,
        request: client.Request,
        response: client.Response,
        fields: [handshake_fields_len]http.Field,
        key: websocket.handshake.Key,
        random: Random,
        /// The pool `start` handed the call to, and the id it gave.
        pool: *call_options.pool = undefined,
        id: client.RequestId = undefined,
        connection: websocket.Connection = undefined,
        tunnel: Tunnel,
        outgoing: client_stream.Outgoing,
        inbox: receive_file.Inbox,
        scratch: connect.Scratch,
        /// The reader of the response's messages, from the `headers` event on.
        reader: connect.client.Response = undefined,
        /// The response's headers, once the server's M message arrived: one entry for each
        /// value (Connect protocol, "Response Metadata"). The response's trailers are the
        /// reader's `metadata`, once it read the S message.
        metadata: []const connect.Header,
        metadata_octets: []u8,
        metadata_entries: []connect.Header,

        /// Writes the messages of the call's request, as a streamed `ClientCall`'s `Sender`
        /// does. Each one goes to the pool at once, or with the next `body_taken` event while
        /// the pool still holds the piece before it.
        pub const Sender = struct {
            call: *Self,

            /// `TunnelNotOpen` says the `headers` event has not arrived. `PieceHeld` says the
            /// message before this one still waits for room, which the next `body_taken` event
            /// gives. `BodyStopped` says the call ended, and `BodyEnded` that `close_send` ran.
            pub fn send(stream: *Sender, message: *const method.Request) client_call.SendError!void {
                return send_file.send(method.Request, stream.call, message);
            }

            /// Ends the request stream with the C message (Connect protocol, "End of Stream and
            /// Cancellation").
            pub fn close_send(stream: *Sender) client_call.SendError!void {
                return send_file.close_send(stream.call);
            }
        };

        /// Builds the handshake of a call, with `shared`, the client the program made once.
        /// `options` names the codec, the timeout that the handshake's query carries, and the
        /// request's headers, which the M message carries with those the interceptors add.
        /// Connect over WebSocket has no compression of a message, so `request_coding` is
        /// identity. `random` gives the handshake's nonce and each frame's masking key.
        pub fn init(self: *Self, shared: *const connect.Client, context: call_options.Context, options: *const connect.client.Options, random: Random, buffers: *const Buffers) InitError!void {
            // Connect protocol, "Compression and Size Limits": there is no message-level
            // compression, and "WebSocket-Request": the handshake is no Unary-Get-Request.
            assert(options.protocol == .connect);
            assert(options.request_coding == .identity);
            assert(!options.use_get);
            assert(buffers.piece.len > 0);
            self.client = shared.*;
            self.context = context;
            self.options = options.*;
            self.random = random;
            const speaks: connect.Speaks = .{ .protocol = .connect, .codec = options.codec, .enveloped = true, .stream_type = method.stream_type };
            self.call = .{ .speaks = speaks, .http_method = "GET", .target = try target_of(comptime method.path(), options.timeout_ns, buffers.request.values), .body = "" };
            try add_headers(&self.call, options.headers);
            try client_call.run_on_request(interceptors, context, &self.call);
            // Connect protocol, "Request Metadata and Allow List": the handshake carries no
            // application header, so each one goes in the M message.
            const metadata_text = try connect.websocket.write_metadata(.client, self.call.headers(), buffers.request.scratch.message, shared.cpu_features);
            self.tunnel = .{ .unsent = metadata_text, .unsent_type = .text };
            var nonce: websocket.handshake.Nonce = @splat(0);
            random.fill(&nonce);
            self.key = websocket.handshake.key_of(&nonce);
            // Connect protocol, "WebSocket-Request": the version, the key, and one subprotocol
            // token, which names the codec. The client sends no `Connect-*` header.
            self.fields = .{
                .{ .name = "sec-websocket-version", .value = websocket.handshake.version },
                .{ .name = "sec-websocket-key", .value = &self.key },
                .{ .name = "sec-websocket-protocol", .value = connect.websocket.token(options.codec) },
            };
            self.request = .{
                .method = self.call.http_method,
                .path = self.call.target,
                .headers = &self.fields,
                .streamed = .{ .request = true, .response = true },
                .websocket = true,
            };
            self.response = .{ .headers = .{ .buffer = buffers.headers }, .body = buffers.piece };
            self.outgoing = .{ .room = buffers.request.body };
            self.inbox = .{ .body = buffers.body };
            self.scratch = buffers.request.scratch;
            self.metadata = &.{};
            self.metadata_octets = buffers.metadata;
            self.metadata_entries = buffers.metadata_entries;
        }

        /// Hands the call to `pool`, and keeps the id it gives. The pool takes the call while
        /// its protocols are h11 alone (colibri decision 191). The call stays in place until
        /// the pool reports it `finished`.
        pub fn start(self: *Self, pool: *call_options.pool) client.RequestError!void {
            self.id = try pool.request(&self.request, &self.response);
            self.pool = pool;
        }

        /// The writer of the call's request messages.
        pub fn sender(self: *Self) Sender {
            return .{ .call = self };
        }

        /// The pool's `body_taken` event for the call: the frames that wait go as the next
        /// piece.
        pub fn on_body_taken(self: *Self) client_call.SendError!void {
            return send_file.on_body_taken(self);
        }

        /// The pool's `headers` event for the call: the handshake's response arrived. A 101
        /// that answers the handshake opens the tunnel, and the M message leaves. `reader` then
        /// reads each message as its piece arrives, with `storage`, which the call keeps until
        /// it ends. The longest message the call reads is `storage.scratch.message`'s length,
        /// the M message and the S message included.
        pub fn on_headers(self: *Self, storage: connect.client.Storage) void {
            assert(!self.tunnel.headers_seen);
            self.tunnel.headers_seen = true;
            self.reader = self.client.response(self.call.speaks, &.{ .status = connect.constants.protocol.status.ok, .headers = .{ .context = self, .find_fn = find_none }, .body = "", .streamed = true }, &storage);
            receive_file.on_headers(self);
        }

        /// The pool's `body` event for the call: a piece of `len` octets of the tunnel. The
        /// call reads its frames, and gives the piece back to the pool. A message that its
        /// response buffer has no room for waits: the call holds the piece, so the pool reads no
        /// more, until the program read and called `on_read`. A message `reader.next` returned
        /// before it stays valid until the next `on_body` or `on_read`.
        pub fn on_body(self: *Self, len: usize) void {
            assert(self.tunnel.headers_seen);
            receive_file.on_body(self, len);
        }

        /// Tells the call that the program read messages with `reader.next`. A call that waits
        /// for room takes the octets it holds once they fit, gives the piece back to the pool,
        /// and returns true: `reader.next` may then give more messages, and the program calls
        /// `on_read` again after it read them. A call that holds no piece returns false. A
        /// program that calls it outside an event of the pool turns the pool after it, as after
        /// any `release_body`.
        pub fn on_read(self: *Self) bool {
            assert(self.tunnel.headers_seen);
            return room_file.on_read(self);
        }

        /// Ends a call that runs, with `failure` for its outcome: `canceled`, or
        /// `deadline_exceeded` for a deadline that the program's own timer keeps. A piece that
        /// the call holds goes back to the pool. The Close frame with 1000 leaves, and colibri
        /// then closes the connection (Connect protocol, "Connection Closure"). A call whose S
        /// message arrived closed already, and keeps that outcome. Before the `headers` event
        /// no frame can leave: the call closes at that event, and a program that does not wait
        /// for it cancels the exchange with the pool's `cancel`.
        pub fn cancel(self: *Self, failure: connect.RpcError) void {
            cancel_call(self, failure);
        }

        /// Reads the call's outcome once colibri reported it `finished`. The reader goes on
        /// from the messages `on_body` passed: `next` gives each one that is left, and then
        /// null with the outcome in `failure`.
        pub fn read(self: *Self, storage: connect.client.Storage) connect.client.Response {
            return read_outcome(self, storage);
        }

        /// Runs the interceptors' `on_response` once, with the reader, whose headers are the
        /// server's M message. `client_websocket_receive.zig` calls it when that message
        /// arrived.
        pub fn see_response(self: *Self) void {
            self.reader.incoming.headers = .{ .context = self, .find_fn = find_metadata };
            self.see(&self.reader);
        }

        fn see(self: *Self, response: *connect.client.Response) void {
            assert(!self.tunnel.response_seen);
            self.tunnel.response_seen = true;
            client_call.run_on_response(interceptors, self.context, response);
        }

        /// Whether the B message in `envelope` decodes, with the reader's storage.
        /// `client_websocket_receive.zig` calls it as each B message arrives.
        pub fn decodes(self: *Self, envelope: []const u8) bool {
            return message_decodes(method.Response, self, envelope);
        }

        /// The first value of the response's header `name`, from the server's M message.
        fn find_metadata(context: *const anyopaque, name: []const u8) ?[]const u8 {
            const self: *const Self = @ptrCast(@alignCast(context));
            return first_value(self.metadata, name);
        }

        /// A header of an HTTP response that refused the handshake.
        fn find_http(context: *const anyopaque, name: []const u8) ?[]const u8 {
            const self: *const Self = @ptrCast(@alignCast(context));
            return self.response.headers.get(name);
        }
    };
}

/// The handshake's target: the method's path, and the timeout in the query (Connect protocol,
/// "Deadlines and Keepalive": `connect-timeout-ms`).
fn target_of(comptime path: []const u8, timeout_ns: ?u64, room: []u8) error{NoSpaceLeft}![]const u8 {
    const nanos = timeout_ns orelse return path;
    const name = connect.constants.protocol.websocket.timeout_query;
    const digits_max = connect.constants.protocol.connect_timeout_digits_max;
    const prefix = path ++ "?" ++ name ++ "=";
    if (room.len < prefix.len + digits_max) return error.NoSpaceLeft;
    @memcpy(room[0..prefix.len], prefix);
    const digits = connect.timeout.format_connect(nanos, room[prefix.len..][0..digits_max]);
    return room[0 .. prefix.len + digits.len];
}

/// Adds the program's headers to the handshake as an interceptor sees it.
fn add_headers(call: *connect.client.Request, headers: []const connect.Header) connect.client.RequestError!void {
    for (headers) |header| try call.add_header(header.name, header.value);
}

fn cancel_call(self: anytype, failure: connect.RpcError) void {
    receive_file.fail(self, failure);
    switch (self.tunnel.phase) {
        .handshake => self.tunnel.canceled = true,
        .open => {
            room_file.release_held(self);
            send_file.close(self, .normal, "");
        },
        .closing, .refused => {},
    }
}

fn read_outcome(self: anytype, storage: connect.client.Storage) connect.client.Response {
    if (!self.tunnel.headers_seen) return read_unanswered(self, storage);
    if (self.tunnel.phase == .refused) return read_refused(self, storage);
    var response = self.reader;
    response.end_body("");
    // The reader first gives each message that arrived whole. Then it gives the outcome of the
    // S message, or with no S message this one.
    response.end_failure = self.tunnel.failure orelse closed_without_end;
    if (!self.tunnel.response_seen) self.see(&response);
    return response;
}

/// The outcome of a call whose handshake got no response.
fn read_unanswered(self: anytype, storage: connect.client.Storage) connect.client.Response {
    assert(self.response.result != .pending);
    assert(self.response.result != .response);
    var response = self.client.response(self.call.speaks, &.{ .status = connect.constants.protocol.status.ok, .headers = .{ .context = self, .find_fn = find_none }, .body = "" }, &storage);
    response.done = true;
    response.failure = self.tunnel.failure orelse client_call.failure_of(&self.response);
    self.see(&response);
    return response;
}

/// The outcome of a call whose handshake the server refused with an HTTP status. Connect
/// protocol, "Handshake Failures and In-Band Rejections": if the response body is a Connect
/// error, the client reports its code, message and details; otherwise it infers the code from
/// the HTTP status.
fn read_refused(self: anytype, storage: connect.client.Storage) connect.client.Response {
    const status: u16 = @intFromEnum(self.response.status);
    const body = self.inbox.body[0..self.inbox.envelopes_len];
    // The reader takes a status that is not 200 with an error's JSON body, for a stream too.
    var response = self.client.response(self.call.speaks, &.{ .status = status, .headers = .{ .context = self, .find_fn = @TypeOf(self.*).find_http }, .body = body }, &storage);
    if (self.tunnel.failure) |failure| response.failure = failure;
    // The reader fails each status but 200, which here switched no protocol. Connect protocol,
    // "HTTP to Error Code": a status with no row of its own is `unknown`.
    if (response.failure == null) response.failure = .{ .code = .unknown, .message = "the server did not switch protocols" };
    response.done = true;
    self.see(&response);
    return response;
}

/// Whether the B message in `envelope` decodes as a `Message`, with the reader's storage.
fn message_decodes(comptime Message: type, self: anytype, envelope: []const u8) bool {
    var probe = self.client.response(self.call.speaks, &.{ .status = connect.constants.protocol.status.ok, .headers = .{ .context = self, .find_fn = find_none }, .body = envelope }, &self.reader.storage);
    const message = probe.next(Message) catch return false;
    // The envelope holds one message, which is no end of a stream.
    assert(message != null);
    return true;
}

/// The reader's own lookups find no header: the handshake's response names no content type and
/// no coding for it to judge.
fn find_none(_: *const anyopaque, _: []const u8) ?[]const u8 {
    return null;
}

/// The value of the first of `headers` named `name`, compared without case.
fn first_value(headers: []const connect.Header, name: []const u8) ?[]const u8 {
    for (headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}
