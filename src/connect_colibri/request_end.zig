//! How a request that ended before its call reads to the interceptors.
const connect = @import("connect");
const server = @import("colibri").server;

/// What `on_finish` sees for a call whose request ended before the route ended the call, by how
/// colibri ended the request (colibri decision 126; the owner's ruling of 2026-12-20).
pub fn unended_failure(result: server.Result) connect.RpcError {
    return switch (result) {
        // colibri decision 103: the response is whole, and the route wrote no end of the call
        // in it, so colibri's error handler answered an error of the route.
        .sent => answered_by_server,
        .cancelled => |reason| switch (reason) {
            // colibri decision 110: one of colibri's deadlines passed, and it reset the stream.
            .timeout => server_deadline_passed,
            // colibri decision 119: the peer reset the stream, the connection stopped, colibri
            // refused the request, or the program cancelled it.
            .peer_reset, .closed, .refused, .program => request_ended,
        },
    };
}

/// statuscodes.md, INTERNAL: the server answered the request in place of the route, at an error
/// of the route.
const answered_by_server: connect.RpcError = .{ .code = .internal, .message = "the server answered the request before the end of the call" };
/// statuscodes.md, DEADLINE_EXCEEDED: a deadline of the server ended the request. colibri's
/// deadlines are rules of HTTP, and none is the call's own, which the program keeps (decision 3).
const server_deadline_passed: connect.RpcError = .{ .code = .deadline_exceeded, .message = "a deadline of the server ended the request" };
/// statuscodes.md, CANCELLED: the request ended before the route ended the call.
const request_ended: connect.RpcError = .{ .code = .canceled, .message = "the request ended before the end of the call" };
