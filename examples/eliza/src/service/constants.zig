//! The ELIZA service's limits (decision 42).

/// The longest sentence a handler writes.
pub const text_len_max = 4096;
/// The sentences Converse answers in one call, at most.
pub const conversation_turns_max = 16;
/// The octets of the messages of a Converse call over WebSocket, their envelopes included: a
/// function handler takes its whole request there (decision 60), as much as the router's request
/// body holds over HTTP.
pub const websocket_request_bytes = 16 * 1024;
