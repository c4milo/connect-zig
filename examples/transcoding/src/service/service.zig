//! The library service, library.v1.LibraryService: a few books on shelves, which a call reads,
//! adds, changes, lends and removes. A program's `App` holds the service's `Storage` in its field
//! `library`, so one route table may serve it beside other services (decision 41). `Covers`
//! serves the cover of each book, library.v1.CoverService, from the same space (`covers.zig`).
//!
//! Each method holds a `google.api.http` rule. So the generated `Routes` lists a transcoded route
//! for each rule, beside the method's route for Connect, gRPC and gRPC-Web (decision 57). One
//! handler answers them all: a transcoded route builds the handler's request from the path, the
//! query and the body.
const std = @import("std");
const assert = std.debug.assert;
const connect = @import("connect_zig").connect;
const rpc = @import("connect_zig").connect_colibri;
const library = @import("library");
const constants = @import("constants.zig");
const covers = @import("covers.zig");

/// The covers service's handlers over `App`, and their entries in a route table.
pub const Covers = covers.Service;

/// What follows a shelf's name in the name of each of its books.
const books_segment = "/books/";

pub const no_book: connect.RpcError = .{ .code = .not_found, .message = "the library holds no book of this name" };
pub const too_long: connect.RpcError = .{ .code = .invalid_argument, .message = "a text is longer than the library keeps" };

/// A text that a book keeps, in the storage's own memory. A request's strings last one call.
const Text = struct {
    octets: [constants.text_len_max]u8 = undefined,
    len: usize = 0,

    fn set(text: *Text, value: []const u8) void {
        assert(value.len <= text.octets.len);
        @memcpy(text.octets[0..value.len], value);
        text.len = value.len;
    }

    fn slice(text: *const Text) []const u8 {
        return text.octets[0..text.len];
    }
};

/// One book's place in the library.
const Slot = struct {
    used: bool = false,
    name: Text = .{},
    title: Text = .{},
    author: Text = .{},
    reader: Text = .{},
    pages: i32 = 0,
    genre: library.Genre = .genre_unspecified,
    /// The book's cover. A new book has none.
    cover: covers.Kept = .{},

    /// The book as a message, whose strings point into the slot.
    fn book(slot: *const Slot) library.Book {
        return .{
            .name = slot.name.slice(),
            .title = slot.title.slice(),
            .author = slot.author.slice(),
            .pages = slot.pages,
            .genre = slot.genre,
            .reader = slot.reader.slice(),
        };
    }

    /// Takes the title, the author, the pages and the genre of `from`, which `fits` checked.
    fn describe(slot: *Slot, from: *const library.Book) void {
        slot.title.set(from.title);
        slot.author.set(from.author);
        slot.pages = from.pages;
        slot.genre = from.genre;
    }

    fn on_shelf(slot: *const Slot, shelf: []const u8) bool {
        const name = slot.name.slice();
        return std.mem.startsWith(u8, name, shelf) and std.mem.startsWith(u8, name[shelf.len..], books_segment);
    }
};

/// The service's part of a program's `App`: the library's books. A route writes a reply as soon
/// as its handler returns, so one storage serves every call.
pub const Storage = struct {
    slots: [constants.books_max]Slot = @splat(.{}),
    /// The books of one ListBooks reply, whose strings point into the slots.
    listed: [constants.books_max]library.Book = undefined,

    /// Fills the storage with the books of `constants.seed`, and no other.
    pub fn init(storage: *Storage) void {
        comptime assert(constants.seed.len <= constants.books_max);
        storage.slots = @splat(.{});
        for (&constants.seed, storage.slots[0..constants.seed.len]) |*seed, *slot| {
            slot.used = true;
            slot.name.set(seed.name);
            slot.title.set(seed.title);
            slot.author.set(seed.author);
            slot.pages = seed.pages;
            slot.genre = seed.genre;
        }
    }

    pub fn find(storage: *Storage, name: []const u8) ?*Slot {
        for (&storage.slots) |*slot| {
            if (slot.used and std.mem.eql(u8, slot.name.slice(), name)) return slot;
        }
        return null;
    }

    fn free(storage: *Storage) ?*Slot {
        for (&storage.slots) |*slot| {
            if (!slot.used) return slot;
        }
        return null;
    }
};

/// The route options of each method: space for a message and a JSON token of `message_bytes`.
pub const route_options: rpc.RouteOptions = .{ .message_bytes = constants.message_bytes, .token_bytes = constants.message_bytes };

