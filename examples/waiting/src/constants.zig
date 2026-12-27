//! The waiting example's limits (decision 42).

/// Calls the router answers at once, and space for one call's request body and for one reply with
/// its headers. Over WebSocket, the reply's memory holds the header lines of the 101 and one frame of
/// 4 KiB at least.
pub const requests = 16;
pub const body_bytes = 4 * 1024;
pub const response_bytes = 8 * 1024;
/// Octets of a message, and of the text of a note.
pub const message_bytes = 256;
pub const note_text_len_max = 128;
/// The calls that wait at once, and the octets of each. A build with too few names the count
/// that it needs.
pub const waiting_calls = 8;
pub const waiting_call_bytes = 52 * 1024;
/// The notes that the board keeps. A new note takes the place of the oldest.
pub const board_notes = 16;
/// The notes that one WatchNotes sends, at most.
pub const watched_notes_max = 1_000_000;
/// What the check sends: the notes, and the timeout of a call that no note answers, 50 ms.
pub const watched_notes = 3;
pub const short_timeout_ns = 50 * 1_000_000;
