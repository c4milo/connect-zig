//! The streaming example's limits (decision 42), and the numbers its calls send.

/// Calls the router answers at once, and space for one call's request body and for one reply with
/// its headers.
pub const requests = 8;
pub const body_bytes = 16 * 1024;
pub const response_bytes = 16 * 1024;
/// The numbers each Sum call sends, and their sum.
pub const sum_numbers = [_]i64{ 1, 2, 3, 4 };
pub const numbers_sum = 10;
/// The number the Countdown call counts down from.
pub const countdown_from = 3;
/// Octets of each buffer of the call over WebSocket: the frames it writes, a message, the
/// handshake's response, and the answers it has not read.
pub const websocket_buffer_len = 4096;
/// Octets of one piece of the WebSocket connection that colibri hands the call.
pub const websocket_piece_len = 1024;
/// The response headers the call over WebSocket reads, at most.
pub const websocket_entries_max = 8;
