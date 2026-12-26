//! The transcoding example's limits (decision 42).

/// Calls the router answers at once, and space for one call's request body and for one reply with
/// its headers.
pub const requests = 16;
pub const body_bytes = 16 * 1024;
pub const response_bytes = 16 * 1024;
/// Octets of the headers and of the body of one transcoded reply that the check reads.
pub const reply_header_bytes = 1024;
pub const reply_body_bytes = 4096;
