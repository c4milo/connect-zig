//! The library service's limits (decision 42), and the books it holds as it starts.
const library = @import("library");

/// The books the library holds, at most.
pub const books_max = 8;
/// The longest name, title, author or reader of a book, in octets.
pub const text_len_max = 128;
/// The longest cover of a book, in octets. A cover's content type is a text.
pub const cover_bytes_max = 2048;
/// The longest message and JSON token a route reads or writes: space for a list of every book.
pub const message_bytes = 8192;

/// A book the library holds as it starts.
pub const Seed = struct {
    name: []const u8,
    title: []const u8,
    author: []const u8,
    pages: i32,
    genre: library.Genre,
};

/// The books the library holds as it starts, on four shelves.
pub const seed = [_]Seed{
    .{ .name = "shelves/1/books/dune", .title = "Dune", .author = "Frank Herbert", .pages = 412, .genre = .genre_fiction },
    .{ .name = "shelves/1/books/cosmos", .title = "Cosmos", .author = "Carl Sagan", .pages = 365, .genre = .genre_science },
    .{ .name = "shelves/3/books/ulysses", .title = "Ulysses", .author = "James Joyce", .pages = 730, .genre = .genre_fiction },
    .{ .name = "shelves/4/books/solaris", .title = "Solaris", .author = "Stanislaw Lem", .pages = 204, .genre = .genre_fiction },
    .{ .name = "shelves/5/books/walden", .title = "Walden", .author = "Henry David Thoreau", .pages = 352, .genre = .genre_unspecified },
};
