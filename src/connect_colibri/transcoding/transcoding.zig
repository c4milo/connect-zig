//! The transcoded routes of a service: the `google.api.http` rules of its methods, served by
//! colibri's router (decision 57; design §8 step 46).
//!
//! `transcoding_pattern.zig` compiles each rule into a pattern of the router. The rules that share
//! an HTTP method and a pattern share one route. Its `on_request` reads the verb at the path's end
//! and chooses the rule, reads the fields of the path and the query, and accepts or refuses the
//! request. From there the call runs as a Connect unary call runs (`route.zig`), and
//! `connect.server.Reply` writes the reply through HTTP transcoding.
const std = @import("std");
const assert = std.debug.assert;
const connect = @import("connect");
const server = @import("colibri").server;
const constants = @import("../constants.zig");
const dispatch = @import("../dispatch.zig");
const pattern = @import("transcoding_pattern.zig");
const transcoding_allow = @import("transcoding_allow.zig");
const transcoding_fields = @import("transcoding_fields.zig");
const transcoding_raw = @import("transcoding_raw.zig");
const route = @import("../route.zig");
const route_app = @import("../route_app.zig");
const waiting_calls = @import("../waiting/waiting_calls.zig");
const waiting_route = @import("../waiting/waiting_route.zig");

/// The router entries that serve the `google.api.http` rules of `methods` through HTTP transcoding.
/// `methods` is a tuple of `.{ method, handler }`, with the function that serves each method in the
/// other protocols. The generated `Routes` joins the entries to its table, so one `options` gives
/// each route the same interceptors (decision 57, ruling 2).
///
/// A method with no rule adds no entry, and a stream adds none. A rule that no route serves
/// stops the build: a template outside the grammar, a variable that names no field one text
/// fills, or two rules that match the same requests.
pub fn http(comptime App: type, comptime methods: anytype, comptime options: route.Options) @TypeOf(Entries(App, methods, options, pattern.groups_of(methods)).entries) {
    return Entries(App, methods, options, pattern.groups_of(methods)).entries;
}

/// The entries of `groups`, as a tuple whose fields are comptime fields. Zig joins two tuples
/// at compile time only when each field of both is one, and the generated `Routes` joins these
/// entries to its Connect routes with `++`. A tuple literal gives such fields, so each entry
/// is a literal, joined to the entries of the groups after it.
fn Entries(comptime App: type, comptime methods: anytype, comptime options: route.Options, comptime groups: []const pattern.Group) type {
    return struct {
        const entries = if (groups.len == 0) .{} else .{entry_of(App, methods, options, groups[0])} ++ Entries(App, methods, options, groups[1..]).entries;
    };
}

/// One router entry: the HTTP method, the pattern, the route, and the struct that colibri writes
/// the path's parameters into.
fn entry_of(comptime App: type, comptime methods: anytype, comptime options: route.Options, comptime group: pattern.Group) @TypeOf(.{ pattern.router_method(group.http_method), group.pattern, Route(App, methods, options, group), .{ .path = pattern.Path(group.parameter_count, group.wildcard) } }) {
    return .{ pattern.router_method(group.http_method), group.pattern, Route(App, methods, options, group), .{ .path = pattern.Path(group.parameter_count, group.wildcard) } };
}

/// The struct route of the rules of `group`.
fn Route(comptime App: type, comptime methods: anytype, comptime options: route.Options, comptime group: pattern.Group) type {
    if (waits(methods, options, group)) return WaitingRoute(App, methods, options, group);
    return struct {
        pub const State = GroupState(methods, options, group);

        pub fn on_request(app: *App, ctx: *server.RequestContext, state: *State, request: *const server.Request, response: *server.Response) !void {
            return serve_head(methods, options, group, app, ctx, state, request, response);
        }

        pub fn on_data(app: *App, ctx: *server.RequestContext, state: *State, body: *server.RequestBodyStream, response: *server.Response) !void {
            return serve_data(methods, options, group, app, ctx, state, body, response);
        }
    };
}

/// Whether a call of one of the rules of `group` waits (decision 63). Then each does, since the
/// rules share a route.
fn waits(comptime methods: anytype, comptime options: route.Options, comptime group: pattern.Group) bool {
    for (group.bindings) |binding| {
        if (dispatch.call_waits(methods[binding.method][0], methods[binding.method][1], options.interceptors)) return true;
    }
    return false;
}

