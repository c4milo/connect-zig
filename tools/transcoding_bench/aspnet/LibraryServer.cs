// The library of the benchmark's servers (decision 58): the books of
// examples/transcoding/src/service/constants.zig, which no call changes. CreateBook answers the
// book that it names, and does not keep it, so each call answers 200 again. Each server of
// tools/transcoding_bench does the same work, check by check, in the same order.
using Grpc.Core;
using Library.V1;

namespace TranscodingBench;

public sealed class LibraryServer : LibraryService.LibraryServiceBase
{
    // What follows a shelf's name in the name of each of its books.
    const string BooksSegment = "/books/";

    static readonly Book[] Books =
    [
        new() { Name = "shelves/1/books/dune", Title = "Dune", Author = "Frank Herbert", Pages = 412, Genre = Genre.Fiction },
        new() { Name = "shelves/1/books/cosmos", Title = "Cosmos", Author = "Carl Sagan", Pages = 365, Genre = Genre.Science },
        new() { Name = "shelves/3/books/ulysses", Title = "Ulysses", Author = "James Joyce", Pages = 730, Genre = Genre.Fiction },
        new() { Name = "shelves/4/books/solaris", Title = "Solaris", Author = "Stanislaw Lem", Pages = 204, Genre = Genre.Fiction },
        new() { Name = "shelves/5/books/walden", Title = "Walden", Author = "Henry David Thoreau", Pages = 352 },
    ];

    public override Task<Book> GetBook(GetBookRequest request, ServerCallContext context)
    {
        foreach (var book in Books)
        {
            if (book.Name == request.Name)
            {
                return Task.FromResult(book);
            }
        }
        throw new RpcException(new Status(StatusCode.NotFound, "the library holds no book of this name"));
    }

    public override Task<ListBooksResponse> ListBooks(ListBooksRequest request, ServerCallContext context)
    {
        if (request.PageSize < 0)
        {
            throw new RpcException(new Status(StatusCode.InvalidArgument, "page_size is negative"));
        }
        var limit = request.PageSize == 0 ? Books.Length : request.PageSize;
        var response = new ListBooksResponse();
        foreach (var book in Books)
        {
            if (response.Books.Count == limit)
            {
                break;
            }
            if (!OnShelf(book.Name, request.Parent))
            {
                continue;
            }
            if (request.Genre != Genre.Unspecified && book.Genre != request.Genre)
            {
                continue;
            }
            response.Books.Add(book);
        }
        return Task.FromResult(response);
    }

    static bool OnShelf(string name, string shelf) =>
        name.StartsWith(shelf, StringComparison.Ordinal) &&
        name.AsSpan(shelf.Length).StartsWith(BooksSegment, StringComparison.Ordinal);

    public override Task<Book> CreateBook(CreateBookRequest request, ServerCallContext context)
    {
        if (request.BookId.Length == 0)
        {
            throw new RpcException(new Status(StatusCode.InvalidArgument, "book_id is empty"));
        }
        var book = request.Book ?? new Book();
        return Task.FromResult(new Book
        {
            Name = request.Parent + BooksSegment + request.BookId,
            Title = book.Title,
            Author = book.Author,
            Pages = book.Pages,
            Genre = book.Genre,
        });
    }
}
