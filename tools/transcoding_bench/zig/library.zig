//! The library of the transcoding benchmark's server (decision 58): the books of
//! `examples/transcoding/src/service/constants.zig`, which no call changes. CreateBook answers the
//! book that it names, and does not keep it, so each call answers 200 again. Each server of
//! `tools/transcoding_bench` does the same work, check by check, in the same order.
const std = @import("std");
const connect = @import("connect");
const rpc = @import("connect_colibri");
const library = @import("library");
const example = @import("transcoding_example");
const constants = @import("constants.zig");
/// The state the routes read. bench/transcoded.zig makes the same calls in memory (design §8
/// step 65).
pub const App = @import("app.zig").App;

/// What follows a shelf's name in the name of each of its books.
const books_segment = "/books/";

const no_book: connect.RpcError = .{ .code = .not_found, .message = "the library holds no book of this name" };
const not_served: connect.RpcError = .{ .code = .unimplemented, .message = "the benchmark calls no other method" };

/// The example's books, as messages, built at compile time.
pub const books = books: {
    var result: [example.seed.len]library.Book = @splat(.{});
    for (example.seed, &result) |seed, *book| {
        book.* = .{ .name = seed.name, .title = seed.title, .author = seed.author, .pages = seed.pages, .genre = seed.genre };
    }
    break :books result;
};

/// The route options of each method: space for a message and a JSON token of `message_bytes`.
const route_options: rpc.RouteOptions = .{ .message_bytes = constants.message_bytes, .token_bytes = constants.message_bytes };

/// The Connect route of each method, then the transcoded route of each rule.
pub const routes = library.LibraryService.Routes(rpc, App, Handlers, route_options).routes;

/// The router's table: the routes, then a refusal of each method that Connect does not serve,
/// which answers 405 on every path.
pub const table = routes ++ rpc.Refusals(App, library.LibraryService.get_book).routes;

/// The handler of each method, under the name the generated `Routes` reads.
const Handlers = struct {
    pub fn get_book(_: *App, _: *rpc.Context, request: *const rpc.Request(library.GetBookRequest), response: *rpc.Response(library.Book)) ?connect.RpcError {
        for (&books) |*book| {
            if (std.mem.eql(u8, book.name, request.message.name)) {
                response.message = book.*;
                return null;
            }
        }
        return no_book;
    }

    /// Lists the books of the shelf `parent`. The reply's list points into the app's space, which
    /// the route writes out before the next call starts.
    pub fn list_books(app: *App, _: *rpc.Context, request: *const rpc.Request(library.ListBooksRequest), response: *rpc.Response(library.ListBooksResponse)) ?connect.RpcError {
        const asked = &request.message;
        if (asked.page_size < 0) return .{ .code = .invalid_argument, .message = "page_size is negative" };
        // A page_size of 0 asks for every book.
        const limit: usize = if (asked.page_size == 0) books.len else @intCast(asked.page_size);
        var count: usize = 0;
        for (&books) |*book| {
            if (count == limit) break;
            if (!on_shelf(book.name, asked.parent)) continue;
            if (asked.genre != .genre_unspecified and book.genre != asked.genre) continue;
            app.listed[count] = book.*;
            count += 1;
        }
        response.message = .{ .books = .of(app.listed[0..count]) };
        return null;
    }

    /// Answers the book `parent`/books/`book_id`, whose name the app's space holds.
    pub fn create_book(app: *App, _: *rpc.Context, request: *const rpc.Request(library.CreateBookRequest), response: *rpc.Response(library.Book)) ?connect.RpcError {
        const asked = &request.message;
        if (asked.book_id.len == 0) return .{ .code = .invalid_argument, .message = "book_id is empty" };
        const book: library.Book = asked.book orelse .{};
        const name = std.fmt.bufPrint(&app.name, "{s}" ++ books_segment ++ "{s}", .{ asked.parent, asked.book_id }) catch
            return .{ .code = .invalid_argument, .message = "a name is longer than the library keeps" };
        response.message = .{ .name = name, .title = book.title, .author = book.author, .pages = book.pages, .genre = book.genre };
        return null;
    }

    pub fn update_book(_: *App, _: *rpc.Context, _: *const rpc.Request(library.UpdateBookRequest), _: *rpc.Response(library.Book)) ?connect.RpcError {
        return not_served;
    }

    pub fn delete_book(_: *App, _: *rpc.Context, _: *const rpc.Request(library.DeleteBookRequest), _: *rpc.Response(library.DeleteBookResponse)) ?connect.RpcError {
        return not_served;
    }

    pub fn lend_book(_: *App, _: *rpc.Context, _: *const rpc.Request(library.LendBookRequest), _: *rpc.Response(library.Book)) ?connect.RpcError {
        return not_served;
    }
};

fn on_shelf(name: []const u8, shelf: []const u8) bool {
    return std.mem.startsWith(u8, name, shelf) and std.mem.startsWith(u8, name[shelf.len..], books_segment);
}
