// The reference of tools/transcoding_differential_check.sh: the transcoding example's library
// service on vanguard-go, connectrpc's transcoder (decision 57). It holds the books of
// examples/transcoding/src/service/constants.zig, and answers each call as
// examples/transcoding/src/service/service.zig does, check by check, in the same order.
//
//	reference
//
// It listens on a free port of 127.0.0.1, in cleartext, and prints "listening on port <port>".
package main

import (
	"context"
	"fmt"
	"net"
	"net/http"
	"strings"
	"sync"

	"connectrpc.com/connect/v2"
	"connectrpc.com/connect/v2/connectproto"
	"connectrpc.com/vanguard"
	"google.golang.org/genproto/googleapis/api/httpbody"
	"google.golang.org/protobuf/proto"

	libraryv1 "github.com/c4milo/connect-zig/tools/transcoding_differential/reference/gen/library/v1"
	"github.com/c4milo/connect-zig/tools/transcoding_differential/reference/gen/library/v1/libraryv1connect"
)

const (
	// The books the library holds, at most, the longest text of a book, and the longest cover,
	// in octets.
	booksMax      = 8
	textLenMax    = 128
	coverBytesMax = 2048
	// What follows a shelf's name in the name of each of its books.
	booksSegment = "/books/"
)

var (
	errNoBook   = connect.NewError(connect.CodeNotFound, "the library holds no book of this name")
	errTooLong  = connect.NewError(connect.CodeInvalidArgument, "a text is longer than the library keeps")
	errNoCover  = connect.NewError(connect.CodeNotFound, "the book has no cover")
	errBigCover = connect.NewError(connect.CodeInvalidArgument, "a cover is longer than the library keeps")
)

// library holds each book in a slot, as the Zig service does: a new book takes the first free
// slot, and a list reads the slots in order. A book's cover is in the slot of the same index.
type library struct {
	mutex  sync.Mutex
	slots  [booksMax]*libraryv1.Book
	covers [booksMax]*httpbody.HttpBody
}

func newLibrary() *library {
	held := &library{}
	seed := []*libraryv1.Book{
		{Name: "shelves/1/books/dune", Title: "Dune", Author: "Frank Herbert", Pages: 412, Genre: libraryv1.Genre_GENRE_FICTION},
		{Name: "shelves/1/books/cosmos", Title: "Cosmos", Author: "Carl Sagan", Pages: 365, Genre: libraryv1.Genre_GENRE_SCIENCE},
		{Name: "shelves/3/books/ulysses", Title: "Ulysses", Author: "James Joyce", Pages: 730, Genre: libraryv1.Genre_GENRE_FICTION},
		{Name: "shelves/4/books/solaris", Title: "Solaris", Author: "Stanislaw Lem", Pages: 204, Genre: libraryv1.Genre_GENRE_FICTION},
		{Name: "shelves/5/books/walden", Title: "Walden", Author: "Henry David Thoreau", Pages: 352},
	}
	copy(held.slots[:], seed)
	return held
}

// find returns the slot of the book that name names, or -1.
func (l *library) find(name string) int {
	for index, book := range l.slots {
		if book != nil && book.GetName() == name {
			return index
		}
	}
	return -1
}

func (l *library) free() int {
	for index, book := range l.slots {
		if book == nil {
			return index
		}
	}
	return -1
}

func fits(book *libraryv1.Book) bool {
	return len(book.GetTitle()) <= textLenMax && len(book.GetAuthor()) <= textLenMax
}

func describe(slot *libraryv1.Book, from *libraryv1.Book) {
	slot.Title = from.GetTitle()
	slot.Author = from.GetAuthor()
	slot.Pages = from.GetPages()
	slot.Genre = from.GetGenre()
}

func copyOf(book *libraryv1.Book) *libraryv1.Book {
	return proto.Clone(book).(*libraryv1.Book)
}

func (l *library) GetBook(_ context.Context, request *libraryv1.GetBookRequest) (*libraryv1.Book, error) {
	l.mutex.Lock()
	defer l.mutex.Unlock()
	index := l.find(request.GetName())
	if index < 0 {
		return nil, errNoBook
	}
	return copyOf(l.slots[index]), nil
}

func (l *library) ListBooks(_ context.Context, request *libraryv1.ListBooksRequest) (*libraryv1.ListBooksResponse, error) {
	l.mutex.Lock()
	defer l.mutex.Unlock()
	if request.GetPageSize() < 0 {
		return nil, connect.NewError(connect.CodeInvalidArgument, "page_size is negative")
	}
	limit := int(request.GetPageSize())
	if limit == 0 {
		limit = booksMax
	}
	response := &libraryv1.ListBooksResponse{}
	for _, book := range l.slots {
		if len(response.Books) == limit {
			break
		}
		if book == nil || !onShelf(book.GetName(), request.GetParent()) {
			continue
		}
		if request.GetGenre() != libraryv1.Genre_GENRE_UNSPECIFIED && book.GetGenre() != request.GetGenre() {
			continue
		}
		response.Books = append(response.Books, copyOf(book))
	}
	return response, nil
}

func onShelf(name string, shelf string) bool {
	return strings.HasPrefix(name, shelf) && strings.HasPrefix(name[len(shelf):], booksSegment)
}

