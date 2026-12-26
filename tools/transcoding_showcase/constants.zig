//! The showcase server's limits (decision 42).

/// The port the server binds when the command line names none.
pub const port_default = 8080;
/// The base of the port number on the command line.
pub const decimal = 10;
/// TCP connections at once. A connection past them is accepted and closed, so its client learns
/// it at once.
pub const tcp_connections = 16;
/// QUIC connections at once. The check's client opens one for its h3 run.
pub const quic_connections = 4;
/// Calls the router answers at once.
pub const requests = 8;
/// Storage for one call's request body. The suite's largest request takes under 2 KiB as JSON.
pub const body_bytes = 16 * 1024;
/// Storage for one reply with its headers. A reply holds the request it answers.
pub const response_bytes = 16 * 1024;

/// The largest message a route reads or writes: the suite's largest request, with space.
pub const message_bytes = 16 * 1024;
/// The longest JSON token of a request: a string's octets.
pub const token_bytes = 4 * 1024;
