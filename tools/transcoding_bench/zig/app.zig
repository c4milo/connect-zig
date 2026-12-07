//! The state that the transcoding benchmark server's routes read as their `app`.
const platform = @import("stdx").platform;
const library = @import("library");
const constants = @import("constants.zig");

pub const App = struct {
    /// The CPU features the routes read and write each message with, stdx's type. The program
    /// detects them once, as it starts.
    cpu_features: platform.CpuFeatures,
    /// The books of one ListBooks reply.
    listed: [constants.books_max]library.Book = undefined,
    /// The name of one CreateBook reply.
    name: [constants.name_len_max]u8 = undefined,
};
