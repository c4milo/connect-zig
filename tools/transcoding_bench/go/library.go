package main

import (
	"strings"

	libraryv1 "github.com/c4milo/connect-zig/tools/transcoding_bench/go/gen/library/v1"
)

// The library of the benchmark's servers (decision 58): the books of
// examples/transcoding/src/service/constants.zig, which no call changes. CreateBook answers the
// book that it names, and does not keep it, so each call answers 200 again. Each server of
// tools/transcoding_bench does the same work, check by check, in the same order.

// booksSegment follows a shelf's name in the name of each of its books.
const booksSegment = "/books/"

// failure is a call's error: not_found, or else invalid_argument, and its message. Each server
// writes it in its own library's type.
type failure struct {
	notFound bool
	message  string
}

var errNoBook = &failure{notFound: true, message: "the library holds no book of this name"}

var books = []*libraryv1.Book{
	{Name: "shelves/1/books/dune", Title: "Dune", Author: "Frank Herbert", Pages: 412, Genre: libraryv1.Genre_GENRE_FICTION},
	{Name: "shelves/1/books/cosmos", Title: "Cosmos", Author: "Carl Sagan", Pages: 365, Genre: libraryv1.Genre_GENRE_SCIENCE},
	{Name: "shelves/3/books/ulysses", Title: "Ulysses", Author: "James Joyce", Pages: 730, Genre: libraryv1.Genre_GENRE_FICTION},
	{Name: "shelves/4/books/solaris", Title: "Solaris", Author: "Stanislaw Lem", Pages: 204, Genre: libraryv1.Genre_GENRE_FICTION},
	{Name: "shelves/5/books/walden", Title: "Walden", Author: "Henry David Thoreau", Pages: 352},
}

func getBook(request *libraryv1.GetBookRequest) (*libraryv1.Book, *failure) {
	for _, book := range books {
		if book.GetName() == request.GetName() {
			return book, nil
		}
	}
	return nil, errNoBook
}

func listBooks(request *libraryv1.ListBooksRequest) (*libraryv1.ListBooksResponse, *failure) {
	if request.GetPageSize() < 0 {
		return nil, &failure{message: "page_size is negative"}
	}
	limit := int(request.GetPageSize())
	if limit == 0 {
		limit = len(books)
	}
	response := &libraryv1.ListBooksResponse{}
	for _, book := range books {
		if len(response.Books) == limit {
			break
		}
		if !onShelf(book.GetName(), request.GetParent()) {
			continue
		}
		if request.GetGenre() != libraryv1.Genre_GENRE_UNSPECIFIED && book.GetGenre() != request.GetGenre() {
			continue
		}
		response.Books = append(response.Books, book)
	}
	return response, nil
}

func onShelf(name string, shelf string) bool {
	return strings.HasPrefix(name, shelf) && strings.HasPrefix(name[len(shelf):], booksSegment)
}

func createBook(request *libraryv1.CreateBookRequest) (*libraryv1.Book, *failure) {
	if request.GetBookId() == "" {
		return nil, &failure{message: "book_id is empty"}
	}
	book := request.GetBook()
	return &libraryv1.Book{
		Name:   request.GetParent() + booksSegment + request.GetBookId(),
		Title:  book.GetTitle(),
		Author: book.GetAuthor(),
		Pages:  book.GetPages(),
		Genre:  book.GetGenre(),
	}, nil
}