/// The struct route of the rules of `group`, for calls that wait. Each callback goes on with the
/// call of the rule that the head chose.
fn WaitingRoute(comptime App: type, comptime methods: anytype, comptime options: route.Options, comptime group: pattern.Group) type {
    const Chosen = ChosenRule(methods, options, group);
    return struct {
        pub const State = waiting_route.State;

        pub fn on_request(app: *App, ctx: *server.RequestContext, held: *State, request: *const server.Request, response: *server.Response) !void {
            const state = try waiting_route.open(GroupState(methods, options, group), app, ctx, held, response) orelse return;
            // A path that no rule takes chooses none, and ends the call at its head.
            state.transcoded.member = 0;
            try serve_head(methods, options, group, app, ctx, state, request, response);
            return Chosen.run(void, waiting_route.settle_head, app, held.entry.?, .{ app, ctx, state, held.entry.? });
        }

        pub fn on_data(app: *App, ctx: *server.RequestContext, held: *State, body: *server.RequestBodyStream, response: *server.Response) !void {
            const entry = held.entry orelse return route.drain(body);
            return Chosen.run(anyerror!void, waiting_route.data, app, entry, .{ app, ctx, entry, body, response });
        }

        pub fn next(app: *App, ctx: *server.RequestContext, held: *State, response: *server.Response) !void {
            const entry = held.entry orelse return;
            return Chosen.run(anyerror!void, waiting_route.go_on, app, entry, .{ app, ctx, entry, response });
        }

        pub fn on_timer(app: *App, ctx: *server.RequestContext, held: *State, response: *server.Response) !void {
            return Chosen.run(anyerror!void, waiting_route.pass_timer, app, held.entry.?, .{ app, ctx, held.entry.?, response });
        }

        pub fn on_finished(app: *App, _: *server.RequestContext, held: *State, result: server.Result) void {
            const entry = held.entry orelse return;
            return Chosen.run(void, waiting_route.finish, app, entry, .{ app, entry, result });
        }
    };
}

/// Calls a function of `waiting_route.zig` for the rule that the head of a call chose.
fn ChosenRule(comptime methods: anytype, comptime options: route.Options, comptime group: pattern.Group) type {
    return struct {
        fn run(comptime Result: type, comptime function: anytype, app: anytype, entry: *const waiting_calls.Entry, arguments: anytype) Result {
            const state: *const GroupState(methods, options, group) = @ptrCast(app.waiting.memory_of(entry));
            const chosen = state.transcoded.member;
            inline for (group.bindings, 0..) |binding, index| {
                const typed = .{ spec_of(methods, options, group, binding), methods[binding.method][1] };
                if (chosen == index) return @call(.auto, function, typed ++ arguments);
            }
            unreachable;
        }
    };
}

fn spec_of(comptime methods: anytype, comptime options: route.Options, comptime group: pattern.Group, comptime binding: pattern.Binding) route.RouteSpec {
    return .{ .method = methods[binding.method][0], .options = options, .transcoded = true, .waits = waits(methods, options, group) };
}

/// One state for each rule of a route: each is a unary method with a function handler under
/// one `options`, so `route.CallState` gives each the same type.
fn GroupState(comptime methods: anytype, comptime options: route.Options, comptime group: pattern.Group) type {
    const first = group.bindings[0];
    const State = route.CallState(spec_of(methods, options, group, first), methods[first.method][1]);
    for (group.bindings) |binding| {
        dispatch.check(methods[binding.method][0], methods[binding.method][1]);
        assert(route.CallState(spec_of(methods, options, group, binding), methods[binding.method][1]) == State);
    }
    return State;
}

