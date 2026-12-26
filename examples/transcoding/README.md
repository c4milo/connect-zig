# HTTP transcoding

`library.v1.LibraryService`, a library of books whose methods hold `google.api.http` rules. The
generated `Routes` lists a transcoded route for each rule, beside each method's route for Connect,
gRPC, and gRPC-Web (decision 57). One handler answers them all: a transcoded route builds the
handler's request from the path, the query, and the body. The check sends plain HTTP requests, and
compares each reply's status and JSON body.

`library.v1.CoverService` holds the cover of each book. A cover is a `google.api.HttpBody`, which
connect-zig ships, so a transcoded call sends and gets a cover's octets as the raw body, under the
cover's content type.

![A terminal session: zig build run checks each transcoded call, then curl reads a book, lists a shelf, lends a book with a verb, reads a 404 as a google.rpc.Status, and puts a raw text cover on a book and reads it back](walkthrough.gif)

## Files

| Path | Holds |
| --- | --- |
| [proto/library/v1/library.proto](proto/library/v1/library.proto) | The schema, with a rule on each method |
| [proto/library/v1/covers.proto](proto/library/v1/covers.proto) | The covers' schema, whose bodies are a `google.api.HttpBody` |
| [src/service/service.zig](src/service/service.zig) | The handlers, and the storage that holds the books |
| [src/service/covers.zig](src/service/covers.zig) | The covers' handlers, which keep a cover in its book's place |
| [src/app.zig](src/app.zig) | This example's `App` and route table |
| [src/main.zig](src/main.zig) | The check, over h2 and h3 |
| [src/serve.zig](src/serve.zig) | The same routes on a socket, to play with |

## The rules

| Method | Rule | What it shows |
| --- | --- | --- |
| `GetBook` | `GET /v1/{name=shelves/*/books/*}` | A variable of several segments |
| `GetBook` | `GET /v1/books/{name=**}` | A second rule, whose variable takes each segment that follows |
| `ListBooks` | `GET /v1/{parent=shelves/*}/books` | Fields in the query, and `response_body`, which makes the reply the list alone |
| `CreateBook` | `POST /v1/{parent=shelves/*}/books` | `body: "book"`: the body is one field, and the query holds `bookId` |
| `UpdateBook` | `PATCH /v1/{book.name=shelves/*/books/*}` | A variable that names a field of the body's message |
| `DeleteBook` | `DELETE /v1/{name=shelves/*/books/*}` | A request with no body |
| `LendBook` | `POST /v1/{name=shelves/*/books/*}:lend` | A verb, and `body: "*"`: the body is the whole request |
| `GetCover` | `GET /v1/{name=shelves/*/books/*}/cover` | A reply that is a `google.api.HttpBody`: its octets, under its content type |
| `UpdateCover` | `PUT /v1/{name=shelves/*/books/*}/cover` | `body: "cover"` and `response_body: "cover"`: a field that is a `google.api.HttpBody`, raw in the request and in the reply |
| `CheckCover` | `POST /v1/covers:check` | `body: "*"` of a `google.api.HttpBody`: the whole request is the raw body, and the reply is JSON |

The schema imports `google/api/annotations.proto` and `google/api/httpbody.proto` from the Buf
Schema Registry, which `proto/buf.yaml` names and `proto/buf.lock` pins. The generated code takes
`google.api.HttpBody` from connect-zig, as `connect_zig.google_api_httpbody`. The plugin writes each
rule on its method as data, and `connect_colibri` compiles the rules into patterns of colibri's
router. A rule that the library cannot serve stops the build.

## Run it

```sh
zig build run
```

## Play with it

```sh
zig build serve
```

From this folder:

```sh
curl --cacert ../harness/tls/ca.pem https://127.0.0.1:8443/v1/shelves/1/books/dune
curl --cacert ../harness/tls/ca.pem 'https://127.0.0.1:8443/v1/shelves/1/books?pageSize=5&genre=GENRE_SCIENCE'
curl --cacert ../harness/tls/ca.pem --json '{"title":"Emma","author":"Jane Austen"}' \
  'https://127.0.0.1:8443/v1/shelves/2/books?bookId=emma'
curl --cacert ../harness/tls/ca.pem --json '{"reader":"ana"}' \
  https://127.0.0.1:8443/v1/shelves/4/books/solaris:lend
curl -i --cacert ../harness/tls/ca.pem https://127.0.0.1:8443/v1/shelves/9/books/none
```

The first answers the book:

```json
{"name":"shelves/1/books/dune","title":"Dune","author":"Frank Herbert","pages":412,"genre":"GENRE_FICTION"}
```

The second answers a JSON array, since the rule's `response_body` names the list. The last fails
with HTTP 404, and its body is a `google.rpc.Status`:

```json
{"code":5,"message":"the library holds no book of this name"}
```

A cover is raw. The first command puts a cover of plain text on a book, and the second reads it
back, under `content-type: text/plain`:

```sh
curl --cacert ../harness/tls/ca.pem -X PUT -H 'content-type: text/plain' --data-binary 'a plain cover' \
  https://127.0.0.1:8443/v1/shelves/1/books/dune/cover
curl -i --cacert ../harness/tls/ca.pem https://127.0.0.1:8443/v1/shelves/1/books/dune/cover
```

The same handler answers a Connect call:

```sh
curl --cacert ../harness/tls/ca.pem --json '{"name":"shelves/1/books/dune"}' \
  https://127.0.0.1:8443/library.v1.LibraryService/GetBook
```

## What HTTP transcoding leaves out

- A stream method's rule gets no route.
- A transcoded reply holds no trailer.
- A path that no rule takes gets 404, with no body. A path that a rule takes under another HTTP
  method gets 405, with those methods in `Allow` and no body.
- A path with `%2F` in a segment matches no route, and a variable takes no empty segment.
- A request for a rule with a body states `content-type: application/json`, or it gets 415.
  curl's `--json` states it. A body that is a `google.api.HttpBody` takes each content type, and
  none.
- A reply that is a `google.api.HttpBody` with no content type goes out as
  `application/octet-stream`, as vanguard-go sends it.

`tools/transcoding_differential_check.sh` sends one list of requests to this service on connect-zig
and on vanguard-go, connectrpc's transcoder, and compares each answer.
[requests.txt](../../tools/transcoding_differential/requests.txt) holds the list, with the reason
for each request whose two answers differ.
