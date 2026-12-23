# Waiting

`waiting.v1.BoardService`, whose handlers wait for a note that another call publishes. They answer
later, on the same event loop, with no thread and no fiber (connect-zig decision 63).

- `WaitForNote` is a unary call that answers once a note is there.
- `WatchNotes` is a server stream that sends each note as it arrives.
- `Publish` puts a note on the board, and wakes the calls that wait. It never waits.

The check runs them over h2 and h3 in memory. `check.sh` then calls the server with curl over TLS.
Both also end calls at their deadline.

## Files

| Path | Holds |
| --- | --- |
| [proto/waiting/v1/waiting.proto](proto/waiting/v1/waiting.proto) | The schema |
| [src/handlers.zig](src/handlers.zig) | The handlers, with each `await` |
| [src/board.zig](src/board.zig) | The `App`, and `NextNote`, the thing that a handler waits for |
| [src/notes.zig](src/notes.zig) | The notes, and the tokens of the calls that wait |
| [src/routes.zig](src/routes.zig) | The route table |
| [src/main.zig](src/main.zig) | The check, over h2 and h3 |
| [src/serve.zig](src/serve.zig) | The same routes on a socket |
| [check.sh](check.sh) | The check on real sockets, with curl |
| [build.zig](build.zig) | The build, which runs the generator [oruga](https://github.com/c4milo/oruga) over `src/handlers.zig` |

## Run it

```sh
zig build run
```

## Play with it

```sh
zig build serve
```

From this folder, start a call that waits:

```sh
curl --cacert ../harness/tls/ca.pem --json '{}' \
  https://127.0.0.1:8443/waiting.v1.BoardService/WaitForNote
```

Then publish a note from another terminal, and the first call answers:

```sh
curl --cacert ../harness/tls/ca.pem --json '{"text":"hello"}' \
  https://127.0.0.1:8443/waiting.v1.BoardService/Publish
```

```json
{"note":{"id":"1","text":"hello"}}
```