/// The service's handlers over `App`, and their entries in a route table: `Service(App).routes`.
/// Each passes the call's messages to the function below, with the service's storage.
pub fn Service(comptime App: type) type {
    return struct {
        /// The Connect route of each method, then the transcoded route of each rule.
        pub const routes = library.LibraryService.Routes(rpc, App, @This(), route_options).routes;

        pub fn get_book(app: *App, _: *rpc.Context, request: *const rpc.Request(library.GetBookRequest), response: *rpc.Response(library.Book)) ?connect.RpcError {
            return get_book_in(&app.library, &request.message, &response.message);
        }

        pub fn list_books(app: *App, _: *rpc.Context, request: *const rpc.Request(library.ListBooksRequest), response: *rpc.Response(library.ListBooksResponse)) ?connect.RpcError {
            return list_books_in(&app.library, &request.message, &response.message);
        }

        pub fn create_book(app: *App, _: *rpc.Context, request: *const rpc.Request(library.CreateBookRequest), response: *rpc.Response(library.Book)) ?connect.RpcError {
            return create_book_in(&app.library, &request.message, &response.message);
        }

        pub fn update_book(app: *App, _: *rpc.Context, request: *const rpc.Request(library.UpdateBookRequest), response: *rpc.Response(library.Book)) ?connect.RpcError {
            return update_book_in(&app.library, &request.message, &response.message);
        }

        pub fn delete_book(app: *App, _: *rpc.Context, request: *const rpc.Request(library.DeleteBookRequest), _: *rpc.Response(library.DeleteBookResponse)) ?connect.RpcError {
            return delete_book_in(&app.library, &request.message);
        }

        pub fn lend_book(app: *App, _: *rpc.Context, request: *const rpc.Request(library.LendBookRequest), response: *rpc.Response(library.Book)) ?connect.RpcError {
            return lend_book_in(&app.library, &request.message, &response.message);
        }
    };
}

/// Whether the library keeps each text of `book` that a call sets.
fn fits(book: *const library.Book) bool {
    return book.title.len <= constants.text_len_max and book.author.len <= constants.text_len_max;
}

fn get_book_in(storage: *Storage, request: *const library.GetBookRequest, response: *library.Book) ?connect.RpcError {
    const slot = storage.find(request.name) orelse return no_book;
    response.* = slot.book();
    return null;
}

/// Lists the books of the shelf `parent`, in the order the library holds them.
fn list_books_in(storage: *Storage, request: *const library.ListBooksRequest, response: *library.ListBooksResponse) ?connect.RpcError {
    if (request.page_size < 0) return .{ .code = .invalid_argument, .message = "page_size is negative" };
    // A page_size of 0 asks for every book.
    const limit: usize = if (request.page_size == 0) storage.slots.len else @intCast(request.page_size);
    var count: usize = 0;
    for (&storage.slots) |*slot| {
        if (count == limit) break;
        if (!slot.used or !slot.on_shelf(request.parent)) continue;
        if (request.genre != .genre_unspecified and slot.genre != request.genre) continue;
        storage.listed[count] = slot.book();
        count += 1;
    }
    response.* = .{ .books = .of(storage.listed[0..count]) };
    return null;
}

/// Adds the book `parent`/books/`book_id`. In a transcoded call, `parent` comes from the path,
/// `book_id` from the query, and `book` from the body.
fn create_book_in(storage: *Storage, request: *const library.CreateBookRequest, response: *library.Book) ?connect.RpcError {
    const book: library.Book = request.book orelse .{};
    if (request.book_id.len == 0) return .{ .code = .invalid_argument, .message = "book_id is empty" };
    if (!fits(&book)) return too_long;
    var name: Text = .{};
    const written = std.fmt.bufPrint(&name.octets, "{s}" ++ books_segment ++ "{s}", .{ request.parent, request.book_id }) catch return too_long;
    if (storage.find(written) != null) return .{ .code = .already_exists, .message = "the shelf holds a book of this name" };
    const slot = storage.free() orelse return .{ .code = .resource_exhausted, .message = "the library is full" };
    slot.* = .{ .used = true };
    slot.name.set(written);
    slot.describe(&book);
    response.* = slot.book();
    return null;
}

/// Changes the book that `book.name` names. In a transcoded call, the name comes from the path, and
/// each other field of `book` from the body.
fn update_book_in(storage: *Storage, request: *const library.UpdateBookRequest, response: *library.Book) ?connect.RpcError {
    const book: library.Book = request.book orelse .{};
    const slot = storage.find(book.name) orelse return no_book;
    if (!fits(&book)) return too_long;
    slot.describe(&book);
    response.* = slot.book();
    return null;
}

fn delete_book_in(storage: *Storage, request: *const library.DeleteBookRequest) ?connect.RpcError {
    const slot = storage.find(request.name) orelse return no_book;
    slot.used = false;
    return null;
}

/// Lends the book to `reader`. A book that a reader holds fails with failed_precondition.
fn lend_book_in(storage: *Storage, request: *const library.LendBookRequest, response: *library.Book) ?connect.RpcError {
    const slot = storage.find(request.name) orelse return no_book;
    if (request.reader.len == 0) return .{ .code = .invalid_argument, .message = "reader is empty" };
    if (request.reader.len > constants.text_len_max) return too_long;
    if (slot.reader.len != 0) return .{ .code = .failed_precondition, .message = "a reader holds the book" };
    slot.reader.set(request.reader);
    response.* = slot.book();
    return null;
}
