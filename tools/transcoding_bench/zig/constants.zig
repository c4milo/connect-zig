//! The limits of the transcoding benchmark's server (decision 42; decision 58).

/// The port the server binds when the command line names none.
pub const port_default = 8080;
/// The base of the port number on the command line.
pub const decimal = 10;
/// TCP connections at once: the load's 64, the probe's, and storage. A connection past them is
/// accepted and closed, so its client learns it at once.
pub const tcp_connections = 128;
/// QUIC connections at once. The server serves no h3 in cleartext, but its type counts them.
pub const quic_connections = 1;
/// Calls the router answers at once: an HTTP/1.1 connection holds one call, so the load holds 64.
pub const requests = 128;
/// Storage for one call's request body. The benchmark's POST sends 77 octets.
pub const body_bytes = 4 * 1024;
/// Storage for one reply with its headers. The longest reply holds two books.
pub const response_bytes = 4 * 1024;
/// The longest message and JSON token a route reads or writes.
pub const message_bytes = 2 * 1024;
/// The books of one ListBooks reply, at most: the library holds five.
pub const books_max = 8;
/// The longest name of a book that CreateBook answers, in octets.
pub const name_len_max = 128;