/// Reads the head: keeps its headers and its query, and starts the call of the rule that the
/// path's verb names.
fn serve_head(comptime methods: anytype, comptime options: route.Options, comptime group: pattern.Group, app: anytype, ctx: *server.RequestContext, state: *GroupState(methods, options, group), request: *const server.Request, response: *server.Response) !void {
    const query = route.copy_head(app, state, options.message_bytes, request) catch |failure| return route.answer_status(state, response, route.head_status(failure));
    // colibri's router matched the request's path, so the request has one.
    const member = member_of(group, request.path.?) orelse return answer_no_rule(methods, group, state, response, request.path.?);
    state.transcoded.member = member;
    const Path = pattern.Path(group.parameter_count, group.wildcard);
    inline for (group.bindings, 0..) |binding, index| {
        if (member == index) return begin(methods, options, group, binding, app, ctx, state, ctx.path(Path), response, query);
    }
    unreachable;
}

/// Answers a request whose path no rule of `group` takes. The rules of another HTTP method with
/// the group's pattern can take the path: then the answer is 405, with those methods in `Allow`.
/// It is 404 when none takes it. Neither has a body, as the answers of colibri's router.
fn answer_no_rule(comptime methods: anytype, comptime group: pattern.Group, state: anytype, response: *server.Response, path: []const u8) !void {
    const others = comptime transcoding_allow.others_of(pattern.groups_of(methods), group);
    var taken: [others.len]bool = @splat(false);
    inline for (others, &taken) |other, *is_taken| is_taken.* = member_of(other, path) != null;
    var buffer: [transcoding_allow.value_len_max(others)]u8 = @splat(0);
    const allow = transcoding_allow.value_of(others, group, &taken, &buffer);
    // RFC 9110 §15.5.5: the server has no resource for the path, under each method.
    if (allow.len == 0) return route.answer_status(state, response, constants.status_not_found);
    return route.answer_not_allowed(state, response, allow);
}

/// What `connect.server` needs to accept a request of `method`: the program's codings and its
/// CPU features.
fn options_of(comptime method: connect.Method, app: anytype) connect.server.Options {
    const codings = route_app.codings_of(app);
    return .{ .stream_type = method.stream_type, .idempotency = method.idempotency, .decoders = codings.decoders, .encoders = codings.encoders, .cpu_features = route_app.cpu_features_of(app) };
}

/// Reads the fields of the path and the query, and starts the call of the rule's method.
fn begin(comptime methods: anytype, comptime options: route.Options, comptime group: pattern.Group, comptime binding: pattern.Binding, app: anytype, ctx: *server.RequestContext, state: anytype, path: anytype, response: *server.Response, query: ?[]const u8) !void {
    const spec = comptime spec_of(methods, options, group, binding);
    const accept_options = options_of(spec.method, app);
    const decision: connect.server.Decision = decide: {
        const fields = transcoding_fields.read(binding, path, query orelse "", &state.transcoded) catch |failure| switch (failure) {
            // RFC 9110 §15.5.15: a target longer than the server reads gets 414.
            error.NoSpaceLeft => return route.answer_status(state, response, constants.status_uri_too_long),
            // RFC 3986 §2.1: "%" starts an escape of two hex digits.
            error.InvalidQuery => break :decide refusal(.invalid_argument, "malformed query", &accept_options),
            error.TooManyFields => break :decide refusal(.resource_exhausted, "more query parameters than the server reads", &accept_options),
        };
        const raw_content_type = transcoding_raw.request_content_type(spec.method.Request, binding.rule, &state.headers);
        state.transcoded.request = .{ .rule = binding.rule, .fields = fields, .raw_content_type = raw_content_type };
        break :decide connect.server.accept_http(state.headers.lookup(), &state.transcoded.request, &accept_options);
    };
    return route.start(spec, methods[binding.method][1], app, ctx, state, response, &decision, query);
}

/// Passes the body to the route of the rule that the head chose.
fn serve_data(comptime methods: anytype, comptime options: route.Options, comptime group: pattern.Group, app: anytype, ctx: *server.RequestContext, state: *GroupState(methods, options, group), body: *server.RequestBodyStream, response: *server.Response) !void {
    // A request that the head refused ended its response there, and colibri runs `on_data` for
    // no route that ended its response (colibri decision 163 ruling 6).
    assert(!state.done);
    state.call.response = response;
    state.call.context = ctx;
    inline for (group.bindings, 0..) |binding, index| {
        if (state.transcoded.member == index) return route.serve_gathered(spec_of(methods, options, group, binding), methods[binding.method][1], app, state, body);
    }
    unreachable;
}

