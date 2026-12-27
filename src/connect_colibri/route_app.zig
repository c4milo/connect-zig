//! What a route reads of the program's context, its `App`: the CPU features, the codings, the
//! count of messages past the route's storage, and the receive limit. A field the context
//! lacks takes its default, but `cpu_features`, which every context states.
const std = @import("std");
const connect = @import("connect");
const platform = @import("stdx").platform;
const deflate = @import("colibri").websocket.deflate;
const constants = @import("constants.zig");

/// The codings a server uses, which the program keeps in a field `codings` of its context. A
/// context with no such field reads and writes uncompressed messages alone.
pub const Codings = struct {
    decoders: connect.Decoders = .{},
    encoders: connect.Encoders = .{},
};

pub fn codings_of(app: anytype) Codings {
    const App = @TypeOf(app.*);
    if (comptime @hasField(App, "codings")) return app.codings;
    return .{};
}

/// What a server's WebSocket routes read of the program (decision 60), which the program keeps in
/// a field `websocket` of its context. A context with no such field takes each default.
pub const WebSocket = struct {
    /// The keys a client's M message may hold, beside which each other key is a protocol error
    /// (Connect protocol, "Request Metadata and Allow List"). Empty by default.
    allowed_metadata: []const []const u8 = &.{},
    /// The origins the deployment permits beside its own, as a browser writes them (Connect
    /// protocol, "Origin Validation").
    origins: []const []const u8 = &.{},
    /// permessage-deflate (RFC 7692), or null to leave compression off (Connect protocol,
    /// "Compression and Size Limits").
    deflate: ?Deflate = null,
    /// The longest a call runs, in nanoseconds, from the 101 (Connect protocol, "Deadlines and
    /// Keepalive": the server's maximum deadline). A call's deadline is the shorter of it and
    /// of the handshake's `connect-timeout-ms`.
    deadline_ns: u64 = constants.websocket_deadline_ns_default,
    /// How long a route reads for the client's Close frame after its own, in nanoseconds
    /// (Connect protocol, "Connection Closure"). The route then closes the connection.
    close_wait_ns: u64 = constants.websocket_close_wait_ns_default,
    /// The interval of the Ping frames that a route sends while its call runs, in nanoseconds
    /// and above 0, or null to send none (Connect protocol, "Deadlines and Keepalive").
    ping_interval_ns: ?u64 = constants.websocket_ping_interval_ns_default,
    /// The idle timeout of a call, in nanoseconds and above 0, or null for none (Connect
    /// protocol, "Deadlines and Keepalive": a peer MAY configure one). 90 seconds by default,
    /// three Ping intervals. When no octet of the client's arrives for that long, and no
    /// frame that waited for space leaves, the route cancels the call and closes with 1011, with
    /// no S. The interceptors' `on_finish` then sees `unavailable`. The route reads no clock, so it
    /// checks `websocket_idle_checks` times in
    /// each timeout: it closes after `idle_ns` at least, and at most a quarter of `idle_ns` past
    /// it, rounded up to a nanosecond, plus the time by which colibri reports each timer late.
    /// A Ping interval under it keeps a client that answers each Ping open.
    idle_ns: ?u64 = constants.websocket_idle_ns_default,

    pub const Deflate = struct {
        /// The pool of the decoders of compressed messages, which the program places and inits.
        decoders: deflate.Storage,
        /// The encoder of the compressed messages that the calls of one loop write, which the
        /// program places for that loop.
        encoder: *Encoder,
    };

    /// One encoder, and the mark of the call that writes a compressed message with it. A
    /// message keeps the encoder until its last frame is written, which a client that reads
    /// slowly delays past one callback. A call that finds the encoder busy sends its message as
    /// it is: permessage-deflate compresses message by message (RFC 7692 §6).
    pub const Encoder = struct {
        state: deflate.Encoder = undefined,
        busy: bool = false,
    };
};

pub fn websocket_of(app: anytype) WebSocket {
    const App = @TypeOf(app.*);
    if (comptime @hasField(App, "websocket")) return app.websocket;
    return .{};
}

/// The CPU features a route reads and writes each message with: the context's field
/// `cpu_features`, which the program sets once, as it starts. The module probes no CPU and names
/// none for the program (decision 10 as amended). `protovalidate.Interceptor` reads the same
/// field.
pub fn cpu_features_of(app: anytype) platform.CpuFeatures {
    comptime if (app_error(@TypeOf(app.*))) |problem| @compileError(problem);
    return app.cpu_features;
}

/// What is wrong with the program's context for a route, or null. The message is a compile
/// error of each route.
pub fn app_error(comptime App: type) ?[]const u8 {
    if (@hasField(App, "cpu_features") and @FieldType(App, "cpu_features") == platform.CpuFeatures) return null;
    return "connect_colibri: the routes' context needs a field `cpu_features: platform.CpuFeatures`, stdx's type, which the program sets once as it starts, from `platform.CpuFeatures.detect()`";
}

/// Where the decode counts a request message, binary or JSON, whose repeated fields did not all
/// fit the route's storage: the context's field `messages_past_storage`, when it has one. A count that
/// grows tells the program to raise `storage_bytes`.
pub fn short_count_of(app: anytype) ?*u64 {
    const App = @TypeOf(app.*);
    if (comptime !@hasField(App, "messages_past_storage")) return null;
    comptime if (@FieldType(App, "messages_past_storage") != u64) @compileError("connect_colibri: the context's field `messages_past_storage` is a u64");
    return &app.messages_past_storage;
}

/// The longest request message a route reads: the context's field `message_receive_limit` when
/// it has one and it is not 0, else `message_bytes`. The limit counts a message's octets once
/// decompressed.
pub fn receive_limit_of(app: anytype, comptime message_bytes: usize) usize {
    const App = @TypeOf(app.*);
    if (comptime !@hasField(App, "message_receive_limit")) return message_bytes;
    const limit: usize = app.message_receive_limit;
    if (limit == 0) return message_bytes;
    return @min(limit, message_bytes);
}

const testing = std.testing;
const support = @import("pull_test_support.zig");

test "the receive limit is the context's when it is set and smaller, else message_bytes" {
    const message_bytes = 100;
    const Limited = struct { message_receive_limit: u32 = 0 };
    var limited: Limited = .{ .message_receive_limit = 40 };
    try testing.expectEqual(@as(usize, 40), receive_limit_of(&limited, message_bytes));
    limited.message_receive_limit = 0;
    try testing.expectEqual(@as(usize, message_bytes), receive_limit_of(&limited, message_bytes));
    limited.message_receive_limit = message_bytes + 1;
    try testing.expectEqual(@as(usize, message_bytes), receive_limit_of(&limited, message_bytes));
    const Plain = struct {};
    var plain: Plain = .{};
    try testing.expectEqual(@as(usize, message_bytes), receive_limit_of(&plain, message_bytes));
}

test "a context states its CPU features in a field of stdx's type, and a route reads them" {
    const Stated = struct { cpu_features: platform.CpuFeatures };
    try testing.expectEqual(@as(?[]const u8, null), app_error(Stated));
    try testing.expect(app_error(struct {}) != null);
    // A field of another type is no statement of the CPU's features.
    try testing.expect(app_error(struct { cpu_features: bool }) != null);
    // The route reads the context's own value, which differs here from the tests' and from none.
    var stated: Stated = .{ .cpu_features = .{ .ssse3 = true } };
    try testing.expect(!std.meta.eql(stated.cpu_features, support.cpu_features));
    try testing.expectEqual(stated.cpu_features, cpu_features_of(&stated));
}
