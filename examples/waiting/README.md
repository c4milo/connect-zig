# Waiting

`waiting.v1.BoardService`, whose handlers wait for a note that another call publishes, on the same
event loop, with no thread and no fiber. Two use `await` (connect-zig decision 63), and one uses `next`
(decision 33).

- `WaitForNote` is a unary call that answers once a note is there.
- `WatchNotes` is a server stream that sends each note as it arrives.
- `FollowNotes` is a bidirectional stream. The server sends each note while the client sends nothing. It
  is a type handler, whose `next` answers `.wait` until `Publish` wakes the stream (decision 33). The
  server also serves it over WebSocket.
- `Publish` puts a note on the board, and wakes the calls and the streams that wait. It never waits.

The check runs them over h2 and h3 in memory. `check.sh` then calls the server with curl over TLS.
Both also end calls at their deadline. `tools/interop_check.sh`, at the root of the repository, reads
`FollowNotes` over WebSocket.

## Files

| Path | Holds |
| --- | --- |
| [proto/waiting/v1/waiting.proto](proto/waiting/v1/waiting.proto) | The schema |
| [src/handlers.zig](src/handlers.zig) | The handlers, with each `await` |
| [src/board.zig](src/board.zig) | The `App`, and `NextNote`, the thing that a handler waits for |
| [src/notes.zig](src/notes.zig) | The notes, the tokens of the calls that wait, and the handles of the open streams |
| [src/routes.zig](src/routes.zig) | The route table |
| [src/main.zig](src/main.zig) | The check, over h2 and h3 |
| [src/watch.zig](src/watch.zig) | The check's client of `WatchNotes`, which reads each note as it arrives |
| [src/follow.zig](src/follow.zig) | The check's client of `FollowNotes` |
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

With buf, hold a stream open. Type `{"afterId":"0"}` and Enter, and publish more notes from the other
terminal. Each one appears at once. End the stream with Ctrl-D:

```sh
buf curl --cacert ../harness/tls/ca.pem --schema proto -d @- \
  https://127.0.0.1:8443/waiting.v1.BoardService/FollowNotes
```

To read the same stream over WebSocket, run the next command. It prints the first two notes of the
board, and then ends the stream. If the board holds fewer than two, publish another one:

```sh
python3 ../../tools/websocket_follow_notes.py 8443 ../harness/tls/ca.pem 0 2
```
