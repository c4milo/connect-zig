//! The tests of a POST route's end of a call whose request ends before the route ends the call
//! (decision 60 as amended on 2026-12-20): colibri's error handler answers an error of the route,
//! the client goes away or resets its stream, or a timeout of colibri ends the request. The
//! interceptors' `on_finish` sees the code of colibri's result once for each call that their
//! `on_call` let in, through colibri's router and the engine of `pull_test_support.zig`.
const std = @import("std");
const testing = std.testing;
const connect = @import("connect");
const server = @import("colibri").server;
const support = @import("pull_test_support.zig");
const streams = @import("route_test_support.zig");

const shapes = streams.shapes;
const content_types = streams.content_types;
const notes_long = streams.notes_long;
const fixture_of = streams.fixture_of;

/// Each way a request ends with no end of the call that its route wrote, and the code that
/// `on_finish` sees for it (the owner's ruling of 2026-12-20).
const Ending = struct { result: server.Result, code: connect.Code };

const endings = [_]Ending{
    // colibri's error handler answered an error of the route, so the response is whole.
    .{ .result = .sent, .code = .internal },
    .{ .result = .{ .cancelled = .{ .timeout = .idle } }, .code = .deadline_exceeded },
    .{ .result = .{ .cancelled = .{ .timeout = .body_rate } }, .code = .deadline_exceeded },
    .{ .result = .{ .cancelled = .peer_reset }, .code = .canceled },
    .{ .result = .{ .cancelled = .closed }, .code = .canceled },
    .{ .result = .{ .cancelled = .refused }, .code = .canceled },
    .{ .result = .{ .cancelled = .program }, .code = .canceled },
};

test "decision 60 as amended: a POST stream's interceptors see colibri's result once when its request ends first" {
    for (shapes) |shape| for (content_types) |content_type| for (endings) |ending| {
        var fixture = fixture_of(.{});
        // The engine takes no octet, so a stream of `notes_long` notes waits for space.
        fixture.call(shape.path, content_type, notes_long, shape.whole_request);
        try testing.expectEqual(@as(usize, 1), fixture.app.calls);
        try testing.expectEqual(@as(usize, 0), fixture.app.finishes);
        fixture.finish(ending.result);
        try testing.expectEqual(@as(usize, 1), fixture.app.finishes);
        try testing.expectEqual(@as(?connect.Code, ending.code), fixture.app.outcome);
    };
}

test "decision 60: a POST stream that its route ended runs no second on_finish" {
    for (shapes) |shape| for (content_types) |content_type| {
        var fixture = fixture_of(.{});
        fixture.call(shape.path, content_type, 1, true);
        try fixture.drain(support.response_bytes);
        try testing.expectEqual(@as(usize, 1), fixture.app.finishes);
        try testing.expectEqual(@as(?connect.Code, null), fixture.app.outcome);
        fixture.finish(.sent);
        try testing.expectEqual(@as(usize, 1), fixture.app.finishes);
        try testing.expectEqual(@as(?connect.Code, null), fixture.app.outcome);
    };
}

test "decision 60: a POST stream that on_call refused runs no second on_finish" {
    for (shapes) |shape| for (content_types) |content_type| {
        var fixture = fixture_of(.{ .refuse_call = true });
        fixture.call(shape.path, content_type, 1, shape.whole_request);
        if (fixture.engine.pending) try fixture.drain(support.response_bytes);
        try testing.expectEqual(@as(usize, 1), fixture.app.finishes);
        try testing.expectEqual(@as(?connect.Code, .permission_denied), fixture.app.outcome);
        fixture.finish(.{ .cancelled = .peer_reset });
        try testing.expectEqual(@as(usize, 1), fixture.app.finishes);
        try testing.expectEqual(@as(?connect.Code, .permission_denied), fixture.app.outcome);
    };
}

test "decision 60: a request that ends before on_call runs reaches no interceptor" {
    // A server stream's interceptors run once its request ended, and a function handler's with
    // its whole request.
    for ([_][]const u8{ "/test.Svc/Count", "/test.Fn/Count" }) |path| for (content_types) |content_type| {
        var fixture = fixture_of(.{});
        fixture.call(path, content_type, 1, false);
        fixture.finish(.{ .cancelled = .peer_reset });
        try testing.expectEqual(@as(usize, 0), fixture.app.calls);
        try testing.expectEqual(@as(usize, 0), fixture.app.finishes);
    };
    // A request that the route refused at its head: a content type it does not serve.
    var fixture = fixture_of(.{});
    fixture.call("/test.Svc/Chat", "text/plain", 1, false);
    fixture.finish(.sent);
    try testing.expectEqual(@as(usize, 0), fixture.app.calls);
    try testing.expectEqual(@as(usize, 0), fixture.app.finishes);
}