/// A refusal of a transcoded request whose query no decode reads, as a `google.rpc.Status` in JSON.
fn refusal(code: connect.Code, message: []const u8, options: *const connect.server.Options) connect.server.Decision {
    return .{ .refused = .{ .http_status = code.http_status(), .failure = .{ .code = code, .message = message }, .wire_format = http_wire_format, .cpu_features = options.cpu_features } };
}

/// What a transcoded request speaks: JSON with no envelope (decision 57).
const http_wire_format: connect.WireFormat = .{ .protocol = .http, .codec = .json, .enveloped = false };

/// The index of the rule of `group` that `path` names, or null when it names none. The rules
/// of a group differ by their verb alone (http.proto, "Path template syntax": Verb = ":"
/// LITERAL, after the last segment).
pub fn member_of(comptime group: pattern.Group, path: []const u8) ?usize {
    // An empty verb is no verb of the grammar, and vanguard-go matches no route with it.
    if (std.mem.endsWith(u8, path, ":")) return null;
    // No rule has the verb, so the ":" is a part of the last segment's value, as in
    // "/objects/my:id". vanguard-go reads it so too.
    return verb_member(group, path) orelse comptime plain_member(group);
}

/// The rule whose verb follows the last ":" of the path's last segment, after an octet or more.
fn verb_member(comptime group: pattern.Group, path: []const u8) ?usize {
    const start = if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| slash + 1 else 0;
    const last = path[start..];
    const colon = std.mem.lastIndexOfScalar(u8, last, ':') orelse return null;
    // `*` and `**` match an octet or more, so a segment that is the verb alone names no rule.
    if (colon == 0) return null;
    inline for (group.bindings, 0..) |binding, index| {
        if (comptime binding.verb.len != 0) {
            if (std.mem.eql(u8, last[colon + 1 ..], binding.verb)) return index;
        }
    }
    return null;
}

/// The rule of `group` with no verb, or null.
fn plain_member(comptime group: pattern.Group) ?usize {
    for (group.bindings, 0..) |binding, index| {
        if (binding.verb.len == 0) return index;
    }
    return null;
}

const testing = std.testing;
const support = @import("transcoding_test_support.zig");

test "a path's verb names the rule, and a path with another verb names the rule with none" {
    const groups = comptime pattern.groups_of(.{ .{ support.archive_book, {} }, .{ support.rename_book, {} }, .{ support.get_book, {} }, .{ support.read_file, {} } });
    // POST: two rules, each with a verb, and no rule without one.
    try testing.expectEqual(@as(?usize, 0), member_of(groups[0], "/v1/shelves/1/books/2:archive"));
    try testing.expectEqual(@as(?usize, 1), member_of(groups[0], "/v1/shelves/1/books/2:rename"));
    try testing.expectEqual(@as(?usize, null), member_of(groups[0], "/v1/shelves/1/books/2"));
    try testing.expectEqual(@as(?usize, null), member_of(groups[0], "/v1/shelves/1/books/2:other"));
    try testing.expectEqual(@as(?usize, null), member_of(groups[0], "/v1/shelves/1/books/2:archive:"));
    // The verb follows the last ":" of the last segment, after an octet or more.
    try testing.expectEqual(@as(?usize, 0), member_of(groups[0], "/v1/shelves/1/books/a:rename:archive"));
    try testing.expectEqual(@as(?usize, null), member_of(groups[0], "/v1/shelves/1:archive/books/2"));
    try testing.expectEqual(@as(?usize, null), member_of(groups[0], "/v1/shelves/1/books/:archive"));
    // GET: one rule with no verb, which takes a ":" as a part of the value.
    try testing.expectEqual(@as(?usize, 0), member_of(groups[1], "/v1/shelves/1/books/2"));
    try testing.expectEqual(@as(?usize, 0), member_of(groups[1], "/v1/shelves/1/books/my:id"));
    try testing.expectEqual(@as(?usize, null), member_of(groups[1], "/v1/shelves/1/books/2:"));
    // A verb after `**`.
    try testing.expectEqual(@as(?usize, 0), member_of(groups[2], "/v1/files/a/b:download"));
    try testing.expectEqual(@as(?usize, null), member_of(groups[2], "/v1/files/a/b"));
}