func (l *library) CreateBook(_ context.Context, request *libraryv1.CreateBookRequest) (*libraryv1.Book, error) {
	l.mutex.Lock()
	defer l.mutex.Unlock()
	book := request.GetBook()
	if request.GetBookId() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, "book_id is empty")
	}
	if !fits(book) {
		return nil, errTooLong
	}
	name := request.GetParent() + booksSegment + request.GetBookId()
	if len(name) > textLenMax {
		return nil, errTooLong
	}
	if l.find(name) >= 0 {
		return nil, connect.NewError(connect.CodeAlreadyExists, "the shelf holds a book of this name")
	}
	index := l.free()
	if index < 0 {
		return nil, connect.NewError(connect.CodeResourceExhausted, "the library is full")
	}
	l.slots[index] = &libraryv1.Book{Name: name}
	l.covers[index] = nil
	describe(l.slots[index], book)
	return copyOf(l.slots[index]), nil
}

func (l *library) UpdateBook(_ context.Context, request *libraryv1.UpdateBookRequest) (*libraryv1.Book, error) {
	l.mutex.Lock()
	defer l.mutex.Unlock()
	book := request.GetBook()
	index := l.find(book.GetName())
	if index < 0 {
		return nil, errNoBook
	}
	if !fits(book) {
		return nil, errTooLong
	}
	describe(l.slots[index], book)
	return copyOf(l.slots[index]), nil
}

func (l *library) DeleteBook(_ context.Context, request *libraryv1.DeleteBookRequest) (*libraryv1.DeleteBookResponse, error) {
	l.mutex.Lock()
	defer l.mutex.Unlock()
	index := l.find(request.GetName())
	if index < 0 {
		return nil, errNoBook
	}
	l.slots[index] = nil
	l.covers[index] = nil
	return &libraryv1.DeleteBookResponse{}, nil
}

func (l *library) LendBook(_ context.Context, request *libraryv1.LendBookRequest) (*libraryv1.Book, error) {
	l.mutex.Lock()
	defer l.mutex.Unlock()
	index := l.find(request.GetName())
	if index < 0 {
		return nil, errNoBook
	}
	if request.GetReader() == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, "reader is empty")
	}
	if len(request.GetReader()) > textLenMax {
		return nil, errTooLong
	}
	if l.slots[index].GetReader() != "" {
		return nil, connect.NewError(connect.CodeFailedPrecondition, "a reader holds the book")
	}
	l.slots[index].Reader = request.GetReader()
	return copyOf(l.slots[index]), nil
}

// coverFits says whether the library keeps cover: its octets and its content type.
func coverFits(cover *httpbody.HttpBody) error {
	if len(cover.GetData()) > coverBytesMax {
		return errBigCover
	}
	if len(cover.GetContentType()) > textLenMax {
		return errTooLong
	}
	return nil
}

func (l *library) GetCover(_ context.Context, request *libraryv1.GetCoverRequest) (*httpbody.HttpBody, error) {
	l.mutex.Lock()
	defer l.mutex.Unlock()
	index := l.find(request.GetName())
	if index < 0 {
		return nil, errNoBook
	}
	if l.covers[index] == nil {
		return nil, errNoCover
	}
	return proto.Clone(l.covers[index]).(*httpbody.HttpBody), nil
}

func (l *library) UpdateCover(_ context.Context, request *libraryv1.UpdateCoverRequest) (*libraryv1.Cover, error) {
	l.mutex.Lock()
	defer l.mutex.Unlock()
	index := l.find(request.GetName())
	if index < 0 {
		return nil, errNoBook
	}
	cover := request.GetCover()
	if err := coverFits(cover); err != nil {
		return nil, err
	}
	l.covers[index] = &httpbody.HttpBody{ContentType: cover.GetContentType(), Data: cover.GetData()}
	return &libraryv1.Cover{Name: request.GetName(), Cover: proto.Clone(l.covers[index]).(*httpbody.HttpBody)}, nil
}

func (l *library) CheckCover(_ context.Context, request *httpbody.HttpBody) (*libraryv1.CoverCheck, error) {
	if err := coverFits(request); err != nil {
		return nil, err
	}
	return &libraryv1.CoverCheck{ContentType: request.GetContentType(), Data: request.GetData()}, nil
}

func main() {
	server := connect.NewServer()
	held := newLibrary()
	libraryv1connect.RegisterLibraryServiceHandler(server, held)
	libraryv1connect.RegisterCoverServiceHandler(server, held)
	mux := http.NewServeMux()
	// vanguard-go writes each field of a message, its default value included, and drops a member
	// of a JSON body that the message does not name. Proto3 JSON leaves a default value out and
	// refuses an unknown member, as connect-zig does (decision 38), so the reference is told to
	// do the same.
	codec := vanguard.WithCodec(func(resolver connectproto.TypeResolver) vanguard.RESTCodec {
		json := vanguard.NewJSONCodec(resolver)
		json.MarshalOptions.EmitUnpopulated = false
		json.UnmarshalOptions.DiscardUnknown = false
		return json
	})
	if err := vanguard.Mount(mux, server, codec); err != nil {
		panic(err)
	}
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		panic(err)
	}
	fmt.Printf("listening on port %d\n", listener.Addr().(*net.TCPAddr).Port)
	if err := http.Serve(listener, mux); err != nil {
		panic(err)
	}
}
