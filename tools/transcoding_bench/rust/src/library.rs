//! The library of the benchmark's servers (decision 58): the books of
//! examples/transcoding/src/service/constants.zig, which no call changes. CreateBook answers the
//! book that it names, and does not keep it, so each call answers 200 again. Each server of
//! tools/transcoding_bench does the same work, check by check, in the same order.

use tonic::{Request, Response, Status};

use v1::library_service_server::LibraryService;
use v1::{
    Book, CreateBookRequest, DeleteBookRequest, DeleteBookResponse, Genre, GetBookRequest,
    LendBookRequest, ListBooksRequest, ListBooksResponse, UpdateBookRequest,
};

/// The schema's messages, their proto3 JSON, and the bridge from rest_over_grpc's service to the
/// tonic service, which build.rs writes.
pub mod v1 {
    #![allow(
        clippy::all,
        dead_code,
        missing_docs,
        reason = "code that tonic, pbjson and rest_over_grpc write"
    )]
    include!(concat!(env!("OUT_DIR"), "/library.v1.rs"));
    include!(concat!(env!("OUT_DIR"), "/library.v1.serde.rs"));
    include!(concat!(env!("OUT_DIR"), "/library.v1.rest.rs"));
}

/// Follows a shelf's name in the name of each of its books.
const BOOKS_SEGMENT: &str = "/books/";
const NO_BOOK: &str = "the library holds no book of this name";

/// The library's books, as the Go program's `books` holds them.
pub struct Library {
    books: Vec<Book>,
}

fn book(name: &str, title: &str, author: &str, pages: i32, genre: Genre) -> Book {
    Book {
        name: name.to_owned(),
        title: title.to_owned(),
        author: author.to_owned(),
        pages,
        genre: genre.into(),
        reader: String::new(),
    }
}

impl Library {
    pub fn new() -> Self {
        Library {
            books: vec![
                book(
                    "shelves/1/books/dune",
                    "Dune",
                    "Frank Herbert",
                    412,
                    Genre::Fiction,
                ),
                book(
                    "shelves/1/books/cosmos",
                    "Cosmos",
                    "Carl Sagan",
                    365,
                    Genre::Science,
                ),
                book(
                    "shelves/3/books/ulysses",
                    "Ulysses",
                    "James Joyce",
                    730,
                    Genre::Fiction,
                ),
                book(
                    "shelves/4/books/solaris",
                    "Solaris",
                    "Stanislaw Lem",
                    204,
                    Genre::Fiction,
                ),
                book(
                    "shelves/5/books/walden",
                    "Walden",
                    "Henry David Thoreau",
                    352,
                    Genre::Unspecified,
                ),
            ],
        }
    }
}

fn on_shelf(name: &str, shelf: &str) -> bool {
    name.strip_prefix(shelf)
        .is_some_and(|rest| rest.starts_with(BOOKS_SEGMENT))
}

#[tonic::async_trait]
impl LibraryService for Library {
    async fn get_book(&self, request: Request<GetBookRequest>) -> Result<Response<Book>, Status> {
        let request = request.into_inner();
        match self.books.iter().find(|book| book.name == request.name) {
            Some(book) => Ok(Response::new(book.clone())),
            None => Err(Status::not_found(NO_BOOK)),
        }
    }

    async fn list_books(
        &self,
        request: Request<ListBooksRequest>,
    ) -> Result<Response<ListBooksResponse>, Status> {
        let request = request.into_inner();
        let limit = match usize::try_from(request.page_size) {
            Err(_) => return Err(Status::invalid_argument("page_size is negative")),
            Ok(0) => self.books.len(),
            Ok(size) => size,
        };
        let mut response = ListBooksResponse::default();
        for book in &self.books {
            if response.books.len() == limit {
                break;
            }
            if !on_shelf(&book.name, &request.parent) {
                continue;
            }
            if request.genre != i32::from(Genre::Unspecified) && book.genre != request.genre {
                continue;
            }
            response.books.push(book.clone());
        }
        Ok(Response::new(response))
    }

    async fn create_book(
        &self,
        request: Request<CreateBookRequest>,
    ) -> Result<Response<Book>, Status> {
        let request = request.into_inner();
        if request.book_id.is_empty() {
            return Err(Status::invalid_argument("book_id is empty"));
        }
        let book = request.book.unwrap_or_default();
        Ok(Response::new(Book {
            name: format!("{}{BOOKS_SEGMENT}{}", request.parent, request.book_id),
            title: book.title,
            author: book.author,
            pages: book.pages,
            genre: book.genre,
            reader: String::new(),
        }))
    }

    // The benchmark sends none of these calls, as the Go program's handlers do not serve them.
    async fn update_book(&self, _: Request<UpdateBookRequest>) -> Result<Response<Book>, Status> {
        Err(Status::unimplemented("the benchmark sends no UpdateBook"))
    }

    async fn delete_book(
        &self,
        _: Request<DeleteBookRequest>,
    ) -> Result<Response<DeleteBookResponse>, Status> {
        Err(Status::unimplemented("the benchmark sends no DeleteBook"))
    }

    async fn lend_book(&self, _: Request<LendBookRequest>) -> Result<Response<Book>, Status> {
        Err(Status::unimplemented("the benchmark sends no LendBook"))
    }
}
