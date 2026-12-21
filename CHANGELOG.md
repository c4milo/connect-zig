# Changelog

Every release of connect-zig, newest first. Each entry says what a user of the library sees: what
it can do, what changed in its API, and what it still cannot do. The reasons behind each choice
are in [docs/decisions.md](docs/decisions.md), and the steps and their measurements in
[docs/design.md](docs/design.md) §8.

connect-zig follows [Semantic Versioning](https://semver.org/). Before 1.0, a minor version may
change the public API, and the entry marks each change that does.

## v0.13.0 (2026-12-20)

connect-zig v0.13.0 serves a browser's client-streaming and bidirectional calls over WebSocket,
calls such streams over WebSocket as a client, and moves to colibri v0.29.0. A program that
drives colibri's engine itself names one more event, `.timer`. Each other program builds with
no change to its code.

```bash
zig fetch --save git+https://github.com/c4milo/connect-zig#v0.13.0
```

colibri v0.29.0 adds the WebSocket upgrade over HTTP/1.1 for a server and for a client, the
`websocket` module, and one timer for each request. It bounds a compressed WebSocket message's
payload by the message limit and zlib's margin for bytes that do not compress, and it bounds the
bytes after decompression by the limit. colibri v0.29.0 pins stdx at commit `7afb4cd0`, which
numbers stdx 0.12.0, and through it
[chapulin v0.15.0](https://github.com/c4milo/chapulin/releases/tag/v0.15.0). A program links
one colibri and one stdx. So if your `build.zig.zon` also names colibri or stdx, pin
[colibri v0.29.0](https://github.com/c4milo/colibri/releases/tag/v0.29.0) and stdx at
`7afb4cd0e6554fe61a5882c7056d222935b922b8`, the versions connect-zig pins.

### Added

- **The rules of Connect over WebSocket, as `connect.websocket`.** Connect carries a
  client-streaming or a bidirectional call from a browser over one WebSocket connection
  ([the protocol's "WebSocket Streaming RPCs"](https://connectrpc.com/docs/protocol/)). The
  namespace holds the handshake's subprotocol, Origin check and deadline, the marker and the
  order of each message, the metadata of an `M` message with a server's allow list, and the
  close codes. It reads whole WebSocket messages and names no HTTP library.
- **A server answers a browser's client-streaming and bidirectional calls, over WebSocket.**
  `connect_colibri.websocket(App, method, handler, options)` is a route on the GET of a method's
  path, with the handler of the method's POST route. Add it to your route table for each
  method a browser streams to. A type handler takes each message as it arrives, and a function
  handler takes its whole request, whose storage is the new `RouteOptions.request_bytes`.
  [docs/guide.md](docs/guide.md#from-a-browser-over-websocket) shows a table.
  - The new `connect_colibri.WebSocket`, a field `websocket` of your `App`, holds the origins
    that may call, the headers a call may send, the storage of permessage-deflate, and four
    times: the longest a call runs, one hour by default; the interval of Ping frames, 30
    seconds; the wait for a client's Close frame, 5 seconds; and the idle timeout, 90 seconds.
    A client that sends nothing for the idle timeout gets a Close frame with 1011, and no `S`.
  - Your interceptors' `on_finish` runs for a call that ends with no `S`: with `unavailable`
    at the idle timeout, with `canceled` when the connection drops or the client closes first,
    and with the code `S` would carry when the client breaks a rule of RFC 6455 or RFC 7692.
  - A connection opens over h11 and carries one call. The router's response memory holds the
    header lines of the 101 and 4,096 bytes at least.
  - Each generated service's `Routes` also holds `websocket_routes`: the route of each method
    whose path serves no GET, with one set of options. Join it to `routes` with `++` to serve
    a service's streams to a browser.
  - Not yet: a handler with `next` over WebSocket.
  - [examples/streaming](examples/streaming) serves Chat and Sum that way.
- **A client calls a client stream or a bidirectional stream over WebSocket.**
  `connect_colibri.ClientWebSocketCall(method, options)` is the call, on a pool whose protocols
  are h11 alone. So a program whose network carries HTTP/1.1 alone gets a full-duplex stream.
  You drive it as a streamed `ClientCall`: pass colibri's `headers`, `body` and `body_taken`
  events on, write each message with its `Sender` from the `headers` event on, read each answer
  with `reader.next`, and call `on_read` once you read.
  [docs/guide.md](docs/guide.md#calling-over-websocket) shows a call.
  - `init` takes a `connect_colibri.ClientWebSocketRandom`, your cryptographically secure
    random source, for the handshake's nonce and each frame's masking key. It takes the call's
    memory as a `connect_colibri.ClientWebSocketBuffers`, and the options of its tunnel as a
    `connect_colibri.ClientWebSocketOptions`.
  - `ClientWebSocketOptions` names a Ping interval and an idle timeout, 30 and 90 seconds by
    default, as a route's.
    The call reads no clock: arm a timer with the span that `timer_ns` names, and call
    `on_timer` when it fires. A server that sends nothing for the idle timeout fails the call
    with `unavailable`, at most a quarter of the timeout late.
  - `cancel` ends a call that runs, with the error you name: `canceled`, or `deadline_exceeded`
    for a deadline that your own timer keeps, since the call reads no clock.
  - `connect.client.Response` has a new field, `end_failure`: what a body that ends with no end
    of its stream fails with. A transport that knows why the body ended sets it.
  - An answer that the response buffer has no room for waits: the call holds colibri's piece,
    so colibri reads no more of the connection, until you read and call `on_read`, which takes
    it and returns true. An answer longer than the whole buffer fails the call with
    `resource_exhausted`.
  - `ClientWebSocketOptions.deflate` gives the call the storage of permessage-deflate, of the
    type of a route's `deflate`. The call then offers it with no context takeover either way,
    inflates each compressed answer, and compresses each message of 1,024 bytes or more while
    its encoder is free. A server that accepts the offer without both parameters fails the call
    with `internal`. Its client in connectrpc's conformance suite offers it.
  - `init` asserts that the request buffer holds 90 bytes, the call's longest Close frame.
  - [examples/streaming](examples/streaming) calls Chat that way.
- **A recording of a browser's bidirectional streams, under load.** Chrome calls the streaming
  example's `Chat` over WebSocket with Buf's `@connectrpc/connect-web`, from Web Workers,
  against the example's server on one thread. Five closed loops raise the calls, the messages in
  flight, and the length of a message. Four open loops then send 25%, 50%, 75%, and 90% of the
  peak rate, each message at its due time. The page times each echo from its due time, and the
  end gives the median of five runs, with the least and the most.

  [browser.mp4](examples/streaming/browser.mp4) holds the recording, 41.5 s long.

  - 8 calls of 64-byte messages moved 59,000 messages a second each way, 55,000 to 65,000 over
    the five runs. 8 calls of 4,000-byte messages moved 98 MiB a second each way. No call
    failed.
  - With 1 message in flight on 1 call, an echo took 0.15 ms at the p50 and 0.23 ms at the p99.
    With 16 in flight on 1 call, the p99 was 0.51 ms at 59,000 messages a second.
  - The open loops' p99 was 5.5 to 7.2 ms from 25% to 90% of the peak. A capture of the
    loopback device timed connect-zig's part at 15,000 messages a second: 26 µs at the p50 and
    1.7 ms at the p99. Each worker's garbage collector and the virtual machine give the rest.
    The machine wakes a thread that sleeps up to 4 ms late (design §8 step 81).
  - The server's one thread ran at 62% of a core at most. Chrome's network process ran at 88% to
    99% of one at the highest rates. So the browser's side sets these rates, and the run gives
    no limit of connect-zig.
  - It ran on 2026-12-20, at commit `463fd32`, with Chrome 156 and `@connectrpc/connect-web`
    2.4.1, in a Linux virtual machine of 10 cores on an Apple M1 Pro. The browser and the
    server shared those cores.
  - `python3 tools/browser_demo/demo.py` records and renders it again, and its `serve` runs the
    page for your own browser. [tools/browser_demo](tools/browser_demo) says what each number
    counts.
- **An interceptor caps the time that a stream runs, with `Context.end_after`.** Its `on_call`
  passes a span in nanoseconds and an error, and the route ends the call there with that error:
  in Connect's end-of-stream message, in gRPC's trailers, or in the `S` message over WebSocket.
  The span counts from the event that `on_call` runs in, so your interceptor computes it from
  your clock. Of two caps the shorter stands.

### Changed

- **A stream behind `oidc.Interceptor` ends when its token expires.** A POST stream or a
  WebSocket call that a token let in ends at the token's "exp", with the verifier's leeway, with
  `unauthenticated` and "token expired during the call". It verifies nothing again. A call on
  an excluded path has no such end.
- **Over WebSocket, your interceptors' `on_call` runs at the call's first message, for a function
  handler too.** It ran with a function handler's whole request, at the client's end of the
  stream, before. A refusal now ends the stream at once with its `S` message, and a call that
  closes before its end runs `on_finish` with `canceled`.
- **Your interceptors' `on_finish` runs for a POST stream whose request ends first.** A call of
  a type handler runs across callbacks, so its client can go away, or reset its stream, before
  the route ends the call. A timeout of colibri can end the request too, and colibri's error
  handler can answer an error of the route. `on_finish` now runs once then, when `on_call` ran:
  with `canceled` when the client left, `deadline_exceeded` for a timeout of colibri, and
  `internal` when the error handler answered. Nothing goes to the client, so the outcome it
  returns and the trailers it adds are dropped.
- **A `connect-timeout-ms` of 0 fails the call with `deadline_exceeded`.** The server ran such
  a call with no deadline before. connectrpc's conformance suite v1.0.8 checks it.
- **A Connect request in JSON whose charset is not UTF-8 gets 415.** A `content-type` such as
  `application/json; charset=iso-8859-1` passed before. A client fails such a response with
  `internal`, where it read the message before. The suite checks both.
- **CI runs connectrpc's conformance suite v1.0.8**, where it ran v1.0.7. Its new suites hold
  the WebSocket cases. The server passes its 3989 cases, and the client its 11329, with the 132
  WebSocket cases among them.
- **Breaking: colibri's `server.Event` has a new member, `timer`.** A program on `colibri.Server`
  sees no change. A program that drives colibri's engine itself, and switches over each event that
  the router did not take, names `.timer` beside `.writable`. The router takes each timer event.
  [examples/std_io](examples/std_io) shows the switch.
- **A server refuses a server name longer than 253 bytes.** chapulin v0.14.0 ends such a handshake
  with an `unrecognized_name` alert. A DNS host name is at most 253 bytes long.
- **A client with trust anchors offers no raw public key.** So it no longer connects to a server
  that presents a raw public key alone.
- **Each TLS session takes more memory.** chapulin v0.14.0 holds the state of a client's
  certificate, so a TLS client over TCP grows by 9,120 bytes. colibri's `docs/performance.md` gives
  the size of each object.
- **On x86-64, a TLS session runs chapulin's AVX-512, IFMA, and ADX kernels.** chapulin v0.15.0
  runs each one where the program's `CpuFeatures` hold its feature. A program that does not want
  a kernel clears the feature in the value it passes to `stdx.crypto.init`.
- **A server that opens a bidirectional stream to an h3 client reads STREAM_LIMIT_ERROR, 0x04.**
  The client advertises no bidirectional stream, and colibri v0.28.3 admits none under a count of
  zero. Before it, such a server read H3_STREAM_CREATION_ERROR, 0x0103.

### Fixed

- **A peer no longer halts a server or a client of connect-zig through colibri.** colibri v0.27.0
  ends eight halts that a peer's bytes reached in its h2, h3, QUIC, server and client modules,
  and the halts that an order of calls reached. Assertions stay on in production, so each one
  stopped the process. colibri's release notes list each fix.
- **A QUIC client no longer halts an h3 server through a long header's Length field.** colibri
  v0.28.2 sizes the field from the largest packet of its room. Before it, the lengths of a
  client's datagrams set a room in which the server halted at an assertion. A program that serves
  h3 should take this change.

### Charts

- The full-stack charts draw latency as distributions. The row beside each server's bar counts
  its calls by their time at the highest rate that every server held, with a line at its p50 and
  at its p99. Before, the right panel drew a line of p99 as the rate climbed
  ([decision 44](docs/decisions.md) as amended on 2026-12-20).

## v0.12.0 (2026-12-08)

connect-zig v0.12.0 serves a `google.api.HttpBody` as a raw body in HTTP transcoding, and moves
to colibri v0.26.6. A program that decodes with `.format = .http` states one more option. Each
other program builds with no change to its code.

```bash
zig fetch --save git+https://github.com/c4milo/connect-zig#v0.12.0
```

A program links one colibri. So if your `build.zig.zon` also names colibri, pin
[colibri v0.26.6](https://github.com/c4milo/colibri/releases/tag/v0.26.6), the version
connect-zig pins.

### Added

- **The raw body of a `google.api.HttpBody`**
  ([httpbody.proto](docs/specs/google/api/httpbody.proto), design §8 step 66). A transcoded rule
  whose body is an `HttpBody` takes the request's octets as its `data`, and the request's
  Content-Type as its `content_type`. Such a rule takes each content type. A reply that is an
  `HttpBody`, or whose `response_body` names one, goes out as its `data` under its
  `content_type`.
- Where httpbody.proto says nothing, connect-zig answers as vanguard-go v0.6.0 does, with two
  exceptions. A reply's `content_type` with CR, LF or NUL fails `internal` (RFC 9110 §5.5). A
  request Content-Type that is no UTF-8 gets `invalid_argument`.
  [docs/transcoding.md](docs/transcoding.md#a-raw-body) gives each case with its test.
- connect-zig ships the type as `connect_zig.google_api_httpbody`. The plugin names that module
  for a file that imports httpbody.proto, so a program generates no googleapis code.
- `connect.server.HttpRequest` gains `raw_content_type`, `null` by default. A route sets it for a
  raw rule.
- [examples/transcoding](examples/transcoding) keeps a cover for each book, and its walkthrough
  puts a cover and reads it back.

### Changed

- **Breaking: a `.http` decode states `content_type`.** `protobuf.Decoder`'s `decode` with
  `.format = .http` takes `.http = .{ .binary, .tokens, .body, .content_type, .fields }`. Pass
  the request's Content-Type, or `""` for a JSON body. connect-zig's routes pass it, so a program
  that serves through them changes nothing.

### Faster transcoded calls

- The transcoder reads each field path once a level (design §8 step 65). On x86-64 under
  callgrind, a list call of the transcoding benchmark took 13.95% fewer instructions in memory, a
  create 3.27% fewer, and a get 1.12% fewer.
- A route of a message with no `HttpBody` keeps its JSON code. On x86-64, the counts of its calls
  moved by -0.04% to +0.08% with the raw body.
- **colibri v0.26.6 reads the head of an h11 request with fewer instructions.** It finds each
  line end at its LF (colibri's design §8 step 104). In the server of the transcoding benchmark,
  a call took 3.8% to 5.8% fewer user-space instructions under callgrind on arm64.

### Benchmarks

- `bench/call_main.zig` runs the transcoding benchmark's get, list and create calls in memory,
  through the routes of its server, and `tools/perf_check.sh` counts each one.
- The transcoding report gives each server's user and system CPU time a call
  ([docs/benchmarks.md](docs/benchmarks.md#http-transcoding)).

## v0.11.1 (2026-12-07)

connect-zig v0.11.1 changes only the benchmarks and their charts. The library is the same as
v0.11.0's, on colibri v0.26.5 and stdx v0.6.1, so a program builds with no change to its code.

```bash
zig fetch --save git+https://github.com/c4milo/connect-zig#v0.11.1
```

### Benchmarks

- **The benchmark of HTTP transcoding has a sixth server: rest_over_grpc 0.3.2, in Rust.** Its
  build script writes a route from each `google.api.http` rule, and each route calls a tonic
  service in the same process, on hyper
  ([docs/benchmarks.md](docs/benchmarks.md#http-transcoding)).
- In the run of design §8 step 59, rest_over_grpc was the next fastest server in each call.
  connect-zig's peak was 1.15 to 1.16 times its peak on arm64, and 1.09 to 1.12 times on x86-64.
  rest_over_grpc used 10% to 16% more CPU a call, and 4.0 to 5.4 MiB of memory to connect-zig's
  10.5 to 11.3 MiB.
- The probe also sends a list call with `pageSize=1`, and requires one book. No call of the load
  reaches the limit of `page_size`, so before, a server that ignored the limit passed.
- The report no longer flags a rate held above its peak. oha sends its calls in a burst each
  millisecond, and a burst costs a server less CPU a call than h2load's closed loop
  ([decision 58](docs/decisions.md) as amended).

### Charts

- Each chart's title ends with its architecture, as "…, on arm64". The v0.10.0 notes showed two
  charts with the same title.
- The transcoding chart gives a ratio under 2 in hundredths, as "1.15×". It also gives a range in
  hundredths when its two ends round to the same tenth.
- The charts' gold is new, and passes the palette's validator in light and dark mode.

## v0.11.0 (2026-12-06)

connect-zig v0.11.0 calls v0.10.0's feature HTTP transcoding, in its API and in its docs
([decision 57](docs/decisions.md) as amended). Each answer on the wire stays the same. A program
that names a public name of the feature needs the new name, and its generated code needs v0.11.0's
plugin. It builds on the same colibri v0.26.5 and stdx v0.6.1 as v0.10.1.

```bash
zig fetch --save git+https://github.com/c4milo/connect-zig#v0.11.0
```

### Changed

- **Breaking: each public name of HTTP transcoding takes `http`.** Rename each one in your
  program:

  | v0.10 | v0.11 |
  | --- | --- |
  | `connect.Protocol.rest` | `connect.Protocol.http` |
  | `protobuf.Format.rest`, and its option `.rest` | `protobuf.Format.http`, and its option `.http` |
  | `protobuf.RestEncodeError` | `protobuf.HttpEncodeError` |
  | `protobuf.constants.limits.rest_fields_max` | `protobuf.constants.limits.http_fields_max` |
  | `connect.rest` | `connect.http` |
  | `connect.server.accept_rest` | `connect.server.accept_http` |
  | `connect.server.RestRequest` | `connect.server.HttpRequest` |
  | `next_rest` of `connect.server.Messages` | `next_http` |
  | `prepare_rest` and `write_direct_rest` of `connect.server.Reply` | `prepare_http` and `write_direct_http` |
  | `connect_colibri.rest` | `connect_colibri.http` |
  | `connect_colibri.constants.rest_path_bytes` | `connect_colibri.constants.http_path_bytes` |
  | `connect_colibri.constants.rest_eval_branches_per_method` | `connect_colibri.constants.http_eval_branches_per_method` |

- **Breaking: generate your code again.** The generated `Routes` names `transport.http`, so code
  that v0.10's plugin wrote does not compile against v0.11.0.
- `ctx.protocol()` gives `.http` for a transcoded call. Each protocol runs over HTTP, but `.http`
  names a call through a `google.api.http` rule alone.
- The example is [examples/transcoding](examples/transcoding), and
  [docs/transcoding.md](docs/transcoding.md) lists the test of each form of a rule. The checks
  of `tools/ci.sh` are `transcoding-differential`, `transcoding-showcase`, and
  `transcoding-bench`, and the benchmark's chart is `transcoding-vs-others`. So the comparison
  with v0.10.1 gives each value of that chart as new.

## v0.10.1 (2026-12-06)

connect-zig v0.10.1 moves to colibri v0.26.5 and stdx v0.6.1. connect-zig's API does not change,
so a program builds with no change to its code.

```bash
zig fetch --save git+https://github.com/c4milo/connect-zig#v0.10.1
```

A program links one stdx and one chapulin. So if your `build.zig.zon` also names colibri or stdx,
pin [colibri v0.26.5](https://github.com/c4milo/colibri/releases/tag/v0.26.5) and
[stdx v0.6.1](https://github.com/c4milo/stdx/releases/tag/v0.6.1), the versions connect-zig pins.

### Fixed

- **AES-GCM on an Arm Neoverse-V3.** A virtual machine can hide the CPU feature FEAT_DIT from a
  program, as GitHub's arm64 runners do. stdx v0.6.0 knew that a Neoverse-N2 has it, but not a
  Neoverse-V3. So on such a V3, a TLS session held TLS_CHACHA20_POLY1305_SHA256 alone, and a peer
  that offered AES-GCM alone got `handshake_failure`. stdx v0.6.1 knows both cores.

### Faster client calls

colibri v0.26.3 and v0.26.4 make each call of connect-zig's client cheaper:

- A connection's work at each event now grows with the requests it holds, not with the requests
  it can hold. Before, a connection of 100 slots read about 800 slots at each event.
- A `receive` that finds nothing lets the next `receive` skip the pool's connections, until the
  pool changes.
- An h11 response's Content-Length is read once. A ReleaseSafe build no longer fills the array of
  a request head's lines before each request.

colibri's `client.ConnectionPool(.{})` is 32 bytes larger. The notes of colibri
[v0.26.3](https://github.com/c4milo/colibri/releases/tag/v0.26.3),
[v0.26.4](https://github.com/c4milo/colibri/releases/tag/v0.26.4), and
[v0.26.5](https://github.com/c4milo/colibri/releases/tag/v0.26.5) give the counts.

## v0.10.0 (2026-12-06)

connect-zig v0.10.0 serves REST from a service's `google.api.http` rules. It builds on the same
colibri v0.26.2 and stdx v0.6.0 as v0.9.2. Two enums gain a member, so a program with an
exhaustive `switch` on one of them needs a new case.

### Added

- **REST from the same schema.** A method with a `google.api.http` rule also answers plain HTTP
  with JSON, as gRPC transcoding states it ([decision 57](docs/decisions.md)). The plugin writes
  each rule on `connect.Method.http`, and the generated `Routes` lists a route for each rule. So
  a service with rules serves REST with no change to its program, behind the same interceptors.
  - A rule gives an HTTP method, a path template with variables, `body`, `response_body`, and
    `additional_bindings`. A field that the path and the body do not hold comes from the query.
  - An error is a `google.rpc.Status` in JSON, under the HTTP status of its code.
  - A path that a rule takes under another HTTP method gets 405, with those methods in `Allow`.
  - `ctx.protocol()` gives `.rest` for such a call, so a handler and an interceptor can tell.
  - [examples/transcoding](examples/transcoding) serves a library of books, and calls each kind of
    rule.
- `connect_colibri.rest` returns the REST routes of a service's methods, for a program that
  lists its routes by hand.
- `connect.rest` parses a path template (`Template`) and reads a query into fields
  (`read_query`). `connect.server.accept_rest` reads a REST request's head, `next_rest` of
  `connect.server.Messages` reads its message, and `prepare_rest` and `write_direct_rest` of
  `connect.server.Reply` write its reply. A program that serves REST on another HTTP library
  uses them.
- `protobuf.Format.rest`: a decode reads a JSON body together with the fields that a path and a
  query name, each a `protobuf.FieldText`. An encode writes a message, or one field of it.
- `tools/transcoding_differential_check.sh` sends the example's requests to connect-zig and to
  [vanguard-go](https://github.com/connectrpc/vanguard-go), connectrpc's transcoder. It requires
  the same status and the same JSON. A list names each request whose answers differ on purpose,
  with its reason.
- `tools/transcoding_showcase_check.sh` calls the `Compliance` service of
  [gapic-showcase](https://github.com/googleapis/gapic-showcase) on connect-zig with Google's
  generated Go REST client. It runs the 53 calls of Google's compliance suite over h11, h2, and
  h3. 51 pass, and a list gives the reason of the other 2.
- `tools/fuzz_check.sh` fuzzes REST too: a path template and a query in `connect`, a message
  written as a body and as a query in `protobuf`, and requests to the REST routes in
  `connect_colibri`.
- [docs/transcoding.md](docs/transcoding.md) lists each form that a `google.api.http` rule can take,
  what connect-zig does with it, and its tests. `tools/citations_check.sh` requires each of those
  tests to exist.
- `tools/transcoding_bench_check.sh` loads connect-zig's REST routes beside four other transcoders,
  each on one core, over HTTP/1.1 in cleartext: vanguard-go, grpc-gateway, ASP.NET Core, and
  Envoy. Each server answers the same three calls, and the check requires the same message from
  each. It gives each server's peak in its steady state, and the highest rate that it holds with
  p99 at 100 ms or less. It flags a result that breaks a rule of its method. CI runs it on each
  tag, and the README and `docs/benchmarks.md` show its chart of each server's peak, with a dot
  for each round.

### Changed

- **Breaking:** `connect.Protocol` and `protobuf.Format` each gain the member `rest`. An
  exhaustive `switch` on one of them needs a new case.
- A schema that already holds `google.api.http` rules gets REST routes when its code is
  generated again. A program that passes a transport of its own to a generated `Routes` then
  needs a `rest` function on it.

### Not in REST yet

- connect-zig's client calls a method over Connect, gRPC, or gRPC-Web only. It cannot call a
  method over REST yet. Any HTTP client can call a connect-zig server's REST routes.
- A stream method's rule gets no route, and `google.api.HttpBody` is a message like any other.
- A path with `%2F` in a segment matches no route, and a last `**` takes one segment or more.
  colibri's router sets both limits.
- A request names no timeout.

## v0.9.2 (2026-12-04)

connect-zig v0.9.2 moves to colibri v0.26.2 and stdx v0.6.0. connect-zig's API does not change, so
a program builds with no change to its code.

```bash
zig fetch --save git+https://github.com/c4milo/connect-zig#v0.9.2
```

A program links one stdx and one chapulin. So if your `build.zig.zon` also names colibri or stdx,
pin [colibri v0.26.2](https://github.com/c4milo/colibri/releases/tag/v0.26.2) and
[stdx v0.6.0](https://github.com/c4milo/stdx/releases/tag/v0.6.0), the versions connect-zig pins.

### Faster routed calls

colibri's router now matches a path on a radix tree of bytes. Before, it searched a tree of path
segments. A small unary call takes about 5% fewer instructions. connect-zig's benchmark counts
them under callgrind on x86-64 Linux:

| Call | v0.9.1 | v0.9.2 | Change |
| --- | ---: | ---: | ---: |
| Small Connect call | 4,214 | 3,992 | −5.3% |
| Small Connect call, 256 routes | 4,464 | 4,228 | −5.3% |
| Small gRPC call | 4,722 | 4,500 | −4.7% |
| Medium Connect call | 28,285 | 28,113 | −0.6% |

A binary decode takes 0.1% to 0.9% more instructions. The cost is in stdx's UTF-8 check, which
runs on each string field.

### Other changes from colibri and stdx

- A colibri client or server with no QUIC is about 1 MB smaller. It no longer holds buffers for
  UDP sockets that it never opens.
- TLS over TCP decrypts and encrypts each record in place, with no copy. This comes from chapulin
  0.12.0, through stdx.
- A TLS write keeps space for a KeyUpdate message only when it sends one. Before, some writes kept
  space that they did not use.
- On the server, an h3 connection takes about 3% fewer instructions. colibri now changes a
  connection's deadline in place in its heap.
- colibri's client can hold up to 100 requests on one connection, with `connection_requests` in
  `colibri.ClientCapacity` or `client.Config`. The default stays 16.

If your program calls the TLS sessions of `stdx.crypto` itself, read
[stdx 0.5.0's notes](https://github.com/c4milo/stdx/releases/tag/v0.5.0): their calls changed.
The notes of colibri
[v0.25.2](https://github.com/c4milo/colibri/releases/tag/v0.25.2),
[v0.26.0](https://github.com/c4milo/colibri/releases/tag/v0.26.0),
[v0.26.1](https://github.com/c4milo/colibri/releases/tag/v0.26.1), and
[v0.26.2](https://github.com/c4milo/colibri/releases/tag/v0.26.2) give the details of each change.

### Tests

The fuzz tests take their seed writer from stdx, `stdx.testing.fuzz_input`, in place of a copy of
their own ([decision 54](docs/decisions.md) as amended). A fuzz property reads its input through
`std.testing.Smith`, which reads the first four bytes of a slice as its length. So a seed of plain
text lost its first four bytes, and no test failed. The writer puts the length in front of each
seed. [stdx 0.6.0's notes](https://github.com/c4milo/stdx/releases/tag/v0.6.0) explain the fault.
This changes no code that your program runs.

## v0.9.1 (2026-12-02)

It builds on colibri v0.25.1, at d7de0bf0, and on stdx at 7d058e4a, the commit that colibri pins,
with chapulin v0.11.0's TLS sessions, and Rotor at 02004e53. No public name changes.

### Fixed

- A client that accepts zstd no longer stops on a crafted response. It runs on stdx at 7d058e4,
  whose Zstandard decoder refused no match past its window when a call ended in a sequence's
  literals, and stopped on an assertion. connect-zig builds on colibri v0.25.1, which pins that
  stdx.

## v0.9.0 (2026-12-01)

It builds on colibri v0.25.0, at 627c527d, and on stdx at 6f2526ec, the commit that colibri pins,
with chapulin v0.11.0's TLS sessions, and Rotor at 02004e53.

### Added

- CI fuzzes the code the plugin generates. A message of every shape keeps its values through a
  binary and a JSON round trip, and a message with protovalidate rules gets the same verdict
  before and after a binary round trip ([decision 54](docs/decisions.md) as amended).
- CI fuzzes `connect_colibri`. A route answers any request, in any protocol and in any pieces,
  in a response that connect-zig's client reads with the outcome its handler gave, and keeps
  nothing for the next request. A client call reads any response as its messages and one
  outcome, whole or in pieces ([decision 54](docs/decisions.md) as amended).

### Changed

- connect-zig checks UTF-8 with stdx's `utf8` module, and not with `std.unicode`: a protobuf
  string, CEL's `size()` and `string(bytes)`, `bytes.pattern`, `format`'s `%s`, and a URI's
  decoded octets.
- **Breaking:** `protobuf.constants.limits.utf8_vector_len_min` and
  `protovalidate.constants.utf8_sequence_len_max` are removed. stdx's
  `utf8.constants.short_len_max` holds the length below which a string is checked without
  vectors.
- A unary method and a server stream open no wide h2 window for their request, which the route
  keeps whole: a client can send no more than the router's `request_body_bytes` before its
  answer. A client stream's window still opens to every byte, once the route reads a note
  (colibri decision 184).
- Validating a message with CEL rules over strings takes up to 15% fewer instructions.

### Fixed

- protovalidate's CEL reads `[,]` and `{,}` as an empty list and an empty map, as the language
  definition and cel-go do ([decision 56](docs/decisions.md)).
- protovalidate's CEL refuses a `\u` or `\U` escape of a surrogate or of a code point past
  U+10FFFF, and an escape whose digits hold a sign or a "_", such as `\x+1`, as the language
  definition and cel-go do. A rule with one compiled before.
- Each fuzz property's seeds run as written. The fuzzer read the first four octets of each seed
  of plain text as a length, so a property got the seed without them, or empty when the seed held
  four octets or fewer, and `zig build test` ran no seed as written. A lint rule, `fuzz-seeds`,
  refuses such a seed ([decision 54](docs/decisions.md) as amended).

## v0.8.0 (2026-12-01)

It builds on colibri v0.24.0, at 012a59c3, and on stdx v0.4.0, at fdfbb709, the commit that
colibri pins, and Rotor at af06860.

### Added

- CI fuzzes each parser of network input on each push, and for longer on each tag
  ([decision 54](docs/decisions.md)): binary and JSON messages, the three protocols' headers,
  envelopes, and bodies, bearer tokens, and CEL's conversions.
- Each Zig block of the README, the guide, and the examples' READMEs is an excerpt of code that a
  build runs, and the check `doc-snippets` holds them to it ([decision 55](docs/decisions.md)).
- [examples/validate](examples/validate) checks a message with `protovalidate.validate` before
  its calls, as a client may. [examples/std_http](examples/std_http) and the harness show a
  terminal session, as every other example does.

### Changed

- **Breaking.** colibri v0.23.0 renamed three fields of the options a program passes
  `server.Router` (colibri decision 163 as amended). A program that serves calls declares its
  router with them, as the README does, so it renames them. A client changes nothing, and no size
  changes:
  - `.response_bytes` is `.response_buffer_bytes`.
  - `.body_bytes` is `.request_body_bytes`.
  - `.header_bytes` is `.request_header_bytes`.
- Through colibri v0.24.0, an h2 stream's receive window grows from a measured round trip (colibri
  decision 179). A request body or a client stream no longer moves at 64 KiB a round trip.
- **Breaking.** `protobuf.Decoder` holds one call, `decode`, and `protobuf.Encoder` one, `encode`,
  for binary and JSON ([decision 53](docs/decisions.md)). Each takes its options at the call
  site, in a struct literal that names every option of its format, and the compiler checks them:
  - `decode(T, bytes)` is
    `decode(T, bytes, .{ .format = .binary, .storage = null, .storage_usage = null })`.
  - `decode_into(T, bytes, storage)` is `.storage = storage`, and `decode_into_use` also sets
    `.storage_usage = &usage`, a `protobuf.StorageUsage`.
  - `decode_json(T, text, binary, tokens)` is `decode(T, text, .{ .format = .json, .json = .{
    .binary = binary, .tokens = tokens }, .storage = null, .storage_usage = null, .any_types =
    &.{} })`, and `decode_json_with(..., Types)` sets `.any_types = Types`.
  - `protobuf.encode(T, &message, buffer)` is `encoder.encode(T, &message, buffer, .{ .format =
    .binary })`, and `encode_json` is `.{ .format = .json, .any_types = &.{} }`.
  - `merge` is gone.
- **Breaking.** `protobuf.StorageUse` is now `protobuf.StorageUsage`, the name of the option that
  takes it.
- A JSON decode with `.storage` reads the message's lists into it, as a binary decode does, and
  connect's codec does so for a JSON request when the route holds storage.

### Fixed

- A decoded message whose closed enum list held an empty packed record failed to encode, with
  `error.Truncated`. It now encodes, and the empty record goes back out as nothing.
- A `grpc-message` escape and a GET query's escape took a sign, as in `%+1`, and `grpc-status`
  took a sign or an underscore, as in `+5` and `1_0`. An escape now takes two hex digits, and
  `grpc-status` digits alone, as the gRPC and WHATWG URL documents write them.
- A gRPC-Web trailers frame took a line whose name is no token, or whose value holds a line
  feed. The reader refuses it as malformed, as the writer refuses to write it.
- An `Accept-Encoding` weight took `inf`, `1e0`, and `0x1p0`, and a `q=` inside another
  parameter. A weight is now RFC 9110's qvalue alone, and anything else refuses its coding.
- A JSON Duration took `1_0s` as ten seconds. Its seconds now take digits alone.
- protovalidate's `ip` and `ip_prefix` rules, and CEL's `isIp` and `isIpPrefix`, took a sign or
  an underscore in an IPv6 group or a prefix length, as in `::+1` and `::1/+8`. They refuse it.
- CEL's `int` of `"1_0"` gave 10, and `uint` of `"+5"` or `"-0"` gave a number, where cel-go
  refuses each. They now fail as cel-go's do, so a rule gives protovalidate-go's verdict.

## v0.7.0 (2026-11-26)

It builds on colibri v0.22.0, at 3ac8c7bc, and on stdx v0.4.0, at fdfbb709, the commit that
colibri pins, and Rotor at af06860.

### Changed

- **Breaking.** A TLS client takes the program's one `stdx.crypto.Context`, of its CPU features
  and a secure random source (colibri decision 175). Add stdx to your `build.zig.zon` at the
  commit and hash connect-zig pins, ask it for `.target`, `.release` and `.crypto = true`, and
  replace `.cpu = cpu` with `.crypto = stdx.crypto.init(cpu_features, secure.random())`, as
  [examples/quickstart](examples/quickstart) does ([decision 34](docs/decisions.md)). `tls.Cpu`
  is gone.
- **Breaking.** `colibri.Server` takes no `.cpu`. It makes its context of `engine.cpu_features`
  and the system's entropy, or takes yours in `.crypto`.
- **Breaking.** A program that drives colibri's pool or engine itself passes no random source:
  `start_tcp`, `start_quic` and `Engine.init` draw from the context in `tls`.
- [examples/validate](examples/validate) states a `pattern` for each tag, and the full-stack
  check's span rules state one for each attribute key, so its validation numbers include a
  regular expression.

## v0.6.0 (2026-11-26)

It builds on colibri v0.21.0, at 2ab43623, and on stdx at 5de7d89f and Rotor at af06860, the
commits that colibri pins. stdx brings chapulin at f29c066a.

### Changed

- **Breaking.** connect-zig names chapulin no more. colibri takes chapulin through stdx, as
  `stdx.crypto` (colibri decision 174), and `oidc` checks signatures with `stdx.crypto.jws`. A
  program that names stdx beside connect-zig asks it for `.target`, `.release` and `.crypto =
  true`, or Zig builds a second stdx ([decision 34](docs/decisions.md)). With `.colibri = false`,
  stdx fetches and links no chapulin, as before.

- **Breaking.** A program no longer defines chapulin's assertion hook: chapulin's module
  defines `ch_assert_fail` itself (colibri decision 172), and stdx's root keeps it. Delete your `export fn
  ch_assert_fail`, or the link fails with a second definition. A program that reports a failed
  chapulin assertion its own way declares `pub fn chapulinAssertFail(condition: [*:0]const u8,
  file: [*:0]const u8, line: c_int) noreturn` in its root file.
- Several servers on `colibri.Server` share one port over TLS, h3 included: each server's UDP
  socket now binds with SO_REUSEPORT, as its TCP listener does (colibri decision 173).

## v0.5.0 (2026-11-25)

It builds on colibri v0.20.0, at c1aceb5, and on stdx at b643d58, the commit that colibri
pins. `protovalidate` takes `regex` from the same stdx: the second pin, `stdx_regex`, is gone.
stdx's package now exports one module, `stdx`, and connect-zig and colibri both build on that
one module. colibri's `Engine.receive` writes into a `server.ReceiveResult` the program keeps,
and `Router.handle` takes `*const server.Event`: a program that drives the engine itself, as
`examples/std_io` does, changes those calls (colibri design §8 step 58b).

### Added

- A server and a client code, read, and write each message with the CPU features the program
  detects once, as it starts, with `platform.CpuFeatures.detect()`. A program built for a
  generic CPU computes gzip's CRC-32 with the carry-less multiply where the CPU has one, in
  place of a table ([decision 10](docs/decisions.md)).

### Changed

- **Breaking.** A program imports one module, `connect_zig`, which names the library's
  modules, `colibri`, and `CpuFeatures` as its fields: `@import("connect_zig").connect`
  ([decision 52](docs/decisions.md)). The package exports no other module. Replace each
  `module.addImport(name, connect_zig.module(name))` with one
  `module.addImport("connect_zig", connect_zig.module("connect_zig"))`, give each generated file
  the same import, and remove stdx from your `build.zig.zon`. Run `buf generate` again: the
  generated code imports `connect_zig`.

- **Breaking.** colibri's package exports one module, `colibri`, which names each of its others
  (colibri decision 170). A program reads them through it: `@import("connect_zig").colibri.server`.
  `connect_zig` names no `server`, `client`, `http` or `tls` of its own.

- A program that codes messages, or runs the protocol on an HTTP library of its own, passes
  `.colibri = false` and links no chapulin. `examples/std_http` serves ELIZA so on
  `std.http.Server`, over Connect and gRPC-Web.

- **Breaking.** stdx moved its type of CPU features from `codec.Features` to
  `platform.CpuFeatures`. `protovalidate.Options.cpu_features` and an `App`'s `cpu_features` take
  the new type, which `connect_zig` names as `CpuFeatures` ([decision 47](docs/decisions.md)).

- **Breaking.** `connect` and `oidc` read and write JSON and base64 with the program's CPU
  features, never the build target's ([decisions 10 and 34](docs/decisions.md)):
  - `connect.error_json.encode`, `connect.end_stream.encode`, `connect.trailers.write`,
    `connect.get.write_query` and `connect.get.message_octets` take a last argument
    `cpu_features`.
  - `connect.error_json.Storage`, `connect.end_stream.Storage` and `connect.trailers.Storage`
    take a field `cpu_features`, with no default.
  - A route reads the features from a field `cpu_features: platform.CpuFeatures` of your
    `App`, which `protovalidate.Interceptor` reads too. An `App` without it stops the build.
    Name stdx in your `build.zig.zon`, for the type, and set the field once:
    `state.app = .{ .cpu_features = .detect() }`.
  - `connect.server.Options` takes a field `cpu_features`, with no default. `accept` copies it
    into `Accepted`, which the call's `Messages` and `Reply` read, and into `Refused`, which
    `refusal_reply` reads.
  - `connect.compression.compress` and `decompress` take `cpu_features` as their last argument.
    `connect.Encoders` and `connect.Decoders` hold codecs alone.
  - `oidc.VerifierOptions` takes a field `cpu_features`, with no default. `Claims` takes the
    verifier's when `verify` fills it, for `string`, `integer` and `holds`.

- **Breaking.** A program's calls share one `connect.Client`, which holds its CPU features and
  its codecs ([decision 51](docs/decisions.md)). Make it once, as your program starts:
  `const client: connect.Client = .{ .cpu_features = .detect() };`, with `.encoders` and
  `.decoders` for the codings your calls speak.
  - `connect_colibri.ClientCall.init` and `init_stream` take the client as their first
    argument: `try say.init(&client, {}, &.{ .protocol = .grpc }, &messages, &buffers)`.
  - The client's `request`, `write_message`, and `response` replace
    `connect.client.request`, `connect.client.write_message`, and
    `connect.client.Response.init`.
  - `connect.client.Options` holds what differs from call to call. Its fields `encoders` and
    `decoders` moved to the `Client`. Each field left has a default, so `&.{}` is a call with
    the defaults.

- **Breaking.** colibri's `server.Config` and `client.Config` take a field `cpu_features`, with
  no default (colibri decision 169). A program on `colibri.Server` states it in `.engine`, and
  one that holds a pool states it in the pool's configuration, or the build stops. Give each the
  value your program detected once:
  `.engine = .{ .tls_buffer = &state.tls_buffer, .cpu_features = state.app.cpu_features }` and
  `.pool = .{ .authority = name, .cpu_features = state.client.cpu_features }`. No name of
  connect-zig changes ([decision 51](docs/decisions.md)).

- **Breaking.** `protobuf` decodes and writes JSON through a `Decoder` and an `Encoder`, each made
  once with `init(cpu_features)`, the features the program detects as it starts
  ([decision 50](docs/decisions.md)). `decode`, `decode_into`, `decode_into_use`, `merge`,
  `decode_json` and `decode_json_with` are methods of `protobuf.Decoder`, and `encode_json` and
  `encode_json_with` of `protobuf.Encoder`. Binary `encode` and `encoded_len` stay as they were.
  `connect.status.decode` takes `cpu_features` as its last argument.

- **Faster.** A repeated field's iterator and `Lazy.get` no longer check a string for UTF-8 a
  second time: the decode checked it. A JSON decode of the benchmark's strings takes 17% fewer
  instructions.

- **Memory.** The guide and every example take the program's `State` from `rawAlloc`, not from
  `create`. In Debug and ReleaseSafe, `create` writes the undefined pattern over all of it, so
  each page is in memory from the start. The OTLP sink of the benchmarks took 318 MiB before its
  first connection, and now takes 6 MiB. Take yours from `rawAlloc` too
  ([decision 48](docs/decisions.md)).

## v0.4.0 (2026-11-23)

It builds on colibri v0.19.2 and on stdx v0.1.2, the tag colibri pins, with Zig 0.16.0.
`protovalidate` takes `regex` from stdx at 44615ef, as v0.3.0 did. No change below breaks a program
that builds on v0.3.0: each adds a name, or a field with a default.

### Added

- `protovalidate` reads a CEL list or map literal of two element types, such as `[1, 'a']` and
  `{'k': 1, 2: 'v'}`, as cel-go does: its size, `in`, `==`, `type`, `%s` of `format`, an index
  your build knows, and `all`, `exists`, and `exists_one`. An index your build does not know,
  and `filter` and `map` of such a literal, stop your build, because their result has no one
  type. cel-spec's conformance suite passes 1,174 tests, where it passed 1,142.
- Your server can see when a request did not fit the storage its route decodes into. Give your
  context a field `messages_past_storage: u64`, and each route adds one to it for each binary
  request message whose lists did not all fit. Such a list is parsed again by each read of it,
  `protovalidate.Interceptor` among them, so raise the route's `storage_bytes` when the count
  grows. `protobuf.decode_into_use` gives the same answer, and the octets the decode filled, to
  a program that decodes by itself.
- A route's `reply_bytes` sets the longest reply message it writes. Each call holds two buffers
  for its reply, which took `message_bytes` each and take `reply_bytes` when it is set. The
  OTLP sink of the benchmarks sets it to 4 KiB, and each of its calls holds 1.83 MiB in place of
  2.32 MiB.
- [docs/benchmarks.md](docs/benchmarks.md) loads OTLP receivers on connect-zig, connect-go, and
  connect-rust with protovalidate, and with exports in gzip, zstd, and brotli. Over TLS on an
  arm64 core, connect-zig keeps 86% of its spans a second with validation: 2.5 times
  connect-rust's with protovalidate-buffa, and 11.2 times connect-go's with protovalidate-go.
  gzip and zstd exports cost connect-zig 7% and 8% less CPU a span than uncompressed ones over
  TLS, since they save more TLS and HTTP/2 work than its decoders spend.

### Changed

- **Memory.** A route's decode storage defaults to 4 times its `message_bytes`, where it was
  equal to it: 256 KiB a call at the default 64 KiB messages. A decoded message takes more room
  than its octets, an OTLP trace export about 3.6 times, and with the old default a validating
  OTLP server spent 0.96 µs a span decoding lists twice, where with room it spends 0.16 µs. Set
  `storage_bytes` to keep the old size.
- **Memory.** The guide and every example start a router with colibri v0.19.2's `Router.init`.
  A router set to `.{}` copies its whole default value, which the program's image then holds:
  155 MB in the OTLP sink of the benchmarks. Start yours with `init` too.
- `protovalidate`'s `all` and `exists` over a map field search the map for a repeated key only
  when a key's result would end the macro or fail it. The valid `Rules` message of the
  validation benchmark takes 580 instructions, where it took 722.
- `protovalidate` validates the valid `Rules` message in 43.6 ns on an x86-64 machine, where it
  took 68.7. Each element of a macro read its expression's result back from memory in a way
  that x86-64 waits on, and it reads it from registers now.

### Fixed

- A server over h11 no longer closes a new connection with no response. colibri v0.19.1 waits for
  a staged close's shutdown to complete before it closes the socket. A shutdown still in flight
  could end the write side of the next connection that took the same descriptor, and that
  connection's client read "unexpected EOF". connectrpc's conformance suite read it in about one
  run of three.

## v0.3.0 (2026-11-22)

It builds on colibri v0.19.0 and on stdx v0.1.2, the tag colibri pins, with Zig 0.16.0.
`protovalidate` takes `regex` from stdx at 44615ef, a commit of stdx's main whose CI passed.
Four changes to the API are marked below.

### Added

- `protovalidate`, a module that checks a message against the
  [protovalidate](https://github.com/bufbuild/protovalidate) v1.2.2 rules of its schema
  (decision 47). The plugin writes each message's `(buf.validate.message)`,
  `(buf.validate.oneof)`, and `(buf.validate.field)` options as a table, `pub const
  protovalidate`, beside its descriptor. `protovalidate.validate` reads the table at compile
  time, so no rule is parsed at run time, and writes each violation into a `Report` over storage
  the program passes. It checks `required`, `ignore`, oneofs, and every standard rule: numbers,
  bool, enum, string with each well-known form, bytes, repeated fields, maps, Any, Duration,
  Timestamp, and FieldMask.
- The package exports `protovalidate`, and the generated code of validate.proto and of
  descriptor.proto as `buf_validate_validate` and `google_protobuf_descriptor`.
- A message with no rule, in itself or in a message it holds, keeps the code it had.
- A server interceptor may declare `on_message(app, ctx, T, message)`. A route calls it with
  each request message once it is decoded, before the handler takes it: a unary call's one
  message, and each message of a stream, for a function handler and for a type handler. An
  error it returns ends the call. A route whose interceptors declare none makes no call for a
  message.
- `protovalidate.Interceptor(connect, Values, options)` validates each request message in that
  hook. A message that breaks a rule ends its call with `invalid_argument`, a message that
  names the first violation, and a `buf.validate.Violations` detail. The route table's
  `.Values` holds a `protovalidate.InterceptorRoom(connect, options)` in a field
  `protovalidate`. The example project `validate` serves a service behind it.
- `RequestStream(T).next` gives no message after its stream failed.
- `protovalidate` compiles a schema's CEL rules, `cel` and `cel_expression`, at comptime, from
  the text the table holds (decision 47 as amended). An expression unfolds into plain code: no
  interpreter runs, and the plugin writes no function. It reads CEL's operators, conditionals,
  field selection, `has`, and `dyn`. It reads lists and maps, with `in`, `size`, an index, and
  the macros `all`, `exists`, and `exists_one`. It also reads the conversions, the string
  functions, and protovalidate's own functions. A problem of an expression stops the build.
- `protovalidate.Error` gains `Unevaluable`, for an expression that fails as it runs, such as
  by a division by zero.
- The plugin reads the predefined rules of an extension from its request: an extension of a
  rule message whose declaration states CEL rules in `(buf.validate.predefined)`. It writes
  each one's value and rules into the table of the message that sets it, and `protovalidate`
  compiles them as it compiles a schema's own. A value is a scalar, a wrapper, or a list of
  them.
- A CEL string of three quotes, `'''...'''`, which holds line ends, and a comma after the last
  element of a list literal, as the CEL language definition states them.
- A Lean model of the CEL syntax in `spec/lean/`, and `zig build lean`, which requires the
  vectors a unit test replays to be what the model gives. `tools/lean_check.sh` runs it, and
  is the check `lean` of `tools/ci.sh`.
- CEL's `type(x)`, compared with a type's name such as `int`, `list`, `null_type`, or a
  message's full name.
- CEL's timestamps and durations: `timestamp(string)` and `duration(string)` of any text,
  arithmetic between them, the `get` functions such as `getFullYear` and `getHours('+05:30')`,
  and `string` of each. A zone is `UTC` or a fixed offset; a zone's name stops the build.
- CEL's `+` of two strings, two bytes values, or two lists, and `string` of an int, a uint, a
  double, or a bool, so a rule's message may be `'too long: ' + string(size(this))`. A string is
  written into the report's storage, as `format` writes, and a list is joined as it is read.
- CEL reads a map's string key as a field: `this.labels.env` is `this.labels['env']`, and
  `has(this.labels.env)` tells whether the map holds the key.
- CEL's `filter(x, p)`, `map(x, t)`, and `map(x, p, t)` on any list or map, such as
  `this.items.filter(i, i.price > 0).size() > 0`. The list they give is computed as it is read,
  so it needs no memory. Before, only `map` of a list literal compiled.
- CEL's `==` and `!=` of two lists: equal when they have one length and the elements at each
  place are equal, such as `this.tags == ['a', 'b']`. `in` finds a list in a list of lists.
- CEL's empty list literal, `[]`, which is a list of any element type: `this.tags != []`,
  `[] + this.tags`, and `[].all(x, x > 0)` compile.
- CEL's map literals, `{'a': 1, 'b': 2}`, whose keys are ints, uints, bools, or strings of one
  type, and whose values are of one type; `{}` is a map of any. An index, `in`, `size`, `has`,
  a key read as a field, and each macro read one. Two equal keys fail the run. `==` and `!=`
  compare two maps, a map field's included: `this.labels == {'env': 'prod'}`.
- The plugin raises the compiler's branch quota in the table of a message with more than 500
  list and message rules, so a message of a thousand fields with rules compiles.
- `docs/specs/cel/langdef.md`, the CEL language definition as cel-spec published it at
  v0.25.3, with its checksum. `tools/citations_check.sh`, the check `citations`, requires each
  citation of it in the code to name one of its sections.
- `tools/validate_compare_check.sh`, the check `validate-compare`: connect-zig's
  `protovalidate`, protovalidate-go, protovalidate-es on Node.js, protovalidate-buffa, and
  prost-protovalidate on one schema, each message's verdict required to match.
  `tools/validate_chart.py` draws `docs/images/validate-vs-go.svg` from its output.
- `tools/lean_check.sh [seed...]` also compares the Lean model with the Zig grammar on
  expressions that the model draws from a seed, a new seed on each run.
- `tools/cel_differential_check.sh`, the check `cel-differential` of `tools/ci.sh`: random
  CEL rules over random messages, with this library's verdicts held to those of
  protovalidate-go v1.4.1, which runs cel-go.
- `tools/cel_conformance_check.sh`, the check `cel-conformance` of `tools/ci.sh`: cel-spec's
  conformance suite at v0.25.3, over the code a rule's expression compiles into. 1,142 tests
  pass, and `tools/cel_conformance/known.txt` gives the reason for each of the 645 that differ.
- `tools/compile_time_check.sh`, the check `compile-time`: the build of a schema of 690 CEL
  rules against the build of the same schema with none, held to `bench/compile_time.txt`.
  Unit tests hold the compiler's reading and typing of an expression to a count of branches,
  and `tools/branch_budget.py` finds a new count.
- `pattern` of a string and of bytes, and CEL's `matches`, on stdx's regular expressions:
  RE2's syntax, in time linear in the text (design §8 step 35). The compiler reads each
  pattern once. The pattern of `matches` is a string literal, and a pattern stdx refuses is a
  problem of the rules. `bytes.pattern` of octets that are not UTF-8 fails with `Unevaluable`.
- connect-zig pins stdx a second time, as `stdx_regex`, at the commit that brought `regex`,
  and takes that module alone from it (decision 47).
- CEL's `format`, `'text %s'.format([values])`, from the CEL strings extension, which
  `docs/specs/cel/strings.md` holds. The text and the list are literals, and the conversions
  `%s`, `%d`, `%x`, and `%X` are read; `%f`, `%e`, `%o`, `%b`, and a precision stop the build. A
  rule's formatted message is written into the report's storage. protovalidate's conformance
  suite passes all of its 2872 cases.
- A formatted message with no room in the report ends `validate` as a full report does:
  `Invalid`, with the report marked truncated.
- Not yet: arithmetic on a timestamp or a duration, and `timestamp(string)`. A message with such
  a rule stops the build, with a message that names the rule.

### Changed

- The README is a quarter of its length. `docs/guide.md` holds the full walkthrough,
  `docs/protovalidate.md` the guide to validation, `docs/testing.md` every check with its
  command, and `docs/benchmarks.md` every chart.
- A rule's regular expression searches with the CPU features your program passes.
  **Changes a program's call.** `protovalidate.Options` takes `.cpu_features`, stdx's
  `codec.Features`, with no default. Name stdx in your `build.zig.zon` at the commit connect-zig
  pins as `stdx_regex`, call `codec.Features.detect()` once as the program starts, and pass the
  value, as in `.{ .cpu_features = cpu_features }`. An `App` behind
  `protovalidate.Interceptor` holds it in a field `cpu_features`, and one with no such field
  stops the build. On a CPU with AVX2, a search reads 32 octets a step. A validation costs about
  1% more instructions, the features carried and compared.
- connect-zig builds on colibri v0.19.0. **Changes a program's setup.** A program that serves TLS
  on `colibri.Server` passes room for its TLS sessions: a field
  `tls_buffer: [server.Config.tls_buffer_len(n)]u8`, where `n` is the TCP connections over TLS
  it holds at once, and `.engine = .{ .tls_buffer = &state.tls_buffer }` in `init`'s
  configuration (colibri decision 167). With an identity and no buffer, `init` asserts. A
  cleartext server passes nothing. The README's server code shows the form.
- On colibri v0.19.0, a TCP connection holds about 151 KB, where it held about 531 KB, and a TLS
  session takes about 83 KB of the buffer while its connection lasts. In CI's run 185, the OTLP
  sink's peak memory under the full-stack load fell from 483 MiB to 378 MiB. A route search
  compares 8 octets at a time, and the small routed call takes 1.4% fewer instructions.
- An h11 request head longer than 24,582 octets is refused (colibri's step 62).
- A schema's CEL rules compile in a fifth of the time: 2,300 expressions in 20 s of a Debug
  build, where they took 100 s, about 7.5 ms for a rule. The compiler reads each token once,
  keeps one tree and one typing for each expression, and finds a function and a field by its
  name in one step (docs/performance.md, "The compiler's time").
- A CEL expression has the verdict protovalidate-go gives it. **Changes what compiles.** `==`,
  `!=`, and `in` take two values of one type, so `1 == 1u` stops the build, and behind `dyn`
  two values of unlike types are not equal. A conversion of a literal that fails, such as
  `int('x')`, stops the build. One `-` before a number is the number's sign, so
  `-2.5.isInf()` asks -2.5, and `--9223372036854775808` is refused. `uint` takes no double
  below zero, and `int` no double at or below the least int. A duration literal holds an
  int64 of nanoseconds at most, about 292 years, as the definition's "Overflow" states.
- The CEL reader follows the language definition's lexis where it did not. **Changes what
  compiles.** A bytes literal's prefix is `b` then `r`, so `rb'x'` is refused. A hexadecimal
  number starts with `0x` in lower case. A string in single quotes holds no line end. A
  reserved word such as `package` names no variable, and a keyword such as `in` names no
  field. A double past the greatest one is refused. `!-5` reads, since a number's sign is
  part of its literal.
- A table with two entries for one field stops the build.
- CEL's `size` of a repeated field that `decode_into` stored reads no element, and an index of
  one reads only the element at its place. A string form check, such as `email`, `uri`, or
  `hostname`, looks each octet up in a table, and finds a separator eight octets at a time.
  `min_len` and `max_len` count a string's characters only until the count settles the rule.
  docs/performance.md lists what each costs when it is switched off.
- CEL reads a repeated field or a map that `decode_into` stored from its slice, and a stored
  map's lookup stops at the key, from its last entry back.
- A CEL macro over a map whose expression reads the map at the macro's variable, as
  `this.all(k, this[k] > 0)` does, gives the expression each entry's value, so the index
  searches no entry. Such a macro reads each key once, at its last entry. CEL's `size` of a
  short ASCII string counts its octets. The benchmark's valid `Rules` takes 18% fewer
  instructions.
- CEL reads a stored list's element, size, and index inline, and compares two ints or two uints
  directly. The benchmark's valid `Rules` takes 38% fewer instructions again, 722.
- `tools/perf_check.sh` also counts `protovalidate` on the six messages of the validation
  benchmark, `bench-validate --instructions`, against `bench/instructions.txt`.
- `pattern` and CEL's `matches` keep one stdx searcher for each pattern and thread, made ready
  at the first check, so a later check reads the DFA states the earlier ones built. A pattern
  takes about 8 to 14 KiB of thread-local storage a thread. The medium benchmark's checks take
  64% fewer instructions.

### Fixed

- A `pattern` rule or a CEL `matches` with a named group, `(?P<name>re)` or `(?<name>re)`, a
  Unicode property such as `\p{Greek}` or `\pL`, or `(?i)` past ASCII compiles and matches as
  RE2 reads it, from Unicode 17.0.0. Before, stdx refused each and the build stopped. The
  `stdx_regex` pin moved to 44615ef, whose CI passed.
- A message of about 500 fields or more encodes and decodes. Before, the compiler stopped at
  its default branch quota in `encode`, in `decode`, and in the JSON writer.
- A message with more than about 1,000 repeated and map fields compiles. A generated file now
  declares each repeated type once, at the top, as `const RepeatedSpan = proto.Repeated(Span,
  .message);`, and each field uses that name. The field types are the same as before. Before,
  Zig stopped at the branch quota of the struct that held the fields.
- In CEL, a message's duration whose seconds and nanoseconds have unlike signs, as -3s and
  0.5s, compares as their sum, -2.5s, and a timestamp's nanoseconds past a second carry into
  its seconds, as in cel-go. Before, such a value compared by its seconds first.
- In CEL, a conversion of a conversion of a constant that fails, such as `uint(double(-100))`,
  stops the build, as protovalidate-go refuses the rule. Before, only a conversion of a literal
  did, and the rule failed each time it ran.
- In CEL, the least int's remainder by -1 fails, as it fails in cel-go. Before, it gave 0, and
  a rule that read it could pass where protovalidate-go's fails.
- In CEL, a double compares with an int or a uint as cel-go compares them: against the integer
  made a double, so `dyn(9223372036854775807) >= 9223372036854775808.0` is true. Before, the two
  compared exactly.
- In CEL, a side of `&&` or `||` behind `dyn` that holds no bool fails, and the other side
  absorbs the failure: `dyn(1) && false` is false. Before, the whole expression failed.
- In CEL, a list takes a uint and a double with no fraction as its index behind `dyn`, as in
  cel-go: `[7, 8][dyn(1u)]` is 8. Before, the expression failed.
- In CEL's `format`, `%s` writes a timestamp, a duration, and a type, as the strings extension
  says, and `%%` writes one `%`. Before, each stopped the build.
- In CEL, a function that no library declares stops the build behind `dyn` too, as cel-go
  refuses it. Before, `dyn(x).nothing()` compiled and failed each time it ran.
- A macro over a list literal, such as `[1, 2].all(n, n > 0)`, and a signed duration literal,
  such as `duration('-3s')`, compile. Before, each stopped the build with a compiler error.
- A CEL string with a numbered escape, such as `'é'` or `'\x41'`, compiles. Before, the
  build stopped in the escape's own code.
- JSON encode writes a map key once, with its last entry's value, as protobuf's map rule says.
  Before, a map read from binary with a key twice wrote the key twice, which Go's protojson
  refuses. A map of more than 256 entries is written as received. Google's protobuf suite now
  passes 5707 cases, and lists 35 that fail on purpose.

### Checked

- protovalidate's conformance harness v1.2.2 runs against the library, with strict messages
  and strict errors. All 2872 of its cases pass, and `conformance/protovalidate_known_failing.yaml`
  lists none.
- Receivers on connect-go and connect-rust join the full-stack check, each on one core. In CI's
  run 182, one core of connect-zig held 8.2 times connect-go's spans a second over TLS on arm64
  and 5.0 times on x86-64, and 2.8 and 1.9 times connect-rust's.
- The full-stack climb halves the gap after its first failure three times, so each rate is
  known within 1/16 of it. Run 172's ratios came from coarse steps, and could be off by half. In
  CI's run 177, one core of connect-zig held 3.0 times the Collector's spans a second on x86-64
  and 3.4 times on arm64, and 9.5 and 10.4 times Vector's, over TLS. In cleartext it held 2.9
  and 3.5 times Rotel's.
- The conformance server waits 120 s for a connection's first request, past the 90 s that Go's
  client keeps a connection, so a case never reads "unexpected EOF".

## v0.2.0 (2026-11-17)

It builds on colibri v0.18.1 and on stdx v0.1.2, with Zig 0.16.0. Two changes to the API are
marked below.

### Added

- brotli both ways. A program places `connect.BrotliEncoder` in `Encoders.brotli`, and a server
  or a client then writes `br`: stdx's encoder at level 1 with a 128 KiB window, in 519 KiB.
  Before, `br` was read and not written.

### Changed

- CI runs connectrpc's conformance suite v1.0.7, where it ran v1.0.4: the server passes its 3714
  cases, and the client its 10711.
- JSON encode writes a message with no member, `{}`, in one stdx call: tree's JSON encode takes
  27% fewer instructions.
- **Changes the API.** `compression.compress` and `compression.choose` take the encoders as
  `*const Encoders`, since `Encoders` holds three pointers now. A call passes `&encoders`.
- connect-zig builds on colibri v0.18.1 and on stdx v0.1.2, the tag colibri pins. A program that
  names stdx itself pins that tag too, so it links one stdx.
- A server reads a large request body in a time that grows with its length. On colibri v0.17.3
  the time grew with the square of the pieces the body arrived in.
- **Changes the API.** `rpc.failure_of` takes the pool's response, `*const client.Response`, in
  place of its `client.Result`, so it reads the code of a reset stream.
- A call whose stream the server reset ends with the code gRPC's table gives the reset, over h2
  and h3: CANCEL gives `canceled`, ENHANCE_YOUR_CALM `resource_exhausted`, INADEQUATE_SECURITY
  `permission_denied`, and each other code `internal`. Before, each reset gave `unavailable`.

### Fixed

- Over HTTP/1.1, a stream that answers before its request ends keeps its connection, and a
  response that ends its connection says `Connection: close`, so a client never sends its next
  request into a closed connection (colibri v0.17.3).
- A request to a path with no route gets its 404, 405, 501, or 503 when the connection is busy,
  where over HTTP/2 it could read a reset with CANCEL (colibri v0.17.3).
- A Connect GET writes its query in the protocol's order: `connect`, `base64`, `compression`,
  `encoding`, then `message`. connectrpc's conformance suite v1.0.7 checks it.

### Checked

- The routed call runs in tables of 16 and 256 routes, and the performance gate counts its
  instructions there too.
- A full-stack check loads connect-zig's OTLP sink beside OpenTelemetry's Collector, Vector, and
  Rotel, each on one core. In CI's run 172, connect-zig held 4.0 times the Collector's spans a
  second on x86-64 and 5.0 times on arm64, with p99 under 100 ms. It held 12.0 and 13.3 times
  Vector's over TLS, and 3.0 and 3.3 times Rotel's in cleartext.

## v0.1.0 (2026-11-15)

The first release. It builds on colibri v0.17.0, and on the stdx (`22f5139`) and chapulin
(v0.8.0) commits colibri pins, with Zig 0.16.0.

### Protocols

- Connect, gRPC, and gRPC-Web, on the server and the client, over h11, h2, and h3, in cleartext
  and over TLS.
- Unary calls and every stream type. Bidirectional streams are full-duplex over h2 and h3, on the
  server through type handlers and on the client through `rpc.ClientCall`'s `Sender`. Over h11
  both sides are half-duplex (decision 18).
- Server and bidirectional streams of any length. A type handler declares `next`, and its route
  asks it for one message at a time while the response memory has room (decision 33).
- Connect's unary GET for methods marked `NO_SIDE_EFFECTS`.
- gzip and zstd both ways. brotli is read, not written, until stdx has an encoder.
- Interceptors on the server and the client, typed error details, timeouts, headers, and trailers.
  A client interceptor's hooks get the context the call's `init` takes, such as a pointer to the
  program's state (decision 44).
- A handler takes the call's context, its request, and its response, as connect-go splits them:
  `rpc.Context`, `rpc.Request(T)` or `RequestStream(T)`, and `rpc.Response(T)` or
  `ResponseStream(T)`. An interceptor takes `rpc.AnyRequest` and `rpc.AnyResponse`, with no
  message (decision 36).
- Values for each call, of a struct the program names as the route table's `.Values`. An
  interceptor writes them, and each callback of the call reads them with `ctx.values`
  (decision 35).
- Each method is a stream route of colibri v0.17.0's router, which reads a whole body in place
  (decision 45). A small routed Connect call takes 4,204 instructions on CI's judge
  (x86-64-v3), where colibri v0.16.3, which copied each call's state at each request, took
  34,682.
- A method Connect does not serve gets 405 with an `Allow` header, as connect-go answers.

### OpenID Connect

- `oidc`, a module that checks an OpenID Connect bearer token with no I/O: a JWT signed with
  RS256, ES256, or EdDSA, then its issuer, its audience, and its times (decision 34). The program
  passes the issuer's JWK Set and the time.
- `oidc` checks signatures with chapulin, the TLS library colibri links, through one object:
  connect-zig's build asks for chapulin with colibri's own request.
- `oidc.Interceptor`, a server interceptor that refuses a call with no valid token, and lets
  the paths a program excludes through. It writes the claims into the call's values.
  `Claims.string`, `integer`, and `holds` read a program's own claims, such as `email` or
  `roles`.

### Protobuf

- A runtime with no allocator: decoding leaves strings, bytes, and repeated fields pointing into
  the input, and a message is encoded straight into the body it goes out in.
- `decode_into` reads each repeated field's elements, and each recursive field's message, into
  storage the caller owns, once. A program that reads every field takes it, and parses nothing
  twice. `decode` stores nothing (decision 37).
- JSON decode checks the binary it transcodes once, as it writes it, and decodes it one level:
  tree's JSON decode takes 23% fewer instructions, deep 17%, and large 14%. An array of a packed
  field transcodes to one packed record, as the encoder writes it: packed JSON decode takes 18%
  fewer instructions.
- JSON encode opens a nested message's object with its member's name in one stdx call: deep's
  JSON encode takes 9% fewer instructions.
- A repeated field's iterator gives a message in place: for a field of messages, `next`
  returns a pointer, and copies no message that `decode_into` stored or that a program set.
  The pointer holds until the next call. A number, a string, or an enum still comes back by
  value.
- A server reads each binary request's repeated fields into storage once, so a handler that
  reads them parses them once: each route holds `storage_bytes`, `message_bytes` by default, and
  0 keeps `decode`. A client passes storage in its `connect.Scratch`.
- Every scalar type, `optional`, packed and unpacked repeated fields, maps with every key type,
  oneofs, enums, recursive messages, and unknown fields kept and written back.
- proto2, proto3, and editions 2023 and 2024, with groups, closed enums, and `utf8_validation`.
- The proto3 JSON mapping, with every well-known type: Timestamp, Duration, FieldMask, the
  wrappers, Empty, Struct, Value, ListValue, and Any.
- base64 from stdx for bytes in JSON, error details, "-bin" values, and unary GET messages. A
  value whose pad characters do not complete a quantum of four is refused (RFC 4648 §4).
- `protoc-gen-connect-zig`, a protoc and buf plugin that writes one `.pb.zig` file for each
  `.proto` file. A field or an enum value named `protobuf` gains an underscore, since each
  generated type declares its descriptor under that name.

### Runs on any event loop

- The library does no I/O, holds no allocator, and reads no clock. It builds on colibri's protocol
  modules alone and never names Rotor (decision 32).
- The examples run on `colibri.Server` and colibri's in-memory links, and one serves ELIZA on
  colibri's engine over Zig's `std.Io`, with no Rotor at all.
- The package exports colibri's `server`, `client`, `http`, `tls`, and `colibri` modules, so a
  program builds on the colibri that `connect_colibri` uses. `.rotor = true` builds
  `colibri.Server` and `colibri.Client` on Rotor (decision 39).
- Each example is a Zig project of its own, which you can copy: its own manifest, schema, and
  generated code. `zig build test` runs its check, and `zig build serve` serves its service over
  TLS on h11, h2, and h3, for curl and buf curl. `examples/quickstart` holds the README's steps
  (decision 41).

### Checked

- connectrpc's conformance suite v1.0.4: the server passes 2714 of 2714 cases. The client runs
  8264 cases, and passes each but one timing case of the reference server, which may fail and
  is listed as flaky with its reason.
- Google's protobuf conformance suite, of protobuf v37.0's first release candidate, in binary
  and in JSON: 5635 cases pass, and 107 fail, each listed with its reason. The suite found and
  fixed a tag longer than 5 bytes read, lowercase "t" and "z" read in a JSON timestamp, a
  field mask written that JSON could not carry back, URL-safe JSON bytes with pad bits refused,
  and a oneof's repeated `Lazy` member that silently replaced the first.
- Clients in other languages call connect-zig's server: connect-go, grpc-go, connect-es on Node,
  grpcio, tonic, and connect-rust, across every protobuf type. connect-zig's client calls their
  servers too.
- Every protobuf type is compared with Go's runtime, and closed enums and unchecked strings with
  upb's.
- The tests run 97.6% of the library's lines under kcov, on CI's run 136 (decision 43).
- OpenTelemetry's Go SDK exports spans to `examples/otlp`, OTLP's trace receiver, over gRPC with
  gzip and TLS, and the check reads each span back as the SDK ended it (decision 40).
- A performance gate on instruction counts, for the codec and for a routed unary call. A
  benchmark beside Go's protobuf runtime and connect-rust's Buffa, and a routed call beside
  connect-go and connect-rust, which CI publishes.
- CI runs the tests on x86-64 Linux and on arm64 Linux.
- A project that fetches connect-zig as a package follows the README: it generates its code
  with the plugin, and serves a method over TLS on h11, h2, and h3. It calls the method with
  connect-zig's client over h2 and h3, and with curl over h11. `tools/package_check.sh` runs it
  as a CI job of its own.
- `oidc` verifies the RFCs' known answers for RS256, ES256, and EdDSA, and RS256 tokens that
  OpenSSL signs, and each of its checks was broken on purpose to prove a test catches it.

### Known limits

- A function handler writes its whole stream in one call, so the router's response memory
  bounds it (decision 12). A long stream takes a type handler with `next`.
- A stream cannot wait for an event of the program once its request ended. colibri issue 130,
  which asks for it, is still open at v0.17.0.
- Against Buffa, connect-rust's protobuf runtime, on CI's run 129. On x86-64, connect-zig is
  faster on all eight messages in binary decode and in JSON decode, and with every field read
  after a binary decode; on seven in JSON encode; and on five in binary encode. On arm64, it is
  faster on all eight in binary encode, in JSON decode, and with every field read after a binary
  decode; on seven in binary decode; and on six in JSON encode. A message of small nested
  objects takes its JSON encode about 2.3 times Buffa's time on x86-64, and 2.0 times on arm64.
  The ratios move with the runner's CPU, and CI publishes the tables with each run.
- The library does not report a missing required field (decision 23).
