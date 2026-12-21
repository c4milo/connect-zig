# Streaming

Every kind of stream, in `streaming.v1.StreamingService`:

- `Chat`, a bidirectional stream, whose handler is a type that answers each message as it
  arrives, so over h2 and h3 the stream is full-duplex;
- `Sum`, a client stream, which a type handler adds up as the numbers arrive;
- `Countdown`, a server stream of any length, whose handler gives one number at a time with
  `next` (decision 33).

`Chat` and `Sum` also answer a browser, whose `fetch` sends no request stream: each call runs over
one WebSocket connection, with the same handler (decision 60). The example calls `Chat` that way
with `rpc.ClientWebSocketCall`, which is full-duplex over h11 (decision 61).

![A terminal session: zig build run checks every stream type, then buf curl calls Countdown and Chat on zig build serve](walkthrough.gif)

## Files

| Path | Holds |
| --- | --- |
| [proto/streaming/v1/streaming.proto](proto/streaming/v1/streaming.proto) | The schema |
| [src/service/service.zig](src/service/service.zig) | The three handlers, the `Counting` interceptor on Chat, and the routes |
| [src/app.zig](src/app.zig) | This example's `App` and route table, over HTTP and over WebSocket |
| [src/main.zig](src/main.zig) | The check: each stream, a stream that fails, and a refused one, over h2, h11, and h3, and Chat over WebSocket |
| [src/duplex.zig](src/duplex.zig) | The full-duplex rounds, where the client sends each message with its `Sender` |
| [src/websocket.zig](src/websocket.zig) | Chat over one WebSocket connection, with `rpc.ClientWebSocketCall`: each line waits for the answer to the one before |
| [src/serve.zig](src/serve.zig) | The same routes on a socket, to play with |

## Run it

```sh
zig build run
```

## Play with it

```sh
zig build serve
```

Each method streams, so `buf curl` is the simple client. From this folder:

```sh
buf curl --schema proto --cacert ../harness/tls/ca.pem --data '{"from":3}' \
  https://127.0.0.1:8443/streaming.v1.StreamingService/Countdown
buf curl --schema proto --cacert ../harness/tls/ca.pem --data '{"number":1}{"number":2}{"number":3}' \
  https://127.0.0.1:8443/streaming.v1.StreamingService/Sum
buf curl --schema proto --cacert ../harness/tls/ca.pem --data '{"text":"hello"}{"text":"goodbye"}' \
  https://127.0.0.1:8443/streaming.v1.StreamingService/Chat
```

Countdown answers 3, 2, and 1; Sum answers `{"sum":"6","count":"3"}`; Chat answers each line.
curl sends a stream too, when each message has its Connect envelope:

```sh
printf '\000\000\000\000\012{"from":3}' | curl --cacert ../harness/tls/ca.pem \
  -H 'content-type: application/connect+json' --data-binary @- --output - \
  https://127.0.0.1:8443/streaming.v1.StreamingService/Countdown
```

## From a browser

![A browser's page: Chrome calls Chat over WebSocket with Buf's client in five closed loops and four paced stages, and the page shows the messages a second each way, the p50 and the p99 of an echo's time on a log axis, each process's share of a core, and at the end the median of five runs with their range](browser.gif)

The recording replays a run of [tools/browser_demo](../../tools/browser_demo). Chrome calls `Chat`
with Buf's `@connectrpc/connect-web`, from Web Workers, against `zig build serve`. In the first
five stages each call keeps a fixed count of messages on their way, and each stage raises the
calls, that count, or the length of a message. The last four send 25%, 50%, 75%, and 90% of the
peak rate, each message at its due time. The page counts the echoes it reads and times each one,
and the recorder reads the CPU time of the server and of Chrome's network process. The end shows
the median of five runs, with the least and the most, on the machine that its last line names.
[browser.mp4](browser.mp4) holds the same recording as a video.

To run the page in your own browser, from the repository's root:

```sh
python3 tools/browser_demo/demo.py serve
```

It starts this example's server and prints the page's address. A browser sends its page's origin
with each WebSocket handshake, and the routes refuse an origin that is not the server's own. So
the server's second word names the origin of a page that may call:
`zig build serve -- 8443 http://127.0.0.1:8080`.
