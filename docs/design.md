# connect-zig design

connect-zig is [Connect RPC](https://connectrpc.com/docs/protocol/) for Zig 0.16: a protobuf
runtime, a protocol core, `connect_colibri` over [colibri](https://github.com/c4milo/colibri),
and the protoc plugin `protoc-gen-connect-zig`. This document holds the module graph, the
formats, and the numbered build plan. Decisions are numbered in [decisions.md](decisions.md).

## 1. Sources

Each rule in the code cites the document that states it:

- The Connect protocol: <https://connectrpc.com/docs/protocol/>. Its part "WebSocket Streaming
  RPCs" was read from `src/content/docs/docs/protocol.md` of
  <https://github.com/connectrpc/connectrpc.com> at commit `008b3913`, of 2026-12-17.
- gRPC over HTTP/2: <https://github.com/grpc/grpc/blob/master/doc/PROTOCOL-HTTP2.md>.
- gRPC-Web: <https://github.com/grpc/grpc/blob/master/doc/PROTOCOL-WEB.md>.
- The protobuf encoding: <https://protobuf.dev/programming-guides/encoding/>.
- The proto3 JSON mapping: <https://protobuf.dev/programming-guides/json/>.
- The gRPC status codes: <https://grpc.github.io/grpc/core/md_doc_statuscodes.html>.
- For `oidc`: RFC 7515 (JWS), RFC 7517 (JWK), RFC 7518 (JWA), RFC 7519 (JWT), RFC 8037
  (EdDSA in JOSE), RFC 8725 (JWT best practices), RFC 6750 (bearer tokens), and OpenID Connect
  Core 1.0: <https://openid.net/specs/openid-connect-core-1_0.html>.
- For `protovalidate`: `buf/validate/validate.proto` of protovalidate v1.2.2,
  <https://github.com/bufbuild/protovalidate>, whose comments state each rule and whose
  `(buf.validate.predefined).cel` options define it. The code cites a rule by its message and
  its field: "validate.proto, StringRules.min_len".
- For the CEL rules of `protovalidate`: the CEL language definition, `doc/langdef.md` of
  <https://github.com/google/cel-spec> at v0.25.3, which `docs/specs/cel/langdef.md` holds as
  published. The code cites a rule by its section: `CEL language definition, "Equality"`.
  `docs/specs/README.md` lists where the code follows cel-go and not the definition.
- For HTTP transcoding: gRPC transcoding, which the comments of `google/api/http.proto` state,
  and the HTTP status of each code, which the comments of `google/rpc/code.proto` state.
  `docs/specs/google` holds both as published. The code cites a rule by the title of its
  comment or by its field: `http.proto, "Path template syntax"` and `http.proto, HttpRule.body`.

## 2. Rules

The library owns no I/O, reads no clock, and holds no allocator (decisions 3 and 4). Every loop
is bounded, and every bound is a constant in its module's `constants.zig`. Assertions stay on in
production and cover programmer error alone. Hostile input returns an error value.

## 3. Module graph

```text
protobuf          <- stdx json, stdx codec
connect           <- protobuf, stdx json, codec, gzip, zstd, brotli
connect_colibri   <- connect, protobuf, colibri server, client, http
oidc              <- connect, stdx json, codec, chapulin
protovalidate     <- protobuf, buf_validate_validate, google_protobuf_descriptor
buf_validate_validate (generated)      <- protobuf, google_protobuf_descriptor
google_protobuf_descriptor (generated) <- protobuf
protoc-gen-connect-zig (executable) <- protobuf
```

`connect` imports no HTTP library (decision 2). Only `connect_colibri` imports colibri. `oidc`
imports chapulin for its `jws` calls, and no colibri module (decision 34). `protovalidate`
imports no `connect` module (decision 47). Its two generated modules are the plugin's code for
`buf/validate/validate.proto` and `google/protobuf/descriptor.proto`, in
`src/protovalidate/gen`, from the copies in `src/protovalidate/proto`.

## 4. The protobuf runtime

A generated message is a struct. Its `pub const protobuf: proto.Descriptor` names each field:
the Zig name, the number, the kind, the JSON name, the .proto name, and the oneof that holds it.
`Encoder.encode`, `encoded_len`, and `Decoder.decode` read the table at comptime (decisions 6 and
7). A program makes one `Decoder` and one `Encoder` as it starts, with the CPU features it
detected once (decision 50). Each holds one call, for binary and JSON, and the options at the
call site choose the code it compiles to (decision 53).

- A decode copies nothing. Strings and bytes are slices of the input. `Repeated` fields are views,
  read by an iterator that accepts packed and unpacked elements. A decode with `.storage` reads
  each list into storage the caller owns, for a program that reads every field (decision 37).
- A decode checks every element when it reads the message: wire types, UTF-8, and nested
  messages. An iterator over a decoded view therefore reads only checked bytes, and checks no
  string again (decision 50).
- Merge follows "Last One Wins": scalars keep the last value, messages merge, a oneof keeps the
  member read last. A merge that a view cannot hold fails closed (decision 6).
- Unknown fields are kept in a generated message's `_unknown` and written back (decision 24);
  groups nest at most `depth_max` deep.
- A binary encode writes fields in number order. Implicit scalars at their default are left
  off, and packable repeated fields are packed unless the field says otherwise.

## 5. Proto3 JSON

`Encoder.encode` with `.format = .json` writes a message with stdx's `json.TextWriter`.
`Decoder.decode` with `.format = .json` transcodes JSON into the binary encoding in the caller's
buffer `.json.binary` and then decodes it (decision 9). Well-known
types live in `proto.wkt` and have their own JSON forms: Timestamp, Duration, the wrappers,
Empty, FieldMask, Struct, Value, ListValue, and Any. An Any names its type from a comptime list
(decision 21).

## 6. The protocol core

`connect` holds each rule of the three protocols as a function over values:

- `code`: the 16 error codes and `ok`, their names, the Connect HTTP status of each, and the
  code a client reads from an HTTP status when the body is not a Connect error.
- `envelope`: the 5-byte prefix of a streamed message. Flag 0x01 is compressed, 0x02 is Connect's
  end-stream message, and 0x80 is gRPC-Web's trailers frame.
- `protocol`: the content types of each protocol and codec, and the request's protocol.
- `timeout`: `Connect-Timeout-Ms` (at most 10 digits) and `grpc-timeout` (at most 8 digits and a
  unit of H, M, S, m, u, or n), as nanoseconds.
- `error_json`: the Connect error body `{code, message, details[{type, value}]}`, where `value`
  is unpadded base64.
- `end_stream`: the end-stream message `{error, metadata}`.
- `trailers`: `grpc-status`, a percent-encoded `grpc-message`, and `grpc-status-details-bin`, the
  base64 of a `google.rpc.Status`.
- `get`: a unary GET of a `NO_SIDE_EFFECTS` method: `message`, `encoding`, `base64`,
  `compression`, and `connect=v1`.
- `compression`: the names of the codings and the choice of one, over stdx (decision 10).
- `Method`: what generated code names for each RPC: the service, the method, the request and
  response types, the stream type, the idempotency, and the rules of `google.api.http`.
- `http`: HTTP transcoding, which http.proto calls gRPC transcoding (decision 57). A path
  template parsed at compile time into its segments, its variables, and its verb, and a query
  read into the fields it names. A transcoded request is a unary call in JSON whose message comes
  from the body, the query, and the path, and whose error is a `google.rpc.Status` as JSON.
- `websocket`: Connect over WebSocket (decision 59). The handshake's subprotocol token, its
  check of the Origin, and the deadline in its query. The marker of each message, the order of
  the messages of one call, and the count of a response's messages. The Metadata-JSON of an `M`
  message, with the names a peer may not send and a server's allow list. The close codes. The
  caller's HTTP library holds the upgrade and the frames, and passes whole messages.

## 7. connect_colibri

`connect_colibri` maps a `connect.Method` onto a stream route of `server.Router` (colibri
decision 163, decision 45), and onto `client.Request` and `client.Response`. A function
handler's route keeps the body in the router's memory and reads it whole, in place, at its end
(decision 12). A type handler's route reads the body as it arrives and answers each message at
once, full-duplex over h2 (decision 18). A type handler with `next` gives one message at a time,
at colibri's `next`, so its stream may be longer than the router's response memory (decision
33). A client's streamed call writes each
message with its `Sender` and reads each answer as its piece arrives, full-duplex over h2 and h3
(decision 18 as amended). A client of a server stream sends its one message whole, and may read
each answer as its piece arrives too. Interceptors wrap a route's handler and a client's exchange (decision
19). The client speaks Connect, gRPC-Web, and gRPC (decision 11).

`http` maps the `google.api.http` rules of a service's unary methods onto routes of the same
router (decision 57). Each path template becomes a colibri pattern at compile time, and the
route joins the segments a variable took into the field's value. The rules that share an HTTP
method and a pattern share one route, which reads the verb after the last segment.

## 8. Build plan

Each step names the check that proves it. A step is done when its check passes in CI.

1. **Skeleton.** README, CLAUDE.md, LICENSE, this document, decisions.md, `build.zig`,
   `build.zig.zon`, and CI. Check: `zig build test` runs the lint and the public-names test.
2. **Binary runtime.** `protobuf` with round trips, packed and unpacked input, merge semantics,
   UTF-8, group skipping with a depth bound, and the encoding guide's vectors. Check: `zig build
   test-protobuf`, with each check's mutation caught.
3. **Proto3 JSON and the first well-known types.** Check: `zig build test-protobuf` holds round
   trips through JSON and the JSON forms of each well-known type.
4. **The protocol core.** Check: `zig build test-connect`, with each rule's vector from the
   protocol documents of §1.
5. **`connect_colibri` and `examples/eliza`.** Generated code committed, and a server on
   Rotor's loop. Check: `zig build examples` runs a client against the server over an in-memory
   link, in each protocol the client speaks; `tools/interop_check.sh` calls the socket server
   with buf curl in each protocol.
6. **The plugin.** `protoc-gen-connect-zig` reads a `CodeGeneratorRequest` from stdin and writes
   one `<file>.pb.zig` for each file. Check: CI runs `buf generate` with a pinned buf over
   `examples/`, and the output equals the committed code.
7. **Conformance.** The connectrpc conformance suite against the client and the server. Check:
   the suite's report, pinned to a release, for both halves.
8. **Calls, interceptors, and full-duplex streams.** `Call` exposes the protocol, codec,
   timeout, and request headers, and takes response headers and trailers. Interceptors run on
   both sides, and type handlers stream (decisions 18 and 19). New public names:
   `ExchangeWith`. Check: `zig build examples` runs `interceptors`, `streaming`, and `errors`
   over the in-memory link; `tools/interop_check.sh` calls the demo service with buf curl in
   each protocol, and requires Chat's first answer before the client's second message.
9. **Every protobuf type against a reference.** `examples/proto/coverage` holds each scalar in
   each cardinality, every map key type, oneofs, enums, recursion, and each well-known type.
   Check: `tools/coverage_check.sh` converts each case in `examples/testdata/coverage`,
   `editions`, and `legacy` with Zig and with Go, through buf convert, and requires the same
   message both ways. `editions` and `legacy` hold edition 2023's features and proto2's groups
   (decision 23).
10. **h3 in memory.** A test-only TLS identity, and a round over h3 in each program over the
    in-memory link, beside its cleartext rounds (decision 25). Check: `zig build examples` runs
    `eliza`, `streaming`, `interceptors`, and `errors` over h3, with the checks of their other
    rounds.

11. **OpenID Connect tokens.** The `oidc` module: a `Verifier` of a JWT bearer token on
    chapulin's `jws` calls, and a server interceptor with excluded paths (decision 34). New
    public names, all in `oidc`: `Verifier`, `VerifierOptions`, `Claims`, `Error`, `Interceptor`,
    `InterceptorOptions`, `bearer_token`, and `constants`. Check: `zig build test-oidc` holds the
    RFCs' known answers for each algorithm and each refusal, with each check's mutation caught.
12. **Values for each call.** `RouteOptions.Values`, a struct the program declares, which the
    route keeps for each call; `Context.values` reads it (decision 35, in its final form after
    step 13). `oidc.Claims` holds its own storage,
    `Verifier.verify` writes into it, and `Claims.string`, `integer`, and `holds` read a
    program's own claims. New public names: none at a module's root; a field of `RouteOptions`,
    a method of the call, and the methods of `oidc.Claims`. `Verifier.claims` goes. Check: `zig
    build test-connect-colibri` runs two interleaved streams through colibri's router, and each
    callback reads its own call's values; `zig build test-oidc` holds each lookup and each
    claims' owner.
13. **A handler takes ctx, request, and response.** `Call`, `Sender`, and `Receiver` go; a handler
    and an interceptor take `Context`, a request, and a response (decision 36). New public names
    in `connect_colibri`: `Context`, `Request`, `RequestStream`, `Response`, `ResponseStream`,
    `AnyRequest`, and `AnyResponse`. Check: every module's tests, the examples, and the
    conformance server build and pass on the new signatures.
14. **Decode into the caller's storage.** `decode_into` reads each repeated field's elements,
    and each `Lazy` field's message, into storage the caller passes, once (decision 37).
    `decode` does not change. New public name in `protobuf`: `decode_into`. Check: `zig build
    test-protobuf` holds a proof harness that decodes each input with both calls and requires
    the same message or the same refusal; `tools/bench_check.sh` decodes with `decode_into`
    before its binary walk, and still matches Go's and Buffa's octets and sums.
15. **Services decode with storage.** `connect.Scratch` gains `storage`, and the codec takes
    `decode_into` for a binary message when it is not empty. Each route of `connect_colibri`
    holds `storage_bytes` of it for its requests: `message_bytes` unless a program names another
    size, and 0 keeps `decode` (decision 37). A client passes storage in its own `Scratch`. New
    public names: none at a module's root; the field `storage` of `connect.Scratch`, and the
    field `storage_bytes` of `connect_colibri.RouteOptions`. Check: `zig build test-connect`
    decodes into a scratch's storage and without one; `zig build test-connect-colibri` holds
    each size of a request's storage.
16. **Read a repeated field's messages in place.** A repeated field's iterator gives a
    message as a pointer, and copies none that lies in `items`; it gives any other element by
    value, as before (decision 37). This changes `next` for a field of messages: its result is
    `?*const T`, where it was `?T`. New public names: none at a module's root; the type `Item`
    of a `Repeated` field's `Iterator`, and its field `current`. Check: `zig build
    test-protobuf` reads each node its harness decodes through its iterators, from a view and
    from storage, and requires the same elements in the same order; `tools/bench_check.sh`
    walks each field of messages in place, and still matches Go's and Buffa's sums.
17. **Google's protobuf conformance suite.** `tools/protobuf_conformance_check.sh` runs the
    suite's runner against `conformance/protobuf_testee.zig`, in binary and in JSON, and
    `tools/ci.sh` holds it as the check `protobuf-conformance` (decision 38). New public
    names: none. `zig build plugin` builds the plugin alone. Check: the runner passes with the
    cases of `conformance/protobuf_known_failing.txt` as its expected failures. At its first
    run 5629 cases pass, 48 are skipped, and 113 are listed. The fixes it led to leave 5635
    passing and 107 listed. On 2026-11-17, JSON encode wrote a map key once (decision 38), and
    5707 pass with 35 listed. Runner 37.0.0-rc1 is the npm package's newest; protobuf's rc2 and
    rc3 change no file under `conformance/`.
18. **Checks out of the examples.** The coverage converter, the interop client, and the test of
    the generated code move to `tools/`, with the schemas that only they read (decision 41).
    New public names: none. Check: `tools/coverage_check.sh`, `tools/interop_servers_check.sh`,
    and `zig build test-generated` pass from their new places.
19. **Each example a project.** `examples/harness` and one project for each example, each
    with its own manifest, schema, and generated code, and `examples/quickstart`, the README's
    steps (decision 41). New public names: none. Check: `zig build examples` runs `zig build
    test` in each project; `tools/package_check.sh` builds `examples/quickstart` against a
    fetched copy and calls it over h2 and h3.
20. **The library's rules on every tree.** The lint reads `examples/`, `bench/`, and
    `conformance/` with every rule but the four of a library, and each program allocates its
    one `State` at startup (decision 42). New public names: none. Check: `zig build lint`.
21. **OpenTelemetry's trace export.** `examples/otlp` serves `TraceService`, and
    `interop/otel` exports spans to it with OpenTelemetry's Go SDK (decision 40). New public
    names: none. Check: `tools/interop_check.sh`, which runs `interop/otel` against the socket
    server, and `examples/otlp`'s own `zig build test`.
22. **A client interceptor's context.** `ClientCallOptions.Context`, and a context argument of
    `ClientCall.init` and `init_stream`, which each hook gets first (decision 44). New public
    names: none; the options gain a field, and `init` and `init_stream` an argument. Check:
    `zig build test-connect-colibri`, and `examples/interceptors`, whose `Count` counts each
    response in the program's `Tally`.
23. **A routed call in the benchmark.** `bench/call.zig` runs a unary call of the small and of
    the medium message through `connect_colibri`'s route on colibri's router, in Connect and in
    gRPC, so the judge counts what a call costs beside the codec (`docs/performance.md`).
    bench/go and bench/rust make the same calls through connect-go and connect-rust. New public
    names: none. Check: `zig build bench -- --quick` checks each reply's octets,
    `tools/bench_check.sh` compares them across the three, and `tools/perf_check.sh` counts the
    four calls.
24. **colibri v0.17.0.** `connect_colibri` serves each method as a stream route, reads a whole
    body in place at its end, and takes a call's values from colibri's request context
    (decision 45, decision 35 as amended). New public names: none; `RouteOptions.Values` goes.
    Check: `zig build test` on the tag, and `tools/perf_check.sh`, whose routed calls take a
    new baseline.
25. **What conformance suite v1.0.7 asks of the client.** A Connect GET writes its query in the
    protocol's order, and a call whose stream the server reset ends with the code gRPC's table
    gives the reset. New public names: none; `rpc.failure_of` takes the pool's response,
    `*const client.Response`, in place of its `client.Result`. Check: `zig build test-connect`,
    `zig build test-connect-colibri`, `zig build test-conformance`, and runner v1.0.7 in client
    mode.
26. **brotli written.** A program places stdx v0.1.1's brotli encoder in `Encoders.brotli`, and
    a server or a client then writes `br` as it writes gzip and zstd (decision 10 as amended).
    New public names: `connect.BrotliEncoder`; `Encoders` gains the field `brotli`. Check:
    `zig build test-connect`, the conformance suite with `COMPRESSION_BR` in both halves'
    features, and `tools/interop_check.sh`, where curl reads a br answer.
27. **Route tables in the routed call.** The small message's routed call runs in tables of 1,
    16, and 256 routes (225 before colibri v0.18.0, whose router compiles a table of 256), in
    connect-zig, connect-go, and connect-rust, each a square of services and methods with the
    same paths. connect-go's call goes through an `http.ServeMux`, as a connect-go server's
    does. New public names: none. Check: `tools/bench_check.sh`, which fails
    when a table size lacks its row, and `tools/routes_chart.py`, which draws each call's time
    against its time with one route.
28. **The full stack.** `tools/fullstack_check.sh` loads connect-zig's OTLP sink,
    `tools/otlp_sink`, and OpenTelemetry's Collector with the same OTLP exports, over gRPC, TLS
    1.3, and h2, under h2load. It reports calls a second, latency at p50 and p99, CPU time a call,
    and peak memory (decision 44). New public names: none. Check: one export through `buf curl`
    answers with OTLP's full success, and each server's count of the spans it took equals the
    spans it was sent, with none refused.
29. **The production model.** `tools/fullstack/production.sh` loads each server as one gateway
    core of a fleet of 33,000 servers: 516 TLS connections, gzip exports of 16, 128, and 512
    spans from 70%, 25%, and 5% of them, under oha at rates that climb until p99 passes 100 ms
    or a call is refused (decision 44). The sink reads gzip and holds 528 connections. New public
    names: none. Check: the probes and the counts of step 28, over the whole climb. Since
    2026-11-23 `tools/fullstack/load` sends the climb in oha's place, on connections it keeps
    across the climb (decision 44 as amended).
30. **Servers in Rust.** Vector joins the peak part and the climb over TLS. A second climb, in
    cleartext h2, loads connect-zig, the Collector, and Rotel, whose receiver has no TLS. The sink
    takes a second argument, `cleartext`, and then serves with no identity (decision 44). New
    public names: none. Check: the probes and the counts of step 28, with Vector's events and
    Rotel's internal metrics.
31. **Other Connect libraries.** Receivers on connect-go and connect-rust join the peak part and
    the climb over TLS, each on one core (decision 46, issue 7). Each counts the spans it took and
    answers the counts, connect-rust on a port of its own. New public names: none. Check: the
    probes and the counts of step 28.
32. **protovalidate's standard rules.** The `protovalidate` module, and the tables the plugin
    writes for it (decision 47). The plugin reads `(buf.validate.message)`,
    `(buf.validate.oneof)`, and `(buf.validate.field)` from each descriptor's options, and
    writes `pub const protovalidate` and `RuleNumber` in each message that has a rule or holds
    a message that has one. `validate` checks `required`, `ignore`, a oneof's `required`, a
    message's `oneof` rules, and each type's standard rules, and walks nested messages,
    repeated fields, and maps. New public names, all in `protovalidate`: `constants`, `Rules`,
    `validate`, `Options`, `Report`, `Violation`, `Error`, and `rules_error`. The package gains
    the modules `protovalidate`, `buf_validate_validate`, and `google_protobuf_descriptor`.
    Check: `zig build test-protovalidate` and `zig build test-plugin`, with each check's
    mutation caught; `tools/protovalidate_conformance_check.sh` runs protovalidate's
    conformance harness v1.2.2 against `zig build protovalidate-executor`, with the cases that
    wait for steps 34 and 35 in `conformance/protovalidate_known_failing.yaml`, each under its
    reason.
33. **A hook for each request message.** An interceptor may declare `on_message(app, ctx, T,
    message)`, which a route calls with each request message once it is decoded, before the
    handler takes it (decision 47, which amends decisions 19 and 36). An error it returns ends
    the call as a handler's does. `protovalidate.Interceptor(connect, Values, options)`
    validates the message there. It refuses a message that breaks a rule with
    `invalid_argument`, a message that names the first violation, and a
    `buf.validate.Violations` detail. The call's values hold what that error points to, in a
    field `protovalidate` of the type `protovalidate.InterceptorStorage(connect, options)`. New
    public names, all in `protovalidate`: `Interceptor`, `InterceptorOptions`, and
    `InterceptorStorage`, which a server's program names. `connect_colibri`'s root gains none.
    Check: `zig build test-connect-colibri` runs the hook for a unary call and for each message
    of a stream, by both kinds of handler; `zig build test-protovalidate` runs the interceptor
    over a stand-in for `connect`; the example project `validate` serves methods behind the
    interceptor over h2, h11, and h3.
34. **CEL.** The module compiles `cel` and `cel_expression` rules at comptime, from the text
    the table holds (decision 47 as amended on 2026-11-21). The step has four parts, and each
    ends with its conformance cases off the known-failing list.
    - Part a: the tokens, the parser, each part's type from the message's descriptor, and the
      code it unfolds into, for the rules of a message and of a scalar or message field.
    - Part b: lists and maps, with their macros, and the rules of `repeated.items`, `map.keys`,
      and `map.values`.
    - Part c: protovalidate's own functions, such as `isEmail`, over the format checks of step
      32, and `format`.
    - Part d: the predefined rules of an extension. The plugin reads each extension's value
      and its rules from its request, and writes them into the table.

    The grammar is one code for the compiler and for a test at run time. Zig's fuzzer and
    the vectors of a Lean model in `spec/lean/` check it (decision 47 as amended).

    New public names: `protovalidate.Error` gains `Unevaluable`, for an expression that fails
    at run time. `Rules.Field` gains `predefined`, which the plugin writes. No root name is
    new. Check: `zig build test-protovalidate`, with each check's mutation caught, and the
    conformance cases of custom rules, of the library's functions, and of predefined rules
    leave the known-failing list. The cases whose expression calls `matches` stay, for step
    35.
35. **Patterns.** `pattern` rules and CEL's `matches` run on stdx's regular expression module
    (decision 47). New public names: none. Check: the conformance cases of patterns leave the
    known-failing list.
36. **Validation in the full stack.** The sink with `protovalidate.Interceptor`,
    `otlp-sink-validate`, and the receivers on connect-go and connect-rust with protovalidate-go
    and protovalidate-buffa join the peak part and the climb over TLS. Each checks
    OpenTelemetry's span rules of `tools/fullstack/validate` (decision 46 as amended). New public
    names: none. Check: the probes and the counts of step 28, and each refuses an export whose
    trace ID is 3 octets with `invalid_argument`.
37. **Compression in the full stack.** The three Connect receivers run both loads with the
    production model's exports uncompressed and in gzip, zstd, and brotli, over TLS and in
    cleartext h2, in the parts `compression` and `compression-cleartext`, in an order that each
    round rotates. `zig build otlp-compress` writes each export with stdx's encoders, as a
    connect-zig client places them. The sink holds stdx's zstd and brotli
    decoders beside its gzip one, and the receivers on connect-go and connect-rust gain the codings
    their libraries do not hold (decision 46 as amended). The parts run `otlp-sink-compression`,
    the sink with room for 256 calls at once: an uncompressed export holds its call longer while
    its octets arrive, and with 64 calls the climb ended on the calls before the core. New public
    names: none. Check: the counts of step 28 in each coding, which fail when a receiver refuses a
    coding.

38. **Storage that fits.** A route's storage defaults to `storage_per_message` times
    `message_bytes`, 4 times, and a program can see when a request's lists did not fit it
    (decision 37 as amended). `protobuf.decode_into_use` decodes as `decode_into` does and writes
    a `protobuf.StorageUse`: the octets it filled, and whether a field found no room.
    `connect.Scratch` gains `storage_short`, a count the decode adds one to for each such
    message, and a route points it at its context's field `messages_past_storage: u64` when the
    context has one. New public names: `protobuf.StorageUse` and `protobuf.decode_into_use`;
    the field `storage_short` of `connect.Scratch`, and the constant `storage_per_message` of
    `connect_colibri.constants`. Check: `zig build test-protobuf` decodes three messages into
    storage of every length below and past what each takes, and requires `short` exactly below;
    `zig build test-connect` counts a message that does not fit and none that fits;
    `zig build test-connect-colibri` holds the default and the count's path to the context.

39. **A reply of its own size.** `RouteOptions` gains `reply_bytes`, the longest reply message a
    route writes, which takes `message_bytes` when it is null. Each call holds two buffers of it,
    the reply's message and its compressed form, where both took `message_bytes`. The OTLP sink
    sets it to its 4 KiB `response_bytes`, since OTLP's reply to an export is empty: a call holds
    1.83 MiB in place of 2.32 MiB, and the sink 316 MiB in place of 347.5 MiB at 64 calls. New
    public names: the field `reply_bytes` of `connect_colibri.RouteOptions`. Check: `zig build
    test-connect-colibri` holds a reply's scratch to `reply_bytes`, and to `message_bytes` when it
    is not set.

40. **One module.** The package exports `connect_zig` alone (decision 52). It names the library's
    modules, stdx's type `CpuFeatures`, and the library's generated code, and colibri unless a
    program passes `.colibri = false`. Generated code imports it. New public names: the module
    `connect_zig`, with the fields `protobuf`, `connect`, `protovalidate`, `CpuFeatures`,
    `buf_validate_validate`, `google_protobuf_descriptor`, `connect_colibri`, `oidc`, and
    `colibri`, and the build option `colibri`. The exports
    `protobuf`, `connect`, `connect_colibri`, `protovalidate`, `oidc`, `server`, `client`,
    `http`, `tls`, `colibri`, `buf_validate_validate`, and `google_protobuf_descriptor` leave.
    Every program needs the module; a program of messages, or one on another HTTP library,
    needs the option. Check: `zig build test-connect-zig` holds the list and the colibri names,
    `zig build test-plugin` each file's imports, and `zig build examples` a program with colibri,
    and `protobuf_messages`, `sans_io_call`, and `std_http` without it.

41. **JSON into storage.** `Decoder.decode_json_into` reads a JSON message's lists into storage
    the caller passes, as `decode_into` reads a binary message's, and `decode_json_into_use` also
    writes a `StorageUse` (decision 37 as amended). A `Lazy` field keeps its payload. connect's codec
    takes it for a JSON message when its `Scratch` holds storage. New public names:
    `protobuf.Decoder.decode_json_into` and `protobuf.Decoder.decode_json_into_use`. A program
    that reads every field of a JSON message needs them, and so does a route that takes JSON.
    Check: `zig build test-protobuf` decodes the JSON of a message with each kind of list, cut at
    every length and with each bit flipped, with `decode_json` and with `decode_json_into` in
    storage of each size, and requires one outcome. It requires the storage `decode_into` takes
    for the same message, and decodes a deep `Struct` and a nested field named twice as
    `decode_json` decodes them. `zig build test-connect` decodes a JSON message into a scratch's
    storage, and counts one that does not fit.

42. **One decode and one encode.** `Decoder.decode(T, input, options)` decodes binary and JSON,
    and `Encoder.encode(T, message, output, options)` encodes both. The options are a struct
    literal written at each call, which `call_options` checks at compile time (decision 53).
    New public names: `protobuf.Format`, and `protobuf.StorageUsage`, which takes the place of
    `protobuf.StorageUse`. Names that leave: `protobuf.encode`, the `Decoder` calls
    `decode_into`, `decode_into_use`, `merge`, `decode_json`, `decode_json_with`,
    `decode_json_into`, and `decode_json_into_use`, and the `Encoder` calls `encode_json` and
    `encode_json_with`. `Decoder.decode` and `Encoder.encode` take options. Every program that
    decodes or encodes needs them. Check: `zig build test-protobuf` holds the root's list, and
    `Decoder` and `Encoder` to `init` and their one call. `zig build options-check` compiles each
    set of options `call_options` refuses, and requires its message. `tools/perf_check.sh`
    requires each operation's count, against the tree before the step.

43. **The rules of `google.api.http`, as data.** The plugin reads option 72295728 of each
    method, and writes its rules on the method: the HTTP method, the path template, `body`, and
    `response_body`, with each of `additional_bindings` after its rule (decision 57).
    `connect.rest.Template` parses a path template at compile time into its segments, its
    variables, and its verb. New public names: `connect.HttpRule`, the field
    `connect.Method.http`, and `connect.rest` with `Template`, `Segment`, `Variable`, and
    `TemplateError`. New limits: `template_segments_max` and `template_variables_max` of
    `connect.constants`. A program that serves REST needs them, and so does one that matches a
    path on another HTTP library. Check:
    `zig build test-plugin` writes the rules of each pattern, of a `custom` one, and of
    `additional_bindings`, and writes none for a method with no option. `zig build
    test-connect` parses each template of http.proto's comments, and refuses each one the
    grammar refuses. `tools/citations_check.sh` requires each title the code cites to be in
    `docs/specs/google/api/http.proto`.

44. **A REST request, decoded once.** `protobuf.Format` gains `rest`. A decode with it reads a
    JSON body as the message or as one field of it, then each field a path or a query names,
    as one binary that one decode reads (decision 57). An encode with it writes the message,
    or one field of it, as JSON. New public names: the member `rest` of `protobuf.Format`;
    `protobuf.FieldText`, a field's path and its value as text; `protobuf.RestEncodeError`; and
    `protobuf.field_text_refusal` with `protobuf.FieldTextRefusal`, which tell at compile time
    why a text cannot fill a field. New limits: `rest_fields_max` and `eval_branches_options`
    of `protobuf.constants.limits`. `connect` and `connect_colibri` need them. Check:
    `zig build test-protobuf` decodes a body, a body's field, and fields of each scalar kind,
    of a nested message, of a repeated field, of a oneof, and of the well-known types that
    JSON writes as a string. It requires a path value to win over a body's, and refuses a
    field that names a map, a list of messages, or no field. `zig build options-check`
    compiles each set of options that `call_options` refuses for the format.

45. **REST in the protocol core.** `connect.Protocol` gains `rest`. `connect.server.accept_rest`
    reads a REST request's head: the JSON content type, the request's coding, and the codings
    the client accepts. `Messages` builds the request's one message from the body and the
    fields, and `Reply` writes the message, or the field `response_body` names, and an error
    as a `google.rpc.Status` in JSON (decision 57). `connect.rest.read_query` reads a query
    into the fields it names. New public names: the member `rest` of `connect.Protocol`,
    `connect.server.accept_rest`, `connect.server.RestRequest`, the field
    `connect.server.Accepted.rest`, `connect.rest.read_query`, and `connect.rest.QueryError`.
    A program with an exhaustive `switch` on `connect.Protocol` needs a new case.
    `connect_colibri` needs
    them, and so does a program that serves REST on another HTTP library. Check: `zig build
    test-connect` accepts and refuses each head, reads a message from each part of a request,
    writes a reply with and without `response_body`, and writes each code's status and body.

46. **REST routes on colibri.** `connect_colibri.rest` takes a service's methods with their
    handlers, and returns a route for each HTTP method and pattern their rules name (decision
    57). The generated `Routes` lists them, so a service with rules serves REST as it serves
    Connect. A route answers 405 with `Allow` for a path that its rules do not take and a rule
    of another HTTP method of its pattern takes, and 404 when none takes it. `examples/transcoding`
    serves a small service of books, the socket server serves it too, and
    `tools/interop_check.sh` calls it with curl. New public name: `connect_colibri.rest`.
    New limits: `rest_path_bytes` and `rest_eval_branches_per_method` of
    `connect_colibri.constants`, with `status_not_found`. Generated code needs them, and so
    does a program that lists its routes by hand. Check: `zig build test-connect-colibri`
    serves each kind of template through colibri's router, a verb after a variable, two
    methods on one pattern, a path that a rule of another HTTP method takes, and a path no
    rule takes. `zig build transcoding-check` compiles each
    set of rules that `connect_colibri.rest` refuses, and requires its message. `zig build
    test-plugin` holds the generated `Routes`. `zig build example-transcoding` runs the example's
    calls, and `tools/interop_check.sh` calls its server with curl over h11 and h2.

47. **vanguard-go as the reference.** `tools/transcoding_differential_check.sh` starts the example's
    service on connect-zig and on vanguard-go, sends both the requests of one list, and
    requires the same status and the same JSON of each answer (decision 57). For an error it
    requires the same status and the same code, since each library words its own refusals. A
    request where the two differ on purpose is in the list with its reason, and the check
    fails when such a request gets the same answers. A reason can state that the bodies alone
    differ, and then the check requires the same status. `tools/ci.sh` runs it as
    `transcoding-differential`. No public name. Check: the script itself, which needs buf, go, and
    python3, and the tests of `tools/transcoding_differential/transcoding_compare.py` under
    `tools/scripts_test.sh`.

48. **Google's REST client as a second reference.** `tools/transcoding_showcase_check.sh` serves the
    `Compliance` service of gapic-showcase v0.45.0 on connect-zig, and calls it with the Go REST
    client that Google's generator wrote for the service (decision 57). gapic-showcase holds a
    suite of 53 calls for each of Google's client generators. A call sends a message in a
    body, in a query, or in a path, with each scalar kind, an enum, a nested message, and
    optional fields. The server answers each request with the message it read. The check
    requires that message to equal the one the client sent, as Google's own check of a
    generator does. It runs the suite over h11, over h2, and over h3 with quic-go's transport,
    since Go's standard client holds no HTTP/3. A call that fails on purpose is in
    `tools/transcoding_showcase/known_failing.txt` with its reason, and the check fails when such a
    call passes. The server is `showcase-server`, of `tools/transcoding_showcase`, which `zig build
    run-showcase-server -- [port]` starts. Its schema is a copy of gapic-showcase's
    `compliance.proto`, and `tools/generate_check.sh` holds its generated code.
    `tools/ci.sh` runs the check as `transcoding-showcase`. No public name. Check: the script
    itself, which needs go, and the tests of `tools/transcoding_showcase/client`, which the script
    runs first.

49. **No cost of REST on a call of another protocol.** Step 45 read a REST request's message
    and wrote its reply through `Messages.next` and `Reply.prepare`, which asked
    `Accepted.rest` at run time. That branch cost each routed call of another protocol about 1%
    more instructions. A REST route now keeps its `connect.server.RestRequest` in its own
    state. It calls `Messages.next_rest`, `Reply.prepare_rest`, and `Reply.write_direct_rest`
    with it (decision 57). The call's functions take the request as a parameter, and its type
    chooses the code at compile time. A call of another protocol passes `{}`, and runs the code
    it ran before REST. `connect.protocol.content_type` is a `switch`, and the helpers that
    both kinds of route call are inline. A Connect route reads the program's codings first,
    and passes its accept options as a literal, as before REST. Changed public names: the field
    `connect.server.Accepted.rest` goes, and the three methods are new. A program that serves
    REST on another HTTP library calls them. Check: the routed calls' instructions under
    callgrind, beside those of the commit before REST, and `zig build test-connect` and `zig
    build test-connect-colibri`.

50. **REST under the fuzzer.** Three modules gain fuzz properties of REST (decisions 54 and
    57), and `tools/fuzz_check.sh` runs them with the others.
    - `connect`: a template drawn from http.proto's grammar is written as text and parsed. The
      parser must give back its segments, its variables, and its verb. A text of any octets
      parses into a template of the grammar, or is refused. Fields written as a query, with
      each octet escaped or as it is, read back as the fields. A query of any octets reads or
      is refused.
    - `protobuf`: a message's drawn values are written as a JSON body, and as the texts of a
      query with the field `inner` as the body or not. Both requests decode into one message,
      or each is refused with the same error. Step 44's property holds the rest: a request of
      any octets decodes or is refused, and the binary that the transcoder writes is whole.
    - `connect_colibri`: a request of any method, path, query, body, and content type gets one
      answer, which ends. Each call that a route starts ends, and a 2xx comes from a call
      alone. Then, on the same router, a request written from a drawn rule and drawn values
      reaches that rule's handler, and the reply holds the values it read.
    A test draws each seed, and requires the template, the message, or the requests it names.
    No public name. Check: `tools/fuzz_check.sh` for the three modules, and mutations of the
    code under each property, which the property alone must catch.

51. **Each form of a `google.api.http` rule under a test.** The owner asked for a test of each
    form that the annotation can define. `docs/transcoding.md` lists each form by the fields and the
    titles of http.proto, with what connect-zig does and the tests that prove it. The forms
    with no test get one.
    - `protobuf`: a body that names a map or a well-known type, and a query that names two
      members of one oneof. The last member stays, as protobuf's conformance suite requires of
      a JSON object.
    - `connect_colibri`: a `put` rule, and a query beside the body "*". The owner ruled that a
      route takes such a query (decision 57 as amended).
    - `zig build transcoding-check`: a body named by its JSON name or by a field path, and a
      response body named by its JSON name, do not compile.
    - `tools/citations_check.sh` reads the citations of http.proto in `docs/transcoding.md`, and
      requires each test that the page names to exist.
    No public name. Check: the tests, `zig build transcoding-check`, `tools/citations_check.sh`, and
    mutations of the code under each new test.

52. **A REST benchmark against four other transcoders** (decision 58).
    `tools/transcoding_bench_check.sh` starts the five servers of decision 58, each on one core, on
    Linux. It sends each call once to each server, and fails when an answer is not status 200 with
    the same message. Then it loads each server with h2load for the peak and with oha for the climb,
    three rounds each.
    - `tools/transcoding_bench/` holds a program for each server but Envoy, and Envoy's
      configuration. connect-zig's program serves `examples/transcoding`'s library on
      `colibri.Server` in cleartext.
    - Envoy's transcoder takes a `response_body` only for a field of type `google.api.HttpBody`,
      and refuses to start with ListBooks' rule. So Envoy reads the schema without that line,
      serves no list call, and the report gives the reason in that call's table.
    - The script prints a table of each server's peak and highest step, the median of three
      rounds with their range.
    No public name. Check: the script runs whole in a Linux container on the owner's Mac, and
    a changed answer from one server fails it.

53. **The REST benchmark in CI, with its charts** (decision 58). `tools/ci.sh` gains the check
    `transcoding-bench`, which runs on each tag on arm64 and on x86-64. A chart of its peaks and its
    climbs joins `docs/benchmarks.md` and the README, with the test that each chart has.
    No public name. Check: the chart's test, and a CI run on a tag.

54. **The REST benchmark measures each server in its steady state** (decision 58 as amended). A
    review of step 52's run found three faults, and tests in the container confirmed them.
    - Each server takes 45 s of saturated load after it starts, 15 s of each call, before the
      check measures it. ASP.NET Core served about 45,000 calls a second for 25 s, then about
      185,000, as .NET's tiered JIT compiled its code again. Each process served get first, so
      step 52 measured its get cold, its list during the change, and its create warm.
    - The order of the calls turns by one each round, as the order of the servers does.
    - Envoy's upstream runs with one P (`GOMAXPROCS=1`). With six, its goroutines woke each
      other on other CPUs, Envoy's core was 60% busy, and each call waited 2 ms in the upstream.
      With one, Envoy's core was 96% busy.
    - The report flags a peak whose core was less than 90% busy, a peak whose two halves differ
      by more than 10%, and a rate held above its peak.
    - Each cell gives each round. A ratio is the median of the ratios of the rounds, each round's
      over the servers of that round, with their range.
    No public name. Check: the script runs whole in the container and the report flags no
    result, and a run without the 45 s of load flags ASP.NET Core.

55. **The REST chart shows each round and the range of each ratio** (decision 58).
    - A dot marks each round's peak on its bar.
    - connect-zig's label names the next fastest server, with the median ratio and its range.
    - Each label starts past its bar and its dots, and a floor of the rate held has a mark of
      its own.
    - A result that the report flags has a mark, and a line under the title says why.
    - The line of the run says "local" for a run outside CI. The chart stops when the report
      names a commit other than the one the chart names.
    No public name. Check: the chart's tests, and the chart of step 54's run.

56. **HTTP transcoding, by that name** (decision 57 as amended on 2026-12-06). The owner named
    the feature HTTP transcoding, in the prose, the public API, and the names of the files.
    - The public names take `http`, as the option `google.api.http` does. The folders, the
      files, the build steps, the checks of `tools/ci.sh`, and the charts take `transcoding`.
    - The prose says "HTTP transcoding", "transcoded route", "transcoded call", and "HTTP
      transcoder". Released notes and the records of steps 43 to 55 keep their words.
    Changed public names, each from `rest`: `protobuf.Format.http` and its option `.http`,
    `protobuf.HttpEncodeError`, `protobuf.constants.limits.http_fields_max`,
    `connect.Protocol.http`, `connect.http`, `connect.server.accept_http`,
    `connect.server.HttpRequest`, `Messages.next_http`, `Reply.prepare_http`,
    `Reply.write_direct_http`, `connect_colibri.http`, `connect_colibri.constants.http_path_bytes`,
    `connect_colibri.constants.http_eval_branches_per_method`, and the generated
    `transport.http`. A program that names an old name no longer compiles, so the version is
    0.11.0. Check: `zig build test`, the fuzz properties of `protobuf`, `connect`, and
    `connect_colibri`, `tools/scripts_test.sh`, `tools/generate_check.sh`, and
    `tools/citations_check.sh`.

57. **Why a rate held passes the h2load peak on arm64, and the chart's ranges** (decision 58).
    In v0.11.0's run on the arm64 runner, oha held 1.06 to 1.16 times h2load's peak in 8
    results. Each of those peaks kept the server's core 100% busy. On x86-64, no rate held
    passed 1.05 times its peak.
    - Found before the step: the report gives the measured rate held, not the step's rate. A
      step with p99 at most 100 ms over 5 s hides a queue of about 2% at most. h2load and oha
      send the same request but for its headers' order and oha's `accept: */*`, and neither asks
      for compression. connect-zig, which has no JIT and no collector, passes its peak too, and
      Envoy does not. On an arm64 VM of a Mac, connect-zig and vanguard-go show no gap: under
      each tool, a call takes the same CPU time and the same IPIs.
    - The owner ruled on 2026-12-07 a probe on the runner, on a branch that is not merged:
      `probe/held-above-peak`. For each window of load, it records the server's user and
      system time. It also records the irq, softirq and steal time of the server's CPU, and the
      IPIs of the server's CPU and the load's CPUs. Beside each h2load peak, oha runs in a closed
      loop. After each climb, both tools run again in the same process. Its result decides a
      change of the method, which the owner rules.
    - The owner ruled on 2026-12-07, after the probe: the report no longer flags a rate held
      above its peak, and says why a rate held can pass it (decision 58 as amended).
    - The owner ruled on 2026-12-07: a range of the chart whose two ends round to the same
      tenth gives hundredths, as "1.6× ASP.NET Core (1.58 to 1.62)". The title's range does the
      same.
    No public name. Check: the chart's tests and their mutations, and the probe's run.

58. **Each chart's title names its architecture** (decision 44 as amended on 2026-12-07). The
    v0.10.0 notes showed two charts of HTTP transcoding with the same title, one of x86-64 and one
    of arm64. Only the line of the run named the machine.
    - The owner ruled on 2026-12-07: each chart's title ends with its architecture, as "…, on
      arm64". The rule holds for each chart tool.
    - `tools/chart_machine.py` reads the architecture from the first machine line of the chart's
      log. `tools/bench_check.sh` and `tools/validate_compare_check.sh` write it already, and
      `tools/fullstack/machine.py` adds it at the end of its line.
    - The machine of each chart, which `tools/chart_change.py` compares with the previous tag's,
      stays the same.
    - The charts change at the next tag, which draws them again. Released notes keep their charts.
    No public name. Check: each chart's tests and their mutations, and v0.11.0's charts drawn
    again from the logs that CI kept.

59. **A Rust server in the transcoding benchmark** (decision 58 as amended on 2026-12-07). The
    owner ruled on 2026-12-06 that a Rust server joins after v0.10.0, as a step of its own, and
    asked for it on 2026-12-07.
    - `tools/transcoding_bench/rust` serves the library with rest_over_grpc 0.3.2, of Microsoft's
      Oxidizer project. Its build script writes the routes of each rule, over a tonic service, and
      pbjson writes the JSON.
    - hyper serves HTTP/1.1 in cleartext on one thread of tokio's current-thread runtime.
    - The check builds the program with Cargo, LTO and `target-cpu=native`, from the crates that
      its `Cargo.lock` pins. The build reads the schema's descriptors, which `buf build` writes.
    - The chart draws a sixth bar in magenta, which the palette's validator passes beside Envoy's
      purple in each mode. The legend takes a second row when its names pass the chart's width.
    - The charts change at the next tag, which draws them again.
    No public name. Check: the chart's tests and their mutations, the three calls on the Mac, and
    the benchmark alone on CI's runners, from a branch that is not merged.

60. **A ratio under 2 gives hundredths in the transcoding chart** (decision 58). Step 59's chart
    of arm64 labeled get "1.1× rest_over_grpc (1.1 to 1.2)" for ratios of 1.13 to 1.16. Its title
    said "1.1 to 1.2 times" for medians of 1.15 to 1.16.
    - The owner ruled on 2026-12-07: a ratio under 2 gives hundredths, with its range, in each
      label and in the title, as "1.15× rest_over_grpc (1.13 to 1.16)". A ratio of 2 or more
      keeps tenths, and step 57's rule.
    - The other charts keep their tenths.
    No public name. Check: the chart's tests and their mutations, and step 59's charts drawn
    again from the logs that CI kept.

61. **The gold of the charts passes the palette's validator** (decision 44). The validator failed
    the gold of `tools/transcoding_chart.py` and `tools/validate_chart.py` in each mode. In light
    mode, gold beside orange measured ΔE 3.5 for a deutan reader and 12.9 for full color vision,
    under the floors of 8 and 15. In dark mode, gold's lightness of 0.759 was over the band's
    limit of 0.70.
    - The owner ruled on 2026-12-07 a step of its own that picks new gold steps that pass the
      validator.
    - Only the gold changes, so that each other color keeps its server.
    No public name. Check: the validator over each chart's colors in each mode, and the charts
    drawn again.

62. **The probe reaches the limit of `page_size`** (decision 58 as amended on 2026-12-07). In
    step 59, a Rust list that passed `page_size` was NOT CAUGHT. The list call asks for 5 books
    and its filter matches 1, so no call reached the limit, in any program of the benchmark.
    - The owner ruled on 2026-12-07: the probe sends one more list call, `pageSize=1` on shelf 1,
      and requires Dune alone from each server that serves list. The load does not send it.
    No public name. Check: the probe's tests and their mutations, the Rust and Zig programs with
    a list that passes `page_size`, and a quick run of the benchmark on CI's runners, from a
    branch that is not merged.

63. **Why the EPYC 9V45 adds CPU time to each transcoded call** (decision 58). In v0.11.1's run,
    x86-64 drew an AMD EPYC 9V45. There, each server but Envoy took 3.1 to 4.3 µs more CPU a call
    than on step 59's Xeon 6975P-C. So connect-zig's peak fell from 1.09–1.12 times
    rest_over_grpc's to 0.99–1.05 times (work not done yet).
    - The owner ruled on 2026-12-07 a probe on CI's runners, on a branch that is not merged:
      `probe/epyc-call-cost`. For each peak of h2load, it reuses step 57's counters: the server's
      user and system time, the server CPU's irq, softirq and steal time, and the IPIs of the
      server CPU and the load CPUs. It also counts the context switches of the server's threads.
    - The probe runs the peaks of connect-zig, rest_over_grpc and vanguard-go alone, in three
      rounds, with no climb. It prints the runner's hypervisor, its clock source, and the
      kernel's mitigation of each CPU flaw.
    - GitHub chooses the runner's CPU. The probe runs again until x86-64 draws an EPYC 9V45, four
      times at most, and the record keeps each draw.
    - Its result decides a change of the method or of connect-zig, which the owner rules.
    No public name. Check: the probe's runs.

64. **The report splits each server's CPU time a call into user and system time** (decision 58).
    Step 63 found that the kernel holds most of each call, and that connect-zig's lead over
    rest_over_grpc is mostly system time.
    - The owner ruled on 2026-12-07: the report's "CPU a call" gives the user and the system time
      after the total, from the utime and stime that the check reads already. Each peak's line of
      the results ends with the server's user and system ticks, so a line without them still reads.
    - `docs/benchmarks.md` says that the kernel holds most of each call, and that the ratio on
      x86-64 depends on the CPU that GitHub draws.
    - The chart stays the same.
    No public name. Check: the report's tests and their mutations, and a quick run of the
    benchmark on CI's runners, from a branch that is not merged.

65. **The callgrind check counts a transcoded call, and connect-zig's user time a call falls**
    (decision 58). Steps 63 and 64 found that connect-zig takes 1.1 to 3.6 µs of user time a
    transcoded call, and 4.7 to 6.1 µs of system time. So half the user time gives about 10% to
    20% more peak. No instrument counts the instructions of a transcoded call yet.
    - The owner ruled on 2026-12-07: `bench-call` runs the transcoding benchmark's get, list and
      create calls in memory. They go through the routes of the benchmark's server, in
      `tools/transcoding_bench/zig/library.zig`.
    - Each call sends the load's request: its method, its path and query, and its JSON body. One
      call of each checks the status and the body of its reply before the calls are timed or
      counted. The table gives the reply's octets as a call's bytes, because a GET sends no body.
    - `tools/perf_check.sh` counts each call, and `bench/instructions.txt` holds its baseline.
    - A callgrind profile of each call then shows where its instructions go. Each change that cuts
      them follows the admission rule of `docs/performance.md`. The commit names the counts before
      and after.
    - A change that needs a new public name, or that a decision rejected, stops for the owner's
      ruling.
    - A run of the transcoding benchmark on CI's runners, from a branch that is not merged, gives
      connect-zig's user time a call after the changes.
    No public name. Check: the checks of each reply and their mutations, `tools/perf_check.sh`
    with the new baselines, and the run on CI's runners.

66. **The raw body of a `google.api.HttpBody`** (decision 57 as amended on 2026-12-08). A
    transcoded route reads an `HttpBody` as a message like any other, so its `data` is base64 in
    a JSON body. httpbody.proto makes its `data` the raw body, and its `content_type` the
    body's content type (`docs/specs/google/api/httpbody.proto`). The owner asked for it on
    2026-12-08.
    - The type. `src/protobuf/transcoding/gen/google/api/httpbody.pb.zig` is the plugin's code of
      the copy in `docs/specs`, and `tools/generate_check.sh` writes it again. The package exports
      it as `google_api_httpbody`, and the plugin's `library_files` maps httpbody.proto to that
      module.
    - The request. A rule's body is raw when it is an `HttpBody`: the body "*" of a method whose
      request is `HttpBody`, or a body that names a top-level field of that type.
      - `content_type` takes the request's `Content-Type`, and `data` takes the body's octets.
      - Such a rule takes each content type, so its request gets no 415.
      - The path and the query fill the other fields, as for each rule. A field under the body
        is refused, since the body sets it.
      - `connect.server.HttpRequest` gains `raw_content_type`. The route sets it for a raw rule,
        since it knows the method's types, and `accept_http` then skips the 415 check.
      - `protobuf.Format.http`'s options gain `content_type`, the value that the decode writes.
        Each decode of the `.http` format states it, "" for a JSON body.
      - A `content_type` that is no UTF-8 is refused, as each string of a message is.
    - The reply. A reply is raw when the method returns `HttpBody`, or when `response_body` names
      a field of that type.
      - The reply's body is `data`, and its `Content-Type` is `content_type`.
      - A `content_type` that is not a valid field value is the server's error, and the call
        gets `internal` (RFC 9110 §5.5). The interceptors see that error, and one that clears it
        does not send the head.
      - An error stays a `google.rpc.Status` in JSON.
    - The build finds an `HttpBody` from each type's full name, as `wkt.form` finds a well-known
      type. A route of another message keeps its JSON code: each raw-body helper is inline, so
      the build leaves out each raw branch. Its call pays only for `HttpRequest`'s new field, a
      few instructions (amended on 2026-12-08; the step record gives the counts).
    - The silent cases. connect-zig gives vanguard-go v0.6.0's answer to each of these
      (decision 57 as amended):
      - a request with no `Content-Type`, and a request with an empty body;
      - a reply whose `content_type` is empty;
      - a reply whose `extensions` hold an `Any`;
      - a query parameter that names a field of the `HttpBody` that is the body "*", or a field
        under the field that holds the body.

      Two cases differ from vanguard-go v0.6.0. A `content_type` with CR or LF fails `internal`,
      where Go's net/http sends a space for each. A request `Content-Type` that is no UTF-8 gets
      `invalid_argument`, where vanguard-go closes the connection.
    - The example. `examples/transcoding` gains `CoverService`, in a file of its own,
      `covers.proto`. Each book can keep a cover in storage the program owns, with its content
      type:
      - `GetCover` returns the cover as an `HttpBody`, with
        `GET /v1/{name=shelves/*/books/*}/cover`.
      - `UpdateCover` takes the cover from the body, a field of type `HttpBody`, with
        `PUT /v1/{name=shelves/*/books/*}/cover`. Its `response_body` names the stored cover.
      - `CheckCover` takes an `HttpBody` as its whole request, with `POST /v1/covers:check`. It
        answers in JSON with the content type and the octets that it read.
    - The benchmark's `buf build` and its Go generation name `library.proto` alone. So its six
      servers stay the same.
    - The differential check. A line of `requests.txt` can give a request's `Content-Type` and
      a raw body. `transcoding_compare.py` compares a raw reply's status, its `Content-Type`, and
      its octets. The reference serves `CoverService` too.
    - `docs/transcoding.md` gives each form a row, with the test that covers it.
    New public name: `connect_zig.google_api_httpbody`. Two public types gain a field:
    `connect.server.HttpRequest.raw_content_type`, and the `content_type` of the `.http` decode
    options, which each caller now states. Check: the tests of each form in
    `protobuf`, `connect`, and `connect_colibri`, and their mutations; the example's check;
    `tools/transcoding_differential_check.sh`; `tools/generate_check.sh`; and
    `tools/citations_check.sh`.

67. **Connect over WebSocket, the protocol core** (decision 59). The owner asked for Connect's
    WebSocket streaming on 2026-12-19. This step builds its rules in `connect`, with no HTTP
    library. A later step joins them to colibri's WebSocket connection in `connect_colibri`,
    with the conformance suites and the example.
    - `websocket.zig` reads one whole WebSocket message: its marker, the frame type that its
      codec takes, and its payload. `ServerState` and `ClientState` hold the order of the
      messages of one call. A message after this side's `S` is discarded, since it was on its
      way. `check_response_body` and `check_response_end` hold the count of a response's
      messages to the method's stream type.
    - `websocket_handshake.zig` decides a handshake: 403 for an origin that the deployment does
      not permit, 400 with no token the server serves, and else the upgrade. An error of the
      call itself goes in the `S` message after the upgrade: a method that WebSocket does not
      carry, and a `connect-timeout-ms` that is invalid or 0.
    - `websocket_metadata.zig` writes and reads the Metadata-JSON of an `M` message. A writer
      joins the values of one key, trims each value, and leaves the padding out of a `-bin`
      value. A reader refuses a key in upper case, a key in two entries, a value outside ASCII,
      and text after the array. `websocket_metadata_keys.zig` holds the reserved names, the
      names that the handshake itself uses, and a server's allow list.
    - The close codes: 1002 from a server and 3102 from a client for a protocol error, and the
      code of a call that ends with no `S`.
    New public name: `connect.websocket`, a namespace of the names above, with `metadata` inside
    it. Check: the tests of each rule, each named for its section of the protocol, and their
    mutations against `zig build test-connect`.
68. **Connect over WebSocket, the route on colibri** (decision 60). The server of step 67's
    rules, in `connect_colibri`, over colibri's WebSocket connection, its 101 and its timer
    (colibri's decisions 191 and 192).
    - `websocket_route.zig` holds the struct route and its state. `on_request` decides the
      handshake by step 67's rules and answers 101, or 400 and 403 with no upgrade. An error of
      the call itself goes in band after the 101.
    - `websocket_serve.zig` reads the tunnel: the frames, the messages they make, and the
      handler's calls. It refuses a message out of order, a message past the limit, and a
      message after the client's `C`. It holds the call's timer: the deadline, the Ping at
      each interval, and the wait for the client's Close frame.
    - `websocket_tunnel.zig` holds colibri's connection, the frame that waits for room, and the
      messages that wait behind it: `M`, one `B`, `S`, and the Close frame, in that order.
    - `websocket_headers.zig` joins the handshake's header lines and the `M` message's keys
      into the call's headers.
    - `connect` gains three rules of Connect over HTTP that runner v1.0.8 checks. A server
      answers a `connect-timeout-ms` of 0 with `deadline_exceeded`, and a JSON content type
      whose charset is not UTF-8 with 415 (`server_head.zig`). A client fails a JSON response
      whose charset is not UTF-8 with `internal` (`client_response.zig`).
    - The conformance server serves `ConformanceService` over WebSocket too, and
      `conformance/config.yaml` declares it. The runner moves to v1.0.8, whose suites hold the
      WebSocket cases.
    New public names: `connect_colibri.websocket`, the router entry, which a program that
    serves a browser's client-streaming or bidirectional call needs; `connect_colibri.WebSocket`,
    the settings in the program's context, with `Deflate` and `Encoder` inside it; and the
    field `RouteOptions.request_bytes`, the storage of a function handler's whole request. New
    limits in `connect_colibri/constants.zig`: `websocket_input_bytes`, `websocket_frame_bytes`,
    `websocket_frames_per_callback_max`, `websocket_protocol_lines_max`,
    `websocket_events_per_piece_max`, `websocket_drain_bytes_max`,
    `websocket_compress_len_min`, `websocket_refusal_message_bytes`, and the three defaults of
    decision 60's times. Check: the tests of each file, each named for its section of the
    protocol or of RFC 6455, their mutations against `zig build test-connect-colibri`, and the
    conformance runner in server mode.
69. **Connect over WebSocket, the client on colibri** (decision 61). The client of step 67's
    rules, in `connect_colibri`, over the upgrade of colibri's `client.ConnectionPool`
    (colibri's decision 191, its design §8 step 124).
    - `client_websocket.zig` holds the call: the handshake that `init` builds, the events of
      the exchange that the program passes on, `cancel`, and `read` for the outcome.
    - `client_websocket_send.zig` writes the client's half of the tunnel: the `M` message at
      the 101, each `B` message, the `C` message, the Pong of each Ping, and the Close frame.
      A message that the request buffer does not hold whole leaves as fragments.
    - `client_websocket_receive.zig` reads the server's half: the handshake's response, the
      frames, and each message by its marker and its order. It keeps each `B` message and the
      `S` message as an envelope for the reader of a streamed `ClientCall`. It fails the call
      and closes the connection with the code that the protocol names for each violation.
    - `connect.client.Response` gains the field `end_failure`: what a body that ends with no
      end of its stream fails with. The call sets it, so the reader gives each message that
      arrived and then the tunnel's failure.
    - The conformance client calls a client stream and a bidirectional stream over WebSocket,
      and `conformance/client_config.yaml` declares it.
    - The streaming example's `Chat` over WebSocket runs on the client, in place of frames
      that the example wrote by hand.
    New public names: `connect_colibri.ClientWebSocketCall`, which a program that calls a
    client stream or a bidirectional stream over HTTP/1.1 alone needs;
    `connect_colibri.ClientWebSocketBuffers`, the call's memory;
    `connect_colibri.ClientWebSocketRandom`, the program's random source for the handshake's
    nonce and each frame's masking key; and the field `connect.client.Response.end_failure`.
    Check: the tests of the three files, each named for its section of the protocol or of RFC
    6455, their mutations against `zig build test-connect-colibri`, the example's check, and
    the conformance runner in client mode.
70. **A browser's bidirectional streams, recorded under load** (the owner's request of
    2026-12-19). Steps 68 and 69 hold the routes to the conformance runner and to connect-zig's
    own client, and no browser ran against them. `tools/browser_demo` runs one:
    - `page/` is a browser's page. Its Web Workers call the streaming example's `Chat` with
      Buf's `@connectrpc/connect-web`, each call over one WebSocket connection. Its stages
      raise the calls, the messages in flight on a call, and the length of a message.
    - `demo.py record` runs Chrome with no window on the page, against the example's
      `zig build serve`. It keeps each sample of the page's echoes with the CPU seconds of the
      server and of Chrome's network process. `demo.py render` draws the page from those
      samples with HyperFrames into `examples/streaming/browser.gif`.
    - The example's `serve` takes the page's origin as its second word, which the WebSocket
      routes then permit.
    No new public name. Check: the tests of `page/timeline.js` and of the script in
    `demo_test.py`, their mutations, and a recorded run in which no call fails.

71. **Each full-stack chart draws latency as distributions** (decision 44 as amended on
    2026-12-20). The right panel of `tools/fullstack_chart.py` drew each step's p99 against the
    rate, a line for each server. colibri's WebSocket latency chart draws each server's
    distribution at one rate (colibri's design §8 step 131), and the owner asked on 2026-12-20
    for the same form here.
    - `tools/fullstack/production_step.py` counts each call of a step in a bin of 1/20 of a
      decade of its time, from 1 µs. It reads the time that the load writes to the microsecond.
      The step's line ends with the bins, and `tools/fullstack/climb.py` reads them.
    - The report gains a table of the first round's calls by their time: a row for each step
      of a server's climb, up to its first that failed.
    - `tools/fullstack_chart_latency.py` draws the rows of one rate, a row for each server
      beside its bar: the highest rate at which every server of the chart held its step, or
      the lowest rate where there is none.
    - No measurement is new. Only the first round's steps fall on the same rates for every
      server, so a row is one step of 10 s, and its p99 has no range over the rounds.
    No public name. Check: the tests of the step, the climb, the report, and the chart, their
    mutations, and each chart drawn from the log of a real climb.
72. **The WebSocket route's idle timeout** (decision 60 as amended on 2026-12-20). Decision 60
    left it out, and the owner asked for it on 2026-12-20. Connect's protocol lets a peer
    configure one: with no frame of any kind for that long, a server cancels the call and closes
    with 1011 ("Deadlines and Keepalive").
    - `websocket_timing.zig` holds `Timing`, which moved out of `websocket_tunnel.zig`: the
      spans of the route's one timer, and what the route counts of them. `span` gives the
      soonest of the deadline, the next Ping, and the next check of the idle timeout. `pass`
      counts the timer that passed, and names what it ended. A Ping now leaves when its own
      interval passed, and not at each timer.
    - `websocket_serve.zig` marks each piece of the tunnel as an arrival, and cancels the call
      when `pass` names its idle timeout.
    - `websocket_tunnel.zig` gains `cancel`: it drops the messages that no frame holds yet,
      and must send the Close frame with 1011, with no `S`.
    - The tests' `fill_with_pongs` and `fill_mixed` moved from `websocket_space_test.zig` to the
      shared support, for the new tests.
    New public name: the field `connect_colibri.WebSocket.idle_ns`, which a program needs to
    close a call whose client went silent. New limit in `connect_colibri/constants.zig`:
    `websocket_idle_checks`. Check: the tests of `websocket_timing.zig` and of
    `websocket_idle_test.zig`, each named for its section of the protocol, and their mutations
    against `zig build test-connect-colibri`.
73. **The WebSocket client's keepalive, compression, and back-pressure** (decision 61 as
    amended on 2026-12-20). Step 69's client failed a call whose program read later than its
    response buffer filled, wrote no Ping, and offered no compression. The owner asked on
    2026-12-20 for a wait in place of the failure, a Ping, an idle timeout, and
    permessage-deflate.
    - A message that the response buffer holds, but not in the room that the unread messages
      leave, waits. The call holds the pool's piece that carries it, so colibri reads no more
      of the connection, and takes the piece again at `on_read`, which the program calls once
      it read. A message longer than the whole buffer still fails the call with
      `resource_exhausted` and 1009.
    - A message whose start arrives while the unread messages leave less than the room of its
      envelope's prefix no longer moves octets past the buffer's end once the program read.
    - `ClientWebSocketOptions` names a Ping interval and an idle timeout, each null by default.
      The call reads no clock: it names the span of its one timer with `timer_ns`, and the
      program calls `on_timer` when that span passed. At each interval a masked Ping with no
      payload leaves. A server that sends nothing for the timeout fails the call with
      `unavailable` and 3102, at most a quarter of the timeout late
      (`constants.websocket_idle_spans`).
    - `ClientWebSocketOptions.deflate`, null by default, gives the call the program's decoders
      and encoder. The handshake then offers permessage-deflate with no context takeover either
      way. A 101 that lacks either parameter, or accepts another extension, fails the call with
      `internal` and 3102. The call inflates each compressed message into its response buffer,
      and compresses each `B` message of `constants.websocket_compress_len_min` octets or more.
    - `init` asserts that the request buffer holds the call's longest Close frame, 90 octets.
    New public names: `ClientWebSocketCall.on_read`, which a program needs to take a message
    that waited for room; `connect_colibri.ClientWebSocketOptions`, with `ping_interval_ns` and
    `idle_ns`, which `init` takes after `connect.client.Options`; `ClientWebSocketCall.timer_ns`
    and `on_timer`, which a program that sets either option needs;
    `constants.websocket_idle_spans`; and `ClientWebSocketOptions.deflate`, of the type
    `WebSocket.Deflate` that a route takes, which a program that compresses needs.
    Check: the tests of `client_websocket_space_test.zig`, `client_websocket_timer_test.zig`, and
    `client_websocket_deflate_test.zig`, their mutations against
    `zig build test-connect-colibri`, the streaming example's check, and the conformance
    runner's WebSocket cases in client mode.

74. **The plugin writes the WebSocket routes** (decision 60 as amended on 2026-12-20). A
    program named each WebSocket route by hand, and the owner asked on 2026-12-20 for the
    plugin to write them.
    - The generated `Routes` gains `websocket_routes`: `transport.websocket(App, method,
      Handlers.method, options)` for each method whose path serves no GET, which is each
      method but a unary method with no side effects.
    - `routes` keeps its entries, so a program that serves no WebSocket keeps its table, and
      Zig reads `websocket_routes` only where a program names it.
    - The eliza example serves the generated list, with room for a whole Converse call. The
      streaming example keeps its own list, since its Chat runs behind an interceptor that its
      Sum does not. So does the conformance server, which serves no route on Unimplemented's
      path.
    New public name: the declaration `websocket_routes` of each generated `Routes`, which a
    program that serves a service's streams to a browser needs. Check: the plugin's test of
    the list, its mutations against `zig build test-plugin`, `tools/generate_check.sh`, the
    eliza example's check, and a WebSocket call of Converse against its server.
75. **The owner's rulings on the WebSocket route's times and interceptors** (decision 60 as
    amended on 2026-12-20). The owner ruled three points on 2026-12-20.
    - The defaults of `deadline_ns`, `ping_interval_ns`, and `close_wait_ns` stand, and their
      doc comments say that the owner ruled them.
    - `idle_ns` is 90 seconds by default, three Ping intervals: `websocket_idle_ns_default`.
      The tests of a deadline alone, and of Pings alone, set it to null.
    - The interceptors' `on_finish` runs once for a call that ends with no `S`, when their
      `on_call` ran: `websocket_serve.zig` runs it at the idle timeout, at the client's Close
      frame, at a failed connection, and at colibri's `on_finished` while the tunnel is open.
      `websocket_finish_test.zig` holds the tests.
    New public name: none. The default of the field `connect_colibri.WebSocket.idle_ns` changes.
    New limit in `connect_colibri/constants.zig`: `websocket_idle_ns_default`. Check: the tests,
    their mutations against `zig build test-connect-colibri`, and the conformance runner in
    server mode.

76. **The WebSocket client takes a route's times** (decision 61 as amended on 2026-12-20). The
    owner ruled on 2026-12-20 that `ClientWebSocketOptions.ping_interval_ns` is 30 seconds and
    `idle_ns` 90 seconds by default, the constants a route reads. The tests of a Ping alone and
    of an idle timeout alone set the other to null. The owner also ruled the bound on a
    compressed message's octets: `message_len_max`, with no margin, at both ends. It goes into
    colibri's `websocket` module, which skips that check for a compressed frame, and both ends
    take it with a colibri release that holds it.
    New public name: none. The defaults of two fields of `connect_colibri.ClientWebSocketOptions`
    change. Check: a test of the defaults, its mutations against
    `zig build test-connect-colibri`, and the conformance runner in client mode.

77. **A POST stream's interceptors see the end of a call that its request ended** (decision 60
    as amended on 2026-12-20). The owner ruled on 2026-12-20 that the POST route matches the
    WebSocket route here.
    - A POST route of a type handler declares colibri's `on_finished`. When the call's
      `on_call` ran and the route did not end the call, `on_finish` runs with the code of
      colibri's `server.Result`, as the owner ruled on 2026-12-20: `internal` for `sent`, where
      colibri's error handler answered the route's error; `deadline_exceeded` for a timeout of
      colibri; and `canceled` for each other cancellation. The WebSocket route keeps
      `canceled`, step 75's ruling.
    - `call.Call` keeps a stage, `call.Stage`, which the interceptors' `on_call` and
      `on_finish` set. Each asserts the stage it runs in, so neither runs twice for one call.
    - `route.zig`'s tests move to `route_test.zig`, so the route stays under 500 lines.
      `route_finish_test.zig` holds the new tests, over each stream type that a type handler
      serves and each protocol of a POST. `pull_test_support.zig` gives its fixture to another
      route table, and ends a request with a result.
    New public name: none. Check: the tests, their mutations against
    `zig build test-connect-colibri`, and the conformance runner in server mode.

78. **An interceptor caps a call's time, and an OIDC call ends at its token's "exp"** (decisions
    34, 35, 36 and 60 as amended on 2026-12-20). The owner ruled on 2026-12-20 that the
    WebSocket route runs `on_call` at the client's `M` for every handler, and that a call ends
    when the token that let it in expires.
    - `Context.end_after(span_ns, failure)` caps the call's time from `on_call`. The call keeps
      the limit, `call.TimeLimit`, and the shorter of two spans stands.
    - The WebSocket route runs `on_call` at `M`, for a function handler too, and a refusal
      ends the stream there with `S` and 1000. Its timer counts the limit beside the deadline,
      the Pings and the idle timeout (`websocket_timing.zig`), and the call ends at the limit
      with `S`, the interceptor's error, and 1000.
    - A POST route of a type handler declares colibri's `on_timer`, and sets the request's
      timer when `on_call` left a limit. The stream ends there with the interceptor's error in
      Connect, gRPC, and gRPC-Web.
    - `oidc.Interceptor` passes `end_after` the time to the token's "exp", with the verifier's
      leeway, and `unauthenticated`.
    - The owner ruled on 2026-12-20 on three choices of the step, each as built: the WebSocket
      route sets its timer again at `M`, so the limit counts from `on_call`, and the deadline,
      the Pings and the idle check pass late by what ran before `M`; the span of the OIDC limit
      is "exp" plus the leeway less the verifier's time; and a refusal at `M` sends the
      server's `M` with the headers that `on_call` added, then `S`, then a Close frame with
      1000.
    - `websocket_limit_test.zig` and `route_limit_test.zig` hold the routes' tests, over the
      route table that `route_test_support.zig` now holds for them and for
      `route_finish_test.zig`. `pull_test_fixture.zig` takes the fixture out of
      `pull_test_support.zig`, which stays under 500 lines. The OIDC example's
      `src/expiry_test.zig` ends a POST stream and a WebSocket call at the token's "exp", and
      its `zig build test` runs it.
    New public name: `connect_colibri.Context.end_after`. New limit in `oidc/constants.zig`:
    `ns_per_s`. Check: the tests, their mutations against `zig build test-connect-colibri`,
    `zig build test-oidc` and the OIDC example, and the conformance runner in both modes.

### Step records

Each step records here what was run, on what, and what it printed, once its check passes. Each
ran on Linux x86-64 with Zig 0.16.0.

- **Steps 1 and 2.** `zig build test` printed 24 of 24 tests passed, with the lint. Each
  mutation of a check's commit was CAUGHT once its test existed; the commits list them.
- **Step 3.** `zig build test-protobuf` printed 39 of 39 tests passed.
- **Step 4.** `zig build test-connect` printed 42 of 42 tests passed. `exchange_test.zig` plays
  a client against a server for each protocol, codec, and stream type.
- **Step 5.** `zig build example-eliza` printed "every call answered as expected over h2 and
  h11": Connect POST and GET, a gRPC-Web server stream, a Connect bidirectional stream with a
  trailer, and a gRPC Trailers-Only error. `tools/interop_check.sh` with buf 1.74.0 printed 17
  of 17 calls answered, gRPC's trailers among them.
- **Step 6.** buf 1.74.0 ran the plugin over `examples/proto`, and `tools/generate_check.sh`
  printed "examples/gen matches buf generate". `zig build test-generated` compiles the output,
  `large.proto`'s split pieces among it, and `zig build lint` reads it with every rule and reports
  no finding (decision 17).

- **Step 8.** `zig build examples` printed every call answered over h2 and h11 for `eliza` and
  `streaming`, and over h2 for `interceptors` and `errors`. `tools/interop_check.sh` with buf
  1.74.0 printed 35 of 35 calls answered, Chat's full-duplex check among them.

- **Step 9.** `tools/coverage_check.sh` with buf 1.74.0 printed "every coverage case matches
  Go": 14 cases of `coverage.v1.Everything`, 70 checks against Go's runtime, in each direction
  between binary and JSON. It found three faults, now fixed: float's maximum refused, an Any of
  Empty read differently from Go, and map entries and Any bytes not written as Go writes them.

- **Step 6, later.** Each generated service gains `Routes(transport, App, Handlers, options)`,
  whose `routes` list every method for a transport such as `connect_colibri`, and a unary method
  with no side effects as a GET too. Generated code still imports no HTTP library (decision 2).
  `examples/services/eliza.zig` routes ELIZA through it.

- **Step 10.** `zig build examples` printed every call answered over h2, h11, and h3 for `eliza`
  and `streaming`, and over h2 and h3 for `interceptors` and `errors`. Over h3 that is Connect
  POST and GET, gRPC-Web, gRPC's Trailers-Only errors with their details, and the type handlers
  of Chat and Sum. It found one fault, now fixed: a GET's route read its query from colibri's
  head memory after the head's event, and h3 had reused those octets.

- **Step 7, the server half.** `tools/conformance_check.sh` with runner v1.0.4 printed 2714
  of 2714 cases passed (decision 26), once `rpc.Refusals`, a new public name, answers 405 to a
  DELETE (decision 27). The suite found three faults,
  now fixed. A unary request with no message now fails `unimplemented`, as connect-go answers.
  A compressed message with no coding named now fails `internal`, as gRPC's Message-Encoding
  and Connect's Streaming-Request ask. A gRPC error after response headers keeps its own head.
  `connect_colibri` gains `Call.request_headers`, `Call.request_query`, and a context's
  `message_receive_limit`. It also gains 16 KiB of trailer room, for details that echo headers.

- **CI across languages and against a baseline.** `tools/interop_languages_check.sh` printed 507
  calls passed: Go's connect-go in five modes and grpc-go, connect-es in five, grpcio, and tonic
  (decision 29). It found the example server hanging a connection past its eight sockets, which
  it now accepts and closes, and which `tools/interop_check.sh` checks. `tools/perf_check.sh`
  counts 24 operations (decision 30). CI runs each check of `tools/ci.sh --list` as its own job.

- **Closed enums and unchecked strings.** The plugin resolves `enum_type` and
  `utf8_validation` (decision 23). `proto.EnumDescriptor` gains `closed` and `names`, and
  `proto.Kind` gains `unvalidated_string`. `tools/coverage_check.sh` printed 117 checks passed,
  eight of them binary cases checked against upb 5.29.3. Strings of 32 bytes and longer are
  checked with stdx's vector UTF-8 check, shorter ones with the standard library's.

- **`ClientCall`.** `connect_colibri.Exchange`, `ExchangeWith`, and `ExchangeBuffers` become
  `ClientCall`, `ClientCallWith`, and `ClientCallBuffers`, so the client's side of a call reads as
  the pair of the server's `Call`. The records above keep the names of their day.

- **The gRPC client.** connect-zig pins colibri `2cf693b1`, whose client holds a response's
  headers and trailers in buffers (colibri decision 152). `connect_colibri.Exchange` reads its
  headers through `Headers.get` and a gRPC status through `Trailers.get`, and
  `ExchangeBuffers` takes `headers` and `trailers` in place of `values`. `wanted_names` leaves
  the root's list. `zig build example-eliza` reads a gRPC unary and server stream over h2, h11,
  and h3, and `example-github` reads gRPC errors that follow response headers.

- **A GitHub-style example.** `zig build example-github` runs one session against
  `github.v1.RepositoryService` and `IssueService` over h2 and h3: tokens, a rate limit, pages,
  an update mask, a private repository, a client stream, and a server stream.
  `tools/interop_check.sh` calls it with `buf curl` in gRPC and gRPC-Web. It found a fault in
  colibri's h3 client, which panics on a status its enum lacks, such as 429; the rate-limit step
  runs over h2 alone until colibri fixes it.

- **h3 on the socket server.** `tools/interop_check.sh` calls Introduce with `buf curl --http3`
  in Connect, gRPC, and gRPC-Web, under the test identity, beside the h2 and h11 calls (decision
  28).

- **Compression, later.** `connect` gains `ZstdEncoder`, `ZstdDecoder`, and `Encoders`; the gzip
  `encoder` of `Reply`, `client.Options`, and `connect_colibri.Codings` becomes `encoders`,
  `accept`'s `can_compress` becomes `encoders`, and `compression.compress_gzip` becomes
  `compression.compress` (decision 10). `tools/interop_check.sh` reads a zstd answer with curl.

- **colibri v0.14.0 and `colibri.Server`.** Both socket servers run on `colibri.Server`; the
  example server serves h11 and h2 over TLS and h3 under the test identity (decision 31).
  `tools/interop_check.sh` calls it over https and passes; `tools/interop_languages_check.sh`
  runs 507 scenarios across Go, TypeScript, Python, and Rust over TLS, all passing.
  `zig build example-github` runs the rate-limit step over h3 too, now that colibri's h3 client
  reads 429. The server set the endpoint's `ecn`, since v0.14.0's server read each datagram's
  ECN codepoint and left the endpoint's flag at false.

- **colibri v0.14.1.** colibri's server sets `ecn` itself, so the example server drops its own.
  The pin moves with colibri's: Rotor v0.9.0 for the examples, chapulin v0.3.0 through colibri.
  `tools/interop_check.sh` passes, h3 calls among them, as do `zig build test`, the 507
  scenarios across languages, conformance 2714/2714, and the perf gate.

- **One generated file per .proto file.** The plugin writes each .proto file as one
  `<file>.pb.zig`, and the file-length rule skips `.pb.zig` (decision 17). `coverage.proto`'s 28
  files become one of 814 lines. `zig build test` passes, and `tools/generate_check.sh` matches.

- **The public API audit.** The owner ruled a TigerStyle-first audit of the public API on
  2026-11-07. `connect` exports the error sets its functions return (`get.Error`,
  `timeout.Error`, `protocol.Error`, `error_json` and `end_stream`'s `EncodeError` and
  `DecodeError`, `trailers.Error`) and `BrotliDecoder`; `protobuf` exports `WireType`.
  `client.read` becomes `client.Response.init`. `Reply.head` takes a `server.Body`, `.plain` or
  `.compressed`, which `Prepared.body()` gives. `Call.set_header` becomes `add_header`, and
  `EnumDescriptor.names` becomes `contains`. `ClientCall(method, options)` replaces
  `ClientCallWith`, with `ClientCallOptions` (decision 19). The Any types are a `[]const type`
  (decision 21). A struct argument past 16 bytes goes by `*const`. `trailers_max` stays.

- **The library runs on any event loop.** The owner ruled on 2026-11-08 that connect-zig's library
  names neither Rotor nor colibri's `colibri` module (decision 32). The `layering` lint rule
  reports a reference to either in `src/`. A `rotor.Loop` and a `colibri.Server` planted in
  `refusal.zig` each failed the lint.

- **pepegrillo 9ae244b and the performance appendix.** connect-zig moves to the pepegrillo commit
  colibri pins, whose API follows its 2026-11-07 audit: `lint.Scope` replaces `lint.scope.Scope`,
  and no lint verdict changes. `zig build guide` installs pepegrillo's performance method, and
  `docs/performance.md` holds connect-zig's appendix to it. `zig build lint` and the commit lint
  pass.

- **colibri v0.15.0 and stdx 0c0ba95.** connect-zig pins colibri v0.15.0 (`de74e9c5`) and the
  stdx commit it pins, so the build holds one stdx. colibri's step 45 renames reach the programs:
  `server.Router(App, table, options)`, `server.Engine(.{})` with an `Instant`,
  `client.ConnectionPool(.{})`, and `http.Status` as an enum. `connect` keeps the status as a
  number, and `connect_colibri` converts it at colibri's edge. stdx's decoders take methods, and
  `json.Item` is `json.TextReader.Item`. Every check passes, and no instruction count moved:
  `zig build test`, conformance 2714/2714, the 507 scenarios across languages, coverage, and
  interop. Colibri's client tries TCP first now; the h3 rounds offer h3 alone and check the
  protocol they spoke, so they still run h3.

- **The protobuf fast paths.** The owner approved an audit's nine fixes on 2026-11-08. Four
  benchmark messages that each hold one kind of field joined the four of `bench/inputs.zig`, and
  stdx builds ReleaseFast in the benchmark. A proof harness compares each fast path with a
  reference that steps one octet at a time. The fixes then landed one commit each: repeated items
  encode from their slice, a child's length is guessed at 2 octets, short strings are checked for
  ASCII a word at a time, base64 tries the standard alphabet first, a `Lazy` child encodes
  through its pointer, varints of one and two octets are written and read inline, the next packed
  element is read inline, and a JSON member's name is matched against comptime names. Per
  operation, from the first baseline to the last: large binary encode 2,161,408 to 901,289
  instructions (-58.30%), large binary decode 1,213,474 to 786,889 (-35.15%), deep binary encode
  21,511 to 13,548 (-37.02%), small binary decode 738 to 525 (-28.86%), large JSON decode
  13,135,358 to 10,832,454 (-17.53%). JSON encode moved by +0.81% at most. `zig build test`,
  `tools/coverage_check.sh`, and `tools/bench_check.sh` pass.

- **Client-side full-duplex.** The owner approved on 2026-11-09 the first of three client
  commits: a streamed `ClientCall` over colibri v0.15.0's pieces (colibri decision 153; decision
  18 as amended). New public names:
  - `connect_colibri`: `ClientSendError` and `full_duplex` at the root; `ClientCall`'s
    `init_stream`, `start`, `sender`, `Sender` with `send` and `close_send`, `on_headers`,
    `on_body` and `on_body_taken`, and its fields `id` and `reader`; `ClientCallOptions.pool`;
    `ClientCallBuffers.piece`.
  - `connect`: `client.write_message`; `client.Response.feed` and `end_body`;
    `client.Incoming.streamed`.

  No existing name changed. `zig build example-streaming` gains a streamed round over each of
  h2, h11, and h3. Chat runs in Connect, gRPC, and gRPC-Web: over h2 and h3 each answer arrives
  before the next line goes, and over h11 every line goes first. Sum hands each number as a
  piece of its own.
  `zig build test`, `zig build -Drelease`, `tools/generate_check.sh`, and `tools/perf_check.sh`
  pass, with no instruction count moved. `tools/interop_check.sh` printed 48 calls answered,
  conformance 2714 of 2714, and `tools/interop_languages_check.sh` 507 calls passed.

- **Step 7, the client half.** `tools/conformance_check.sh` runs runner v1.0.4 in client mode
  against `zig build conformance-client` (decision 26 as amended): 8264 cases in Connect, gRPC, and
  gRPC-Web, over h11, h2, and h3, in cleartext and over TLS, proto and JSON, identity, gzip, and
  zstd, every stream type, Connect GET, timeouts, cancels, and the 1 MiB receive limit. 7349
  pass, and the rest fail on purpose, listed with their reasons in
  `conformance/client_known_failing.txt` and `client_known_flaky.txt`. The server still passes
  2714 of 2714. The suite found these faults in `connect`'s client, now fixed:
  - a program could add 8 headers, and the runner sends 9; `extra_headers_max` is 16;
  - a compressed end-stream message, trailers frame, or Connect error body was read compressed;
  - an error body's null, missing, or unknown code read `unknown`, not the HTTP status's code,
    and an end-stream's `"error": null` failed the stream;
  - a message past the client's receive limit failed `internal`, not `resource_exhausted`, and a
    Connect unary body was not bounded at all;
  - a 200 response of another media type or codec was read as the protocol's;
  - a head's `grpc-status` counted even when a body or trailers followed it.

- **ELIZA over `std.Io`, with no Rotor.** The owner ruled on 2026-11-09 that it lands before
  v0.1.0, to prove decision 32. `examples/std_io_server.zig` drives colibri's `server.Engine` over
  Zig 0.16's `std.Io`: one task owns the engine. An acceptor, a reader for each socket, and a
  50 ms ticker send it messages through one bounded `std.Io.Queue`. It serves h11 and h2 in
  cleartext, with no TLS and no h3. `examples/std_io.zig` starts it on port 0 and drives a
  `client.ConnectionPool` over a `std.Io` TCP socket. No public name changed. Check: `zig build
  example-std-io`, which `zig build examples` runs, answers six calls over h2 and over h11, and
  sees an idle socket close at the first-request deadline. `zig build test` printed 80 of 80
  steps and 183 of 183 tests passed; `zig build -Drelease` and `tools/interop_check.sh`, 48 calls,
  pass.

- **The client against servers in other languages.** The owner approved on 2026-11-09 the third
  of three client commits, the mirror of decision 29: connect-zig's client calls servers in other
  languages, across the protocol and every type (decision 29 as amended). `interop/` gains a
  server beside each client: connect-go and grpc-go, connect-node, grpcio, and a serve mode of
  connect-rust, each over TLS with the test identity. `examples/interop_client.zig`, which `zig
  build interop-client` builds, drives one pool per run with the conformance client's transport
  (decision 32). No public name changed. Check: `tools/interop_servers_check.sh`, which
  `tools/ci.sh` runs as `interop-servers`, printed 782 calls passed: 238 against connect-go, 33
  against grpc-go, 238 against connect-node, 33 against grpcio, and 240 against connect-rust.
  connect-go and connect-node answer chat over HTTP/1.1 with 505, so the client leaves it out
  there. `zig build test` printed 86 of 86 steps and 212 of 212 tests passed;
  `tools/interop_languages_check.sh` still prints 713 calls passed, and `tools/interop_check.sh`
  passes.

- **Compress when asked.** The owner ruled on 2026-11-09 that a client compresses each request
  message in the coding it asked for, as connect-go does (decision 22 as amended).
  `connect.client.Options` gains `compress_len_min`, default 0; no name changed. A server's
  replies keep their floor of 1 KiB. Conformance's client half printed 8204 of 8264 passed, the
  rest known failing: the 855 cases of a Connect unary request in gzip or zstd now pass. The
  server passes 2714 of 2714, `tools/interop_check.sh` 48 calls,
  `tools/interop_languages_check.sh` 713, and no instruction count moved, since no benchmark
  compresses.

- **Response cardinality.** The owner ruled on 2026-11-09 that a client checks the count of a
  unary or client-stream response's messages. `connect.WireFormat` gains the field
  `stream_type: ?StreamType = null`, which `client.request` sets from the method, and
  `client.Response.next` then fails a second message, or a success with none, `unimplemented`:
  gRPC's statuscodes.md names a response cardinality violation so, at the client, and connect-go
  reads it the same way. An error with no message keeps its own code. No name changed; a
  server's `WireFormat` leaves the field null. Conformance's client half printed 8252 of 8264
  passed, 48 more; the 12 left are known failing. The server passes 2714 of 2714,
  `tools/interop_check.sh` 48 calls, `tools/interop_languages_check.sh` 713, and no instruction
  count moved.

- **Lowercase header names in the library.** The owner ruled on 2026-11-09 that
  `connect_colibri`'s `ClientCall.init` writes each request header name in lowercase, as h2 and
  h3 carry it (RFC 9113 §8.2.1, RFC 9114 §4.2), so a program's own names and its interceptors'
  may take any case. A name with an uppercase letter goes into `ClientCall.names`, a new field of
  `constants.client_header_name_bytes`, 1 KiB, and no allocator; a lowercase one is used as it
  is. The conformance client's copy goes. Conformance's client half still printed 8252 of 8264
  passed, the server 2714 of 2714, `tools/interop_check.sh` 48 calls, and
  `tools/interop_languages_check.sh` 713. No instruction count moved.

- **The lint reads `conformance/`.** The owner ruled on 2026-11-09 that the conformance programs
  keep the tree's rules. `build/lint.zig` scores `conformance/` and passes it to the rules, which
  read it as `examples/`, and `conformance/gen` as `examples/gen`. denied-words skips
  `conformance/proto`, connectrpc's copy. Its findings are fixed: `echo.zig`'s `add_each`
  (complexity 21) and `unary.zig`'s `server_stream` (18) are split, and the local buffers the
  undefined-fill rule names move to the container, or are written whole. No public name changed.
  Conformance printed 2714 of 2714 and 8252 of 8264, `tools/interop_servers_check.sh` 782 calls,
  `tools/interop_check.sh` 48, and `tools/interop_languages_check.sh` 713. No instruction count
  moved.

- **JSON integers as the mapping reads them.** The owner ruled on 2026-11-09 that
  `json_scalar.parse_integer` refuses what the proto3 JSON mapping and Go's protojson refuse. Its
  general path read a string's text with the standard library's parsers, which took "+1",
  "1_000", "0x10", and "007". It now takes a JSON number alone (RFC 8259 §6), in a string or not,
  and reads its digits exactly once the exponent moves the point, as Go does: "1e2", "1.0",
  "10e-1", and "-0" are integers, and "9.223372036854775807e18" is maxInt(i64), which the old path
  rounded through an f64 to 2^63 and refused. The fast path refuses a leading zero, and the proof
  harness's reference follows the new rules with code of its own. Go 1.24 with protobuf v1.36.12
  gave each verdict. No public name changed. `tools/coverage_check.sh` printed 123 checks passed,
  with the case `coverage/integer_forms`, which the clients of `interop/` echo too:
  `tools/interop_languages_check.sh` prints 758 calls passed and `tools/interop_servers_check.sh`
  831. Conformance printed 2714 of 2714 and 8252 of 8264. The general path stays out of line; the
  varints JSON decode takes 1.39% more instructions, inside the gate, so the baseline stays.

- **colibri v0.15.1.** colibri's client hands a response's status through when it is three
  digits, whatever its value (colibri's ruling on RFC 9110 §15), so a status of 800 reaches
  connect-zig, which maps it to unknown (Connect protocol, "HTTP to Error Code"). The 12
  `nonexistent-http-status-code` cases leave `conformance/client_known_failing.txt`, which is
  empty now. Conformance printed 2714 of 2714 and 8263 of 8264, the last a flaky timing case.

- **Long streams.** The owner ruled on 2026-11-09 that a long stream's handler gives one
  message at a time, for server and bidirectional streams (decision 33). New public name:
  `Next`. `connect.server.Reply` gains `envelope_of` and `ending`, and writes each envelope and
  each stream's end as one slice. A route with `next` declares colibri's `on_writable`, holds
  one envelope that found no room, and builds the stream's end once. connect-zig pins colibri
  v0.15.2 (`a2bda1e`) and the stdx commit it pins, `57a7040`, so the build holds one stdx
  (decision 10).
  - `zig build test-connect-colibri` runs 22 tests of a route with `next` through colibri's
    router and an engine each test controls: 200 notes through 256 octets of response memory,
    over an engine that copies each run and over one that holds each run until its
    acknowledgment. A sweep of 40 stream lengths makes the stream's end find the memory full.
  - colibri's `end` and `trailers` return `error.Full` or `error.NoSpaceLeft` and leave the
    response as it was. The route then returns from `on_writable` and makes the call again at
    the next one, as colibri's usage guide states for v0.15.2. A test of this route found the
    `error.Full` case on colibri's branch, before the tag.
  - The demo's Countdown is a handler with `next`. `zig build examples` runs it over h2, h11, and
    h3 in memory, and `tools/interop_check.sh` reads a Countdown from 200000 with buf curl:
    about 1.6 MiB through 64 KiB of response memory, in Connect, gRPC, and gRPC-Web over h2, and
    in gRPC over h3.

- **base64 from stdx.** The owner approved on 2026-11-10 the move from `std.base64` to stdx's
  `base64` module, which colibri v0.15.2's stdx commit `57a7040` holds (decision 10 as
  amended). The `protobuf` and `connect` modules import it, and so does the benchmark's copy of
  `protobuf`. Each base64 value goes through one encoder or decoder, and a long one through one
  encoder in pieces of 60 letters, which the `undefined-fill` rule keeps under a cache line.
  - A sweep compares stdx's decoder with `std.base64`, the reference of
    `protobuf_fast_path_test.zig`, over every text of up to four letters and each letter at each
    place of longer text. Both accept and refuse the same texts and give the same octets.
  - Connect's error details and gRPC's "-bin" values now refuse a text whose pad characters do
    not complete a quantum, such as `/w=`, and a URL-safe letter, as before.
  - Mutations, 17, each CAUGHT, on the alphabet, the padding, the room, and the input of each
    encoder and decoder.
  - The judge, CI's `perf` job: large JSON decode -7.19% instructions, large decode+walk -5.95%,
    large JSON encode -0.80%. No other operation moved.

- **JSON encode reads a repeated or lazy field in place.** A profile of the tree message's JSON
  encode, on stdx `8eefa96`, put about 73% of its time in stdx's `TextWriter`: about 2.3 ns for
  each brace or bracket, and 7.4 ns for each name. connect-zig's own 27% was a copy of each
  node's repeated field, and a recursive frame that held the iterator a program's message never
  uses. `write_fields` now passes a repeated or lazy field by pointer, and the iterator's loops
  run out of line. On x86-64-v3 the tree's recursive frame shrinks from 168 to 96 octets.
  - The judge: tree JSON encode -1.28% instructions; no other operation moved past 0.05%.
  - A new test writes JSON for a message decoded from binary, with an array and a map.
  - stdx's session takes the rest to the owner: a cheaper step for a brace or a bracket, and a
    name call for octets that need no escape.

- **colibri v0.16.0.** connect-zig pins colibri v0.16.0 (`b6049724`), and the stdx (`1d1b46f8`)
  and Rotor v0.10.0 (`93398588`) it pins, so the build holds one copy of each (decision 10). The
  library's API does not change; the programs do:
  - `colibri.Server(capacity, .private)` replaces `ServerOf`, and takes the router in `init`.
    `.private` runs on Rotor, so `build.zig` passes `.rotor = true` to colibri only when
    connect-zig is the root build, as it asks for Rotor itself (decision 32).
  - `ServerConfig.unix_seconds`, which colibri's TLS session tickets carry, and `engine` for
    `endpoint`. `server.Instant` is `server.Timestamp`. The pool and Rotor's loop take their
    options by pointer.
  - `std_io_server` shuts a socket's write side at the engine's `half_close` (colibri decision
    160), and keeps reading.
  - colibri's h11 server now reads, or closes in stages, a body it answered early, so the
    conformance server's unexpected-verb case leaves `conformance/known_flaky.txt`.

- **colibri v0.16.1.** connect-zig pins colibri v0.16.1 (`14ae68a9`) and the stdx it pins
  (`89a021c3`). chapulin v0.5.0 and Rotor v0.10.0 stay, and colibri's API does not change. The
  owner ruled on 2026-11-11 that v0.1.0 ships on this stdx.
  - A bytes field's JSON goes through stdx's `TextWriter.base64` (stdx decision 73), which
    writes the letters straight into the text. The loop of 60-letter pieces leaves
    `json_scalar.zig`. Connect's error details keep their loop: they are unpadded, and the new
    call pads.
  - stdx's reader returns a string with no escape as a slice of its input (stdx decision 74).
    connect-zig's readers do not change.
  - Mutations, 2, each CAUGHT: a bytes field written as hexadecimal, and as a plain string.
  - The judge, CI's `perf` job on `ce62759`: JSON encode takes 42% to 70% fewer instructions on
    each of the eight messages, and JSON decode 12% to 22% fewer. No binary operation moved.
    `bench/instructions.txt` holds the new counts.
  - CI's `bench-compare` job, run 86: connect-zig's JSON decode is faster than Buffa's on 7 of
    8 messages, and its JSON encode on 5 of 8. The tree message's JSON encode still takes about
    three times Buffa's time. The README's tables and chart come from this run.

- **The package builds for a project that fetches it.** `build.zig` imports the helpers of
  `build/`, and `.paths` of `build.zig.zon` did not name that folder. `zig fetch` keeps only the
  files the list names, so a project that depended on connect-zig by URL could not compile its
  build script. No check saw it: each one built the whole tree.
  - `.paths` names `build`.
  - `tools/package_check.sh`, the `package` check of `tools/ci.sh`, packs the tracked files,
    fetches them into a new project, and builds it. The project imports `protobuf`, `connect`,
    and `connect_colibri`, and installs the plugin.
  - Mutation, 1, CAUGHT: with `build` out of `.paths`, the check fails with
    "unable to load 'lint.zig'".

- **The `oidc` module** (step 11, decision 34). The owner ruled on 2026-11-11 that it ships in
  v0.1.0, and named its two option types `VerifierOptions` and `InterceptorOptions`. A `Verifier`
  checks a JWT bearer token with chapulin's `jws` calls, at chapulin's main (`17fd1f0b`) with
  `JWS=on`, and `Interceptor` refuses a call with no valid token.
  - Files: `token.zig` splits a token and reads its header, `jwks.zig` reads a JWK Set into the
    key forms chapulin takes, `claims.zig` reads the claims, `verifier.zig` orders the checks,
    and `interceptor.zig` holds the interceptor and `bearer_token`. `reader.zig` is stdx's JSON
    decoder with one difference from `json.TextReader`: a string longer than its storage is an
    item, not an error, so a JWK Set with a certificate chain reads.
  - Known answers: RFC 7515 appendix A.2 (RS256) and A.3 (ES256), and RFC 8037 appendix A.4
    (EdDSA), each through `Verifier.verify` under the RFC's key. `tools/oidc_vectors.py` signs
    RS256 tokens with OpenSSL under keys of 1024, 2048, and 4096 bits; the verifier does not keep
    the first. The tests sign ES256 and EdDSA tokens with Zig's standard library, so each
    signature chapulin checks comes from another implementation.
  - Tests, 46, for each refusal: the form, the header, the key a header names, the
    signature, the issuer, the audience, "exp" and "nbf" with the leeway at each side of its
    bound, each rule of a JWK, the paths the interceptor excludes and its challenge.
  - Mutations, 103, each CAUGHT by a test, on each check of the six files. Five more only
    stopped the compiler, and each has a form among the 103 that compiles.
  - One `verify` took about 32 µs with RS256 under a 2048-bit key, 41 µs with ES256, 88 µs with
    EdDSA, and 153 µs with RS256 under a 4096-bit key. That is ReleaseSafe on an arm64 Mac that
    ran other builds, so each number is an upper bound there.
  - `oidc` links chapulin's main, and colibri v0.16.1 links chapulin v0.5.0. So no program links
    `oidc` beside a colibri module yet, and the module's tests give the interceptor a call type
    of their own.

- **A request context for each call** (step 12, decision 35). The owner asked how a handler
  reads the claims, and chose on 2026-11-11 a typed value on the route over a `State` for each
  interceptor and over a generic `Call`. The owner then named it `RequestContext`, over `Local`
  and `Locals`. Step 13 renamed it `Values`, read with `ctx.values`, and ended the hook's extra
  parameter; this record keeps the names of its day.
  - `RouteOptions.RequestContext` is a struct whose fields each have a default. Each call's
    state holds one, and colibri sets that state to its defaults at each request, so each call
    starts with `.{}`. `Call.request_context(T)` returns it, after an assertion compares `T`'s
    name with the route's.
  - An interceptor's `on_call` or `on_finish` takes the request context when it declares one
    more parameter. The chain counts a hook's parameters at compile time. A hook with two, or three
    for `on_finish`, runs as before.
  - `oidc.Claims` owns a copy of the subject and of the payload, and room for a lookup's
    string: about 4.4 KB, 1.3% of a call's 326 KB with the default sizes. `verify(token,
    *Claims)` writes into it, and empties it after a refusal. The interceptor verifies into
    `request_context.oidc`, and leaves it null on an excluded path or a refusal.
  - `Claims.string`, `integer`, and `holds` read one member of the payload when asked, and the
    last of a name that appears twice (RFC 7519 §4). stdx's typed decoder refuses the members
    a struct does not name, which every token holds, so a struct of claims would need a walker
    of its own.
  - Tests: two bidirectional streams interleave through colibri's router, and each of six
    callbacks reads its own call's value; each entry of the router serves two calls, and each
    starts with the defaults; a function handler reads the value its interceptor wrote. In
    `oidc`: two calls keep their own claims beside a refused third, and each lookup, its
    types, its bounds, and its duplicates.
  - Mutations, 29, each CAUGHT by a test: the hooks with and without the request context; the
    pointer and the type check of `Call.request_context`; each lookup's types, bounds, and
    duplicates; the claims `verify` writes and empties; and the interceptor's clears. A test that puts the
    value only in a nested array came from the one a first run did not catch.

- **A handler takes ctx, request, and response** (step 13, decision 36). The owner found the
  split of connect-go cleaner than one object for the call, and approved each signature by
  card on 2026-11-11. `Call`, `Sender`, and `Receiver` go from the root.
  - `context.zig` holds the views: `Context`, `AnyRequest`, `AnyResponse`, `Request(T)`,
    `RequestStream(T)`, `Response(T)`, and `ResponseStream(T)`. Each holds a pointer to the
    call the route keeps, which `call.zig` still writes, so no write path changed.
  - The per-call values of step 12 move to `ctx.values(T)`, and `RouteOptions.RequestContext`
    becomes `RouteOptions.Values`. A hook takes no extra parameter for them: a library's
    interceptor names the program's type, as `oidc.Interceptor(Values, options)` does.
  - One change from the approved cards: a stream's `on_end` takes the request with no
    message too, `(app, ctx, state, request, response)`. The conformance server echoes the
    request headers at a client stream's end, one with no message among them, and connect-go
    keeps the request headers readable to the end as well.
  - The examples, the conformance server, and the tests move to the new signatures. The
    conformance helpers take the context, the request, or the response each needs, no longer
    the whole call.
  - `context_test.zig` drives a unary call, a GET, a client stream, a server stream, and a type
    handler's `on_end` through colibri's router. Its engine keeps each response header and
    trailer, so each view's reads and writes are checked where the client would see them.
  - Mutations, 24, each CAUGHT by a test: each member of each view, the counts, and the
    outcome `on_finish` sees. A test of the response stream's headers and trailers came from
    the two a first run did not catch. One more gave a hook a second view of the same call,
    which behaves the same, so it is no mutation and is not counted.

- **Binary encode counts or writes, chosen at compile time.** Buffa led binary encode on 7 of
  8 messages. A profile of Small's encode, and then its disassembly, showed why each field cost
  about 65 instructions: the encoder's `Sink` tested at run time whether it wrote, and kept a
  count of the octets while it wrote them. `Sink` now takes its mode at compile time (commit
  `c416354`), so the compiler builds each message's walk once to count and once to write.
  - The judge, CI's `perf` job on `c416354`: binary encode takes 33.24% fewer instructions on
    strings, 28.27% on small, 21.13% on deep, 16.96% on large, 16.25% on varints, 15.09% on
    medium, 3.02% on tree, and 0.30% on packed. No other operation moved past 0.03%.
    `bench/instructions.txt` holds the new counts.
  - A second change followed from the same disassembly (commit `764ee37`). Each scalar field
    built its tag at run time: the wire type went to a stack slot and came back before it
    joined the field's number. `Sink.tag` now takes both at compile time, and writes one
    constant varint. The judge on `764ee37`: binary encode takes 5.11% fewer instructions on
    small, 3.86% on strings, 3.55% on varints, 3.37% on large, 3.28% on deep, and 3.00% on
    medium; tree did not move. From the baseline before both changes, small went from 382
    to 260 instructions, and strings from 1125 to 722. Mutations, 5 on the two tag paths, each
    CAUGHT.
  - CI's `bench-compare` of that run, on an EPYC 7763: connect-zig's binary encode is faster
    than Buffa's on small, deep, varints, tree, and packed, and slower on medium, large, and
    strings. The README's tables came from another machine, an EPYC 9V74, so one later run
    refreshed each cell: run 97, on `52fc27a` and an EPYC 7763. Buffa is faster in 6 of the
    README's 16 cells there, and was in 7 in run 86. The three runs of that day ran on three
    CPUs, and Buffa's ratios moved with each, so the README names its run's machine.
  - A trial that copied a string of up to 32 octets with two loads and no call did not pay on
    a local counter: 1.6% fewer instructions on strings, 3.7% more on deep. It was dropped.
  - Mutations, 7, each CAUGHT: each count of the counting walk, the write of a value, and the
    restore of the writer when a child's length guess fails.
- **`oidc` beside `connect_colibri`, on colibri v0.16.2.** connect-zig pins colibri v0.16.2
  (`03d56223`); stdx `89a021c3` and Rotor v0.10.0 stay. colibri v0.16.2 pins chapulin v0.6.0
  (`17fd1f0b`), the commit connect-zig already pinned, and its request for chapulin's
  TCP object now holds `JWS=on` and `SCRAM=on` (colibri decision 162). `build/chapulin.zig`
  copies that request key for key, so a program links one chapulin object.
  - `examples/oidc.zig` runs a client against `services/account.zig`, a generated `Routes`
    behind `oidc.Interceptor`, over h2 and h3. Status answers with no token, since its path is
    excluded. Whoami is refused with no token, an expired one, and one for another audience, each
    with RFC 6750's challenge, and answers a valid token with its subject, email, and role.
    `services/issuer.zig` stands where the provider would be. It changes its key between the
    rounds: the verifier refuses the new key's token, reports its keys stale, takes the new
    JWK Set, and then takes the same token.
  - This is the first program that compiles `oidc.Interceptor` against `rpc.Context`,
    `rpc.AnyRequest`, and `rpc.AnyResponse`. Until now two chapulin objects kept `oidc` and
    `connect_colibri` out of one binary, and the interceptor's tests used views of their own.
  - `tools/package_check.sh` imports `oidc` beside `connect_colibri` in the fetched project,
    and calls `Verifier.init`. `tools/interop_check.sh` reads Status and Whoami's refusals
    from the socket server with curl and `buf curl`: 401 with the challenge in Connect, and
    `unauthenticated` in gRPC and gRPC-Web.
  - The example server's `App` holds the verifier, and each server starts it before it takes
    a call. `build/examples.zig` builds the servers on a host target alone, where `oidc` exists.
  - Mutations, 6, each CAUGHT. The request without `SCRAM=on`, and with `KEYLOG=on`: the link
    fails with "duplicate symbol definition". No excluded path, no challenge header, claims
    dropped after a valid token, and a lookup of a string before another lookup: the example
    fails.

- **Medium binary against Buffa** (steps 14 and 15, decision 37). The owner wrote on
  2026-11-13 "we need to beat buffa on binary encoding and decoding for medium size docs".
  - Encode, commit `69595b7`: a flat child, with no message and no repeated field, is
    measured before it is written, and no longer moves. The judge on `69595b7`: medium binary
    encode takes 6.21% fewer instructions, and no other operation moved past 0.1%.
  - Decode, commit `e491ebc`: `decode_into`, which the benchmark takes before its binary
    walk. The judge on `e491ebc`: binary decode+walk takes fewer instructions on medium
    (41.32%), deep (38.75%), large (33.53%), packed (21.17%), and tree (18.26%). Two counts
    rose past 2%. Medium binary decode took 4.72% more, because the benchmark now calls
    `decode` from fewer places; with the old calls the library counted the same, on an M1.
    Tree's JSON decode+walk took 2.51% more, from the iterator's inline items check.
  - CI's `bench-compare` on `e491ebc` ([run 43441672466](https://github.com/c4milo/connect-zig/actions/runs/43441672466)),
    an EPYC 9V45. Buffa's time over connect-zig's, medium: decode+walk 1.06, from 0.78 in run
    97; decode 1.22; encode 0.74. Decode+walk elsewhere: large 1.18, deep 1.21, tree 0.73,
    packed 0.64. Buffa still leads binary encode on medium, deep, tree, and packed.
  - Each fast path, switched off, counted under callgrind in an x86-64 container on the
    owner's Mac, built for x86-64-v2: the flat child, medium binary encode +7.35%; the inline
    items check, binary decode+walk +86.22% on packed, +26.59% on large, +22.66% on medium,
    and +8.35% on tree, with tree's JSON decode+walk 3.18% lower.
  - Tries that lost, each dropped: varints of three to eight octets read and written as one
    word, which took 11% to 15% more cycles to decode on an M1; a copy of short strings with
    no call, which took small 22% more cycles; a packed record's varints written in room
    checked once, 6% more instructions on large and packed; a long varint written with no
    length first, on x86-64 2.78% more on medium and 22.44% more on varints.
  - `bench/instructions.txt` holds the judge's counts of `e491ebc`, which `1fac7e6` repeats.
  - Encode on x86, commits `34558ab` and `d648336`. On x86-64 under callgrind, Buffa ran
    14,432 instructions for medium binary encode and connect-zig 12,173, yet connect-zig took
    16% to 26% longer on CI's x86 runners. Its writer lived in memory: `varint_long` took the
    writer's address, so each write stored the length and the next loaded it. An M1 hides that
    wait, and its cycles had put connect-zig ahead. `varint_long` now takes the buffer and the
    position by value, and the writer's small calls are inline. `varint_len` also divides by 7
    with a multiply and a shift.
  - Both, measured on a branch before they landed, with the owner's word. [Run
    43472841911](https://github.com/c4milo/connect-zig/actions/runs/43472841911) ran on a Xeon
    8573C, the CPU of `69595b7`'s run: medium binary encode went from 771 to 683 ns, against
    Buffa's 646 ns, so Buffa's time over connect-zig's went from 0.84 to 0.94. It read 1.03 on
    a Xeon 6975P-C in the run before. The judge: binary encode takes fewer instructions on
    varints (22.52%), packed (15.95%), small (12.69%), strings (9.70%), and medium (7.27%), and
    more on large (2.00%) and deep (1.38%). Large's count is the price of the inline writer:
    its packed loop calls no function now, and its walk takes more instructions to set up.
  - Tries that lost on x86-64-v2: the reader's `varint_long` by value, 20% to 44% more
    instructions to decode, since its two-part result came back through memory; and a flat
    child written once behind a one-octet length, 2.8% more on medium.
  - Varints and the iterator, commits `9e5ce7a`, `b63de14`, and `214d579`. A packed record's
    varints are read with the position in a local, so no element waits for a stored position.
    Binary encode writes a varint of three or four octets inline, as samples, counts, and ids
    are. A field's stored items answer their end with no call.
  - JSON encode, commit `b636a88`. The owner wrote on 2026-11-13 "we also need to win on json
    encode speed over Buffa". The encoder calls each method of stdx's `TextWriter` inline, and
    stdx did not change.
  - The judge on `b63de14`, [run 43604260449](https://github.com/c4milo/connect-zig/actions/runs/43604260449),
    against the baseline before the four commits. Binary encode takes fewer instructions on
    medium (21.54%), varints (10.24%), large (4.79%), small (3.96%), and packed (2.43%). Binary
    decode+walk takes fewer on packed (32.86%), medium (13.89%), large (8.14%), and tree
    (1.35%). JSON encode takes fewer on deep (23.10%), small (20.13%), varints (17.86%), tree
    (16.47%), strings (15.43%), large (9.68%), and medium (6.00%). The largest rise is 0.95%,
    on deep binary encode. `bench/instructions.txt` holds these counts.
  - The same run's `bench-compare`, on an EPYC 7763, the CPU of run 97. Buffa's time over
    connect-zig's, from run 97 to this run: medium binary encode 0.86 to 1.16, medium
    decode+walk 0.78 to 1.46, and packed decode+walk 0.62 to 1.19. JSON encode: small 0.83 to
    0.87, deep 0.76 to 0.84, and strings 0.88 to 0.92. Buffa still leads JSON encode on those
    three, on tree (0.47), and on packed (0.96).
  - Two times rose on x86 while their instructions fell, and an M1 shows neither. Large
    binary encode took 73.2 µs on `b636a88` and 81.5 µs on `b63de14`, on the same CPU, with
    4.79% fewer instructions. Tree's binary decode+walk took 9.6 µs in run 97, before
    `decode_into`, and 13.8 µs in this run, with 19.36% fewer instructions. Both causes are
    open.
  - The x86 lab, with the owner's word: a branch whose one CI job builds the benchmark of the
    tree and of the tree with each of a set of patches, runs each three times on that one
    runner, and prints each operation's lowest time. [Run
    43607446083](https://github.com/c4milo/connect-zig/actions/runs/43607446083) ran on an EPYC
    9V45. It never lands.
  - The writer's length stored once. Each inline write did `writer.len += n` after it stored
    octets through the buffer. A store through `[]u8` may be the length itself, so the
    compiler read the length again from memory, and each write waited for the one before it.
    The out-of-line `varint_long` returned the length in a register, so the inline paths of
    three and four octets were the slower ones on x86. Each write now reads the length once,
    stores its octets, and stores the length. In the lab, medium binary encode went from 416
    to 347 ns; no other encode moved past 4%. Mutations, 13, each CAUGHT, after a new test of
    the room a fixed-width value needs.
  - A run's next tag read with no copy of the reader. To learn whether a run of records went
    on, `decode_into` copied the reader, read a tag from the copy, and copied it back: two
    copies through memory at each record. It reads the tag in place now, and moves the
    position back when the tag is another field's. In the lab, binary decode+walk took 10.8%
    less time on medium and 9.0% less on large, with 0.53% fewer instructions on medium.
    Mutations, 5, each CAUGHT.
  - The lab also placed tree's cost: `decode_into` alone took 3.66 µs and the walk 4.69 µs. A
    walk that read the stored nodes in place took 1.74 µs: the iterator's `next` returns each
    56-octet node by value, and the walk copies it three times. Large binary encode showed no
    loss there: the wide varint path was 4.5% faster than the path before it on that CPU.
  - The judge and the times of both fixes, on `c3ad49d`, [run
    43609978018](https://github.com/c4milo/connect-zig/actions/runs/43609978018). No count
    moved past 2%: deep binary encode takes 1.88% more instructions and packed binary
    decode+walk 1.71% more, and tree's binary decode+walk takes 1.76% fewer.
    `bench/instructions.txt` holds these counts. `bench-compare` runs on an arm64 runner too
    since `d44aa02` (decision 16), a Neoverse-N2. There, from the run before to this run,
    binary encode went from 680 to 575 ns on medium and from 51.2 to 43.3 µs on large, and
    medium's decode+walk from 877 to 808 ns. On a Xeon 8573C, Buffa's time over connect-zig's
    is above 1 in each of the README's 16 cells: binary encode reads 1.44 on medium and 1.33
    on large, where the same CPU read 1.32 and 1.10 before the fixes. So the loss on large
    binary encode was the length read again from memory.
  - A run of messages counted with no call. Before `decode_into` reads a run of messages
    that hold runs of their own, it counts the run's records, and the count called
    `Reader.skip` for each one. A message's record is length-delimited, so the count reads
    that length itself, and calls `skip` for a group alone. The lab's second round, [run
    43613206326](https://github.com/c4milo/connect-zig/actions/runs/43613206326), ran on an
    EPYC 9V74 and on a Neoverse-N2: tree's binary decode+walk took 21.5% and 9.1% less time,
    and large's 5.1% and 2.7% less. On x86-64-v2, tree takes 10.22% fewer instructions.
    Mutations, 3, each CAUGHT, after a new test of a counted run of groups.
  - Messages in place (step 16), ruled by the owner on 2026-11-14. The first round of the lab
    placed tree's cost in the walk: `next` returned a 56-octet node by value, and the walk
    copied it three times. `next` now gives a message as a pointer into `items`, or into the
    iterator's slot for a message of a view, and answers the end of a view with no call. The
    benchmark's walk reads each field of messages so, as Go's reads a slice of pointers and
    Buffa's a vector by reference. The lab's second round timed this as a second method,
    `next_ptr`, which the owner then folded into `next`. With the run counted with no call,
    binary decode+walk took less time on tree, 55.5% on the EPYC 9V74 and 45.6% on the
    Neoverse-N2, and on large, 27.5% and 15.1%; medium moved less than 5%. On x86-64-v2, the
    change alone takes 21.33% fewer instructions on tree and 3.93% fewer on large. The
    encoders, the plugin, and the conformance server read messages through the pointer; the
    plugin copies a descriptor where it keeps one. Mutations, 7, each CAUGHT.
  - The judge and the times of both, on `989d740`, [run
    43622491626](https://github.com/c4milo/connect-zig/actions/runs/43622491626). Binary
    decode+walk takes 26.88% fewer instructions on tree and 5.80% fewer on large, and tree's
    JSON decode+walk 4.12% fewer; no count rose past 0.5%. `bench/instructions.txt` holds
    these counts. Buffa's time over connect-zig's for tree's binary decode+walk reads 1.79 on
    a Xeon 6975P-C and 2.01 on the Neoverse-N2, where run 116 read 0.85 and 1.10; large's
    reads 1.50 and 1.63.
  - JSON on arm64. The owner asked on 2026-11-14 whether connect-zig beat Buffa on arm64 as on
    x86-64: binary yes, JSON less, with Buffa faster on 14 of 48 rows on the Neoverse-N2 of run
    119 against 9 of 48 on x86-64. A local counter, callgrind in a linux/arm64 container on the
    owner's Mac, counted both runtimes. JSON encode runs fewer instructions than Buffa on every
    message but tree, so its loss there is in cycles, which callgrind does not show; stdx's
    session measured TextWriter at 4.3 instructions a cycle on an N2. JSON decode ran 13% to
    32% more instructions than Buffa on small, varints, tree, and packed.
  - JSON decode reads the transcoder's binary one level (decision 9, amended). On x86-64-v2 it
    takes fewer instructions on tree (23.26%), deep (17.07%), large (13.94%), and medium
    (8.20%), and on arm64 alike; the largest rise is 0.36%, packed. Tree's JSON decode on arm64
    now runs 0.91 of Buffa's instructions, from 1.15. Packed, small, and varints hold no nested
    message and did not move: their cost is in reading numbers, a later step.
  - JSON arrays of numbers transcode packed (decision 9, amended again). The transcoder wrote
    each element of an array as a record of its own, so the decode read a tag, matched the field,
    and widened the view once for each element. A field the descriptor packs is now one packed
    record. On x86-64-v2: packed JSON decode takes 17.57% fewer instructions, and 27.57% fewer
    with every field read; medium 7.00% and 10.83%; large 10.02% with every field read. Large's
    JSON decode alone takes 0.53% more: each of its records' 8 values closes a record of its
    own. arm64 moves alike. Mutations, 5, each CAUGHT, after a test of a repeated enum's null.
  - The judge on `80b8e69`, [run
    43646988363](https://github.com/c4milo/connect-zig/actions/runs/43646988363): packed JSON
    decode takes 17.67% fewer instructions, 27.64% with every field read, medium 7.03% and
    10.86%, large 11.05% with every field read; large's JSON decode alone moved 0.08%.
    `bench/instructions.txt` holds these counts. On a Xeon 6975P-C, connect-zig is faster than
    Buffa in each of the README's 16 cells.
  - JSON encode on the N2, with the owner's word, in the lab: stdx main `22f5139`, past stdx's
    decision 77, makes JSON encode beat Buffa there on small (1.18), deep (1.08), and packed
    (1.13), where connect-zig's pin `89a021c` lost them; strings (0.89) and tree (0.48) still
    trail. It reaches connect-zig when colibri pins it. The numbers went to stdx's session.
  - The judge on `808a25e`, [run
    43642289829](https://github.com/c4milo/connect-zig/actions/runs/43642289829): JSON decode
    takes fewer instructions on tree (23.07%), deep (17.25%), large (14.92%), and medium
    (8.12%), and no count rose past 0.5%. `bench/instructions.txt` holds these counts. Buffa's
    time over connect-zig's for JSON decode, on the Neoverse-N2, from run 119 to this run:
    tree 1.22 to 1.53, deep 1.32 to 1.55, large 1.05 to 1.20, medium 1.51 to 1.61.

- **colibri v0.16.3, with stdx `22f5139`.** connect-zig pins colibri v0.16.3 (`6ff19aa4`) and the
  stdx it pins, `22f5139`, which is stdx's main of 2026-11-14. colibri's API does not change, and
  chapulin v0.6.0 stays. The owner asked on 2026-11-14 to nudge colibri for a release with stdx's
  main, and colibri cut v0.16.3 from v0.16.2 with that one change.
  - The new stdx holds its decisions 76 to 79: the TextReader's token queue, the JSON writer's
    write-back of its state, `TextWriter.member_*` and `TextReader.next_items`, and the base64
    option `pad_bits`. connect-zig's code needs no change for any of them.
  - On x86-64-v2 under callgrind, the new stdx alone takes connect-zig's JSON decode 11% to 34%
    fewer instructions (tree 33.78%, deep 30.17%, packed 26.63%) and its JSON encode 3% to 12%
    fewer; no count rises. On the Neoverse-N2, the lab measured JSON encode beating Buffa on
    small, deep, and packed with this stdx.
  - connect-zig keeps its own base64 fallback: stdx's `.pad_bits = .drop` costs about 18
    instructions a bytes field on a valid text, and the fallback costs none (owner, 2026-11-14).
  - The JSON encoder opens a `Lazy` child's object with `TextWriter.member_begin_object` (stdx
    decision 78): one call writes the member's name and the brace. Deep's JSON encode takes 8.65%
    fewer instructions on x86-64-v2, and no other count moves. A scalar member through
    `member_*` took small's and varints' JSON encode 5% to 10% more instructions, and an optional
    message field 0.09% more, so both keep `name` and `write`.
  - The judge on `493b3e0`, [run
    43657281850](https://github.com/c4milo/connect-zig/actions/runs/43657281850), with this pin
    and the member call: JSON decode takes 10% to 34% fewer instructions (tree 34.02%, deep
    30.19%, packed 26.08%), and JSON encode 2% to 13% fewer (deep 13.34%, packed 11.85%, small
    11.19%). No binary count moved past 0.1%. `bench/instructions.txt` holds these counts.
  - Run 129 timed the same commit on an AMD EPYC 9V45 and on a Neoverse-N2. On the N2,
    connect-zig is faster than Buffa in each of the README's 16 cells, and in JSON encode of six
    of the eight messages. On the AMD, Buffa leads deep's binary encode (0.87), as on each run on
    that CPU.

- **A fetched project serves and calls, on colibri's exported modules** (decision 39). The owner
  chose on 2026-11-14 to prove the package before v0.1.0, and to decide its build API now, not
  at the move to colibri v0.17.0.
  - `build.zig` exports colibri's `server`, `client`, `http`, `tls`, and `colibri` modules, and
    takes the option `rotor`, which it passes to colibri. A dependent's default stays
    `rotor = false`, so it fetches no Rotor.
  - `tools/package_check.sh` builds the README's steps in a fetched project. It installs the
    plugin with `zig build plugin`, runs `buf generate`, and builds `greet-server` and
    `greet-client` with `.rotor = true`. The server serves `greet.v1.GreetService/Greet` on
    `colibri.Server`, in cleartext. The client calls it over h2 in Connect and in gRPC, on
    `colibri.Client`, and curl calls it in JSON over h11.
  - The first run found a fault that the README taught: a handler's `app` parameter shadows a
    global `app`. The README's server now names its global `state`.
  - The README's step 1 imports the colibri modules from connect-zig, and step 2 installs the
    plugin in a step of its own. Step 4 serves the router on `colibri.Server`, and step 5 names
    `colibri.Client`.
  - TLS and h3, the same day: the owner asked why the server ran in cleartext, and chose TLS
    and h3. The check copies `examples/testdata/tls` into its project (decision 25 as amended).
    The server presents that identity. The client trusts its CA and runs a round over h2 and a
    round over h3, each on a `colibri.Client` of its own, and checks the protocol of each round.
    curl calls over h11 with `--cacert`. The README's step 4 shows the TLS form first.
  - CI's package job failed on `c7bf280`, [run
    43660036629](https://github.com/c4milo/connect-zig/actions/runs/43660036629). Zig 0.16's
    x86_64 backend, which builds Debug on x86-64, placed the client's global off its type's
    alignment, and Rotor's loop stopped on an assertion in `layout.take`. Each global of the
    check, and of the README's server, now states its alignment (pepegrillo's
    `static-alignment` rule), which the lint does not read inside a script.
  - In a linux/amd64 container, `c7bf280`'s client stops on the same assertion, and the new one
    starts its loop. Rosetta has no `epoll_pwait2`, so the run goes no further there. In an
    arm64 container, on Ubuntu 24.04 and 26.04, the client reads every answer over h2 and h3.
  - Mutations, 2, each CAUGHT: a server with no identity, and a server with no h3.

- **Each example a project** (step 19, decisions 41 and 42). The owner ruled on 2026-11-14 that
  each example is a Zig project of its own, on a shared harness, and that each owns the schema
  it is about.
  - `examples/harness` holds colibri's in-memory links, `Rounds(App, Router)`, `Call`, `Served`
    for `zig build serve`, the test identity, and chapulin's hook. Its two sides are plain
    structs, and the route table reaches the server through a type-erased reference, so each
    function scores 15 or less.
  - Eleven projects: quickstart, protobuf_messages, sans_io_call, eliza, streaming,
    interceptors, errors, github, oidc, std_io, and socket_server. `demo.proto` split into the
    streaming, interceptors, and errors schemas. A service is generic over the program's `App`,
    which holds its room in a field named after it, so `socket_server` joins every service
    under one router.
  - Each project's `zig build test` runs its check, and `zig build serve -- [port]` serves its
    service over TLS on h11, h2, and h3, under the test identity. The owner chose on 2026-11-14
    that each example is a program to play with.
  - The root's `zig build examples` runs each project's build as a child, with `--system` on
    the root's `zig-pkg` and the root's cache. A project's own `zig build` fetched 559 MB
    before; the child builds fetch nothing.
  - Every project asks connect-zig with the same options. Other options make Zig build a second
    `connect` module, and the compile fails with "file exists in modules". `eliza` and the
    harness take a `rotor` option, so `std_io` builds them with no Rotor (decision 32).
  - `tools/package_check.sh` builds `examples/quickstart` against a fetched copy, and its
    generated code must equal the fetched plugin's. No program source lives in a script.
  - The lint matches a directory at any depth, so `src` named each project's `src/`. The four
    library-only rules and the library's import rule now exclude `examples`; `magic-numbers`
    and `global-state` read each project, and each `gen/`.
  - One check went: `streaming`'s client interceptor counted responses in statics. A client
    interceptor gets no context in `connect_colibri`, so it cannot count without one. The
    program checks each response's status itself.

- **The library's rules on every tree** (step 20, decision 42). `magic-numbers` and
  `global-state` read `bench/`, `conformance/`, and `tools/`, beside `src/`, each `gen/`, and each
  example project. Before the change they found 52 and 34 in `bench/`, 4 and 71 in
  `conformance/`, and 32 and 37 in `tools/`; now none.
  - Each program allocates one `State` from `init.arena` before the first call. The
    conformance client's transport is a `Transport` struct, which the interop client holds too.
  - The benchmark's buffers moved from statics to the heap. On x86-64-v2 under callgrind, 46 of
    48 operations moved less than 0.1%. Medium binary decode+walk took 30 instructions more
    (+0.19%), and small JSON decode 3 more (+0.11%): with a static, LLVM folded the buffer's
    address into the alignment of `decode_run.zig`, and a heap buffer computes it at run time,
    as a program's own storage does. No library code changed.
  - The benchmark's message values stay named constants in `bench/inputs.zig`, which the Go and
    Rust benchmarks cite as their source.

- **OpenTelemetry's trace export** (step 21, decision 40). `examples/otlp` serves
  `TraceService/Export` of opentelemetry-proto v1.11.1 and `otlpstore.v1.SpanStore/Received`.
  Its check exports a checkout trace of three spans over h2 in gRPC, over h11 in Connect, and
  over h3 in gRPC, and reads every export back each time.
  - `interop/otel` exports spans with OpenTelemetry's Go SDK v1.47.0 and its gRPC exporter, with
    gzip, over TLS under the test CA, through the socket server. Each span comes back equal to
    the one the SDK ended: IDs, parent, name, kind, times, every attribute kind with the slices,
    events, links, and status. `tools/interop_check.sh` runs it.
  - The check moved from `tools/interop_languages_check.sh`, as design §8 first said, to
    `tools/interop_check.sh`: the languages check runs the interop server of `tools/`, and the
    receiver is an example, which the socket server serves.

- **A client interceptor's context** (step 22, decision 44). A client interceptor's hooks get
  the value that the call's `init` takes, of the type `ClientCallOptions.Context` names.
  - `examples/interceptors` counts each response again, as it did before step 19: `Count`
    adds to the program's `Tally`, one `State` field, through each call's `*Tally`. The check
    asks for 3 responses a round, each with HTTP 200.
  - Every call that names no context passes `{}`: the examples, the conformance client, the
    interop client, and the README's steps.
  - The test of a streamed call reads what its interceptor saw through the call's context, in
    place of two thread-local statics.

- **colibri v0.17.0** (step 24, decision 45). colibri v0.17.0 (`9d17c88a`), with chapulin v0.8.0
  (`c45f661d`), Rotor `f2890f5`, and stdx `22f5139`, the pins colibri names.
  - The move ran on a branch at each of colibri's sub-step commits, and reported what the API
    left out. colibri took two of the reports before the tag: one stdx pin for colibri and
    connect-zig, since two stdx in one program failed to link, and the kept octets of a body
    given once more at its end.
  - Counted on x86-64-v2 under callgrind, a routed call took: small Connect 77,238 instructions
    on v0.16.3 and 3,935 on v0.17.0; small gRPC 77,728 and 4,430; medium Connect 100,878 and
    27,344; medium gRPC 101,336 and 27,806. The codec's 48 counts did not move.
  - A copy of the body into the call's state cost the same within 0.7%, and needed a public
    option to size it, so the route reads the body in place.
  - Every router names `header_bytes = 0`, and an error handler takes the request context. A
    test's request event gives `body` a reader of its own, `std.Io.Reader.fixed(&.{})`.
  - Mutations, 10 of 10 CAUGHT: the first piece taken for the body, no piece kept, a longer
    piece taken for the last, a body with no octets never served, a stream's cut envelope not
    kept, a body cut inside an envelope accepted, `drain` that reads nothing, a done call that
    drains nothing, and each of the two counters `on_request` sets left as it was.

- **What conformance suite v1.0.7 asks of the client** (step 25). Runner v1.0.7 in client mode
  failed 58 to 60 of its 8232 cases, in three groups.
  - A Connect GET's query, 10 cases. The suite now checks the order the protocol gives:
    `connect`, `base64`, `compression`, `encoding`, then `message` ("Query-Get"). `write_query`
    wrote `encoding` before `base64`.
  - gRPC-Web's Trailers-Only, 46 cases. A stream that ends with no message carries its status
    and its trailers in the HTTP head. The library read the status there already. The
    conformance client reported the trailers of the body's frame alone, so it now reports the
    head's fields when the head holds `grpc-status`.
  - A reset stream, 2 to 4 cases a run, in "Timeouts" against the reference gRPC server over
    h2. That server ends a call at its deadline with a reset whose code is CANCEL, and the
    reset may arrive before the client's own timer runs. The client then answered
    `unavailable`, where the suite takes `deadline_exceeded` alone.
  - `failure_of` now reads the reset's code. gRPC's table maps h2's codes (PROTOCOL-HTTP2.md,
    "Errors") and h3's (gRFC G2, "Errors"): CANCEL and H3_REQUEST_CANCELLED give `canceled`,
    ENHANCE_YOUR_CALM and H3_EXCESSIVE_LOAD `resource_exhausted`, INADEQUATE_SECURITY
    `permission_denied`, and each other code `internal`. Before, each reset gave `unavailable`.
  - colibri's response names no HTTP version. h2's codes end at 0xd and h3's start at 0x100, so
    one table reads both.
  - The conformance client keeps the call's deadline, since the library reads no clock. Past
    that deadline it reports a call the server canceled as `deadline_exceeded`, as grpc-go's and
    grpc-java's clients do. A program with a deadline of its own must follow the same rule.
  - With the four changes, runner v1.0.7 passed its 8232 client cases, and its "Timeouts" suite
    alone 8 times of 8. The pinned runner v1.0.4 passed its 8264.
  - Mutations, 28 of 28 CAUGHT: 2 on the query's order, 8 on the trailers' source, 11 on the
    reset's code, and 7 on the deadline's rule. The two on the query first passed in a copy of
    the tree whose cloned `.zig-cache` gave a false hit. An empty cache caught them.

- **brotli written** (step 26, decision 10 as amended). On colibri v0.17.1 and stdx v0.1.1.
  - `connect.BrotliEncoder` is stdx's encoder at level 1 with WBITS 17. It takes 519 KiB, where
    the gzip encoder takes 293 KiB and the zstd encoder 1.4 MiB. `Encoders.brotli` places it, and
    `writes`, `compress`, and `choose` take br as they take gzip and zstd.
  - `Encoders` grew from two pointers to three, 24 octets. So `compression.compress`,
    `compression.choose`, and `Encoders.writes` take it as `*const Encoders`, and the server's
    head passes its options by pointer. By value, a routed call took 5 instructions more in
    Connect and 8 more in gRPC. By pointer it takes 12 and 16 fewer than before the step: small
    Connect 3,934 to 3,922, and small gRPC 4,434 to 4,418, on x86-64-v2 under callgrind. The
    codec's 48 counts did not move.
  - The tests' shared codecs hold the encoder, and a decoder of the encoder's window alone. The
    decoder a program places takes 19.5 MB, which overruns the reach of thread-local data on
    aarch64 Linux beside the zstd decoder. With the two, the test binary's thread-local data
    takes 14.0 MiB of the 16 MiB that reach allows, and its tests pass on aarch64 Linux.
  - Both conformance programs place the encoder, and both features files declare
    `COMPRESSION_BR`. Runner v1.0.4 then ran 3536 server cases, where it ran 2714, and 10758
    client cases, where it ran 8264. Each passed. The runner's reference server and client read
    and write br with a Go library.
  - One client run of three failed 2 of the 10758 cases, on a Mac whose load was near 45. Both
    were identity cases of a half-duplex stream over h11 against the reference gRPC server, with
    "invalid Read on closed Body": the race `client_known_flaky.txt` describes, in two other
    suites. Those cases alone passed 6 runs of 6, and a full run beside the client of the commit
    before passed each case.
  - `examples/socket_server` reads and writes br, and `tools/interop_check.sh` asks it for a br
    answer that curl decodes.
  - CI's [run 156](https://github.com/c4milo/connect-zig/actions/runs/43956832740) on
    `2e31fdb` agreed: 3536 and 10758 cases, curl's read of a br answer, the tests on the arm64
    runner, and on the judge 10 to 22 instructions fewer for each routed call (small Connect
    4,204 to 4,194, small gRPC 4,711 to 4,699).
  - Mutations, 12 of 12 CAUGHT: br written never, always, and when the zstd encoder is placed;
    the window at WBITS 18; level 5; the gzip encoder in br's arm; the export gone; the
    conformance client's refusal of br; and no encoders handed to a POST's choice, to a GET's
    choice, to a unary reply, and to a stream's reply. The GET's was NOT CAUGHT first: no test
    asked a GET for a compressed answer, and one does now.

- **A message with no member in one call** (a hot-path change, `docs/performance.md`). On stdx
  v0.1.1, whose `TextWriter.empty_object` writes `{}` in one call (stdx decision 82).
  - `write_message` tests each field as its writer does, and writes `{}` through
    `empty_object` when no field writes a member. An empty `Any` takes the same call. The tree
    benchmark holds 341 messages, and 256 of them write no member.
  - Local judges, under callgrind: tree JSON encode 64,928 to 47,626 instructions on
    x86-64-v2 (26.65% fewer), and 57,175 to 42,177 on aarch64 (26.23% fewer). Small, strings,
    and varints JSON encode take 2 more for each message, +0.05% to +0.16%, and large on
    aarch64 2 more for each of its 1000 records, +0.07%. No other count moved.
  - CI's judge on `22b3767`, on x86-64-v3, in
    [run 43982316500](https://github.com/c4milo/connect-zig/actions/runs/43982316500): tree
    JSON encode 64,670 to 47,880 instructions, 25.96% fewer. Small, strings,
    varints, and deep JSON encode took 2 more, large 2,002 more, medium 14 more. The baseline
    now holds these counts, and with them the cost of stdx v0.1.1 below.
  - Mutations, 8 of 9 CAUGHT: the test always true, the test inverted, and each of the five
    kinds of field left out of the test. The one NOT CAUGHT never calls `empty_object`, and
    writes the same text: the judge catches it once the baseline holds the new counts.

- **colibri v0.17.3 and stdx v0.1.2** (decision 10). colibri v0.17.3 (`2c2144db`) holds the
  two changes that the runner's pin at v1.0.7 waited for, and pins stdx v0.1.2 (`f45a045e`).
  - Over h11, a head says `Connection: close` only when its route ended the response as the
    head goes out, so a stream that answers early keeps its connection. colibri's router sets
    the new `server.ResponseHeader.request_body` for this; no program here calls the engine's
    `respond` itself. The `streaming` example's streamed round over h11 passes again.
  - colibri's router waits for room to write an answer that has no entry, where it cancelled
    the request.
  - Runner v1.0.7's server half, with br declared, runs 3714 cases: 39 runs of 40 passed each
    one. One run failed one h11 case, a Connect server stream that ends at once with an error:
    Go's client read "unexpected EOF", the fault of v0.17.0, now rare. 60 runs with traces did
    not show it again. colibri's session has the report.
  - CI's judge in run 160: a small routed call takes 8 instructions more, +0.19%, and a medium
    one 2 fewer. No codec count but base64's moved past 0.03%.

- **base64's pad bits in stdx's decoder** (decision 10 as amended on 2026-11-10). On stdx
  v0.1.2. proto3 JSON reads a last base64 letter whose pad bits are set, as protobuf's parsers
  do. connect-zig read such a text in a fallback of its own, after stdx's decoder refused it.
  stdx's `pad_bits = .drop` now drops the bits, and the fallback's four functions go.
  - stdx v0.1.1 made the decoder's `init` inline, but kept its options, and whether the CPU has
    AVX2, in fields of one or two bits. Zig 0.16 stores such a field at its width and loads it
    as an octet, and LLVM carries no such store to the load. So a decode knew its options at
    compile time only when each was zero. stdx v0.1.2 keeps each as a whole octet.
  - CI's judge counted large JSON decode at 4,969,617 instructions on stdx v0.1.1, 8 more for
    each of its 1000 bytes fields than on stdx `22f5139`; the baseline holds that count.
  - Local judges, with stdx v0.1.2's decoder: large JSON decode takes 26 instructions a field
    fewer than the fallback's code on x86-64-v2, and 8 more on aarch64; 5 of those 8 come from
    the function's shape once the fallback's call goes.
  - CI's judge on x86-64-v3, in
    [run 160](https://github.com/c4milo/connect-zig/actions/runs/44007655863), with the pin of
    colibri v0.17.3: large JSON decode 4,969,617 to 4,952,616 instructions, 17 fewer a field,
    and 9 fewer than on stdx `22f5139`. The run holds the pin and this change together.
  - Mutations, 4 of 4 CAUGHT: pad bits refused, the standard alphabet alone, padding required,
    and a refused text passed as an empty field.

- **Runner v1.0.7** (step 25, decision 26 as amended on 2026-11-16). On colibri v0.17.3.
  - `tools/conformance_check.sh` downloads runner v1.0.7 for Linux-x86_64, pinned by SHA-256.
    In server mode it passes `--parallel 16`: the runner's default follows the CPU count, and
    the server's router holds 16 calls.
  - With br declared, the server half runs 3714 cases, and the client half 10711.
    `client_known_flaky.txt` lists none: v1.0.5 removed the "Client Message Size" suite whose
    case it held, and runner v1.0.7 refuses a pattern that matches no case.
  - On this Mac the client half passed all 10711 cases. The server half passed every case in 39
    runs of 40, and failed one h11 case in one run with "unexpected EOF". The cause was the
    conformance server's idle wait of 1 s, against Go's 90 s: with 50 ms, about 200 cases a run
    failed the same way. The wait is now 30 s, colibri's default, with 512 sockets for the
    grpc-go client's connections: 8 runs of 8 passed every case. At 30 s with 128 sockets, the
    grpc-go client's cases failed to connect.
  - CI's run 173 failed one h11 client-stream case with "unexpected EOF". The server closed a
    connection that Go's client opened and kept, at the first-request wait of 5 s. At 50 ms,
    24 h11 cases failed in one run. Both waits are now 120 s, past Go's 90 s.
  - `tools/conformance_report.awk` reads both runners' names for the grpc-go peer: v1.0.4's
    "(grpc)" and v1.0.7's "grpc-reference-".

- **Route tables in the routed call** (step 27). On colibri v0.17.3.
  - Each implementation built a router of one route, and connect-go none: its benchmark called
    the handler itself. So the routed call held no routing cost.
  - The small message's call now runs in tables of 1, 16, and 225 routes: 1, 4, and 15 services,
    each of as many methods. The echo method's service holds it and `Filler<j>` methods, and
    each service `bench.v1.Filler<i>` holds `Call<j>` methods. The calls never reach those.
  - colibri finds a route by binary search over each segment's sorted literals, connect-rust by
    a hash map of the whole path, and Go's `ServeMux` by a tree of maps.
  - 225, not 256: colibri v0.17.3's router does not compile a table of 256 routes, since two of
    its functions switch over each route with Zig's default branch quota. colibri's session has
    the report, and the largest table moves to 256 at the release that fixes it.
  - A quick local run on an M1 Pro, from 1 to 225 routes: connect-zig's call took 11% to 13%
    more time, connect-rust's 1% more, and connect-go's moved within its noise.
  - The local judge on x86-64-v2, small Connect call: 3,962 instructions with 1 route, 3,988
    with 16, and 4,203 with 225 (+6.1%); gRPC 4,458, 4,485, and 4,699 (+5.4%). Of the 241 more
    at 225 routes, about 110 are the binary search's steps, about 13 instructions each, about
    40 a copy that the one-route build left out, and about 30 calls that the compiler no longer
    inlines into the larger router.
  - CI's [run 164](https://github.com/c4milo/connect-zig/actions/runs/44014548420) on `cc20a73`.
    The judge, x86-64-v3: the small Connect call takes 4,224 instructions with 1 route, 4,264
    with 16, and 4,432 with 225 (+4.9%); gRPC 4,730, 4,770, and 4,937 (+4.4%). The baseline holds
    the new rows. Times, from 1 to 225 routes: connect-zig's call took up to 14% more on the
    EPYC 9V74 and 8% more on the Neoverse-N2, connect-rust's up to 3%, and connect-go's up to 2%.
- **The full stack** (step 28). On colibri v0.17.3.
  - CI's [run 168](https://github.com/c4milo/connect-zig/actions/runs/44024752259) on `8cf269e`,
    an EPYC 9V45. At 16 spans, connect-zig answered 52,806 calls a second at 19.0 µs of CPU a
    call, and the Collector 23,695 at 42.0 µs. At 512 spans, connect-zig answered 1,607 at
    620.0 µs, and the Collector 1,275 at 785.0 µs.
  - The check found a copy in colibri's body path whose cost grew with the square of a body's
    pieces (colibri v0.18.1, below).
- **The production model** (step 29). The 516 connections, the 70/25/5 mix, and the 100 ms
  limit were chosen on 2026-11-17.
  - A local run on an M1 Pro, in a Linux VM, on colibri's fix `ed40807`: connect-zig held
    712,098 spans a second, at p99 33 ms with its core 99% busy, and the Collector 213,620, at
    p99 27 ms with its core 85% busy. On v0.17.3, connect-zig's CPU grew faster than its load,
    from 38% busy at 213,600 spans a second to 79% at 284,800, where calls were refused.
  - The sink holds about 480 MiB from its start: about 0.5 MiB for each of 528 connections, and
    about 3 MiB for each of the 64 calls that it holds at once.
  - CI's [run 170](https://github.com/c4milo/connect-zig/actions/runs/44077206597) on `253404b`,
    on colibri v0.18.1. On an EPYC 9V74, connect-zig held 569,536 spans a second at p99 1.46 ms,
    and the Collector 213,580 at p99 20.71 ms. On a Neoverse-N2, connect-zig held 712,014 at
    p99 18.65 ms, and the Collector 142,400 at p99 14.31 ms. `tools/fullstack_chart.py` draws
    the README's charts from the job's output.
- **Servers in Rust** (step 30). CI's
  [run 172](https://github.com/c4milo/connect-zig/actions/runs/44093381647) on `c2c75dd`.
  - Over TLS, on a Xeon 6975P-C: connect-zig held 854,352 spans a second, the Collector 213,600,
    and Vector 71,200. On a Neoverse-N2: 712,000, 142,400, and 53,400.
  - In cleartext: connect-zig held 854,352 and 712,032, the Collector 213,600 and 142,404, and
    Rotel 284,800 and 213,604.
  - Vector spent 8.99 µs of CPU a span on x86-64 and 13.54 µs on arm64, and grew to 1,471 MiB
    and 709 MiB. Rotel spent 3.02 µs and 4.51 µs. Rotel's p99 stayed near 41 ms from 53,400
    spans a second up, on both machines, and Vector's passed 40 ms at about the same rate.
  - The steps grow by up to half, so run 172's ratios could be off by half. Now three halvings
    follow the first failure (decision 44). CI's
    [run 177](https://github.com/c4milo/connect-zig/actions/runs/44148697298) on `ca4bea6`, on
    an AMD EPYC 7763 and a Neoverse-N2: over TLS, connect-zig held 551,704 and 694,200 spans a
    second, the Collector 186,896 and 204,700, and Vector 57,834 and 66,748. In cleartext,
    connect-zig held 640,800 and 783,184, the Collector 169,116 and 195,800, and Rotel 222,488
    and 222,478.
- **Other Connect libraries** (step 31). CI's
  [run 182](https://github.com/c4milo/connect-zig/actions/runs/44322389021) on `15e6986`.
  - Over TLS, on a Neoverse-N2: connect-zig held 729,750 spans a second, connect-rust 258,090,
    and connect-go 89,000. On an EPYC 9V74: 622,968, 329,300, and 124,600.
  - connect-rust spent 3.76 µs of CPU a span on arm64 and 3.03 µs on x86-64, and connect-go
    10.30 µs and 7.21 µs, where connect-zig spent 1.37 µs and 1.43 µs. connect-rust grew to 53
    MiB and 55 MiB, and connect-go to 144 MiB and 131 MiB.
  - A local run in an arm64 container before it gave 4.5 times connect-go's rate and 1.8 times
    connect-rust's, with every span counted.
- **protovalidate's standard rules** (step 32, decision 47). Run on a Xeon at 2.1 GHz, x86-64
  Linux, with buf 1.74.0 and go 1.24.7.
  - `zig build test-protovalidate` printed 72 of 72 tests passed, and `zig build test-plugin` 20
    of 20. `zig build test` passed. The lint reads the module and each generated table with
    every rule (decision 17).
  - `tools/generate_check.sh` printed a match for each `gen/`. No example's generated code
    changed: a message with no rule keeps the code it had.
  - `tools/protovalidate_conformance_check.sh` built the harness from protovalidate's commit
    `4baed765`, the release v1.2.2. With strict messages and strict errors it printed `PASS
    (failed: 0, skipped: 1054, passed: 1818, total: 2872)`. Of the 1,054 listed cases, 796 state
    a CEL rule, 244 a predefined rule, and 14 a `pattern`.
  - The suites `library/*` are 635 of the CEL cases. They state `string`'s well-known forms as
    CEL expressions. An executor that called `format_name.zig`, `format_ip.zig`, and
    `format_uri.zig` in the expressions' place passed all 635. The tree does not keep it.
  - The suite found two faults, now fixed. A map's message values were not read, since an
    entry holds its value as an optional. A timestamp in a rule's message was not written as RFC
    3339 text.
  - Mutations of the plugin, against `zig build test-plugin`: 29 of 29 CAUGHT.
  - Mutations of the library, against `zig build test-protovalidate`: 343. A test caught 336:
    78 of the walk, the report, and the tables; 124 of the rules; and 134 of the formats and
    the messages' text. The compiler stopped 4 more: each made a table of the tests' own
    messages one that `rules_error` refuses. 3 are NOT CAUGHT and equivalent: an IPv6 host with
    no brackets, a userinfo with an "@", and a path with a "?" cannot arrive, because the text
    is split at those characters first.
  - Mutations of the conformance check, 6 of 6 CAUGHT: a validation error answered as success
    failed 754 cases; rules that cannot be checked answered as a run-time error failed 29; a
    failing case left off the list and a passing case put on it failed 1 each; another message
    for `string.min_len` failed 2; and a map key's violation with no `for_key` failed 11.
  - The first run of each set found mutations that no test caught. Each now has a test: a
    message's `oneof` rules, a oneof with `required` unset, strings compared by their octets,
    a map entry's path, equal bounds of a range, a port's and an IPv4 octet's letters and digit
    count, the text after an IPv6 host's bracket, a URI's host and zone, and the fraction and
    leap day of a timestamp's text. Six checks that no input could reach are gone: a hostname's,
    an email domain's, and a Protobuf name's empty text, the end of an IPv4 address inside an
    IPv6 one, a prefix's empty length, and a list's reset of its path.
- **A hook for each request message** (step 33, decision 47). Run on a Xeon at 2.1 GHz, x86-64
  Linux, with buf 1.74.0.
  - `zig build test-connect-colibri` printed 72 of 72 tests passed, 7 of them the hook's
    (`message_hook_test.zig`). They run a route for each place that decodes a request message:
    a function handler's one message and its `RequestStream`, a type handler's `on_message`,
    and the `on_request` of a server stream's type handler.
  - `zig build test-protovalidate` printed 83 of 83 tests passed, 11 of them the
    interceptor's and its error text's, over a stand-in for `connect`.
  - `zig build example-validate` printed "every call answered as expected over h2, h11 and
    h3": an account taken over Connect, one refused in JSON with 1 violation, one refused over
    gRPC with 3, a stream of 2 taken over gRPC-Web, and a stream refused at its second
    account, whose third no handler took. `zig build serve` answered curl 400 and
    `invalid_argument`, with the message "email: must be a valid email address (and 1 more)"
    and a `buf.validate.Violations` detail.
  - `zig build test` passed, and `tools/generate_check.sh` matched each `gen/`. The example's
    schema takes validate.proto from the Buf Schema Registry at v1.2.2, whose file equals the
    tree's.
  - `tools/perf_check.sh` with valgrind 3.22 counted 4,177 instructions for the small routed
    Connect call and 4,430 in 256 routes, as before the hook: a route whose interceptors declare
    no `on_message` makes no call for a message.
  - Mutations of the hook, against `zig build test-connect-colibri`, 14 of 14 CAUGHT: the hook
    skipped at each of the four places, run after the handler, its error dropped, only the
    first interceptor run, the list read backwards, no list read, a stream with no hook, a
    refused message passed on, a refusal that is not the call's failure, a failed stream read
    on, and a message counted after the hook.
  - Mutations of the interceptor, against `zig build test-protovalidate`: 29. A test caught 28.
    The compiler stopped 1: with `values_error` refusing every `.Values`, the tests' own
    interceptor does not build.
  - Mutations of the example, against `zig build example-validate`, 2 of 2 CAUGHT: routes that
    list no interceptor, and a schema with no email rule.
  - The step changes one thing a program may see: `RequestStream(T).next` gives no message
    after its stream failed. Before, `next` read the body again when a handler asked after a
    failure.
- **CEL, parts a to c** (step 34, decision 47 as amended). Run on a Xeon at 2.1 GHz, x86-64
  Linux.
  - A spike came first: 200 lines that parse an expression at comptime, type it from a
    message's fields, and unfold it, in Zig 0.16. The owner then ruled for the comptime
    compiler in the module, in place of functions the plugin writes.
  - `zig build test-protovalidate` printed 148 of 148 tests passed, 65 of them the compiler's,
    in `src/protovalidate/cel/`. `zig build test` passed.
  - `tools/protovalidate_conformance_check.sh` printed `PASS (failed: 0, skipped: 258, passed:
    2614, total: 2872)`. Part a moved 130 cases off the list, part b 22, and part c 644: the
    seven `library/*` suites, 635 cases, pass whole. The 258 listed cases are 244 of predefined
    rules and 14 of patterns.
  - Mutations of part a, 167: a test caught 127, and the compiler stopped 40, where the tests'
    own expressions no longer compiled. Of part b, 39 of 39 CAUGHT, and of part c, 17 of 17.
  - The first runs found 15 mutations with no test: bytes of one length, an unsigned kind, a
    bool's default, a variable named `now`, arithmetic on strings, `dyn` through a call and
    through a negation, a double that is not a number, a wrong left side of `&&`, a rule's path
    under `repeated.items` and `map.keys`, a list's and a map's own rule, and three counts of
    the elements read. Each has a test now. Two checks no input reached are gone.
  - The commit `b6f90a1` has a subject of 74 columns, 2 past the limit, and `zig build
    lint-commits` refuses it. A rewrite of a pushed commit needs the owner's word.
- **CEL, part d** (step 34, decision 47 as amended). Run on a Xeon at 2.1 GHz, x86-64 Linux.
  - The module's side came first, in `e12c39d`: `Rules.Field.predefined`, and the check of
    each entry's CEL rules, which read the field as `this`, the extension's value as `rule`,
    and the rule message as `rules`. Of its 20 mutations a test caught 17 and the compiler
    stopped 3.
  - The plugin's side, in `95ecace`, is `src/protoc_gen/rules_predefined.zig`. It finds each
    extension of a rule message in the request, reads its records from the message's unknown
    fields, and writes the field's `predefined` list. `zig build test-plugin` printed 31 of 31
    tests passed, and `zig build test` 97 of 97 steps and 533 of 533 tests.
    `tools/generate_check.sh` matched every `gen/`.
  - `tools/protovalidate_conformance_check.sh` printed `PASS (failed: 0, skipped: 50, passed:
    2822, total: 2872)`. 208 cases of `predefined_rules` left the list. The 50 listed cases
    wait for step 35: 36 predefined rules whose expression calls `matches`, and 14 of
    `pattern`.
  - Mutations of the plugin's side, 76: a test caught each one. Six of the first mutants did
    not compile for a reason of their own, and each ran again in a form that compiles.
  - A reading of the mutation list before its run found five checks with no test: a wrapper's
    default for a bool and for a string, the member of `Predefined.Value` for each type, a list
    of no value, two CEL rules of one extension, and FieldRules itself as a site. Each has a
    test now. A test with hand-written octets holds the four new numbers of
    `descriptor_pb.zig`, which an encoding by the same file cannot check.
  - The plugin walks the tags of a span in code of its own, about 40 lines, as the protobuf
    module exports no wire reader. The owner has not ruled on a public name for one.
- **CEL: the grammar's checks, and large schemas** (step 34, decision 47 as amended). Run on a
  Xeon at 2.1 GHz, x86-64 Linux, 4 cores. The owner asked whether a large schema compiles in
  reasonable time, and for a fuzzer and a Lean model of the CEL reader.
  - Compile time of a Debug build, a schema of M messages of N fields, each field with a CEL
    rule of its own text and each message with three. Before and after:
    1 × 200, 203 expressions, 10.7 s and 3.5 s; 1 × 500, 31.8 s and 8.0 s; 20 × 50, 1,060
    expressions, 48.2 s and 13.4 s; 100 × 20, 2,300 expressions, 100.4 s and 27.7 s. After
    alone: 1 × 1,000 in 14.4 s and 1 × 2,000 in 27.9 s, which did not compile before. With
    standard rules alone, 100 × 20 built in 2.8 s and 1 × 1,000 in 3.6 s, where 1 × 1,000
    took 23.1 s. A CEL expression costs about 13 ms.
  - Where the time went: the reader read each token again at each level of operators, each
    reader of a tree asked the compiler for a tree of its own, and each field searched the
    table for its entry. The reader now holds one token ahead, `cel_parse.tree_of` gives one
    tree for each text, and `table.entry_of` reads a place computed once for each type.
  - Three limits fell. The protobuf module stopped at a message of about 500 fields: each
    function that reads every field at compile time now raises its branch quota. The table of
    a message with more than 1,000 `.of(` calls stopped the compiler: the plugin now writes
    such a table in a block that raises the quota. One limit stayed: about 1,000 repeated and
    map fields in one message. The record "Repeated types declared once" removes it.
  - `tools/wide` holds one message of 600 fields with rules, and `zig build test-generated`
    reads it through binary, JSON, and `validate`.
  - The CEL reader was read against the language definition for the model. Nine things
    differed, and each follows the definition now: a string of three quotes, a bytes literal's
    prefix order, `0X`, a line end in a string of single quotes, the reserved words, a keyword
    as a field's name, a comma after a list's last element, a double past the greatest one,
    and a number's sign after a "!". One error was found in the reader itself: a string with a
    numbered escape, such as `'é'`, did not compile.
  - The Lean model, 6,647 vectors: the Zig grammar gave the model's tree or its refusal for
    each. The first run differed on one, `r'a\'`, where the model was wrong: a raw string ends
    at its first quote. `tools/lean_check.sh` printed `Build completed successfully`, and
    exits 1 on a vector file that was changed.
  - Zig's fuzzer: `zig build test-protovalidate -Drelease --fuzz=2M` ran 2,001,782 inputs,
    1,423 of them unique, in 327 s, with no failure.
  - `zig build test` printed 97 of 97 steps and 544 of 544 tests passed.
    `tools/protovalidate_conformance_check.sh` printed `PASS (failed: 0, skipped: 50, passed:
    2822, total: 2872)`. `tools/perf_check.sh` printed no operation past the baseline: the
    small routed Connect call takes 4,177 instructions.
  - Mutations, 64: a test caught 58, and the compiler stopped 6, where the tests' own
    expressions no longer compiled. The CEL reader took 50 of them, the table 6, the plugin 4,
    and the protobuf module 4. Three of the first mutants did not compile for a reason of
    their own, and each ran again in a form that compiles.
  - pepegrillo moved to `e94a349`. Its commit linter still holds a subject to 72 columns, so
    `b6f90a1` still fails `zig build lint-commits`.
- **The method review's fixes in CI** (`a69e377` and `1a541bd`, decisions 44 and 46 as
  amended). CI's [run 265](https://github.com/c4milo/connect-zig/actions/runs/45231244610) and
  [run 266](https://github.com/c4milo/connect-zig/actions/runs/45246119951).
  - Run 265 failed both `fullstack` jobs. Vector's gRPC listener speaks TLS 1.2 alone, and
    refused the new load's offer of TLS 1.3 alone; and `tools/fullstack_chart.py` read the long
    step's table as the table of rates held. `1a541bd` fixed both, and every job of run 266
    passed. The longest full-stack job took 70 minutes of its 90.
  - Run 265's micro benchmarks ran in three rounds in rotated order. With Go's and Rust's
    request built outside the timed calls, connect-zig's routed call was 9.6 to 12.4 times as
    fast as connect-go's on arm64, where run 256 gave 14.9 to 22.9.
  - Run 266 climbed each server in three rounds on the load that keeps its connections. On arm64,
    connect-zig held 711,570 spans a second over TLS, from 711,570 to 729,800 over the rounds:
    7.0 times connect-go, 2.7 times connect-rust, 3.3 times the Collector, and 8.6 times Vector.
    With protovalidate it kept 87%, at 12% more CPU a span.
  - In the step of 60 s at the median rate, every Connect receiver held on arm64, and the
    Collector and Vector did not. On x86-64 Vector and connect-rust with protovalidate-buffa did
    not, and in run 265 on other runners most servers did not, connect-zig among them.
  - In the peak, connect-go with GOGC=off and GOMEMLIMIT=320MiB answered 20% to 22% more calls
    than connect-go as it ships, and connect-zig 6.2 and 3.3 times its calls of 16 and 512 spans.
- **Step 39 and the compression parts' sink in CI** (`57ec581`). CI's
  [run 256](https://github.com/c4milo/connect-zig/actions/runs/45171587471). Every job passed.
  - The sink's peak memory was 321 MiB on arm64 and 322 MiB on x86-64, where run 250 gave 352 and
    354: the route's `reply_bytes` of 4 KiB.
  - On `otlp-sink-compression`, of 256 calls, each uncompressed climb of connect-zig ended when p99
    passed 100 ms, with its core busy, where with 64 calls each ended on a refused call. Over TLS
    on arm64, connect-zig held 115%, 118%, and 102% of its uncompressed rate in gzip, zstd, and
    brotli, and spent 7% and 8% less CPU a span in gzip and zstd, and 3% more in brotli.
  - On x86-64, connect-zig's two main climbs passed every step, up to 1,139,200 spans a second,
    the top of the climb. Its rates there are floors.
- **Steps 36 to 38 in CI** (`a5db7e1`, decisions 37 and 46 as amended). CI's
  [run 250](https://github.com/c4milo/connect-zig/actions/runs/45111071415), on colibri v0.19.2.
  Every job passed.
  - Step 36: each validating receiver refused the export whose trace ID is 3 octets, and took
    every span of the load. Over TLS on arm64, connect-zig with protovalidate held 658,600 spans
    a second, 86% of its 765,400. connect-rust with protovalidate-buffa held 242,522, 90%, and
    connect-go with protovalidate-go 58,926, 61%. At the highest rate each pair held, validation
    cost 11%, 10%, and 50% more CPU a span.
  - Step 37: each receiver took every span in every coding, over TLS and in cleartext. Over TLS
    on arm64, connect-zig held 136%, 137%, and 117% of its uncompressed rate in gzip, zstd, and
    brotli, and spent 8% and 10% less CPU a span in gzip and zstd, and 3% more in brotli. Each
    uncompressed climb of connect-zig ended on its 64 call slots.
  - Step 38: the sink counted no request past its storage in any part. Its peak memory was 352
    MiB on arm64 and 354 MiB on x86-64.
- **Ubuntu 26.04** (`fa83b86`, decision 44 as amended on 2026-11-20). CI's
  [run 191](https://github.com/c4milo/connect-zig/actions/runs/44673102412), the first on
  `ubuntu-26.04` and `ubuntu-26.04-arm`. Every job passed. Over TLS on arm64, connect-zig held
  712,016 spans a second, connect-rust 267,000, and connect-go 89,002: 2.7 and 8.0 times. The
  first attempt of `bench-compare` on arm64 timed some of connect-zig's cells at twice the lab's
  time, with the same CPU and code; a second attempt matched the lab, and the README takes it.
  valgrind 3.26 counted the routed call's instructions as 3.22 did: 4,177 and 4,430.
- **colibri v0.19.2** (colibri `377ad658`). It is v0.19.1 with colibri's pull request
  [149](https://github.com/c4milo/colibri/pull/149), for colibri issue
  [148](https://github.com/c4milo/colibri/issues/148): `Router.init` starts a router in place.
  - `router = .{}` copied the router's whole default value from the program's image, and the
    image held it. In the OTLP sink, with 64 calls of 1 MiB of decode storage each, that was 155
    MB of `.data.rel.ro`, and the sink's peak memory was 500 MiB in CI's run 248.
  - Every program here that starts a router now calls `init`: the OTLP sink, the interop and
    conformance servers, the benchmark's routed call, the quickstart, `std_io`, and the
    examples' harness.
- **colibri v0.19.1** (colibri `b785d8eb`). It is v0.19.0 with one fix, colibri's pull request
  [145](https://github.com/c4milo/colibri/pull/145): a socket closes only once its staged
  close's shutdown has completed.
  - io_uring runs a shutdown on a worker, which looks up the descriptor only when it starts. A
    close that ran first freed the descriptor's number, the next accept took it, and the
    shutdown then ended the write side of that new connection.
  - This was the h11 "unexpected EOF" that the conformance suite still read after the 120 s
    waits: one case in about one run of three, each with no response at all. A capture showed
    the server read the whole request and send a FIN with no octet of a response.
  - The race came most often while a handler waited. `pause` in `conformance/echo.zig` sleeps on
    `std.Io`, so the server's one thread stops, and the closes of that wait run together after it.
  - On v0.19.0 with the fix, 30 runs of the h11 cases in zstd and br passed, where v0.19.0 failed
    4 of its first 11. The whole server half then passed 5 runs of 5.
- **colibri v0.19.0** (`af0b01e`). CI's
  [run 185](https://github.com/c4milo/connect-zig/actions/runs/44627403358). colibri issue 137
  halved each socket's buffers and decision 167 moved each TLS session into a buffer the program
  passes, so the sink's peak fell from 483 MiB to 378 MiB on both machines. The small routed
  Connect call took 4,177 instructions, 1.42% fewer, and 4,430 in 256 routes. Over TLS on arm64,
  connect-zig held 694,200 spans a second, connect-rust 266,990, and connect-go 97,898: 2.6 and
  7.1 times, where run 182 gave 2.8 and 8.2, within the climb's 1/16.
- **colibri v0.18.1** (steps 27 to 29, decision 10). colibri v0.18.1 (`0942b20a`) pins the
  stdx, chapulin, and Rotor that v0.17.3 pins, so only colibri moves.
  - v0.18.0's router compiles a table of 256 routes, so the largest route table moves from 225
    routes to 256: 16 services of 16 methods.
  - v0.18.1 fixes the copy that step 28 found. The router copied a body's held octets onto
    themselves after each piece, and a unary call holds its body until its end. The TLS
    connection shifted its buffers in a byte loop. v0.18.1 copies nothing in place, and shifts
    with `@memmove`.
  - Measured in turns on the M1 Pro, the sink under h2load, five rounds each. These numbers
    order the builds, and the published ones come from CI (docs/performance.md). At 16 spans:
    36,152 calls a second on v0.18.0's tree and 62,102 on the fix, at 27 and 16 µs of CPU a
    call. At 512 spans: 819 and 1,997 calls a second, at 1,220 and 495 µs.
  - CI's [run 169](https://github.com/c4milo/connect-zig/actions/runs/44076765191) on `87b91d5`,
    a Xeon Platinum 8370C. The judge, x86-64-v3: each routed call takes 13 instructions more
    (+0.3%), the medium call 23 more, and no codec count moved. The small call takes 4,460
    instructions in a table of 256 routes, +5.3% on one route, and 4,965 in gRPC, +4.7%. The
    baseline holds them.
  - The full stack in run 169: at 16 spans connect-zig answered 3.12 times the Collector's
    calls a second, and at 512 spans 1.80 times; in run 168, on v0.17.3 and an EPYC 9V45, 2.23
    and 1.26 times. In the production model connect-zig held 427,128 spans a second on one core,
    at p99 2.55 ms, and the Collector 142,402, at p99 25.21 ms. A burst filled the sink's 64
    calls at 569,600 spans a second, with its core 94% busy, and a call was refused.

- **CEL: the compiler's time, and cel-go's verdicts** (step 34, decision 47 as amended). Run on a
  Xeon at 2.1 GHz, x86-64 Linux, 4 cores, Zig 0.16.0. The owner asked whether an expression
  compiles in microseconds and how far the cost goes down, for a guard against a compile time
  that grows back, and for a randomized differential test.
  - Microseconds: no, while the compiler compiles the rule. A check written by hand as a Zig
    function costs the compiler 0.17 ms. Zig runs comptime code as an interpreter, at about
    3 µs a step, and a rule's text takes about a thousand steps to read. A tree written as a
    Zig literal is read in 0.04 ms: the plugin could write it, which "Work not done yet"
    names.
  - A rule cost 11.8 ms and costs 7.5 ms: 6.5 ms and 4.1 ms to read its text, 1.9 ms and
    1.2 ms to type it, 3.4 ms and 2.2 ms for its code. A schema of 100 messages of 20 fields,
    2,300 expressions, built in 27.7 s and builds in 19.7 s. One message of 2,000 fields built
    in 27.9 s and builds in 20.9 s.
  - Where the time went. The reader compared each identifier's text with 21 words. A function
    under the typing raised the compiler's branch quota, and the compiler keeps no answer of
    such a function nor of its callers, so it typed each part again for each question. Each
    part of an expression was two functions. docs/performance.md, "The compiler's time",
    holds the costs and the rules.
  - The guards. The compiler counts a call it answers from memory as the call counted when it
    ran, so a count of branches is the same in each build. `read_branches_max` holds six
    expressions' reading to 4,460 branches, and `typing_branches_max` twelve expressions'
    typing to its count and 2% more. The reader took 6,781 branches before.
    `tools/compile_time_check.sh` printed `690 CEL rules: 6796 ms with the rules, 1651 ms
    without, 7.46 ms a rule on this machine`, and records the ratio 4.12. Two more runs gave
    4.16 and 4.05. With a quota raise put back under a search of the table on purpose it
    printed `ratio 4.56, baseline 4.12: +10.6%`, under its tolerance of 12%. So a unit test
    refuses `@setEvalBranchQuota` in each file on the typing's path, and the table's functions
    that raise the quota moved to `table_once.zig`: the test fails for that raise.
  - One limit came back and fell again: a function that loops over a message's fields had
    relied on another function's quota raise. `message.check` raises its own now, and
    `tools/wide` has 1,200 fields, more than the default quota: without the raise,
    `zig build test-generated` stops at `evaluation exceeded 1000 backwards branches`.
  - The differential check. `tools/cel_differential_check.sh 3 4 5 6 7 8`, with 250 rules and
    40 messages a seed, printed for each seed `10000 verdicts of 250 rules` and no difference
    from protovalidate-go v1.4.1 on cel-go v0.33.2. Its first runs found six differences,
    which decision 47 lists. Three were errors of this module that stopped a valid schema's
    build or compiled a rule cel-go refuses: a macro over a list literal, a signed
    `duration` literal, and `==` between numbers of two types.
  - The grammar follows cel-go where the language definition gives two readings: one "-"
    before a number is its sign. The Lean model changed with it, and its vector file holds
    6,655 expressions.
  - Mutations: 76 of the compile-time changes and 30 of the changes for cel-go's verdicts,
    each `CAUGHT`. Seven of the first set were `NOT CAUGHT` until a test was written: the
    level of "-" beside "*", a function's name the module does not hold, `dyn` with two
    operands, a macro's name with no target, a field whose Zig name differs from its .proto
    name, in the table and in an expression, and a cost under the budget's first margin of
    10%. One of the second set was: `in` behind `dyn` with a right side that is no list.
  - `zig build test` printed 97 of 97 steps and 552 of 552 tests passed.
    `tools/protovalidate_conformance_check.sh` printed `PASS (failed: 0, skipped: 50, passed:
    2822, total: 2872)`. `zig build test-protovalidate -Drelease --fuzz=300K` found no
    failure. `tools/perf_check.sh` printed no operation past its baseline.

- **CEL: the language definition in the tree** (step 34, decision 47 as amended). The owner
  asked whether the CEL rules were written against the specification, and for the
  specification in the tree, cited as the code is written.
  - The reader and the Lean model were written from the definition, from a copy outside the
    tree. `docs/specs/cel/langdef.md` holds it now, as cel-spec published it at v0.25.3, with
    its checksum. `tools/citations_check.sh` printed `44 citations of the CEL language
    definition name a section of it`. Three citations named a section the definition lacks,
    and each names its section now.
  - Each section the module follows was read against the code. The definition states two
    rules that the code did not follow, and the differential check had found the first:
    "Type-checking asserts that arguments to equality operators must be the same type"
    ("Equality"), and "Duration values are limited to a single int64 value" ("Overflow"). A
    duration literal past 2,562,047 hours is refused now, as protovalidate-go refuses it.
  - Six places follow cel-go where the definition is silent or gives two readings, and
    `docs/specs/README.md` lists them.
  - Mutations of the duration's range: 3, each `CAUGHT`.
  - The owner asked for random expressions given to the Lean model and to the Zig grammar.
    `lake exe vectors --random <seed> <count>` draws four kinds of text from a seed, and
    `zig build cel-vectors-replay` reads each with the grammar the compiler runs.
    `tools/lean_check.sh 7 8 9 11 12` printed, for each seed, `10000 expressions: the Zig
    grammar and the Lean model differ on 0`. With "%" given the level of "+" on purpose, the
    replay of seed 7 printed `differ on 165`.

- **protovalidate beside the other implementations** (step 34, decision 47). The owner asked for
  a chart of the popular protovalidate libraries in Go, Zig, Node.js, and Rust.
  - `tools/validate_compare_check.sh` runs five, docs/benchmarks.md, "Validation", says how,
    and each gave each of the six messages the same verdict on the first run.
  - On this tree's Xeon at 2.1 GHz, decode with validation: connect-zig took 59 to 932 ns, and
    was 13 to 67 times as fast as protovalidate-go. protovalidate-buffa, whose plugin writes
    Rust code for each rule, was faster in the valid message of CEL rules alone: 295 ns to 519.
    The benchmark decoded into views, so CEL read each repeated field and map from the octets.
  - The benchmark now decodes with `decode_into`, as `connect_colibri`'s route does. CEL's
    `size` of a stored list reads no element, an index reads only the element at its place, and
    a string form check looks each octet up in a table. `bench-validate --instructions` counts
    the six messages, and `tools/perf_check.sh` holds them to `bench/instructions.txt`. The rule
    `rules.last` indexes the last value, so the judge sees the index. Each of the three switched
    off failed the judge: docs/performance.md's table holds the numbers.
  - Mutations against `zig build test-protovalidate`: a stored list's size read through its
    elements, its index walked through them, an index of the next element, an index of the
    length admitted, a size that ignores a list of views, and a table without its last member.
    Each was `CAUGHT`.
  - Then decode with validation took 52 to 759 ns, 12 to 62 times as fast as protovalidate-go,
    and connect-zig was the fastest in all six.
  - A profile of `Medium` showed two more costs in string rules. `min_len` and `max_len` counted
    every octet, and the form checks searched one octet a step, since `std.mem.indexOfScalar`
    compares a vector only from 32 octets. A length rule now stops once its count settles it,
    the form checks search a 64-bit word a step (`octet_search.zig`), and `uuid`, `tuuid`, and
    a hostname's labels read tables. `validate medium valid` fell from 5,112 instructions to
    3,295, and `validate small valid` from 570 to 348. docs/performance.md's table holds what
    the judge reported with each one off. Mutations: 11 more, each `CAUGHT`. A twelfth, of a
    `max_len` test of the octets, was equivalent, and the test went.
  - Then decode with validation took 47 to 584 ns, 17 to 71 times as fast as protovalidate-go.
    Validation alone of the valid `Medium` took 331 ns to protovalidate-buffa's 351. Times on
    this machine move between runs: the valid `Rules` message, whose code and count did not
    change, took 355 ns in this run and 241 in the one before, so protovalidate-buffa, at 299,
    was faster in it this time. Its validation alone stays faster, 34 ns to 109. A CEL index
    of a map, `this[k]`, reads the entries from the last one until it finds the key, so `all`
    over a map reads its entries once for each key. "Work not done yet" names it.
  - The chart came from CI's run 201, at a36988d, on an AMD EPYC 9V45. That commit
    is c06c45d on main, the same files with the author's name fixed. There
    connect-zig decoded and validated 13 to 58 times as fast as protovalidate-go, and was the
    fastest in all six. Validation alone, protovalidate-buffa was faster in two: the valid
    `Medium`, 177 ns to 190, and the valid `Rules`, 20 ns to 71. Run 223 drew it again,
    after `Medium`'s name took a `pattern` and each thread kept its searchers: 13 to 48 times
    as fast as protovalidate-go, on an AMD EPYC 9V74. Validation alone, connect-zig took the
    valid `Medium`, 305 ns to 314, and protovalidate-buffa kept the valid `Rules`, 31 ns to
    93. Run 228, at 7e60c8c, after the map change, drew it again on an Intel Xeon 6975P-C: 14
    to 57 times as fast as protovalidate-go, and the fastest in all six. Validation alone,
    protovalidate-buffa was faster in the valid `Medium`, 237.5 ns to 250.7, and in the valid
    `Rules`, 24.1 ns to 69.0. Run 231, at 4c471a9, v0.3.0, after the stored lists read inline,
    drew it again on an AMD EPYC 7763: 13 to 58 times as fast, and the fastest in all six.
    Validation alone, connect-zig took the valid `Medium`, 397.1 ns to 405.6, and
    protovalidate-buffa kept the valid `Rules`, 39.2 ns to 77.5. Run 242, at 48bb3e1, after the
    right side of `&&` and `||` was unwrapped, drew it on an AMD EPYC 9V74 and, for the first
    time, on a Neoverse-N2: 12 to 58 and 14 to 68 times as fast, and the fastest in all six on
    each. Validation alone, protovalidate-buffa kept the valid `Rules` on x86-64, 31.2 ns to
    41.7, and connect-zig took it on arm64, 38.7 ns to 43.4.

- **Step 35, patterns** (decision 47 as amended). `pattern` of a string and of bytes, and CEL's
  `matches`, run on stdx's `regex` at commit 85d3fe7, pinned as `stdx_regex`.
  - `tools/protovalidate_conformance_check.sh` printed `PASS (failed: 0, skipped: 36, passed:
    2836, total: 2872)`. The 14 cases of `pattern` left the known-failing list. The 36 cases of
    predefined rules that call `matches` stay: their messages call `format` too, which the
    module does not read ("Work not done yet").
  - `tools/cel_differential_check.sh 1 2 3 4 5 6 7 8`, whose generator now writes `matches`
    with 15 RE2 patterns, printed no difference from protovalidate-go v1.4.1 for any seed.
  - The benchmark's `Medium` name takes a pattern now. `validate medium valid` took 9,685
    instructions, where it took 3,295: the search of a 12-octet name takes about 6,400, most of
    it the DFA's states, which each search builds again. stdx's matcher alone took about 4,800
    there, but about 375 an octet as the text grows, so the module keeps the searcher.
  - `tools/validate_compare_check.sh` on this tree's Xeon: all five gave each message the same
    verdict, `string.pattern` included. Decode with validation of the valid `Medium` took
    1,112 ns, protovalidate-buffa's 1,193, and protovalidate-go's 12,797. Validation alone took
    847 ns to protovalidate-buffa's 397.
  - Mutations against `zig build test-protovalidate`, 12: each pattern rule's answer inverted,
    its rule taken off the handled list, a bytes value that is not UTF-8 taken, the bytes
    rule's message, a search's answer inverted, a refused pattern of each type and of
    `matches` taken, a `matches` with no literal taken, `matches` of the empty text, and its
    overload removed. Each was `CAUGHT`.

- **CEL's `format`** (decision 47 as amended). `'text %s'.format([values])`, from the CEL strings
  extension, which `docs/specs/cel/strings.md` holds at cel-spec's pinned commit.
  - `tools/protovalidate_conformance_check.sh` printed `PASS (failed: 0, skipped: 0, passed:
    2872, total: 2872)`. The 36 cases of predefined rules left the known-failing list, which
    is empty.
  - `tools/cel_differential_check.sh 1 2 3 4 5 6 7 8`, with 400 rules a seed and messages from
    `format`, printed no difference from protovalidate-go v1.4.1. The first run found one:
    cel-go copies bytes that are not UTF-8 into `%s`, where the extension writes U+FFFD. The
    module keeps the extension's text, and docs/specs/README.md lists the difference.
  - A test found that a text with no room crashed `validate`: the report was not marked
    truncated, which `validate` asserts. A text with no room now marks it.
  - The judge counted `validate rules invalid` 2.18% over its baseline at first: each rule
    set up a text and caught its errors, though none formats. A rule that does not format now
    holds no text, and the text marks the report itself, so no rule catches: +0.32%.
  - Mutations against `zig build test-protovalidate`, 18: a replacement for each octet that is
    not UTF-8, NaN and negative infinity written as Zig writes them, a negative hex with no
    sign, `X` in lower case, an octet's hex with no leading zero, a count of conversions not
    checked, `%d` of a string, the text after the last conversion dropped, null written as
    nothing, a list joined with no space, a violation that keeps the text where `format`
    wrote it, a tail that counts no text, no rule given the room, a formatted text added as
    it lies, a room that ignores the violations written, a text with no room that does not
    mark the report, and a rule's text given no mark. Each was `CAUGHT`.

- **Stored lists and maps in CEL** (decision 37). A list's and a map's iterator read the
  elements that `decode_into` stored from their slice, and build no iterator of the octets. A
  stored map's lookup starts at its last entry, whose value counts, and stops at the key. The
  benchmark's `validate rules valid` fell from 1,498 instructions to 1,402. Its time was spread
  over each element's steps: the map lookup itself took about 270 of the 1,498.
  - Mutations against `zig build test-protovalidate`, 3: a stored map's first entry of a key
    counted, a lookup that reads every entry, and an iterator that does not move. Each was
    `CAUGHT`. With the slice walk and the lookup switched off, the judge failed:
    docs/performance.md's table holds its numbers.

- **Repeated types declared once.** The plugin declares each repeated field's type once, at
  the top of the generated file, and the field uses that name: `const RepeatedSpan =
  proto.Repeated(Span, .message);`, then `spans: RepeatedSpan = .{}`. Zig counts every function
  call in a struct's field types against one branch quota of 1,000, and nothing inside the
  struct can raise it. So a message with more than about 1,000 repeated and map fields did not
  compile. A declaration at file level gets a quota of its own.
  - A name is `Repeated` and the element in TitleCase: the kind of a scalar, as in
    `RepeatedString` and `RepeatedSint32`, and the path of a message or an enum in its own
    file, as in `RepeatedNodeLabelsEntry` and `RepeatedKeyValue`. A message written as a group
    is `RepeatedGroupNote`. A name that the file already gives a type or a service, at any
    depth, or that an earlier repeated type took, gets the next free number: `RepeatedEmbed2`.
  - `tools/wide` holds a second message, `Lists`, of 1,100 repeated and map fields: 275 times over, a
    list of int32, a list of strings, a list of `Leaf`, and a map. With each call written in its field,
    the file failed with "evaluation exceeded 1000 backwards branches". With the declarations
    it compiles, and `zig build test-generated` reads it through binary, JSON, and `validate`.
  - Mutations against `zig build test-plugin`, 13: a taken name used again, a type declared
    twice, numbers that start at 1, the file's types left out of the taken names, a service
    left out, a nested type taken by its full path, a well-known type looked up in the index,
    an imported type named with its module, a part left in lower case, an empty part read, a
    group named as a message, a scalar's kind left in lower case, and a quoted part kept
    quoted. Each was `CAUGHT`.

- **`filter` and `map` as lazy lists** (decision 47, amended 2026-11-22). `filter(x, p)`,
  `map(x, t)`, and `map(x, p, t)` take any list or map, and give a list that computes each
  element as it is read: `cel_lazy_list.zig`. The list holds no element, so it needs no room.
  `size`, `in`, an index, and the macros read it as any other list.
  - The differential check generates `filter` and `map` over repeated fields, a map, and a
    literal, under `size`, an index, `in`, and the macros. Seeds 11 to 14, 21 to 28, 31, and 32
    agreed with protovalidate-go on each of their 112,000 verdicts.
  - Mutations against `zig build test-protovalidate`, 7: a predicate that leaves no element
    out, a predicate that fails and leaves its element out, a map key read once for each
    entry, a predicate of int typed, `filter` with three arguments, a stored list read element
    by element, and `map(x, p, t)` without its predicate. Each was `CAUGHT`.

- **A map's key as a field.** `this.labels.env` reads a map of string keys at the key `env`, as
  `this.labels['env']` does, and `has(this.labels.env)` tells whether the map holds the key (CEL
  language definition, "Field Selection"). The checker tries a message first, so a selection of
  a message's field costs the compiler no more branches.
  - The differential check selects keys of `this.msi` and asks `has` of them. Seeds 41 to 46,
    with 76 such rules, agreed with protovalidate-go on each of their 48,000 verdicts.
  - Mutations against `zig build test-protovalidate`, 3: `has` of a key always true, a map of
    int keys that takes a selection, and a selection that reads another key. Each was `CAUGHT`.

- **Text and lists an expression writes** (decision 47, amended 2026-11-22). `+` joins two
  strings, two bytes values, or two lists, and `string` writes an int, a uint, a double, or a
  bool (CEL language definition, "Arithmetic Operators" and "Types and Conversions"):
  `cel_text.zig`. A string and a bytes value are written into the room that `format` writes
  into, the report's free storage. A
  `+` whose left side is the last text written writes its right side after it, so `a + b + c`
  writes each part once. A list is joined as it is read, and two list literals join into one.
  - A part whose value holds no text, such as a comparison or a `size`, gives back the text it
    wrote once its value is known. A macro, `size`, `in`, and an index give back each element's
    text once they are done with it, and `filter` each element it leaves out. A list cannot do
    that itself: `format` writes between two reads of it. So a rule over a long list writes
    only as much text as one element takes.
  - The checker finds whether a rule writes text from its tree, where it looked for the word
    `format` in its text before.
  - The differential check writes `+` of strings, bytes, and lists, and `string` of each type.
    Seeds 51 to 62 agreed with protovalidate-go on each of their 96,000 verdicts, but one
    verdict of the smallest int's `% -1`, which the next commit fixes. A schema of 108 chosen
    values of `string` of a double, an int, a uint, and a bool agreed too, `+Inf` and `1e+06`
    among them.
  - Mutations against `zig build test-protovalidate`, 14: the last text copied again, no text
    freed, a part that holds no text keeping what it wrote, `all`, an index, and `filter`
    keeping each element's text, a double of 1e6 in fixed form, an exponent of one digit,
    infinity without its sign, a string joined with bytes, lists of two element types joined,
    a joined list without its right side, a `+` not seen to write, and a uint written with a
    `u`. Each was `CAUGHT`.

- **Timestamps and durations** (decision 47, amended 2026-11-22). `timestamp(string)` and
  `duration(string)` read a literal once as the build runs, and any other text as the
  expression runs. A timestamp plus or minus a duration, the duration between two timestamps,
  and the sum and difference of two durations fail where cel-go's checked arithmetic fails.
  The ten `get` functions of a timestamp take `UTC` or a fixed offset, and the four of a
  duration round as Go's do. `string` writes a timestamp in RFC 3339 and a duration in
  seconds: `cel_timestamp.zig`, `cel_duration.zig`.
  - The typing reads a literal through `cel_time_literal.zig`, whose constants each raise the
    branch quota for one literal. The typing's own files raise none, so the compiler keeps
    their answers (docs/performance.md, "The compiler's time").
  - Three schemas of chosen values compared the module with protovalidate-go: 3,072 verdicts
    of texts, zones, and durations; 30 of zones; and 7 of durations at the int64 range. They
    found three differences: `getMilliseconds` of a duration, which now follows cel-go; a zone
    of minutes past 59, which cel-go refuses and now the module does too; and `string` of a
    timestamp read with an offset, which follows the definition (docs/specs/README.md). The
    differential check writes timestamps, durations, arithmetic, and the `get` functions, and
    seeds 71 to 86, with 219 such rules, agreed on each of their 128,000 verdicts.
  - Mutations against `zig build test-protovalidate`, 21: every fourth century year a leap
    year, January as month 13, a month of 31 days, a timestamp outside the range read, a
    fraction's digit counted ten times, an offset's sign turned, a fraction's last zeros kept,
    a zone of 24 hours or 60 minutes read, a negative zone that adds its minutes, 1970 on a
    Wednesday, January as month 1, a zone that moves no part, a sum past the last timestamp
    kept, a span past an int64 that wraps, a long duration as zero, units with no rounding,
    milliseconds under a second, a timestamp minus a duration that adds it, a literal that
    names no timestamp typed, and a zone name that stops no build. Each was `CAUGHT`, the
    first and the fifth as the compiler read a test's literal.

- **Types as values** (CEL language definition, "Type Values"). `type(x)` gives a value's
  type, and CEL's own names, `int` to `type`, name types, as do a well-known type's and a
  message's full names: `cel_type_value.zig`. The compiler knows each value's type but a
  wrapper's, which is `null_type` when it is not set, so a type value is the type's name. A
  dotted name is read as a type only where its first name is no value, so a selection of a
  field costs the typing no more branches.
  - The differential check writes `type` of each kind of value beside a type's name or another
    value's type. Seeds 91 to 98, with 54 such rules, agreed with protovalidate-go on each of
    their verdicts but those of one rule, `uint(double(-100))`, which the next commit fixes.
  - Mutations against `zig build test-protovalidate`, 7: a short type name that names nothing,
    a message in a field that names no type, an unset wrapper of the wrapped type, a map's type
    as list, two names of one length as one type, Duration's name as no type, and a dotted name
    never a type. Each was `CAUGHT`, four as the compiler typed a test's expression.

- **A pattern's searcher kept on its thread** (decision 47, amended 2026-11-22). `pattern.zig`
  keeps one stdx searcher for each pattern and thread, made ready at its first check, where it
  made one for each check. The pin moved to stdx's `85f532c`, whose CI passed, and whose
  `Searcher.init` takes a `codec.Features`: the module passes none, so the searches take their
  16-octet paths.
  - `tools/perf_check.sh`: validate medium valid fell from 9,684 instructions to 3,521, medium
    invalid from 6,899 to 3,596, and decode and validate medium valid from 12,988 to 6,830. The
    other rows did not move past 2%.
  - Mutations: a searcher made ready at each check, which `tools/perf_check.sh` failed at
    +93.07%, and one searcher for every pattern, which `zig build test-protovalidate` failed.
    Each was `CAUGHT`.

- **The CPU's features in a search** (decision 47, amended 2026-11-22). The pin moved from
  stdx's `652513d` to `a32eae9`, whose CI passed. Its `Searcher.init` takes one
  `SearcherOptions`, and its `codec.Features` names SSSE3 too, with which a search of a set of
  literals takes Teddy on a CPU with no AVX2. stdx wrote its history again from `regex`'s first
  commit, so `652513d` holds the tree of `85f532c`. `protovalidate` imports that stdx's `codec`, and names its
  `Features` with no name of its own: `Options.cpu_features` takes it with no default,
  `Env.cpu_features` points at it, and `Interceptor` reads the App's `cpu_features`. The
  validate example depends on stdx at the same commit, so its `codec.Features` is that type.
  - `tools/perf_check.sh` builds for x86-64-v3 and counts with `codec.Features.target()`:
    validate medium valid 3,572 instructions, +1.45%; rules valid 1,418, +1.14%; small valid 352,
    +1.15%. Counted with `codec.Features.none()`, the rows were the same: the texts are short, so the
    AVX2 path costs no instruction more, and the cost is the features carried and compared. A
    first form, with `std.meta.eql` and the features copied into each `Env`, cost +2.2% to
    +3.5%.
  - `tools/protovalidate_conformance_check.sh` printed `PASS (failed: 0, skipped: 0, passed:
    2872, total: 2872)`, `tools/cel_conformance_check.sh` `pass 1045 known 742 unchecked 29
    refused 0 wrong 0 skipped 688`, and `tools/cel_differential_check.sh 1 2 3` agreed on each
    of its 24,000 verdicts.
  - Mutations against `zig build test-protovalidate`, 9: a searcher made ready once whatever
    the features; made ready with no feature; never marked ready; found by its slice and not
    its octets; `string.pattern`, `bytes.pattern`, and `matches` each with no feature; the
    interceptor that ignores the App's features; and an App's features of any type. Each was
    `CAUGHT`.

- **cel-spec's conformance suite** (decision 47, amended 2026-11-22).
  `tools/cel_conformance_check.sh` clones cel-spec at v0.25.3 and runs its 1,819 tests that
  declare no variables and build no message over `src/protovalidate/cel_expression.zig`, the
  code a rule's expression compiles into. It is the check `cel-conformance` of `tools/ci.sh`.
  - Its first run printed `pass 1027 refused 577 wrong 10`. The ten were four differences
    from cel-go, which the module now follows: the order of a double and an integer past 2^53,
    a side of `&&` and `||` behind `dyn` that holds no bool, a list's index of a uint or a
    double behind `dyn`, and `%s` of a timestamp and a duration. The suite also showed `%%`,
    which `format` now writes as `%`, and `dyn(x).flatten()`, which compiled: a function that
    no library declares now stops the build.
  - It prints `pass 1045 known 742 unchecked 29 refused 0 wrong 0 skipped 688`. The 742 are
    the lines of `tools/cel_conformance/known.txt`: eight extensions that protovalidate's CEL
    environment does not turn on, the strings extension but `format`, and the parts of the
    language that "Work not done yet" names. The 29 turn the type check off.
  - Mutations against `zig build test-protovalidate`, 10: a double compared with an integer
    exactly, the greatest int's bound as `>=`, no side behind `dyn` absorbed, a side that holds
    no bool as false, a uint index past the list wrapped, a double index with a fraction read,
    a uint index taken without `dyn`, `%s` of a type refused, `%%` written as nothing, and an
    undeclared function compiled behind `dyn`. Each was `CAUGHT`. Against the check: a line of
    `known.txt` that names no test, a line taken away, a value changed, and a value made a
    failure each made `compare.py` exit 1.

- **A map's entry in a macro** (decision 47). A macro over a map whose
  expression reads the map at the macro's variable, as `this.all(k, this[k] >= 0)` does, binds
  each entry's value beside the key (`cel_entry.zig`). The index reads that binding and
  searches no entry. The macro reads each key once, at the last entry that holds it, so it
  searches the later entries for the key: n(n − 1)/2 reads for a map of n keys, where the
  indexes read n(n + 1)/2. A macro inside the expression that binds the key's name or the map's
  first name again hides the binding, and the index searches the map. `size` of a string shorter
  than a word counts its octets when each is ASCII, where std's count decoded each one.
  - `tools/perf_check.sh`: validate rules valid took 1,169 instructions, where it took 1,418,
    and rules invalid 1,118, where it took 1,262. Decode and validate rules valid took 2,878,
    where it took 3,127. Each fast path, switched off, failed the check, and
    docs/performance.md lists by how much.
  - `tools/protovalidate_conformance_check.sh` printed `PASS (failed: 0, skipped: 0, passed:
    2872, total: 2872)`, and `tools/cel_conformance_check.sh` the counts it printed before.
    `tools/cel_differential_check.sh 1 2 3 4`, whose rules read `this.msi[x]` inside a macro
    over `this.msi`, agreed on each of its 32,000 verdicts. `tools/compile_time_check.sh`
    printed a ratio of 4.25, +3.2% over its baseline of 4.12.
  - Mutations against `zig build test-protovalidate`, 10: no skip of a key that a later entry
    holds, an index that reads the binding though an inner macro hides the map's name, or though
    the binding is another map's, no binding at all, a binding for each macro over a map, the
    first entry's value for each key, no search of the later stored entries or of a view's, a
    binding for an index at any name, and a short string's size with no ASCII check. Each was
    `CAUGHT`.

- **`==` of two lists, and `[]`** (decision 47). `==` and `!=` take two lists whose elements
  they take, and compare the elements at each place (CEL language definition, "Lists and
  Maps"; `cel_equal.zig`). Lists of two known lengths that differ read no element. Behind
  `dyn` the elements are compared as they run, so `dyn([1]) == [1u]` is true. `[]` is a list of
  `NoElement`, which the checker reads as `dyn`: it compares with any list, joins any list,
  and `in` and each macro take it. `filter` and `map` of it give `[]`.
  - `tools/cel_conformance_check.sh` printed `pass 1070 known 717 unchecked 29 refused 0 wrong
    0 skipped 688`, where it printed `pass 1045 known 742`. Its two lines for `[]` and for `==`
    of two lists left `known.txt`.
  - `tools/protovalidate_conformance_check.sh` printed `PASS (failed: 0, skipped: 0, passed:
    2872, total: 2872)`, `tools/cel_differential_check.sh 5 6` agreed on each of its 16,000
    verdicts, and `tools/perf_check.sh` counted each validation as before.
  - Mutations against `zig build test-protovalidate`, 13: two lists not taken by `==`, `[]`
    not taken with a list, no early end for two known lengths, a list taken as equal to a
    longer one, an element that differs ignored, the elements' text kept, no mark when only
    the left list writes text, two lists not compared as they run, and five that refuse `[]`:
    a variable over it read with no `dyn`, an index of it the same way, `in` over it, it joined
    with a list, and `filter` and `map` of it. Each was `CAUGHT`.

- **Map literals** (decision 47). The grammar reads `{k: v, ...}` ("'{' [MapInits] [','] '}'",
  CEL language definition, "Syntax"), and the Lean model reads it too: its vector file holds
  6,671 expressions, 16 of them new texts for the map's rules. A map literal is a
  `MapLiteral(K, V, n)` (`cel_map_literal.zig`): its keys are all of one type, and its values
  are all of one type. A key is an int, a uint, a bool, or a string ("Aggregate Values"). It computes each key and
  each value in the order of the text, and fails when two keys are equal. `==` compares two
  maps, a map field's too, key by key, and reads a message map's repeated key at its last
  entry. `{}` holds `NoElement` keys and values.
  - `tools/cel_conformance_check.sh` printed `pass 1142 known 645 unchecked 29 refused 0 wrong
    0 skipped 688`. A map literal of two key or two value types, and a field's name in
    backquotes, are the new lines of `known.txt`.
  - `tools/lean_check.sh 11 12 13` read 30,000 random expressions alike in the model and the
    Zig grammar. `tools/protovalidate_conformance_check.sh` printed `PASS (failed: 0, skipped:
    0, passed: 2872, total: 2872)`, `tools/cel_differential_check.sh 7 8` agreed on each of its
    16,000 verdicts, `tools/perf_check.sh` counted each validation as before, and
    `tools/compile_time_check.sh` printed a ratio of 4.26, +3.5% over its baseline of 4.12.
  - Mutations against `zig build test-protovalidate`, 20: no colon in an entry, no comma after
    the last entry, no map literal read, the tree's text of an entry, a key of any type, values
    of two types, two equal keys taken, the first value for each key, no step for each key
    read, each key read again later, no field of `{}`, a field of `{}` read with no `dyn`, two
    maps not taken by `==`, not compared as they run, no count of keys, keys of two types
    taken as equal, a repeated key read at its first entry, a key the right map lacks taken, the
    two values of a key not compared, and the text a map literal's value writes not kept. Each
    was `CAUGHT`.

- **Named groups in a pattern** (decision 47). The `stdx_regex` pin, and the validate
  example's stdx, moved from `a32eae9` to `d925231`, whose CI passed (stdx's run 45035200923).
  stdx's `compile` reads `(?P<name>re)` and `(?<name>re)` as RE2 does, checks the name as Go's
  regexp does, and keeps no name when its caller gives no storage, as `pattern.zig` gives none.
  At `a32eae9` the test of a named group stopped the build with `UnsupportedGroupName`.
  - `tools/protovalidate_conformance_check.sh` printed `PASS (failed: 0, skipped: 0, passed:
    2872, total: 2872)`, `tools/cel_conformance_check.sh` the counts it printed before, and
    `tools/perf_check.sh` counted each validation as before. `tools/compile_time_check.sh`
    printed a ratio of 3.87, -6.2% from its baseline of 4.12.

- **Stored lists read inline** (decision 37). In the valid `Rules`, the six rules together took
  about 190 instructions more than the sum of each alone. With all six in one function, the
  compiler stopped inlining a stored list's `Iterator.next`, `count`, and `at`, and made each a
  call. Each now reads a stored list inline and a view in a call of its own: the fast path
  first, as docs/performance.md asks. `<`, `<=`, `>`, and `>=` of two ints, or of two uints, now
  compare the two values, where they made a `?std.math.Order` of them first.
  - `tools/perf_check.sh`: validate rules valid took 722 instructions, where it took 1,169,
    and rules invalid 872, where it took 1,118. Decode and validate rules valid took 2,441,
    where it took 2,878. Each of the four fast paths, switched off, failed the check, and
    docs/performance.md lists by how much.
  - `tools/protovalidate_conformance_check.sh` printed `PASS (failed: 0, skipped: 0, passed:
    2872, total: 2872)`, `tools/cel_conformance_check.sh` the counts it printed before, and
    `tools/cel_differential_check.sh 9 10` agreed on each of its 16,000 verdicts.
    `tools/compile_time_check.sh` printed a ratio of 4.23, +2.6% over its baseline of 4.12.
  - Mutations against `zig build test-protovalidate`, 6: each of the four comparisons of two
    ints with its neighbour, the first stored element read for each, and a stored list's size
    one too large. Each was `CAUGHT`.

- **Unicode in a pattern** (decision 47). The `stdx_regex` pin, and the validate example's
  stdx, moved from `d925231` to `44615ef`. stdx's `regex` reads Unicode 17.0.0's properties,
  `\pL`, `\p{Greek}`, `\P{Lu}`, and `\p{^Lu}`, with Go's loose names, and folds `(?i)` by
  Unicode's simple case folding, as Go's regexp does. A `\p` that names nothing is
  `InvalidProperty`, which the test of a refused pattern now names. At `d925231` the new tests
  stopped the build with `UnsupportedProperty` and `UnsupportedCaseFolding`.
  - `tools/protovalidate_conformance_check.sh` printed `PASS (failed: 0, skipped: 0, passed:
    2872, total: 2872)`, `tools/cel_conformance_check.sh` the counts it printed before,
    `tools/cel_differential_check.sh 11` agreed on each of its 8,000 verdicts, and
    `tools/perf_check.sh` counted each validation within 0.1% of before.
  - `tools/compile_time_check.sh` printed a ratio of 4.68 on its first run, +13.5% over its
    baseline of 4.12, and 4.35, +5.7%, on the next. Its schema holds no pattern, and its runs
    earlier the same day gave 3.87 to 4.26, so the first run measured the machine's load.

- **Literals of two element types** (decision 47). A list literal such as `[1, 'a']`, or a map
  literal whose keys or values are of two types, is a `MixedList` or a `MixedMap`
  (`cel_mixed.zig`): a tuple of each element's type, typed `list(dyn)` or `map(dyn, dyn)` as
  cel-go types it. Its size, `in`, `==`, `type`, `%s` of `format`, an index the build knows,
  and `all`, `exists` and `exists_one` unfold for each element. A macro types its expression
  once for each element's type, with the variable read as behind `dyn` (`Scope.with_dynamic`).
  An index the build does not know gives no one type, and stops the build, unless a map's
  values are of one type; so do `filter` and `map`.
  - `tools/cel_conformance_check.sh` printed `pass 1174 known 614 unchecked 28 refused 0 wrong
    0 skipped 688`. `%s` of a map is the one new line of `known.txt`.
  - `tools/protovalidate_conformance_check.sh` printed `PASS (failed: 0, skipped: 0, passed:
    2872, total: 2872)`, `tools/cel_differential_check.sh 13 14` agreed on each of its 16,000
    verdicts, and `tools/perf_check.sh` passed.
  - `tools/compile_time_check.sh` printed a ratio of 4.75 on its first run, +15.3% over its
    baseline of 4.12. Run in turns with the tree before the change, it printed 4.49 and 4.46,
    where that tree printed 4.40 and 4.51, so the first run measured the machine's load.
  - Mutations against `zig build test-protovalidate`, 31: one type for each list, two equal
    keys taken, keys never equal, a size one too large, `in` true for any value, `in` and an
    index with no step, `==` of two maps refused, two lengths taken as equal, a longer list
    taken as equal, no count of keys, the values of a key not compared, keys of two types taken
    as equal, no index by the values' one type, a place past the end, the first key for each
    constant, a missing key's index read as the first value, the variable not behind `dyn`, no
    absorbing value, a failure dropped, `all` inverted, `exists_one` of two matches, an
    expression that gives no bool read as false, the `dyn` flag lost in the checker and in the
    scope, `%s` that takes no mixed list or writes no comma, `type` of a list as a map, a key
    of any type, no constant keys, and a literal of two types read as one. Each was `CAUGHT`.

- **A repeated key searched for after its result** (decision 47). `all` and `exists` over a
  map whose expression reads the map at the key searched the entries after each key for a
  repeat before the expression ran. In the valid `Rules`, three such searches took 148 of its
  722 instructions. An earlier entry of a repeated key holds a value that is not the map's. But
  a result that does not end the macro changes nothing, since the key's last entry runs too. So
  the search now runs only for the absorbing value or a failure, and a valid message runs none.
  `exists_one` still searches before each key: no benchmark holds such a rule.
  - `tools/perf_check.sh`: validate rules valid took 580 instructions, where it took 722, and
    rules invalid 831, where it took 872. Decode and validate rules valid took 2,299, where it
    took 2,441. With the search first again, three rows failed the check, and
    docs/performance.md lists by how much. A form that searched from two places in the loop
    counted 574 and 872, and the tree holds the form of one place.
  - A loop over a stored map's entries beside the map's iterator counted 651. The compiler
    built the expression a second time, and that copy cost more than the iterator it spared.
    The tree does not hold it.
  - `tools/protovalidate_conformance_check.sh` printed `PASS (failed: 0, skipped: 0, passed:
    2872, total: 2872)`, `tools/cel_conformance_check.sh` the counts it printed before, and
    `tools/cel_differential_check.sh 15 16` agreed on each of its 16,000 verdicts.
  - `tools/compile_time_check.sh` printed 4.45 and 4.63, in turns with the tree before the
    change, which printed 4.42 and 4.49: about 3% more, for the map rules of its schema. The
    check's limit is 12% over 4.12, and CI's runner printed 4.06 for the tree before.
  - Mutations against `zig build test-protovalidate`, 4: no search for the absorbing value, no
    search for a failure, a search for every result, and a failure kept for a repeated key.
    Each was `CAUGHT`.

- **The right side of `&&` and `||` unwrapped** (decision 47). `bench-validate --counters` gave
  no counts on GitHub's x86-64 runners, and on its arm64 one it gave valid `Rules` 2.72
  instructions a cycle and no branch miss, so the time went to waits. Its disassembly showed
  each element of a macro write the right side's result as a 16-bit error and an 8-bit bool,
  then load the four octets as one, which store forwarding on x86-64 does not serve.
  `eval_logic` passed the side's error union on with `return`; it unwraps it with `try` now.
  The disassembly of `bench-validate` holds no such pair of stores.
  - `zig build bench-validate`, eight rounds in turns on this tree's x86-64 machine: validate
    rules valid took 43.6 ns, where it took 68.7, and rules invalid 56.5, where it took 78.2.
    Decode and validate rules valid took 164.3 ns, where it took 189.4. Each other case moved
    within the spread of its rounds.
  - `tools/perf_check.sh`: validate rules valid took 561 instructions, where it took 580. With
    the side passed on again, it failed the check by 3.39%.
  - `tools/protovalidate_conformance_check.sh` printed `PASS (failed: 0, skipped: 0, passed:
    2872, total: 2872)`, `tools/cel_conformance_check.sh` the counts it printed before,
    `tools/cel_differential_check.sh 19 20` agreed on each of its 16,000 verdicts, and
    `tools/compile_time_check.sh` printed a ratio of 4.41, +6.9% over its baseline of 4.12.
  - No behaviour changed, so no mutation applies.

- **The program's CPU features in `connect` and `oidc`** (decisions 10 and 34, amended
  2026-11-24; https://github.com/c4milo/connect-zig/issues/14). No public name changes. Five
  calls of `connect` take `cpu_features` as their last argument: `error_json.encode`,
  `end_stream.encode`, `trailers.write`, `get.write_query` and `get.message_octets`. Three
  `Storage` types and `oidc.VerifierOptions` take a field `cpu_features`, with no default. The
  server and the client pass the features of their `Encoders` and `Decoders`. The oidc, quickstart
  and socket server examples detect the features and pass them, and the oidc example names stdx.
  - `zig build test` passed, with the examples. `zig build test-connect` printed 76 of 76 tests
    passed, and `zig build test-oidc` 57 of 57.
  - Mutations, 16. Against `zig build test-oidc`: `Verifier.init` that keeps the target's
    features in place of the options', and `verify` that writes no features into the `Claims`.
    Each was `CAUGHT`. A JSON reader or a base64 coder on the target's features writes the same
    octets, so no test sees it. 11 such mutants each passed every test, and the lint's new rule
    `target-features` refused each one: oidc's header, claims and JWK Set readers, its string
    lookup and its `Reader` through `@import("platform")`, and connect's `Tokens`, the base64 that
    `Tokens` keeps, the error body, the end-stream message with `.target()`, a GET's query
    through an alias, and a "-bin" trailer. Three mutants of the rule, which reads comments,
    refuses the ruled default, or reads every directory, were each `CAUGHT`.
- **A `Decoder` and an `Encoder` in `protobuf`** (decision 50;
  https://github.com/c4milo/connect-zig/issues/14). Public names: `protobuf.Decoder` and
  `protobuf.Encoder` join, each made once with `init(cpu_features)`. `decode`, `decode_into`,
  `decode_into_use`, `merge`, `decode_json`, `decode_json_with`, `encode_json` and
  `encode_json_with` leave the root and become their methods. Every program needs them: each
  one that decodes or writes JSON. `connect.status.decode` takes `cpu_features`. The plugin and
  the examples detect the features once and pass them.
  - `zig build test` passed, with the examples, and each check program built.
  - `tools/perf_check.sh` wrote a new `bench/instructions.txt`. `main`'s baseline already failed
    four rows on this machine: validate medium valid and invalid, +5.5% and +5.8%, and decode
    and validate medium, +2.9% and +3.3%. Against `main` counted here, binary decode took 1.1%
    to 3.8% more instructions and JSON decode 1.5% to 17.3% fewer (decision 50).
  - Mutations against `zig build test-protobuf`, 8, each `CAUGHT`: no string checked; a string
    a decode checked checked again; `decode`, `decode_into`, a repeated string, a stored repeated
    string, a singular string and a `Lazy` message each read with no check. Against `zig build
    lint`, 4, each `CAUGHT` by `target-features`: `Decoder.init`, `encode_json`, `decode_json`
    and JSON bytes on the target's features.
- **One statement of the CPU's features in a server** (decision 10, amended 2026-11-24 again;
  https://github.com/c4milo/connect-zig/issues/14). No public name changes. The module graph
  gains one edge: `connect_colibri` imports stdx's `platform`, for the type of the App's field.
  `connect.server.Options`, `Accepted`, and `Refused` hold `cpu_features`; `connect.Encoders`
  and `connect.Decoders` lose it. `compress`, `decompress`, and the client's `Response.init`
  take it as their last argument. Each example's App holds the field, and each example names
  stdx. `route.zig` passed 500 lines, so what a route reads of the App is `route_app.zig`.
  - `zig build test` passed, with the examples, and each check program built.
  - Mutations, 16, each `CAUGHT`. Against `zig build test-connect`, 8: a POST's `Accepted`, a
    GET's, a refusal with an error, and one with no body each without the options' features;
    a refusal's reply and a client's `Response` without theirs; `compress` and `decompress`
    each on other features. Against `zig build test-connect-colibri`, 4: a route that reads no
    features of the App, one that accepts with none, an envelope inflated with none, and an
    App's field of another type that passes. `route_app_test.zig` catches the first three: a
    route inflates a gzip request, and the decoder's CRC-32 path names the features it took.
    Against `zig build lint`, 3: a route on the build target's features, a server's `Options`
    with that default, and the rule's one passing line taken in any file. One more showed a
    gap, and the design closed it: the features of a refused request went through two calls
    by hand, where no output shows a wrong value. `Refused` now carries them from `accept`.
  - A program that asks stdx with a `.release` other than connect-zig's fails its build with
    "file exists in modules 'platform' and 'platform0'". The quickstart project showed both
    results, and docs/guide.md states the rule.
- **A `Client` that a program's calls share** (decision 51;
  https://github.com/c4milo/connect-zig/issues/14). Public names: `connect.Client` joins. Each
  program that makes a call needs it: it holds the program's CPU features and its codecs, and
  its calls are `request`, `write_message`, and `response`. `connect.client.request`,
  `connect.client.write_message`, and `connect.client.Response.init` leave, and
  `connect.client.Options` loses `encoders`, `decoders`, and `cpu_features`.
  `connect_colibri.ClientCall.init` and `init_stream` take the client as their first argument.
  Each example, the conformance client, and the interop client make one `Client` as they
  start. No default of the build target's features is left, and the rule `target-features`
  passes the test-support files alone.
  - `zig build test` passed, with the examples, and each check program built.
  - Mutations, 13, each `CAUGHT`. Against `zig build test-connect`, 8: a GET's message, and
    a POST's or a stream's, each compressed with no features; a response that keeps no
    features of its client, and one that keeps no decoder; an HTTP failure read with no
    decoder; a POST, and a GET, that names no coding the client's decoders read; and `Client`
    off the list of public names. Against `zig build test-connect-colibri`, 3: a call that
    keeps nothing of its client, one that keeps no codec, and one that keeps no features.
    Against `zig build lint`, 2: a `Client` with the build target's features as its default,
    and the rule passing a field's default again.
  - Two of the 13 first passed every test: the GET's message compressed with no features,
    and the GET that names no coding. Both lines are older than this step. Two tests of
    `client_call.zig` now hold them: the gzip encoder's CRC-32 path names the features each
    kind of request took, and each kind of request names the client's codings.
- **colibri at 19a4b51, whose configurations state the CPU features** (decision 51, amended
  2026-11-24; https://github.com/c4milo/colibri/issues/156). No public name changes, and no
  file of `src/` changes: `zig build test-connect-colibri` passed its 77 tests on the new pin
  as it was. colibri's `server.Config` and `client.Config` take `cpu_features` with no
  default, so each program states it, or its build stops:
  - A server states its App's value in `.engine`: the quickstart, the harness's `serve`, the
    conformance server, the interop server, and the OTLP sink. `examples/std_io` and the
    harness's in-memory server state it in the `server.Config` they hold.
  - A client states its `connect.Client`'s value in its pool's configuration: the quickstart's
    client, and the conformance and interop clients through `Transport.begin`, which takes it
    as its last argument. The harness's `Rounds.init` gives both of its sides the App's value.
  - No check of connect-zig changes, so no mutation ran: the compiler refuses a configuration
    without the field, and colibri's own tests hold what its codecs do with the value.
  - Run on x86-64 Linux, each passed: `zig build test`, with the examples;
    `tools/generate_check.sh`; `tools/interop_check.sh`; and `tools/conformance_check.sh`,
    3,714 cases against the server and 10,711 against the client. `tools/perf_check.sh` gave
    each operation the count it gave on the pin before, the routed calls included.
  - Those checks ran on colibri at 012b745. Its package is the package of 19a4b51, with the
    same hash: the two commits differ in colibri's `tools/` and `docs/` alone. 012b745 failed
    one section of colibri's CI, its consumer project, and 19a4b51 holds the fix.

- **One module** (decision 52). Public names: see step 40. Each example adds `connect_zig`
  alone and names no stdx. `protobuf_messages`, `sans_io_call`, and the new `std_http` pass
  `.colibri = false`. `kitchen.proto` and `large.proto` lose their services, which no program
  called, so the example of messages declares no RPC. `tools/generate_check.sh` matched every
  `gen/` folder, with buf 1.74.0.
  - On x86-64 Linux, `protobuf_messages`, `sans_io_call`, and `std_http` build static programs
    with no `ch_` symbol, where `eliza` links libc. `std_http` answered curl over Connect, with
    a 400 and `invalid_argument` for an empty sentence, and buf curl over gRPC-Web.
  - Mutations, 8, each `CAUGHT`. Against `zig build example-std_http`: the module without
    colibri that still names it. Against `zig build example-eliza`: the option false by
    default. Against `zig build example-oidc`: `oidc` never named. Against `zig build
    test-connect-zig`: `server`, and `tls`, named by the refusal with colibri. Against `zig
    build test-plugin`: the library's own files importing `connect_zig`, a library module
    imported by its own name, and every file importing `protobuf`.
  - `server` named by the refusal first passed `zig build test-connect-zig`, which checked
    the list with `@hasDecl` alone. A test now reads one declaration of each colibri name.
  - The `layering` rule leaves out `src/connect_zig`, which names colibri's modules for a
    program, as `build.zig` exported them before, and calls none of them. No library module
    imports it, so the rest of `src/` still runs on any event loop (decision 32).
  - `zig build test` passed on x86-64 Linux, with Zig 0.16.0, on colibri at 19a4b51.
  - `tools/package_check.sh` passed on the same machine: the quickstart, which adds
    `connect_zig` alone, built against connect-zig as a fetched package, and its server answered
    its client over h2 and h3 and curl over h11.

- **colibri at a88c515, whose package exports `colibri` alone** (decision 52, amended
  2026-11-25; colibri decision 170). No public name of connect-zig changes. `connect_colibri`,
  `connect_zig`, the conformance programs, the interop programs, the OTLP sink, and the routed
  calls of `bench/` import `colibri`, and read its modules as fields.
  - `zig build test` and `tools/package_check.sh` passed on x86-64 Linux, with Zig 0.16.0. The
    package's hash came from `zig fetch` over a `git archive` of a88c515, which hashes the files
    of `.paths` as a fetch of the URL does.
  - The owner had colibri's history rewritten on 2026-11-25, to name him as each commit's author.
    The commit this record first named dfc5021 is a88c515, with the same tree and package hash.
  - colibri at f8d107a pins stdx at its rewritten 1ef992a, so connect-zig pins it in its place.
    Its package hash changed with its `build.zig.zon`, and came from `zig fetch` over a
    `git archive` of the commit, as before.

- **colibri at a99272f and stdx at b643d58, whose package exports `stdx` alone** (stdx decision
  6, amended 2026-11-25; colibri decision 171). No public name of connect-zig changes:
  `connect_zig.platform` is `@import("stdx").platform`. Each module that took stdx's `json`,
  `platform`, `base64`, `gzip`, `zstd`, `brotli` or `regex` takes the one module `stdx`, the
  instance colibri builds on, and reads them as its fields: `stdx.encoding.json`,
  `stdx.compress.gzip`. The routed calls of `bench/` copy that module in ReleaseFast.
  - colibri's design §8 step 58b changed two calls. `Engine.receive` writes into a
    `server.ReceiveResult` that the program keeps, and `Router.handle` takes the event by
    pointer. The harness of `examples/`, `examples/std_io`, the routed calls and the tests of
    `connect_colibri` keep one result beside their engine, or pass the event's address.
  - `zig build test` passed on x86-64 Linux, with Zig 0.16.0, and so did the build of every
    program `zig build test` does not run, `zig build bench -- --quick` and
    `tools/package_check.sh`.
  - colibri c1aceb5, which v0.20.0 tags, differs from a99272f in its version and its install
    lines alone, so connect-zig pins it in its place.

- **One name for each thing in `connect_zig`** (decision 52, amended again 2026-11-25). No
  program uses the API yet, so the owner chose to change it. `CpuFeatures`, stdx's type, takes
  the place of `platform`, the whole module. `server`, `client`, `http`, and `tls` leave, since
  `colibri` names each: a program writes `connect_zig.colibri.server`. Every example, the
  README, the guide, and docs/protovalidate.md follow.

- **colibri at b53e1d3a and chapulin at bda41cf6, whose module defines its own hook** (decision
  34 as amended on 2026-11-25; colibri decision 172). No public name of connect-zig changes. No
  program, example, or check defines `ch_assert_fail`, and the harness exports no `hooks` module.
  `connect_zig` references colibri when a program reaches it, so the export of chapulin's
  module runs. The new test `zig build test-connect-zig-messages` codes a message with colibri
  in the module and names no colibri type, as a program's own unit test does.
  - Mutations, 4, each `CAUGHT`. Against `zig build test-connect-zig-messages`: the module's
    reference to colibri removed. Against `zig build checks`: the interop client's test without
    its reference. Against `zig build examples`: the github service's test without its
    reference. Against `zig build test-oidc`: a program's own `ch_assert_fail` beside chapulin's.
  - `zig build test`, the build of every other program, the three servers on a socket, `zig
    build bench -- --quick`, and `tools/package_check.sh` passed on x86-64 Linux, with Zig
    0.16.0. The package hash of colibri came from the colibri session, by `zig fetch` over a
    `git archive` of the commit.
- **colibri at 64f02df4 and Rotor at af06860, whose server shares its h3 port** (colibri decision
  173, https://github.com/c4milo/colibri/issues/155). No public name of connect-zig changes. The
  socket server and the OTLP sink on `colibri.Server` can run several copies on one port over TLS.
  colibri pins Rotor at af06860, so this tree and `examples/harness` pin it there too, and a
  program links one Rotor.
  - No check changes, so no mutation ran.
  - `zig build test` and `zig build examples` passed on x86-64 Linux, with Zig 0.16.0. The
    package hashes came from `zig fetch` over a `git archive` of each commit.
- **colibri at 3ea5851d and stdx at 5de7d89f: chapulin through stdx** (decision 34 as amended
  again on 2026-11-25; colibri decision 174; stdx's decision 87). No public name of connect-zig
  changes. `oidc` reads its JWS calls from `stdx.crypto.jws`, and the build asks stdx with
  colibri's request, so `build/chapulin.zig` and the chapulin pin are gone. The module
  `connect_zig` references stdx's root, which keeps chapulin's hook. The github service's tests
  name `connect_zig` in place of colibri, and the interop client's tests keep their reference to
  colibri, whose root reads stdx's.
  - Mutations, each `CAUGHT`: the module's reference to stdx removed, against `zig build
    test-connect-zig-messages`, whose link fails on `ch_assert_fail`; the github service's and the
    interop client's references removed, against `zig build examples` and `zig build checks`,
    which fail the same way; and stdx asked with no `crypto` beside colibri, against `zig build
    test-oidc`.
  - `zig build test` passed on x86-64 Linux, with Zig 0.16.0.
  - The package hashes were computed from each commit's tree by a script that gives Zig 0.16's
    hashes of the pins before them, and the colibri session confirmed stdx's and chapulin's with
    `zig fetch`.

- **JSON into storage** (step 41, decision 37 as amended on 2026-11-30). Public names: see step
  41. The benchmark's JSON decode+walk takes `decode_json_into`, with the storage its binary
  decode+walk takes.
  - `zig build test` passed, with the examples. `zig build test-protobuf` printed 123 of 123
    tests passed, and `zig build test-connect` 80 of 80.
  - The judge, against `main` counted on the same machine: JSON decode+walk took 16.2% fewer
    instructions for medium, 10.6% fewer for packed, 10.4% fewer for tree, and 2.7% fewer for
    large, and 1.3% more for varints and 0.6% more for small. Binary decode+walk took 2.1% fewer
    for medium and packed, and 0.3% more for tree. Small's JSON decode, whose code did not
    change, took 1.1% more, and the routed calls moved by 1.4% or less.
  - `bench/instructions.txt` takes each row that moved by its change on this machine, and no
    other. This machine counts the validation rows 5% to 9% under the file, for `main` too, so a
    whole new file would carry this machine's counts into rows the change does not touch.
  - Timed on an Intel Xeon at 2.30 GHz, in five rounds in turns on one core: tree's JSON
    decode+walk took 10.7 µs, where `main` took 22.7 µs. The rounds of a row spread by up to 95%,
    so no other row's time is claimed.
  - Mutations, 13, each `CAUGHT`. Against `zig build test-protobuf`, 7: no fallback in
    `decode_json_into`, or in `decode_json_into_use`; the fallback reporting what the refused
    decode took; no shortage reported; no list stored; each `Lazy` message stored; and a list's
    elements decoded as `stored`. Against `zig build test-connect`, 4: JSON decoded with no
    storage; a short JSON message not counted; every message counted; and storage of no octets
    taken. Against `tools/perf_check.sh`, 2: `run_count` out of line, which took tree's binary
    decode+walk 3.0% over the new baseline; and each string checked again, which took strings'
    JSON decode+walk 22.3% over it and medium's 4.9%.
  - `zig build test-protobuf -Drelease --fuzz=20K` passed. Zig 0.16.0's runner reported one
    property, so the new one ran over its corpus alone.

- **One decode and one encode** (step 42, decision 53). Public names: see step 42. Every call in
  the library, the examples, the checks, the conformance programs, and the benchmarks takes the
  two calls. connect's `Status.encode` and protovalidate's `Report.encode` keep their signatures,
  and encode with an `Encoder` of no features.
  - `zig build test` passed, with the examples and `zig build options-check`. `zig build
    test-protobuf` printed 125 of 125 tests passed.
  - The judge, against the tree before the step, counted on the same machine: 55 of the 68
    operations took the same count. Medium's binary decode took 5 more instructions, and its
    JSON decode and JSON decode+walk 10 more each: one copy of the decoded message took 80
    instructions in `memcpy` where it took 75. Each row runs the same copies as before. Medium's
    decode and validate took 5 fewer, its routed calls 2 fewer, and small's routed calls 1 more.
    `bench/instructions.txt` takes each of those 13 rows by its change, and no other.
  - Timed on an Intel Xeon at 2.30 GHz, in five rounds in turns on one core: each operation's
    median moved by 3% or less, but tree's binary encode, whose count did not move, which took
    4.5% less. The rounds of a row spread by up to 93%, so no time is claimed.
  - Mutations, 16, each `CAUGHT`. Against `zig build options-check`, 10: each refusal of
    `call_options` taken out in turn, for options that are no struct, no `.format`, a format
    known at run time, a format that names no `Format`, a missing option, an unknown option,
    `.storage_usage` without `.storage`, a `.json` of other buffers, and `.any_types` known at run
    time; and `.any_types` taken off a JSON encode's options, which the case `accepted` then
    refuses.
    Against `zig build test-protobuf`, 6: a binary and a JSON decode that ignore `.storage`, and
    that ignore `.storage_usage`, and a JSON decode and a JSON encode that ignore `.any_types`.

- **Fuzz properties at each parser of network input.** No public name changes. Each property
  holds a parser to a reference written in its test from the rule it follows, or holds what a
  writer writes to what the reader reads back. `zig build test` runs each over its corpus.
  - `connect`: `grpc-message` escapes, `grpc-status`, and the gRPC-Web trailers frame
    (`trailers.zig`); a GET query's escapes, and any message through `write_query` and
    `read_query` (`get.zig`); `Accept-Encoding` weights (`compression.zig`); envelopes
    (`envelope.zig`); `Connect-Timeout-Ms` and `grpc-timeout` (`timeout.zig`); the error body
    (`error_json.zig`); and the end-stream message (`end_stream.zig`).
  - `protobuf`: a Duration's and a Timestamp's text (`time_text.zig`), and a JSON round trip of a
    message of every kind and every well-known type, through binary too
    (`protobuf_json_round_trip_test.zig`).
  - `protovalidate`: CEL's `int` and `uint` of a string, against Go's `strconv`, which cel-go
    calls (`cel_function.zig`); and IP addresses and prefixes (`format_ip.zig`).
  - `oidc`: a token no key signed is refused, and so is a signed one cut short or changed
    anywhere but its last letter, and a refusal leaves the claims empty
    (`verifier_fuzz_test.zig`).
  - What the properties found, each now fixed and named in CHANGELOG.md:
    - `std.fmt.parseInt` takes a sign and an underscore. A percent escape read "%+1" as 0x01,
      in `grpc-message` and in a GET query; `grpc-status` read "+5", "-0", and "1_0"; an IPv6
      group read "+1" and "1_0", and a prefix length "+8"; a Duration read "1_0s" as 10
      seconds; and CEL's `int` read "1_0" as 10, and `uint` read "+5" and "-0", which cel-go
      v0.33.2 refuses, run here.
    - An `Accept-Encoding` weight went through `std.fmt.parseFloat`, which reads "inf", "1e0",
      and "0x1p0", and was found by "q=" anywhere in the parameters, so ";x-aq=0" refused gzip.
      It is now RFC 9110 §12.4.2's qvalue, in thousandths, with no float.
    - The gRPC-Web trailers frame took a line whose name is no token, or whose value holds a
      line feed, which its writer refuses (RFC 9112 §5, RFC 9110 §5.5).
  - The fuzzer ran each module with `-Drelease`: `connect` 21,008,355 runs, `protovalidate`
    9,006,713, `oidc` 300,299, and `protobuf` 8,013,497 in its last pass. None failed but on
    the bugs above, and on two buffers of the properties' own, which were too small.
  - The record of step 41 says Zig 0.16.0's runner fuzzed one property of a module. It fuzzes
    each in turn, `<runs>` times each, and its report names the first alone, with the runs of
    all of them.
  - Mutations, 16, each `CAUGHT`. Against `zig build test-connect`, 8: each escape read by
    `std.fmt.parseInt` again, in `grpc-message` and in a GET query; `grpc-status` read so; a
    frame's lines left unchecked; a qvalue's dot left unchecked; any parameter read as the
    weight; an envelope's reserved flags left unchecked; and a `grpc-timeout` of a unit alone
    read as zero. The last two were `NOT CAUGHT` at first, so ";x=1" and "S" joined the tests
    and the corpora. Against `zig build test-protovalidate`, 4: a group, and a prefix length,
    read by `std.fmt.parseInt`; `int` taking "_"; and `uint` taking a sign. Against `zig build
    test-protobuf`, 2: a Duration's digit check taken out, and a FieldMask path read with its
    capitals. Against `zig build test-oidc`, 2: a failed signature ignored, and a refusal that
    keeps the claims it wrote.
  - `zig build test` passed.

- **CI fuzzes each push and each tag** (decision 54). No public name changes.
  `tools/fuzz_check.sh` fuzzes each module that holds a property, and `tools/ci.sh` runs it as
  `fuzz`, 50K runs of each property, and on a tag as `fuzz-long`, 500K.
  - Mutations, 13, each `CAUGHT` by `tools/scripts_test.sh tools/fuzz_check_test.py
    tools/ci_test.py`: an `error: ` line ignored; the exit status ignored; `error: ` read anywhere
    on a line; the list of modules left unchecked; a folder's `_` kept in its step's name; an
    input of 4,096 octets cut; the cut keeping one octet more; the build out of ReleaseSafe; a
    failure that stops the modules after it; the report left empty; a named module left
    unchecked; a failure that prints no input; and `fuzz-long` run on each push.
  - `tools/scripts_check.sh` passed: ruff, ShellCheck, and the 149 tests of the scripts.
  - CI's first `fuzz` job, in [run
    46539663900](https://github.com/c4milo/connect-zig/actions/runs/46539663900) on GitHub's
    x86-64 runner, found no failure in 10 minutes, from an empty cache. Most of that time went to
    the ReleaseSafe builds. It ran `protobuf` 408,120 times, `connect` 352,885, `protovalidate`
    151,310, and `oidc` 50,859, and saved the fuzzer's inputs in its cache.
  - `tools/ci.sh --only fuzz-long` found no failure in 901 seconds, with its builds cached, on an
    x86-64 Linux machine of 4 cores. It ran `protobuf` 4,006,090 times, `connect` 3,501,327,
    `protovalidate` 1,500,518, and `oidc` 500,251.
  - Before them, on the same machine, `zig build test-<module> -Drelease --fuzz=<runs>` found no
    failure: `connect` 56,004,121 runs in 1,466 seconds, `protovalidate` 24,001,147 in 1,629, and
    `oidc` 2,000,742 in 312.

- **colibri v0.24.0, at 012a59c3** (decision 34 as amended; colibri decisions 163 as amended,
  176, and 179). No public name of connect-zig changes. colibri v0.23.0 renamed the router's
  three sizes, so each program, example, and test that sets them takes `response_buffer_bytes`,
  `request_body_bytes`, and `request_header_bytes`, as the README and the guide now show. colibri
  v0.24.0's router opens an h2 stream's receive window once a route accepts a request with a
  body, through the engine's `expect_body`. A connect-zig route names no `.request_body_max`, so
  the window opens to every byte the client sends. The stand-in engines of connect-colibri's
  tests and of the benchmark's routed calls take the call. stdx v0.4.0, chapulin, and Rotor stay
  at the commits colibri pins, and colibri asks stdx for the same options as before.
  - Mutations, 3, each `CAUGHT` by the new test of `pull_test.zig`, against `zig build
    test-connect-colibri`: the routes given a body limit of 1 MiB, and one of 1 KiB, below h2's
    first window; and a stand-in that records no window. The third first failed to compile,
    which proves nothing, and was written again.
  - `zig build test` passed on x86-64 Linux, with Zig 0.16.0: 141 steps and 699 tests.
  - `tools/perf_check.sh` passed. The routed calls count 0.4% to 0.6% more instructions, from the
    router's check of each request's body, and no operation passed 2%. It first failed to build
    `bench-call`, whose stand-in engine had no `expect_body`; `zig build test` does not compile it.
  - `tools/conformance_check.sh` passed: the server's 3,714 cases and the client's 10,711, with
    none listed as known to fail.
  - The package hash came from `zig fetch` on a local copy of v0.24.0's tree, since Zig's HTTP
    client could not reach GitHub through this machine's proxy. It equals the hash in colibri's
    release notes.

- **Each Zig block of the docs is an excerpt of code that runs** (decision 55). No public name
  changes. `tools/doc_snippets.py` is the check `doc-snippets` of `tools/ci.sh`. Its first run
  refused 24 of 26 blocks. The README, the guide, `docs/protovalidate.md`, and the READMEs of
  `eliza` and `harness` now quote the examples, and `examples/validate` checks a message with
  `protovalidate.validate` before its calls, so the document that shows that call quotes code
  that runs.
  - Mutations, 11, each `CAUGHT`. Against `tools/scripts_test.sh tools/doc_snippets_test.py`,
    10: a block's indentation kept; a fence under a list item missed; a window compared with its
    indentation; `tools/` read as a source; `docs/specs` read; a block found nowhere not counted;
    the program exiting 0 on one; a first line compared with its indentation; a blank line that
    keeps its spaces; and a window that stops a line before a file's end. Against `zig build
    example-validate`, 1: the program checking a valid account, which gives no violation.
  - `tools/scripts_check.sh` passed: ruff, ShellCheck, and the 173 tests of the scripts. It also
    found that `tools/fuzz_check_test.py` passed no `check` to `subprocess.run`: the check ran
    before the file was tracked, so CI's `scripts` failed from 633d913 on. The calls pass
    `check=False` now.
  - `zig build test` passed on x86-64 Linux: 141 steps and 699 tests.

- **The code the plugin writes is fuzzed** (decision 54 as amended). No public name changes.
  `zig build test-generated-fuzz`, in `tools/generated_fuzz`, holds one property. Any bytes that
  decode as `kitchen.Tree` encode the same twice, and the message of that round trip writes the
  JSON of the message it came from. Any bytes that decode as the validation benchmark's `Small`,
  `Medium`, or `Rules` give one verdict, with the same violations in order, before and after a
  binary round trip. `tools/fuzz_check.sh` fuzzes it as the module `generated-fuzz`.
  - A fuzz build of `test-generated` took 8.7 GB and had not finished after 14 minutes, since it
    compiles the message of 1,200 fields in ReleaseSafe, so the property is a test of its own. Its
    build and 51,481 runs took 83 seconds, and found no failure.
  - Mutations, 6, each `CAUGHT`. Against `zig build test-generated-fuzz`, 3: a `sint64` written
    with no zigzag, caught by the binary round trip; a list's count read from its message's
    length, caught by the verdicts of two tags written long; and an `optional` integer's zero
    left off, which both binary passes agree on, caught by the JSON of the round trip alone.
    Against `tools/scripts_test.sh tools/fuzz_check_test.py`, 3: the list check that reads `src/`
    alone, that reads the first folder alone, and a list that leaves out `generated-fuzz`.
  - `zig build test` passed on x86-64 Linux: 144 steps and 701 tests.

- **Each fuzz seed runs as written** (decision 54 as amended). The new module `fuzz_input`, which
  the tests alone import, exports `slice`, `value`, and `slices`, which write a corpus entry in
  the form `std.testing.Smith` reads. Each corpus of the 20 properties is written with it. Before,
  the Smith read each entry of plain text as an empty slice, so each property ran on an empty
  input alone. The lint rule `fuzz-seeds` refuses a corpus of plain text.
  - Each property holds on each of its seeds, under `zig build test`, and under the fuzzer for
    2K runs of each property of `connect`, `oidc`, and `generated-fuzz`.
  - Mutations, 6, each `CAUGHT`. Against `zig build test-fuzz-input`, 3: a slice's length
    written big-endian; a value written big-endian; and `slices` that keeps each text plain.
    Against `zig build lint`, 3: the rule that passes a string literal as an entry; the rule that
    refuses a corpus line naming `fuzz_input`; and the plain timeout seeds put back.
  - `zig build test` passed on x86-64 Linux: 146 steps and 707 tests.

- **A route and a client call are fuzzed** (decision 54 as amended). No public name changes.
  `zig build test-connect-colibri` holds two properties, and `tools/fuzz_check.sh` fuzzes them as
  the module `connect-colibri`.
  - `route_fuzz_test.zig` sends a route any request: its route, content type, version, codings,
    accept list, timeout, query, and body, in up to eight pieces, to an engine that takes from 0
    to 4,096 octets at a time, and resets some requests early. The router takes each event, and
    the response ends or the router cancels its stream. connect-zig's client reads the response
    in the request's protocol with no error, in the outcome the interceptor saw. The next request
    on the same router gets the response of a new router.
  - `client_fuzz_test.zig` gives a client call any response: status, headers, trailers, body, and
    how its exchange ended. Each read ends with one outcome. A unary or client-stream success
    holds one message. A client or bidirectional stream read in pieces gives the first messages
    of the whole read, and every one when the whole read succeeds.
  - `tools/fuzz_check.sh 20K connect-colibri` ran 42,518 runs in 173 seconds, its build
    included, and found no failure.
  - Mutations, 8, each `CAUGHT`, against `zig build test-connect-colibri`. On the client: the
    unread octets kept from the end of the last feed, which loses a message when the program
    reads after the last piece alone; a second message of a client stream taken; and gRPC's status
    read from the headers. On the route: a chat's trailers kept for the next request; a cut
    envelope dropped; a gathered body not kept; a held message not counted as sent; and each error
    body naming `internal`, which a seed caught, the truncated chat request.
  - `zig build test` passed on x86-64 Linux: 146 steps and 714 tests.

- **oidc's check measured** (design §8, "Work not done yet"). No public name changes.
  `zig build bench-oidc` runs bench/oidc_main.zig, which times `Verifier.verify` ReleaseFast for
  a token of each algorithm, and two refusals that split a check. A verifier that holds the key
  under another "kid" reads the header alone. A token with one letter of its signature changed
  is read up to its signature's check. src/oidc/rsa_vectors.zig is now the module
  `oidc_rsa_vectors`, which the tests and the benchmark both read, since a file belongs to one
  module of a compile.
  - The median of three rounds on an Intel Xeon at 2.10 GHz with 4 virtual CPUs, each round
    beside `zig-out/bin/bench-call`. A whole check, then its refused signature, took 69.0 µs and
    65.2 µs for ES256, and 111.1 µs and 110.3 µs for EdDSA. They took 41.3 µs and 46.7 µs for
    RS256 with a key of 2048 bits, and 151.4 µs and 150.4 µs with 4096 bits. Reading a header
    took 0.56 µs to 0.66 µs.
  - A small Connect unary call took 0.34 µs, and a gRPC one 0.39 µs. One check costs 120 to 450
    calls. On one core, RS256 checks of 2048 bits alone hold about 24,000 calls a second.
  - RS256's refused signature took longer than its whole check, which costs more: its rounds
    ranged from 40.8 µs to 49.1 µs, a spread that other work on the machine gives.
  - `zig build test` passed on x86-64 Linux: 146 steps and 714 tests.

- **The CEL grammar compared with cel-go's parser** (decision 56). No public name changes.
  `tools/cel_grammar_check.sh` holds the grammar the compiler runs to cel-go's parser, text by
  text, over the Lean model's vectors and random texts, and is the check `cel-grammar` of
  tools/ci.sh. Its first run found three departures from the definition, which this step fixes
  in the grammar, in the model, and in the vectors: `[,]` and `{,}` read as an empty list and an
  empty map; a `\u` or `\U` escape of a surrogate or past U+10FFFF is refused; and an escape's
  digits are digits alone, so `\x+1` is refused. `zig build lean -- write` rewrote five lines of
  `cel_vectors.txt`.
  - `tools/cel_grammar_check.sh` with seeds 1 to 45 passed: 900,000 random texts and the
    vectors, with no difference but those `known.txt` holds. `tools/lean_check.sh 1 2 3`
    passed: 30,000 random expressions read alike by the model and the grammar.
  - Mutations, 14, each `CAUGHT`. Against `zig build test-protovalidate`, 6: an escape's
    digits not checked; a surrogate taken; a code point past U+10FFFF taken; a list's lone comma
    and a map's refused; and a call's lone comma taken. Against `tools/scripts_test.sh`, 5 of
    `compare.py`: no pair dropped, two refusals that disagree, every text read as no UTF-8,
    lines split at a form feed, and a pair of two operators. Against `tools/cel_grammar_check.sh
    1`, 3: each side's chain of `&&` and `||` written as its tree, and the leading-dot entry
    taken out of `known.txt`.
  - `zig build test` passed on x86-64 Linux: 146 steps and 715 tests.

- **UTF-8 through stdx's `utf8` module, on colibri 2862eb2c** (decision 34 as amended; stdx
  decision 86 as amended on 2026-12-01). connect-zig's library calls `std.unicode` no longer.
  protobuf checks a string with `utf8.is_valid`, so stdx makes the split of short strings from
  long ones, at `utf8.constants.short_len_max`. protovalidate counts CEL's `size()` with
  `utf8.character_count`, checks `string(bytes)` and `bytes.pattern` with `utf8.is_valid`, reads
  `format`'s `%s` with `utf8.character_len`, and checks a URI's decoded octets with
  `utf8.Validator`. CEL's `run` takes the features by pointer, so a function that reads none
  copies none. The constant folder runs as the compiler runs, where stdx's vector code cannot,
  so `string(bytes)` checks a literal through `utf8.Validator` there. colibri 2862eb2c pins stdx
  5403c9c2, which carries chapulin v0.11.0's TLS sessions, and Rotor 02004e53. No name of
  connect-zig changes for them. Removed public names: `protobuf.constants.limits.utf8_vector_len_min`
  and `protovalidate.constants.utf8_sequence_len_max`.
  - `zig build test` passed on x86-64 Linux: 149 steps and 715 tests. The examples ran over h11, h2, and h3
    on the new colibri.
  - Mutations, 8, each `CAUGHT`. Against `zig build test-protobuf`: `read` with no check of a
    string. Against `zig build test-protovalidate`: `size()` counting octets; `string()` taking
    any octets as a rule runs; `string()` folding a cut character as UTF-8; `format`'s `%s`
    taking one octet a character; a URI taking a character its end cuts; a URI taking any decoded
    octet; and `bytes.pattern` running on octets that are not UTF-8. The fourth was first `NOT
    CAUGHT`, so a test of folds of `string(bytes)` was added.
  - `tools/perf_check.sh` fails at this pin. The strings message's binary decode takes 16.8% more
    instructions, and four validation rows 2% to 5% more. stdx 5403c9c2 took a short string that
    is not ASCII an octet at a time through `Validator`, and a call of `is_valid` that the
    compiler left out of line copied the features. stdx 6f2526ec, its design §8 step 38, takes
    such a string a character at a time through a table and inlines the call. On a stand-in
    colibri that differs from 2862eb2c by its stdx pin alone, no operation passed 2%: the strings
    decode took 0.65% more, and four validation rows 5% to 15% fewer. connect-zig moves to it
    when colibri does.

- **colibri ba9652bb, stdx 6f2526ec, and colibri decision 184** (decision 34 as amended). colibri
  ba9652bb pins stdx 6f2526ec, which checks a short UTF-8 slice through a table of first octets
  (stdx design §8 step 38). It also carries colibri's decision 184, which amends decision 179: a
  stream route with `on_data` gets, at its head, the window that a function route gets, and its
  whole bound once `on_data` reads a byte. A client stream's route reads each note as it arrives,
  so its window still opens to every byte the client sends. A unary method's route and a server
  stream's keep the request whole, so a client can send no more than the router's
  `request_body_bytes` before its answer. No public name changes.
  - `zig build test` passed on x86-64 Linux: 149 steps and 716 tests. The test of decision 179's window at
    the head became two: a chat's window opens once its route reads a note, and a server
    stream's request never opens it wide.
  - Mutations, 2, each `CAUGHT` against `zig build test-connect-colibri`: the stand-in engine
    records no window, and each route bounds its body at 1 KiB. The second first failed to
    compile, which proves nothing, and was written again with its return type.
  - `tools/perf_check.sh` passed, and `--write` recorded its counts as the baseline. The strings
    message's binary decode takes 0.65% more instructions than before the step above, the routed
    calls 0.25% to 0.29% more, from colibri's router, and four validation rows 5% to 15% fewer.
  - `tools/conformance_check.sh` passed: the server's 3,714 cases and the client's 10,711.

- **colibri v0.25.0, at 627c527d** (decision 34 as amended). The release holds the library of
  ba9652bb, the step above, unchanged: its version, an example's address, and its examples' pins
  differ. stdx and Rotor stay at the commits it pins, 6f2526ec and 02004e53. No public name
  changes.
  - The package hash came from `zig fetch` on a local copy of v0.25.0's tree, and equals the hash
    in colibri's release notes.
  - `zig build test` passed on x86-64 Linux: 149 steps and 716 tests.

- **colibri at dbe2f376, with stdx at 7d058e4** (decision 34 as amended). stdx 7d058e4 fixes a
  crash of its Zstandard decoder: a frame decoded in pieces could stop the program on an
  assertion, when one call ended in a sequence's literals and the next copied its match past the
  window (stdx's design §8 step 40). colibri's client decodes a zstd body with it, so a server
  could stop a client that accepts zstd. colibri dbe2f376 changes its stdx pin alone since
  v0.25.0, with its h11 read of a request head made faster. Rotor stays at 02004e53. No public
  name changes.
  - The package hashes came from `zig fetch` on local copies of the two trees, and equal the
    hashes in colibri's manifest and in the message of the session that moved colibri.
  - `zig build test` and `zig build examples` passed on x86-64 Linux, with no step skipped.

- **colibri v0.25.1, at d7de0bf0** (decision 34 as amended). The release holds the library of
  dbe2f376, the step above, unchanged: its version and its examples' pins differ. stdx and Rotor
  stay at the commits it pins, 7d058e4 and 02004e53. No public name changes.
  - The package hash came from `zig fetch` on a local copy of v0.25.1's tree, and equals the hash
    that the session which released colibri reported.
  - `zig build test` and `zig build examples` passed on x86-64 Linux, with no step skipped.

- **colibri v0.25.2, at 59ef0541** (decision 34 as amended). Its one change of the library since
  v0.25.1 moves a connection's deadline in place in the server's heap of deadlines (colibri's
  design §8 step 96). stdx and Rotor stay at 7d058e4 and 02004e53. No public name changes.
  - The package hash came from `zig fetch` on a local copy of v0.25.2's tree, and equals the hash
    that the session which released colibri reported.
  - `zig build test` and `zig build examples` passed on x86-64 Linux, with no step skipped.
  - `tools/perf_check.sh` passed: each count lies within 0.1% of `bench/instructions.txt`, and the
    routed unary calls moved by +0.02%.

- **colibri v0.26.0, at 8f9d2ded, and stdx 0.5.0, at d251ef0f** (decision 34 as amended). colibri
  adds a pool that names the requests of each connection (colibri's design §8 step 97), and a TLS
  seal that keeps room for a KeyUpdate only when it writes one (step 98). stdx 0.5.0 takes chapulin
  0.12.0, whose TCP sessions read and seal in place. connect-zig calls no TLS session itself, and
  `crypto.tls.build_matches`, its one call of stdx's TLS, keeps its name. Rotor stays at 02004e53.
  No public name changes.
  - The package hashes came from `zig fetch` on local copies of the two trees, and equal the hashes
    that colibri v0.26.0's release notes give.
  - `zig build test` and `zig build examples` passed on x86-64 Linux, with no step skipped.
  - `tools/perf_check.sh` passed. The routed unary calls moved by +0.02% to +0.18%. The binary
    decodes of the strings message moved by +0.87% and +0.88%, in stdx's UTF-8 check, which
    `scalar.zig` runs on each string field. The other binary decodes, which check their strings
    the same way, moved by +0.12% to +0.33%. Every other count moved by 0.09% or less.

- **The fuzz seeds' writer is stdx's** (decision 54 as amended). The tests write each corpus with
  `stdx.testing.fuzz_input`, which stdx names from 237b5a21 (stdx's decision 90 as amended). This
  tree's module `fuzz_input` and its step `zig build test-fuzz-input` are gone. Each test binds the
  writer as `fuzz_input`, so `fuzz-seeds` reads the same lines. colibri moves to 0b9fb0ae, which
  pins the same stdx, so a program holds one stdx. No public name changes: the package exported no
  `fuzz_input`.
  - The package hashes came from `zig fetch` on local copies of the two trees.
  - Mutations, 2, each `CAUGHT`, against `zig build lint`: a corpus of plain text, and the writer
    bound under another name, whose corpus line `fuzz-seeds` then refuses.
  - `zig build test` passed on x86-64 Linux: 147 steps and 711 tests. `zig build examples` and
    `zig build test-generated-fuzz` passed.
  - `tools/perf_check.sh` passed, with each count equal to its count at colibri v0.26.0.

- **colibri v0.26.2, at 0e7f1bea, and stdx 0.6.0, at c6b9eb99** (decision 34 as amended). stdx
  0.6.0 is the tree that the step above pinned, 237b5a21, with its version. colibri v0.26.2 is
  colibri's main with stdx 0.6.0: since 0b9fb0ae, its router walks a radix tree of bytes (colibri
  design §8 step 99). No public name changes.
  - The package hashes came from `zig fetch` on local copies of the two trees.
  - `zig build test` and `zig build examples` passed on x86-64 Linux, and `tools/perf_check.sh`
    passed. Each routed call took 0.6% to 5.3% fewer instructions, from colibri's radix tree: a
    small Connect call 3,992 against 4,214, and one in a table of 256 routes 4,228 against 4,464.
  - `bench/instructions.txt` records the new counts, so a later loss of that gain fails the
    check. The file also takes the binary decodes' counts, 0.1% to 0.9% above it since an earlier
    stdx move, which the 2% margin let pass.

- **colibri v0.26.2, at d03179e8.** At 0e7f1bea, colibri's router built its radix tree at
  compile time in time that grew with the whole tree: colibri's server tests took 1,108 s to build
  from an empty cache. d03179e8 keeps the tree's drafts in a comptime var, and they take 96 s
  (colibri design §8 step 99). It changes no run-time code, and v0.26.2 is tagged on it.
  - The package hash came from `zig fetch` on a local copy of the tree.
  - `zig build test`, `zig build examples`, `zig build test-generated-fuzz`, and
    `tools/doc_snippets.py` passed on x86-64 Linux. `tools/perf_check.sh` passed: each of its 68
    counts was within 0.08% of `bench/instructions.txt`, and each routed call's count was equal.

- **Steps 43 to 47, REST** (decision 57). These ran on macOS arm64 with Zig 0.16.0, buf 1.75.0,
  and go 1.27.4, and not on Linux x86-64. CI runs each check on Linux.
  - `zig build test` passed: 164 of 164 steps and 797 of 797 tests. It holds `zig build lint`,
    `zig build transcoding-check`, and the example's check, which printed "rest: every call answered
    as expected over h2 and h3" after 10 REST calls and 1 Connect call over each.
  - Step 43. `zig build test-plugin` printed 39 of 39 tests passed, and `zig build test-connect`
    122 of 122. Mutations, 27, each `CAUGHT`: 11 of the plugin's rules and 16 of the template,
    one of them after a new test.
  - Step 44. `zig build test-protobuf` printed 157 of 157 tests passed. Mutations, 52, each
    `CAUGHT`, against that step and `zig build options-check`. One more was equivalent: after
    a body's one value the JSON reader refuses each octet itself, so a comparison of its
    answer changes nothing. The mutation that removes the read was `CAUGHT`.
  - Step 45. Mutations, 37, each `CAUGHT`, against `zig build test-connect`.
  - Step 46. `zig build test-connect-colibri` printed 112 of 112 tests passed. Mutations
    against it, 67. 65 were `CAUGHT`: 40 of the routes, one of them after a new test of the 431
    status, and 25 of the 405 answer. 7 more against `zig build test-protobuf`, 11 against
    `zig build transcoding-check`, and 2 of the generated `Routes` against `zig build test-plugin`
    were each `CAUGHT`, one of the 2 after a new test. Four were `NOT CAUGHT`, and each has a
    reason:
    - A guard dropped the body of a request that the head refused. colibri runs `on_data` for
      no route that ended its response (colibri decision 163 ruling 6), so no test reaches the
      guard. It is an assertion now.
    - Two mutations removed the mark of a request that the route refused at its head: by a
      status, and with 405. Only `on_data` reads the mark, so no test reaches it, as for the
      guard above.
    - `HandlerState` returns `NoState` for a handler with no state. A mutation that returns a
      new `struct {}` is equivalent: Zig gives a struct that captures nothing one type.
    - Corrected on 2026-12-05, in step 50. The first record counted 11 mutations as `CAUGHT`,
      but they did not compile, so no test caught them. In a form that compiles, 9 were
      `CAUGHT`, and the 2 marks above were `NOT CAUGHT`.
  - Step 46, two findings.
    - Zig joins two tuples at compile time only when each field of both is a comptime field. A
      tuple type from `@Tuple` has run-time fields, and the generated `Routes` did not compile
      with it. `connect_colibri.rest` builds its tuple from literals, and a test joins it to a
      Connect route as generated code does.
    - On macOS, Zig 0.16's linker aligns a thread's block of thread-locals to the variables of
      the section `__thread_data` alone. A test's thread-local of alignment 8 there put each
      thread-local of alignment 16 after it 8 octets off. `route_fuzz_test.zig` gives that
      variable the larger alignment. The library holds no thread-local.
  - `tools/generate_check.sh` printed "matches buf generate" for each `gen/`,
    `examples/transcoding/gen` included. `python3 tools/doc_snippets.py` passed.
  - `tools/interop_check.sh` printed `ok` for each of its 17 REST lines: 8 calls over h11, the
    same 8 over h2, and a Connect call of the same method. One call is a POST that gets 405
    with `Allow: GET, HEAD, DELETE, PATCH`. Its two lines failed for each of 3 mutations of
    the 405 answer. 2 of the 3 did not compile at first, and each failed the two lines in a form
    that compiles (step 50). Two older lines failed, "zstd answer decodes" and "br answer decodes":
    this Mac's curl 8.7.1 decodes gzip alone.
  - Step 47. `tools/transcoding_differential_check.sh` printed "73 requests: 61 the same, 12 listed,
    0 failed", against vanguard-go v0.6.0 on connect-go v2.0.2. The first run found one
    difference that the list did not hold: vanguard-go drops an unknown member of a JSON
    body. The reference now refuses it, as proto3 JSON does (decision 57 as amended). For 5
    of the 12 listed requests the bodies alone differ, and the check requires the same status.
    - `tools/scripts_test.sh tools/transcoding_differential/transcoding_compare_test.py` ran 15
      tests. Mutations of `transcoding_compare.py`, 43, each `CAUGHT`. One of them, a request sent
      with no body, passed the whole check, since both servers refuse an empty body alike. A unit
      test of `send` against a local HTTP server catches it now.
    - The whole check failed for each of 16 changes made on purpose: a reason removed from the
      list, a reason added to a request with the same answers, a `body differs:` mark on a
      request whose statuses differ, another book in the reference, each of the reference's
      two codec settings, no content type sent, both answers taken from one server, each way,
      and 7 mutations of connect-zig. One of the 7 did not compile at first, and the check
      failed for it in a form that compiles (step 50).
    - `tools/citations_check.sh` printed "54 citations of http.proto name a title of its
      comments or a field of HttpRule". It failed for each of 4 wrong citations: a title and a
      field in a comment, and a title in a string of the library and of the build.
    - ruff 0.17.6's lint and format check, ShellCheck 0.11.0, complexipy, and gocognit passed
      over the new Python, shell, and Go files.

- **Step 48, Google's REST client** (decision 57). It ran on macOS arm64 with Zig 0.16.0, buf
  1.75.0, and go 1.27.4, and not on Linux x86-64. CI runs the check on Linux.
  - `tools/transcoding_showcase_check.sh` printed "53 calls: 51 passed, 2 listed, 0 failed" for each
    of h11, h2, and h3, with gapic-showcase v0.45.0 and quic-go v0.66.0. A first run with an
    empty list failed the same 2 calls and no other.
  - The baseline is Google's client against Google's own showcase server v0.45.0. It passed
    52 of the 53 calls. "Binding testing additional binding" failed there too, with 400.
  - `go test` of `tools/transcoding_showcase/client` ran 12 tests. One runs each of the suite's 8
    methods against a local server over each HTTP version, and reads the version of each
    request. Mutations of the client, 29, each `CAUGHT`. Each mutant compiles, so no result
    is a compile error.
  - The whole check failed for each of 6 changes made on purpose. Four change the list: a
    reason removed, a call added that passes, another status, and a call that the suite does
    not hold. Two change the server: an answer with an empty request, and an answer with
    another name. They ran with the client over the three versions.
  - The whole check failed for each of 11 mutations of connect-zig: 5 of the REST decode, 4 of
    the path's variables, one of a query's "+", and one of the body `*`. They ran with the
    client over h11 and h2. The h3 run adds calls and removes none, so each result holds.
  - Two mutations of connect-zig passed the whole check. Each has a reason, and a unit test
    catches each:
    - A text that starts with "-" is read as an enum's name. The suite sends no enum as a
      negative number. `zig build test-protobuf` catches the mutation (step 44).
    - A REST decode with no storage reads each body as the whole message. The server decodes
      into storage, so it does not run that path. `zig build test-connect` catches the
      mutation (step 45), and the same mutation of the storage path failed the whole check.
  - One finding. colibri sends one ALTSVC frame on each h2 connection (RFC 7838 §4). Go's
    HTTP/2 transport logs each frame of a type it does not handle. The client drops the
    standard log, so the check's output holds the calls alone.
  - `tools/generate_check.sh` printed "matches buf generate" for `tools/transcoding_showcase/gen`.
    `zig build lint` passed with the server, and gocognit and ShellCheck passed over the
    client and the script.

- **Step 49, no cost of REST on a call of another protocol** (decision 57). Zig 0.16.0 built
  each benchmark for Linux arm64 on macOS arm64. callgrind of valgrind 3.26.0 counted it in an
  ubuntu:26.04 container, as `tools/perf_check.sh` counts. It did not run on Linux x86-64.
  - Each of the 68 operations of `bench`, `bench-call`, and `bench-validate` counted as many
    instructions as main at 45d885f, the commit before REST, or fewer. 61 counted the same,
    the medium Connect call among them, at 24,163. These 7 routed calls counted fewer:

    | Call | main | Before step 49 | Step 49 |
    | --- | ---: | ---: | ---: |
    | small Connect | 3,555 | 3,595 | 3,550 |
    | small Connect, 16 routes | 3,682 | 3,724 | 3,677 |
    | small Connect, 256 routes | 3,773 | 3,813 | 3,767 |
    | small gRPC | 3,960 | 3,999 | 3,931 |
    | small gRPC, 16 routes | 4,085 | 4,130 | 4,056 |
    | small gRPC, 256 routes | 4,177 | 4,218 | 4,146 |
    | medium gRPC | 24,548 | 24,806 | 24,524 |

  - Before step 49, the medium Connect call counted 24,424, 261 more than main. callgrind's
    lines put 229 of them on a second copy of the message, which the run-time branch of the
    decode caused. Two changes kept most of the cost, and did not stay: the field as a
    pointer, and the REST code out of line. With every other change, an `accept_options`
    function in place of main's literal left the small Connect call 6 instructions above main.
  - `zig build test-connect` printed 122 of 122 tests passed, and `zig build
    test-connect-colibri` 115 of 115. Mutations against both, 22. 21 were `CAUGHT`, 3 of them
    after a new test: two of a REST reply to a client that takes gzip, and one of a Connect
    route's options with no encoder. No test of main caught that one. One was `NOT CAUGHT`,
    and is equivalent:
    - A REST reply that `write_direct_rest` finds no room for, prepared with `prepare`.
      colibri 0.26.2 starts a response's body after its head in the router's memory, and
      gives no octet of the head back (`response_ring.zig`, `select`). So a unary reply that
      `write_direct_rest` cannot hold, `write_message` cannot hold either, and each version
      answers 500. A Connect unary reply has the same bound.

- **Step 50, REST under the fuzzer** (decisions 54 and 57). It ran on macOS arm64 with Zig
  0.16.0, and not on Linux x86-64.
  - `zig build test-protobuf` printed 158 of 158 tests passed, `zig build test-connect` 124 of
    124, and `zig build test-connect-colibri` 116 of 116. Each seed of the four new properties
    draws what it names.
  - `tools/fuzz_check.sh 50K` printed "no failure" for each module: `protobuf` after 512,082
    runs, `connect` after 454,030, and `connect_colibri` after 156,056.
  - Mutations, 27, each judged by its property alone: a mutation was `CAUGHT` when the output
    named that property's test as failed. Each mutated file passed `zig ast-check` first.
    - `protobuf`, 5 of `rest_decode.zig`, each `CAUGHT`. One, an enum's negative number read as
      a name, was `NOT CAUGHT` first, since no seed held a negative enum number. One seed does
      now.
    - `connect`, 9 of `rest_template.zig` and 7 of `rest_query.zig`. 15 were `CAUGHT`. One, a
      field path of one identifier, stops the compile, since a test of `rest_template.zig`
      parses a template at compile time. The query's writer leaves the marks that a query holds
      as they are, so a pair can hold two "=", and a reader that splits at the last one fails.
    - `connect_colibri`, 6 of the REST route. 5 were `CAUGHT`. One is `NOT CAUGHT`, and
      equivalent: a route that refused a request at its head does not mark it done. Only
      `on_data` reads the mark, and colibri runs it for no route that ended its response
      (colibri decision 163 ruling 6).
  - Two findings.
    - The runner of the mutations counted each build that failed as `CAUGHT`, a build that did
      not compile among them. A mutation that removes the only use of a name does not compile,
      since Zig refuses an unused name. 22 mutations of steps 44 to 49 were such. Each ran
      again in a form that compiles, such as `_ = name;` or `name and false`. 20 were `CAUGHT`,
      and 2 of step 46 are `NOT CAUGHT`, as its record says now.
    - The first run for `connect_colibri` failed after 20 runs, in the client's property. Step
      45 added `rest` to `connect.Protocol`, and the client asserts that a call does not speak
      it. The property drew any protocol. It now draws the three that a client speaks.
  - `zig build lint` and `tools/citations_check.sh` passed. The second printed 55 citations of
    http.proto, one more than before.

- **Step 51, each form of a rule under a test** (decision 57). It ran on macOS arm64 with Zig
  0.16.0, and not on Linux x86-64.
  - `zig build test-protobuf` printed 161 of 161 tests passed, and `zig build
    test-connect-colibri` 117 of 117. `zig build transcoding-check` passed its 18 cases.
  - `tools/citations_check.sh` printed 71 citations of http.proto, and "88 tests that
    docs/transcoding.md names exist". It failed for each of 7 wrong inputs in `docs/transcoding.md`:
    a test name, a file, a case, and a request that do not exist, a test name cut short, a title,
    and a field of `HttpRule`.
  - `tools/fuzz_check.sh 50K` printed "no failure" for `protobuf` after 506,787 runs, and for
    `connect_colibri` after 152,878.
  - Mutations, 7, each `CAUGHT` by its new test or case. Each mutated file passed `zig
    ast-check` first, and the output named the test or the case that failed.
    - `protobuf`: a oneof keeps its first member, a JSON map's key is written empty, and a
      Timestamp's JSON is refused.
    - `connect_colibri`: a route drops the query beside the body "*", and the route of a PUT
      rule takes POST. The first form of the second did not compile, since the rule of kind
      "*" then made a second POST route on one pattern.
    - `zig build transcoding-check`: the check of a body's name takes a JSON name, or a field path.
  - One finding. Five forms had no test: a `put` rule served end to end, a body that names a
    map or a well-known type, two members of one oneof in a query, and a query beside the body
    "*". The check of a body's name refused a JSON name and a field path, but no case held
    them.

- **Step 52, a REST benchmark against four other transcoders** (decision 58). It ran in an
  ubuntu:26.04 container under OrbStack on macOS arm64, with Zig 0.16.0, and not on Linux
  x86-64. Other work shared the Mac, so its times are no measure.
  - `tools/transcoding_bench_check.sh quick` exited 0. Each server answered each call that it serves
    with status 200 and the same JSON. Envoy started with the schema without ListBooks'
    `response_body`, and the list table gave the reason.
  - The whole run, three rounds of 10 s peaks and 5 s steps, exited 0 after 39 minutes. It gave
    these median peaks, in calls a second:

    | Call | connect-zig | vanguard-go | grpc-gateway | ASP.NET Core | Envoy |
    | --- | ---: | ---: | ---: | ---: | ---: |
    | get | 270,702 | 97,252 | 83,470 | 40,176 | 15,099 |
    | list | 265,481 | 65,040 | 72,063 | 44,026 | not served |
    | create | 238,423 | 70,855 | 50,894 | 90,046 | 13,549 |

  - ASP.NET Core's peaks spread the most between rounds: list from 41,865 to 124,196 a second,
    and create from 72,603 to 112,344. Other work shared the Mac, and the cause is not known.
    The runs in CI show whether the spread stays.
  - `zig build test` passed 808 of 808 tests in 170 steps, the lint among them. The server builds
    its books from the example's `seed`, since the lint refuses a copy of the page counts.
    `tools/complexity_check.sh` found each function at 15 or less, and ruff and ShellCheck found
    nothing.
  - Three findings, each handled in the script:
    - Envoy 1.40.2 refuses a `response_body` on a field that is not `google.api.HttpBody`.
    - oha 1.17.0 asks for gzip by default, and connect-go then compressed each answer.
      vanguard-go held no step until oha asked for no coding.
    - ASP.NET Core's peak rose by 20% over its first 20 s of load, and its first climb step
      failed on a server that started cold. Each peak and each climb now starts after 5 s of
      warm load, and the ladder ends at 2.0 times the peak.
  - Mutations, 21, each `CAUGHT`:
    - The probe, through the whole script, which exited 1: vanguard-go writes the fields at
      their default values; connect-zig's list ignores the genre; and Envoy prints
      primitive fields at their defaults, as `"reader":""`.
    - The Python scripts, 18, each by its unit test: the verdicts of a step (the latency limit,
      the calls answered, a failure under load), the halvings, the ladder past 1.3, the median
      peak, the floor mark and the failure that decides it, the text of a climb that held no
      step, the probe's status and JSON checks, its skips, its count of failures, and the
      upstream's CPUs.
  - The report names commit "unknown": git in the container does not reach the worktree's
    folder of git data.

- **Step 53, the REST benchmark in CI, with its chart** (decision 58). It ran on macOS arm64
  with Zig 0.16.0. No CI run on a tag ran it: nothing was pushed.
  - `tools/ci.sh --matrix tag` gives `transcoding-bench` a job on x86-64 and one on arm64, and
    `--matrix push` gives it none. actionlint 1.7.12 found nothing in the workflow.
  - `tools/transcoding_chart.py` drew `transcoding-vs-others.svg` from step 52's whole run, and
    `draw_charts` drew it from the report that `transcoding_chart_test.py` builds. `chart_text`
    found no text past an edge, over another, or over a bar, with and without a previous tag's
    values.
  - `tools/scripts_test.sh` ran 251 tests of 29 files and skipped 2, and ruff 0.17.6 and
    ShellCheck 0.11.0 found nothing. Two files did not run: on this Mac, `charts_release_test.py`
    waits for the commit signer, and `fuzz_check_test.py` fails with no change in the tree.
  - Mutations, 14, each `CAUGHT`: a peak, a floor of the rate held, or a reason not read; the
    ratio over the slowest server; no tick, and a label over a tick past its bar; an axis below
    the previous tag's value; no room for the note; no reference for a change; no version line;
    and in `tools/ci.sh`, no chart, a run on each push, no arm64 run, and no case for the check.
  - Two findings. Three of the mutations above were `NOT CAUGHT` first, and each has its test
    now. No test required each check of `--list` to have its case in `check()`; one does now.

- **Step 54, the REST benchmark in each server's steady state** (decision 58 as amended). It
  ran in an ubuntu:26.04 container under OrbStack on macOS arm64, with Zig 0.16.0. Other work
  shared the Mac, so its times are no measure.
  - The whole run, three rounds, exited 0 after 64 minutes. It gave these median peaks, in calls
    a second:

    | Call | connect-zig | vanguard-go | grpc-gateway | ASP.NET Core | Envoy |
    | --- | ---: | ---: | ---: | ---: | ---: |
    | get | 271,542 | 91,364 | 84,278 | 163,712 | 25,019 |
    | list | 277,507 | 65,152 | 70,939 | 151,147 | not served |
    | create | 189,185 | 72,938 | 51,643 | 145,087 | 21,136 |

  - After its 45 s of load, ASP.NET Core served 1.6 to 4.1 times its peaks of step 52. So it is
    the next fastest server of each call. connect-zig's median ratios over it are 1.48 for get,
    1.76 for list, and 1.29 for create. ASP.NET Core's CPU a call is 5.5 to 6.9 µs, and
    connect-zig's 3.6 to 5.0 µs.
  - With one P in its upstream, Envoy's get rose from 15,099 to 25,019 calls a second.
  - The report flagged 17 results: 1 of round 1, 11 of round 2, and 5 of round 3. In each, the
    server's core ran less than 90% of the peak, or its calls changed by more than 10% between
    the halves. The mutation tests of this step ran on the Mac during round 2. So the check of
    this step, a report with no flag, waits for a run in CI.
  - `quick` exited 0 after 8 minutes, with the order of each round from
    `tools/transcoding_bench/transcoding_bench_order.sh`. Its 2 s of each call left ASP.NET Core
    cold, and the report flagged its three calls again.
  - With step 55, `tools/scripts_test.sh` ran 289 tests of 33 files and skipped 2. ruff 0.17.6
    and ShellCheck 0.11.0 found nothing, and `tools/complexity_check.sh` found each function at
    15 or less. On this Mac, `charts_release_test.py` waits for the commit signer, and
    `fuzz_check_test.py` fails one test with no change in the tree.
  - CI gives `transcoding-bench` 120 minutes, since the whole run took 64 minutes and CI builds the
    servers first. actionlint 1.7.12 found nothing in the workflow.
  - Mutations, 19, each `CAUGHT`:
    - The Python scripts, 14, each by its unit test: each rule of the method off; the change of
      the halves and the busy share misread; the ratio over the slowest server, of the medians,
      or of rounds not paired; the next fastest misnamed; no range of a ratio; no rounds in a
      cell; the halves not read; no flag listed; and no rate held under the rules.
    - The order of a round, 4, by `transcoding_bench_order_test.py`: no turn, a turn of two, no
      wrap, and round 1 turned.
    - The whole script, 1: `quick`, with 2 s of each call, flagged ASP.NET Core's three calls.
  - Two findings. No test checked that the report reads the halves of a peak; one does now. No
    test held the order of a round, since the main script held it.
    `tools/transcoding_bench/transcoding_bench_order.sh` holds it now, with its test.
  - CI ran the whole check twice on commit 0f45050, three rounds each time: run 364 on main, and
    run 365 on the tag v0.10.0. Each cell gives connect-zig's median ratio over the next fastest
    server, then that server:

    | Run | Machine | get | list | create | Flags |
    | --- | --- | --- | --- | --- | ---: |
    | 364 | AMD EPYC 9V45, 2 threads a core | 1.66, ASP.NET Core | 1.77, ASP.NET Core | 1.63, ASP.NET Core | 3 |
    | 364 | Neoverse-N2, 1 thread a core | 3.06, vanguard-go | 3.79, grpc-gateway | 3.47, vanguard-go | 7 |
    | 365 | AMD EPYC 9V45, 2 threads a core | 1.70, ASP.NET Core | 1.73, ASP.NET Core | 1.63, ASP.NET Core | 1 |
    | 365 | Neoverse-N2, 1 thread a core | 3.44, vanguard-go | 3.75, ASP.NET Core | 3.27, ASP.NET Core | 8 |

  - Each flag of the two runs is of one rule: the server held a rate above 1.05 times its peak.
    No flag is of the busy share or of the halves, so the 45 s of load did their work. The Go
    servers have the fault too, and Go does not compile its code again under load. So a warm-up
    is not its cause. h2load keeps 64 calls in flight, and oha sends at fixed rates.
  - So the check of this step, a report with no flag, failed in CI. The owner ruled on 2026-12-06
    to release v0.10.0 with each flag marked †, and to find the cause after it.
  - On the Neoverse-N2, connect-zig served 87% to 98% of its peaks on the EPYC, and each other
    server 42% to 64%. The cause is not known.

- **Step 55, the REST chart of each round** (decision 58 as amended). It ran on macOS arm64
  with Zig 0.16.0.
  - `tools/transcoding_chart.py` drew step 54's run. Its title reads "connect-zig serves 1.3 to 1.8
    times the REST calls of the next fastest transcoder", with ASP.NET Core the next fastest of
    each call. `chart_text` found no text past an edge, over another, or over a bar, and a line
    under the title explains the mark † of each flagged result.
  - `tools/scripts_test.sh`, ruff, ShellCheck, and `tools/complexity_check.sh` ran with step 54,
    as its record says. `transcoding_chart_test.py` holds 19 tests, and `ci_test.py` draws the chart
    through `tools/ci.sh`.
  - Mutations, 18, each `CAUGHT` by `transcoding_chart_test.py`: no dots, and no rounds read; a
    label over its dots, its tick, or its arrow; no arrow, and no floor read; no mark, no line for
    it, and no flag read; no range drawn, and none read; no name of the next fastest; a model of
    "-"; no line of a local run; no stop on another commit; no legend row for the dots; and no
    check of a missing ratio.
  - Four findings. A render showed a tick over two labels, which `chart_text` does not see: a
    tick is a line, not a bar. Each label now starts past its tick and its arrow. Two mutations
    were `NOT CAUGHT` first, a label 1 px past its arrow and a call with no ratio, and each has
    its test now. `ci_test.py` drew no REST chart, since its report named another commit than
    the checkout's, which `tools/ci.sh` names. Its report names the checkout's commit now.

- **colibri v0.26.5, at 38871322, and stdx 0.6.1, at 154cecbc** (decision 34 as amended). On
  the tag v0.10.0, `fullstack (arm64)` drew an Arm Neoverse-V3, whose virtual machine hides
  FEAT_DIT. stdx 0.6.0 stated the timing of an N2 alone, so on the V3 a TLS session held
  ChaCha20 alone. The load of `tools/fullstack/load` offers AES-128-GCM alone, so connect-zig's
  receivers refused it with `handshake_failure`. stdx 0.6.1 states the timing of a V3 too.
  colibri v0.26.5 pins stdx 0.6.1, and holds colibri's v0.26.3 and v0.26.4, which change only its
  client (colibri design §8 steps 101 and 103). colibri's build and its request for chapulin do
  not change. No public name changes.
  - The package hashes come from colibri's and stdx's releases.
  - `zig build test` passed on macOS arm64 with Zig 0.16.0: 170 steps and 808 tests, the
    examples included. `zig build test-generated-fuzz` and `tools/doc_snippets.py` passed.

- **Step 56, HTTP transcoding by that name** (decision 57 as amended on 2026-12-06). It ran on
  macOS arm64 with Zig 0.16.0.
  - `zig build test` passed: 170 steps and 808 tests, the examples, `options-check`, and
    `transcoding-check` among them. `tools/generate_check.sh` with buf 1.76.0 printed that each
    of the 20 `gen/` folders matches `buf generate`.
  - `tools/fuzz_check.sh 50K` passed for `protobuf`, `connect`, `connect-colibri`, and
    `generated-fuzz`.
  - `tools/citations_check.sh` found each of the 88 tests that `docs/transcoding.md` names.
    `tools/doc_snippets.py`, `tools/complexity_check.sh`, ruff, and ShellCheck passed.
    Of the 289 tests of `tools/scripts_test.sh`, 285 passed, and it skipped 2. The other two
    fail on this Mac with no change: `charts_release_test.py` waits for the commit signer, and in
    `fuzz_check_test.py`, macOS's `od` writes a space after the last octet.
  - `tools/walkthrough/walkthrough.py transcoding` drew the example's walkthrough again.
  - One finding. A compile error of `call_options` named "a http call", and `zig build
    options-check` refused it in 3 cases. Each message now gives the format with its article,
    "an http call". The step adds no check, so it has no mutation.

- **Step 57, a rate held above the h2load peak, and the chart's ranges** (decision 58 as amended
  on 2026-12-07). The checks ran on macOS arm64.
  - The probe, `probe/held-above-peak` at ff30b06, ran the transcoding benchmark alone in CI run
    47816776106. arm64 drew a Neoverse-N2, and x86-64 an EPYC 7763. Its report flagged a rate
    held above 1.05 times the peak 10 times on arm64, and once on x86-64.
  - oha in a closed loop reached h2load's peak within 6% in each result. After each climb, h2load
    reached the peak again within 5%, in the same process. So the tool and a drift are not the
    cause.
  - At the step with the most calls a second, the server's core ran 97% to 99% of each second,
    and a call cost less CPU. On arm64, vanguard-go's get took 20.7 µs a call, and 26.7 µs at its
    peak. User, system and softirq time each fell. On x86-64, a call cost at most 7% less. At the
    steps, the load's CPUs took more IPIs a call, as clients that sleep between bursts do.
  - oha 1.17.0 paces each call with `tokio::time::sleep_until`, and tokio's timer has a resolution
    of 1 ms. So its calls arrive in a burst each millisecond.
  - Before the probe, an arm64 VM of the Mac, under OrbStack, showed no gap for connect-zig and
    vanguard-go. Under each tool, a call took the same CPU time and the same IPIs there.
  - The tests of `tools/transcoding_chart.py`, `transcoding_bench_method.py`, and
    `transcoding_bench_report.py` passed. Of the 291 tests of `tools/scripts_test.sh`, 287
    passed, and it skipped 2. The other two fail on this Mac with no change, as in step 56.
  - Mutations, 7, each `CAUGHT`: a range in tenths alone; the title's old range; two ends where
    they are the same; the label's old range; the old rule, by the report's test and by the
    chart's test; and no line in the report that says why a rate held can pass the peak.
  - The probe's branch was deleted after its run. CI keeps the run's logs.
  - One finding. CI's `complexity` check failed on 10486b4: complexipy scored `results_text` of
    `transcoding_chart_test.py` at 19, over the limit of 15, after the test took a core 60%
    busy. The step's checks above left out `tools/complexity_check.sh`. A round's peaks are now
    a function of their own, and the check passes.
- **Step 58, each chart's title names its architecture** (decision 44 as amended on 2026-12-07).
  The checks ran on macOS arm64.
  - The tests of each chart tool, of `tools/chart_machine.py`, and of
    `tools/fullstack/machine.py` passed: 99 tests. Each width test draws its title with
    ", on x86-64", the wider name. Of the 303 tests of `tools/scripts_test.sh`, 300 passed, and
    it skipped 2. `fuzz_check_test.py` fails on this Mac with no change, as in step 56.
  - `zig build lint`, `tools/complexity_check.sh`, and the lint of `tools/scripts_check.sh`
    passed.
  - The step drew v0.11.0's 14 charts again, from the logs of CI run 47736476681. The lines of
    the full-stack and transcoding logs took the architecture, as `machine.py` now writes it. No
    text of a chart passed its edge or crossed another, and each title ended with its
    architecture. Each chart's machine equals the machine of v0.11.0's file of the same chart.
  - Mutations, 20, each `CAUGHT`: a name as `uname -m` gives it; any line, not a machine line;
    a read that finds nothing; an ending with no architecture; `machine.py` with no
    architecture; for each of the 7 chart tools, a `main` that reads none and a `draw` that ends
    no title; and a transcoding `draw` that passes `headings` no architecture.
- **Step 59, a Rust server in the transcoding benchmark** (decision 58 as amended on
  2026-12-07). The checks ran on macOS arm64, and the benchmark on CI's runners.
  - rustc 1.95.0 built the program on the Mac, with hyper 1.13.1, tonic 0.14.9, and prost 0.14.6.
    clippy and rustfmt passed, and so did the probe of the three calls.
  - The tests of `tools/transcoding_chart.py`, `transcoding_bench_report.py`, and
    `transcoding_bench_order.sh` passed. Of the 305 tests of `tools/scripts_test.sh`, 302 passed,
    and it skipped 2. `fuzz_check_test.py` fails on this Mac with no change, as in step 56.
  - `zig build lint`, `tools/complexity_check.sh`, `tools/doc_snippets.py`, and the lint of
    `tools/scripts_check.sh` passed.
  - The probe, `probe/rust-transcoder` at 091b5f1, ran the benchmark alone in CI run
    47901382919, with rustc 1.100.1. arm64 drew a Neoverse-N2, and x86-64 a Xeon 6975P-C. Each
    server answered each call with the same JSON, and no result broke a rule of the method.
  - rest_over_grpc was the next fastest server in each call. connect-zig's peak was 1.15 to
    1.16 times its peak on arm64, and 1.09 to 1.12 times on x86-64. Its CPU a call was 10% to
    16% more than connect-zig's. At its peak it used 4.0 to 5.4 MiB, and connect-zig 10.5 to
    11.3 MiB.
  - The x86-64 job took 95 minutes, and the arm64 job 97, of the 120 that the workflow allows.
  - One finding. The arm64 chart labels get "1.1× rest_over_grpc (1.1 to 1.2)" for ratios of
    1.13 to 1.16, and its title says "1.1 to 1.2 times" for medians of 1.15 to 1.16. The two
    ends round to different tenths, so step 57's rule gives tenths.
  - Mutations of the chart, 9, each `CAUGHT`: a legend that never wraps; a new row at the last
    x; a wrap with no row; bars under one row of names; each row at the first row's y; the held
    line under one row; no sixth server; its version read with a v; and "five" in the run's line.
  - Mutations of the Rust program, under the probe: a list that ignores the genre, `CAUGHT`; a
    create that names no shelf, `CAUGHT`; and a list that passes `page_size`, `NOT CAUGHT`. The
    list call asks for 5 books and its filter matches 1, so no call reaches the limit. The same
    holds for each program of the benchmark.
  - The probe's branch was deleted after its run. CI keeps the run's logs and charts.
- **Step 60, a ratio under 2 gives hundredths in the transcoding chart** (decision 58). The
  checks ran on macOS arm64.
  - The tests of `tools/transcoding_chart.py` passed: 25 tests.
  - The step drew step 59's charts again from the logs of CI run 47901382919. The arm64 chart's
    title says "1.15 to 1.16 times", and its label of get "1.15× rest_over_grpc (1.13 to 1.16)".
    No text of a chart passed its edge or crossed another.
  - Mutations, 7, each `CAUGHT`: tenths for each ratio; hundredths under 1 alone; hundredths at
    2 too; a range in tenths first, as step 57 had it; a range in the places of its high end; one
    number in tenths; and the label's ratio in tenths.
- **Step 61, the gold of the charts passes the palette's validator** (decision 44). The checks
  ran on macOS arm64.
  - The new gold is `#e2af27` in light mode and `#c1980e` in dark mode, in
    `tools/transcoding_chart.py` and `tools/validate_chart.py`.
  - The validator passed each chart's colors in each mode. In light mode, gold beside orange
    measures ΔE 10.8 for a deutan reader, and 16.8 for full color vision.
  - In dark mode, gold beside orange measures ΔE 7.4 for a deutan reader, a WARN: in the band of
    6 to 8, the validator requires a second encoding. Each bar has its value as a label, and the
    legend names each color. No gold in the dark band reached 8 beside orange and 15 beside green.
  - In light mode, the gold's contrast on the surface is 1.97, a WARN, as the old gold's 2.53
    was. The value labels give the relief that the validator asks for.
  - The step drew step 59's transcoding charts and v0.11.0's validation charts again, in each
    mode. No text of a chart passed its edge or crossed another.
  - The step adds no check, so it has no mutation.
- **Step 62, the probe reaches the limit of `page_size`** (decision 58 as amended on
  2026-12-07). The checks ran on macOS arm64, and a quick run of the benchmark on CI's runners.
  - The tests of `transcoding_bench_calls.py` passed: 11 tests. Of the 307 tests of
    `tools/scripts_test.sh`, 303 passed, and it skipped 2. `fuzz_check_test.py` fails on this Mac
    with no change, as in step 56.
  - `charts_release_test.py` failed one test, because git signed each commit with the owner's
    key in 1Password, which did not answer. Without the owner's global git configuration, its 6
    tests passed.
  - `zig build lint`, `tools/complexity_check.sh`, `tools/doc_snippets.py`, and the lint of
    `tools/scripts_check.sh` passed.
  - The Rust and Zig programs passed the probe. With a list that passes `page_size`, each failed
    it.
  - The probe, `probe/page-size-check` at 98dd2fc, ran `tools/transcoding_bench_check.sh quick`
    alone in CI run 47924785596. On each runner, each of the six servers passed the probe. Each of
    the five that serve list answered the call with `pageSize=1` with Dune alone.
  - Mutations of the probe, 4, each `CAUGHT`: a probe that asks no check; a check that names no
    call, so a skip misses it; a check that asks for both books; and a check with no `page_size`.
  - Mutations of the servers, under the probe, each `CAUGHT`: a Rust list that passes
    `page_size`; a Rust list that ignores it; and a Zig list that passes it.
  - The probe's branch was deleted after its run.
- **Step 63, the CPU time an EPYC 9V45 adds to each transcoded call** (decision 58). The probe ran
  on CI's runners.
  - The probe, `probe/epyc-call-cost` at 6d65312, ran the peaks alone in CI runs 47954425127 and
    47954442027. x86-64 drew an EPYC 9V45, then an EPYC 9V74, and arm64 a Neoverse-N2 each time.
    Each runner was a guest of Microsoft's hypervisor, on Linux 7.0.0-1020-azure.
  - On each runner, the server's user and system time made all the time of its CPU. So its system
    time holds its CPU's softirq time. Steal time was 0. The server's CPU took no IPI, and
    neither server switched context.
  - The kernel holds most of each call. The ratio is connect-zig's median peak over
    rest_over_grpc's, and each time is in µs a call, the median of three rounds. The N2's rows
    are from the first run.

    | Runner | Call | Ratio | connect-zig, user and system | rest_over_grpc, user and system |
    | --- | --- | ---: | --- | --- |
    | EPYC 9V45 | get | 1.01 | 1.09 and 6.09 | 1.40 and 5.91 |
    | EPYC 9V45 | list | 1.05 | 1.55 and 5.99 | 1.79 and 6.13 |
    | EPYC 9V45 | create | 1.06 | 2.06 and 5.94 | 2.27 and 6.14 |
    | EPYC 9V74 | get | 1.08 | 1.92 and 5.88 | 1.94 and 6.41 |
    | EPYC 9V74 | list | 1.17 | 2.35 and 5.82 | 2.63 and 6.67 |
    | EPYC 9V74 | create | 1.12 | 2.83 and 6.01 | 3.20 and 6.72 |
    | Neoverse-N2 | get | 1.14 | 2.26 and 5.41 | 2.39 and 6.37 |
    | Neoverse-N2 | list | 1.15 | 2.72 and 5.40 | 3.06 and 6.32 |
    | Neoverse-N2 | create | 1.11 | 3.60 and 5.75 | 3.78 and 6.65 |

  - The two servers' user time a call differed by 0.4 µs at most. The gap is in system time:
    rest_over_grpc took 0.7 to 1.2 µs more on the N2, and 0.5 to 0.9 µs more on the 9V74. On the
    9V45, it took between 0.2 µs less and 0.2 µs more.
  - rest_over_grpc's answers woke the load's CPUs more: 0.12 to 0.31 IPIs a call, against 0.03
    to 0.08 for connect-zig's. Its CPU's softirq time was 0.2 to 0.8 µs more a call.
  - So connect-zig's lead over rest_over_grpc is mostly in the kernel, and the 9V45 takes that
    part away. The probe does not show why. One candidate: an IPI costs its sender less on the
    9V45. rest_over_grpc sends about 0.2 more a call, and its extra system time is about 1 µs on
    the N2 and about none on the 9V45.
  - Part of the 3.1 to 4.3 µs of the step's plan comes from the VM, not from the CPU model. In
    this run, connect-zig's get peak was 138,192 calls a second, against 106,834 in v0.11.1's
    run. rest_over_grpc's rose by about as much, 26% against 29%. So two VMs of one CPU model
    differ, but the ratio stays: 1.01 to 1.06 here, and 0.99 to 1.05 in v0.11.1's run.
  - The EPYCs' kernels report SRSO's Safe RET mitigation, which the N2 does not need. connect-zig's
    system time a call was close on each: 5.4 to 6.1 µs.
  - The probe's branch was deleted after its runs. CI keeps the runs' logs.
- **Step 64, the report splits each server's CPU time a call into user and system time**
  (decision 58 as amended on 2026-12-07). The checks ran on macOS arm64, and a quick run of the
  benchmark on CI's runners.
  - The tests of `transcoding_bench_report.py` passed: 18 tests. The 25 tests of
    `tools/transcoding_chart.py` passed, each on rows that hold the split.
  - Of the 309 tests of `tools/scripts_test.sh`, 306 passed, and it skipped 2. `fuzz_check_test.py`
    fails on this Mac with no change, as in step 56. ruff 0.17.6 and ShellCheck passed.
  - `zig build lint`, `tools/complexity_check.sh`, and `tools/doc_snippets.py` passed.
  - The probe, `probe/cpu-split` at 095865e, ran `tools/transcoding_bench_check.sh quick` alone in
    CI run 47969259847. x86-64 drew an EPYC 9V45, and arm64 a Neoverse-N2. Each report gave the
    split of each server, and each chart read each peak and each rate held.
  - In that run, connect-zig took 1.5 to 3.6 µs of user time a call and 4.7 to 6.0 µs of system
    time, as step 63's probe found. vanguard-go and grpc-gateway spent 49% to 65% of their time in
    user code, and ASP.NET Core and Envoy 65% to 84%.
  - The x86-64 report flagged connect-zig's get: its calls changed by 12% between the halves of a
    peak of 3 s. A quick run's peaks are too short for a steady state, so its times are no
    measure.
  - Mutations, 8, each `CAUGHT`: user and system swapped; no split; the split read from the wrong
    fields; the split a second, not a call; the split after the upstream; no line on the split in
    the report's header; the split in a column of its own, also by the chart's tests; and an
    older line read as split, also by the chart's tests.
  - The shell's part has no unit test. Its first version named an awk variable `system`, which is
    a function of awk, so awk refused the program. The quick run gave each server's user and
    system time in the order of step 63's probe.
  - The probe's branch was deleted after its run.
- **Step 65, the callgrind check counts a transcoded call, and connect-zig's user time a call
  falls** (decision 58). The checks ran on macOS arm64, in arm64 Linux containers with valgrind
  3.26, and on CI's runners.
  - `bench-call` runs the transcoding benchmark's get, list and create calls in memory, through the
    routes of its server. Mutations of its checks, 4, each `CAUGHT`: a list that ignores the genre,
    a create that answers no name, a create with no content type, and a GET whose head says that a
    body follows.
  - CI run 47986753496 counted each call on x86-64: get 4,653, list 7,419 and create 9,322
    instructions. The routed calls moved by -0.11% to +0.73%, because the program grew.
  - A profile of each call on arm64, by the inline stack of each instruction: connect-zig's code,
    with the stdx and std code that it inlines, ran 53% to 70% of each call. colibri's router and
    response ran about 1,300 to 1,500 instructions of each.
  - In a list call, the transcoder read each field path once for each pair of fields at a level,
    with `std.mem.splitScalar`: about 500 instructions. It now reads each path once a level, and
    compares the indexes it read. In CI run 47988520882 on x86-64: get 4,653 to 4,601 (-1.12%),
    list 7,419 to 6,384 (-13.95%), and create 9,322 to 9,017 (-3.27%).
  - Mutations of the change, 5, each `CAUGHT`: `naming` ignores the index, or whether a name is the
    last, or visits the first member alone; `read_names` marks no name as last; and an unknown name
    is written as field 0.
  - A first form skipped each field outside the members with a check of its own. Its mutation was
    NOT CAUGHT: a Debug build fills `undefined` with 0xaa, so no such entry matched. A release
    build can hold an index from an earlier frame there. `naming` now visits the members' bits
    alone.
  - The fuzz check of `protobuf` passed 1,008,942 runs.
  - The benchmark's server ran under callgrind on arm64, in ReleaseSafe as CI builds it, for a
    Neoverse-N1. h2load sent each call 4,000 times over h1 on 64 connections, after 500 calls that
    warmed it:

    | Call | Instructions a call | colibri and Rotor | connect-zig | stdx | std alone |
    | --- | ---: | ---: | ---: | ---: | ---: |
    | get | 19,332 | 79.5% | 9.7% | 4.6% | 6.0% |
    | list | 21,823 | 72.1% | 15.6% | 4.5% | 7.0% |
    | create | 31,132 | 67.7% | 17.4% | 6.8% | 7.9% |

  - Each share is the innermost module of each instruction's inline stack. colibri's part holds
    its h11 parse, its connection states and deadlines, its engine, and its router.
  - So the plan's estimate does not hold: it took all the user time as connect-zig's. Half of
    connect-zig's instructions are 5% to 9% of the server's, which is about 1% to 3% of its CPU
    time a call.
  - The probe, `probe/transcode-user-time` at 5758811, ran the benchmark alone with this step's
    change in CI run 47989020299. x86-64 drew an Intel Xeon 6975P-C, and arm64 a Neoverse-N2.
  - On the N2, connect-zig's CPU time a call was within 0.25 µs of step 63's, and the ratios moved
    by 0.02 at most. The ratio is connect-zig's median peak over rest_over_grpc's, and each time
    is in µs a call:

    | Call | Ratio | connect-zig, user and system | rest_over_grpc, user and system |
    | --- | ---: | --- | --- |
    | get | 1.12 | 2.3 and 5.6 | 2.4 and 6.3 |
    | list | 1.17 | 3.4 and 4.9 | 3.1 and 6.5 |
    | create | 1.13 | 3.6 and 5.9 | 4.0 and 6.9 |

  - The change removed about 1,000 of a list call's 21,800 instructions, which is about 0.15 µs.
    Two VMs of one CPU model differ by more (step 63), so the run cannot show it.
  - No earlier step drew the Xeon 6975P-C. On it, connect-zig took 1.3 to 2.3 µs of user time a
    call and 3.7 to 3.8 µs of system time. Its ratios were 1.11, 1.18 and 1.12.
  - The owner ruled on 2026-12-08 that colibri counts an h11 call through its engine and cuts
    there (colibri's design §8 step 104).
  - The probe's branch was deleted after its run.
- **Step 66, a google.api.HttpBody is a raw body** (decision 57 as amended on 2026-12-08). The
  checks ran on macOS arm64, in arm64 Linux containers with valgrind 3.26, and on CI's runners.
  - `zig build test` passed 825 tests, with the lint, every module's tests, the examples and the
    check of the generated code. `tools/generate_check.sh`, `tools/citations_check.sh` and
    `tools/doc_snippets.py` passed. Each commit of the step passed its module's tests alone.
  - Mutations, 22 in `src/`, each `CAUGHT`; the commits list them: `protobuf` 10, `connect` 2,
    and `connect_colibri` 10. A check of a path that ends at the body field was never `CAUGHT`,
    so it is gone: `write_text` refuses such a path.
  - Mutations of `transcoding_compare.py`, 13, each `CAUGHT`.
  - `tools/transcoding_differential_check.sh` sent 96 requests to the example's service on
    connect-zig and on vanguard-go v0.6.0. 84 answers were the same, and 12 differ as
    `requests.txt` lists. 26 of the requests send or get a cover.
  - Two cases differ from vanguard-go on purpose, since a specification decides them. A
    content_type with CR or LF fails internal (RFC 9110 §5.5). A request Content-Type that is
    no UTF-8 gets invalid_argument.
  - `zig build serve` in `examples/transcoding` answered curl over h2. A PUT and a GET of a
    cover of 75 PNG octets each answered 200, `content-type: image/png`, and the same octets.
    The Connect GetCover answered the same cover as JSON, with its data in base64.
  - CI run 48082478508 failed two checks: `doc-snippets`, since the ELIZA README quoted the
    socket server's route table without the covers, and `scripts`, since ruff had not formatted
    `transcoding_compare_test.py`. 8451f92 and 8dccd50 fix them. Each other check passed.
  - The plan said that a JSON route costs no instruction more. In that run, the perf check
    counted get 4,628 (+0.59%), list 6,416 (+0.50%) and create 9,022 (+0.06%) on x86-64.
  - A profile on arm64 found the cause. `transcode`'s raw branch is dead for a JSON message, but
    it gave `read_names` and `naming` a second caller, so the compiler no longer inlined them.
    2d05c36 makes each raw-body helper inline, so the build leaves out each raw branch.
  - Instructions a call on arm64 (Neoverse-N1), under callgrind:

    | Call | Before step 66 | Step 66 | 2d05c36 | Only `raw_content_type` |
    | --- | ---: | ---: | ---: | ---: |
    | get | 4,083 | 4,109 | 4,084 | 4,085 |
    | list | 5,856 | 5,882 | 5,869 | 5,859 |
    | create | 8,228 | 8,237 | 8,234 | 8,232 |

  - The last column adds `HttpRequest.raw_content_type` alone to the tree before the step: the
    field costs 2 to 4 instructions. The rest of list's 13 is 1 to 3 instructions in each of
    seven functions, such as `accept_http`, with no new work. The owner chose to keep the field.
  - On x86-64, CI run 48135098504 counted get 4,599 (-0.04%), list 6,389 (+0.08%) and create
    9,017 (+0.00%). The routed Connect and gRPC calls fell by 0.11% to 0.33%.
    `bench/instructions.txt` takes that run's counts.
  - A `content_type` argument that is `void` for a JSON message changed no count: the compiler
    had already dropped it. So the step keeps one `transcode`.
  - The fuzz check of `protobuf`, `connect` and `connect-colibri` passed 505,624, 454,159 and
    152,852 runs.
  - The walkthrough ran again, and `walkthrough.gif` shows a cover of text put and read back.
- **colibri v0.26.6, at 6a0c11d9** (decision 34 as amended). Step 65 found that colibri and
  Rotor ran 68% to 80% of a transcoded call's user instructions. So colibri's design §8 step 104
  counted an h11 call through its engine. Its one cut finds each line end of a request head at
  its LF. colibri's build, its request for chapulin, stdx and Rotor do not change, so the
  examples keep their pins. No public name changes.
  - The package hash comes from colibri's release.
  - `zig build test` passed on macOS arm64 with Zig 0.16.0: 170 steps and 825 tests. `tools/doc_snippets.py`
    passed, and `tools/fuzz_check.sh 50K` passed for `protobuf`, `connect` and `connect-colibri`.
  - The benchmark's server was counted again as step 65 counted it: ReleaseSafe for aarch64
    Linux and a Neoverse-N1, under callgrind 3.26 in an arm64 container. h2load sent each call
    4,000 times over h11 on 64 connections, after 500 calls that warmed the server.
  - Each build ran twice, each run in a container of its own. Instructions a call:

    | Call | colibri v0.26.5 | colibri v0.26.6 | Change of the means |
    | --- | ---: | ---: | ---: |
    | get | 19,150 and 19,328 | 18,505 and 18,493 | -3.8% |
    | list | 21,747 and 21,953 | 20,664 and 20,514 | -5.8% |
    | create | 31,130 and 31,088 | 29,744 and 29,779 | -4.3% |

  - colibri's part fell by 1,056, 1,477 and 1,683 instructions a call. std's `mem.findScalarPos`,
    which the cut calls, took back 225 to 321. Under valgrind it reads one byte a pass (colibri's
    step 104), so a build out of valgrind can save more.
  - connect-zig's part did not change: 1,878, 3,408 and 5,404 instructions a call. colibri and
    Rotor now run 65% to 77% of each call, and connect-zig 10% to 18%.
  - Rotor's part differed by up to 169 instructions a call between two runs of one build.
  - A first profile ran the six runs in one container. A server that got SIGINT had not exited
    when the next one started, and the totals fell with each later run. So each run now has a
    container of its own.
- **Step 67, Connect over WebSocket, the protocol core** (decision 59). The checks ran on Linux
  x86-64 with Zig 0.16.0, on 2026-12-19.
  - `zig build test-connect` passed 161 tests, and `zig build test` passed with the lint, every
    module's tests, the examples and the check of the generated code.
  - `python3 tools/doc_snippets.py` and `tools/citations_check.sh` passed.
  - Each name that the code cites is a heading or a rule of the protocol's text at the commit
    that §1 names.
  - Mutations, 92 in the four new files, each `CAUGHT` against `zig build test-connect`:
    `websocket.zig` 28, `websocket_handshake.zig` 23, `websocket_metadata.zig` 23, and
    `websocket_metadata_keys.zig` 18. Eight of them fail a test through a halt and not through
    an expectation: a null or a union field that the test reads, or an assertion.
  - Not run: `tools/ci.sh`, the conformance runner, and the interop checks. No connection
    carries these rules yet.

- **Step 68, Connect over WebSocket, the route on colibri** (decision 60). The checks ran on
  Linux x86-64 with Zig 0.16.0, on 2026-12-19, at colibri commit `060ae51b`, on a machine of 4
  cores.
  - `zig build test` passed with the lint, every module's tests, the examples and the check of
    the generated code. `zig build test-connect-colibri` passed 202 tests, and
    `zig build test-connect` 166.
  - `zig build example-streaming` printed "streaming: Chat over WebSocket answered". Its
    client sends the handshake of RFC 6455 §1.3's key over the harness's link, and writes each
    frame through colibri's `websocket.Connection`.
  - Runner v1.0.8 in server mode, with 16 calls at once, runs 3989 cases. 97 of them are the
    five WebSocket server suites, which passed alone too. Nine full runs: eight passed each
    case. One run failed one case of "Deadline Propagation", an h2 gRPC-Web server stream
    whose client waits 2 s. A compile job held the machine's cores during that run, and the
    conformance server sleeps on its one loop for each response delay, as it did at v1.0.7.
    The three runs on the quiet machine passed, and so did 12 runs of that configuration
    alone. No case is listed as flaky.
  - Runner v1.0.8 in client mode passed its 11065 cases. Its first run failed 20 cases of
    "Connect JSON Content-Type Parameter Responses", which the client's charset rule answers.
  - `tools/perf_check.sh`: no operation passes 2%. A small routed Connect unary call counts
    4056 instructions, 1.00% over the baseline, and a small gRPC one 4525, 0.78% over.
    colibri's timer for each request is most of it (colibri's decision 192). The baseline
    stays.
  - `python3 tools/doc_snippets.py`, `tools/citations_check.sh` and `tools/scripts_check.sh`
    passed. `tools/generate_check.sh` printed "conformance/gen matches buf generate", and
    stopped at a schema that reads buf.build, which the machine could not reach.
  - Mutations, 163, each `CAUGHT`. 135 ran against `zig build test-connect-colibri`:
    `websocket_serve.zig` 65, `websocket_tunnel.zig` 32, `websocket_route.zig` 28,
    `websocket_headers.zig` 6, `call.zig` 3, and `route_app.zig` 1. 28 ran against
    `zig build test-connect`: `protocol.zig` 14, `server_head.zig` 9, and
    `client_response.zig` 5. Some fail a test through an assertion and not through an
    expectation.
  - What the first mutation run did not catch, 21 of 119, and what each one changed:
    - Tests were missing, and `websocket_storage_test.zig` and `websocket_space_test.zig`
      hold them: a Close frame that waits for room, an `M` message past the call's room, a
      token past `token_bytes`, a message counted once in `messages_past_storage`, the 431
      and the 414 of a handshake, and the last octet of a request's storage.
    - Code that changed no behaviour went: a flag `done` beside the tunnel's phase, a count of
      what waits beside the frame's length, and a compare of metadata keys in any case, since
      both sides are lower case.
    - A guard of a state in which colibri calls no route became an assertion: a refused
      handshake's body, a tunnel that ended, and a write after the call's end.
    - One assertion found a length that the route did not reset at a message's end. The room
      of the next message was short by it between two messages, where no octet is written.
  - colibri's `server.Event` gained `timer`, which stopped the build of `examples/std_io`: its
    switch over the events that the router did not take names each member. It names `.timer`
    now.
  - Not run: `tools/ci.sh`, the interop checks, the fuzzer, and `tools/package_check.sh`,
    which fetches packages that the machine could not fetch.

- **Step 69, Connect over WebSocket, the client on colibri** (decision 61). The checks ran on
  Linux x86-64 with Zig 0.16.0, on 2026-12-19, at colibri commit `d6356367`, on a machine of 4
  cores.
  - `zig build test` passed with the lint, every module's tests, the examples and the check of
    the generated code. `zig build test-connect-colibri` passed 245 tests, and
    `zig build test-connect` 167.
  - `zig build example-streaming` printed "streaming: Chat over WebSocket answered, full-duplex
    over h11". Its client is `ClientWebSocketCall`, which reads the answer to each line before
    it sends the next one.
  - Runner v1.0.8 in client mode runs 11329 cases, and each one passed, in two full runs. 132
    of them are the three WebSocket client suites, in cleartext and over TLS, which passed
    alone too. Their first run failed each case whose reference server waits for the client's
    Close frame after its `S` message: the client waited for the server's. So the client now
    closes with 1000 at `S`, as decision 61 records.
  - Runner v1.0.8 in server mode, with 16 calls at once, passed its 3989 cases at the new
    colibri commit.
  - `python3 tools/doc_snippets.py` and `tools/citations_check.sh` passed.
  - Mutations, 99, each `CAUGHT`. 98 ran against `zig build test-connect-colibri`:
    `client_websocket_receive.zig` 46, `client_websocket.zig` 27, and
    `client_websocket_send.zig` 25. One ran against `zig build test-connect`, in
    `client_response.zig`. Some fail a test through an assertion and not through an
    expectation.
  - What the first mutation run did not catch, 35 of 107, and what each one changed. Nine more
    did not compile, and each was written again.
    - Tests were missing, and `client_websocket_space_test.zig` holds most of them: envelopes
      that leave less than a prefix's room, a read between two pieces of a message, a frame
      whose header a piece cuts, a refusal's body past the buffer, and a piece longer than
      the call's input. The others are a message while `C` waits, a target past its room, a
      tunnel that ends before `M`, a cancel before a refusal, a lookup in another case, a Pong
      with no later frame, a piece after `S`, and a message after the server's Close frame.
    - Code that changed no behaviour went: a flag `decided` beside the reader's own end, a
      phase `ended` beside `closing`, the drop of a message that waits where no frame follows
      a Close frame, a second reset of a message's length, a check of the buffer's room before
      the octet that needs it, and a reader of a refusal with no envelopes.
    - A guard of a state that no call reaches became an assertion: a close of a tunnel that
      closed, a message's end after a close, a reader that is done while the tunnel runs, and
      a data frame that colibri's connection refuses after a Close frame.
  - Not mutated: the bounds of the two loops over a piece's events and a callback's frames,
    which no piece reaches.
  - Not run: `tools/ci.sh`, `tools/perf_check.sh`, the interop checks, the fuzzer, and
    `tools/package_check.sh`.

- **Step 70, a browser's bidirectional streams, recorded under load.** It ran on Linux x86-64
  with Zig 0.16.0, on 2026-12-19, at commit `bda55d8`, on a cloud machine of 4 cores of an Intel
  Xeon at 2.30 GHz. The browser and the server shared those cores.
  - `python3 tools/browser_demo/demo.py record` printed "recorded 85 samples of 5 stages".
    Chrome 158 with no window ran `@connectrpc/connect-web` 2.4.1 against the example's server,
    built ReleaseSafe, on one thread, over TLS. The page read 440,219 echoes, and no call
    failed.
  - Each stage ran 4 s. A row gives the stage's echoes over its time, which are its messages a
    second each way, with their text in MiB a second. The two shares are the CPU seconds of the
    server and of Chrome's network process over the same time.

    | Stage | Messages a second | MiB a second | Server | Network process |
    | --- | --- | --- | --- | --- |
    | 1 call, 1 message in flight, 64 bytes | 9,608 | 0.6 | 13% | 55% |
    | 1 call, 16 in flight, 64 bytes | 24,969 | 1.5 | 27% | 95% |
    | 8 calls, 16 in flight on each, 64 bytes | 32,849 | 2.0 | 25% | 99% |
    | 8 calls, 12 in flight on each, 1,000 bytes | 31,206 | 29.8 | 26% | 99% |
    | 8 calls, 3 in flight on each, 4,000 bytes | 21,317 | 81.3 | 35% | 89% |

  - The server's thread ran at 35% of a core at most, and Chrome's network process at 89% to
    99% of one in the stages of 8 calls. So on this machine the browser's side sets these
    rates, and the run gives no limit of connect-zig.
  - `demo.py render` wrote `examples/streaming/browser.gif`: 28.5 s at 12 frames a second.
    `demo.py serve` ran the page for a second browser, which Playwright drove, to its summary.
  - `python3 -m unittest tools/browser_demo/demo_test.py` passed its 9 tests. Mutations, 14,
    each `CAUGHT`: 10 of `page/timeline.js` and 4 of `demo.py`.
  - `zig build test`, `tools/scripts_check.sh`, `tools/complexity_check.sh`, and
    `python3 tools/doc_snippets.py` passed.
  - Not run: `tools/ci.sh`. No check records: the rates of a shared runner differ from run to
    run, and the page's own numbers are what the tests hold.

- **Step 71, each full-stack chart's latency as distributions** (decision 44 as amended on
  2026-12-20). Run 422 of `.github/workflows/main.yml` with the input `benchmarks`, at commit
  `d4527d0`, on 2026-12-20, passed each of its checks.
  - `fullstack` drew its charts on an Intel Xeon Platinum 8573C and on a Neoverse-N2, each of 4
    CPUs, and `fullstack-cleartext` drew its chart on an Intel Xeon 6975P-C. Each chart drew a row
    of each server's calls by their time, at the highest rate that every server held in its
    first round: 71,200 spans a second over TLS on both runners, and 213,600 in cleartext. The
    charts with protovalidate drew theirs at 53,400 and 35,600, the rates that connect-go with
    protovalidate-go held.
  - At 71,200 over TLS, connect-zig's calls had a p50 of 1.2 ms and a p99 of 2.4 ms on both
    runners, on 12% and 14% of its core. Vector's calls fell in two groups, and the Collector's
    in two groups in cleartext, which a p99 alone did not show.

- **Step 72, the WebSocket route's idle timeout** (decision 60 as amended on 2026-12-20). The
  checks ran on Linux x86-64 with Zig 0.16.0, on 2026-12-20, at colibri commit `d6356367`, on a
  machine of 4 cores. Step 71 records no check here.
  - `zig build test` passed 200 of 200 steps and 1002 tests, with the lint, every module's
    tests, the examples, and the check of the generated code. `zig build test-connect-colibri`
    passed 257 tests.
  - `zig build lint` scored 4519 functions, the highest at 15. `python3 tools/doc_snippets.py`
    and `tools/citations_check.sh` passed.
  - The tests of `websocket_idle_test.zig` hold a silent client closed with 1011 after exactly
    `idle_ns`, from the 101 and from its last octet, with no `S` and no `on_finish`. A client
    that answers each Ping stays open for ten timeouts, and so does one that sends one octet
    of a Ping frame in each span. With no `idle_ns`, a silent client gets Pings alone. The
    deadline still ends a call at its time, and a deadline that passes with the idle timeout
    gives `S` and 1000. The idle timeout drops an `M` and a `B` that wait, and gives back the
    encoder of a compressed message that waits.
  - Mutations, 26, each `CAUGHT`, against `zig build test-connect-colibri`:
    `websocket_timing.zig` 13, `websocket_tunnel.zig` 6, `websocket_serve.zig` 4, and
    `websocket_route.zig`, `route_app.zig`, and `constants.zig` 1 each. One of them, a span
    that ignores what is left of the timeout, only the unit tests of `websocket_timing.zig`
    catch. Some fail a test through an assertion and not through an expectation.
  - Not mutated: the assertions.
  - Not run: `tools/ci.sh`, the conformance runner, the interop checks, the fuzzer, and
    `tools/perf_check.sh`.

- **Step 73, the WebSocket client's back-pressure, keepalive, and compression** (decision 61 as
  amended on 2026-12-20). The checks ran on Linux x86-64 with Zig 0.16.0, on 2026-12-20, at
  colibri commit `d6356367`, on a machine of 4 cores. Each feature is a commit of its own.
  - `zig build test` passed with the lint, every module's tests, the examples and the check of
    the generated code. `zig build test-connect-colibri` passed 277 tests.
    `python3 tools/doc_snippets.py` and `tools/citations_check.sh` passed.
  - `zig build example-streaming` printed "streaming: Chat over WebSocket answered, full-duplex
    over h11" after each commit.
  - Runner v1.0.8 in client mode, with `--run '**/WebSocket:true/**'`, passed its 264 cases
    after each commit. From the third commit on, the conformance client offers
    permessage-deflate. The reference server accepted it, and the client inflated the server's
    compressed messages. No message of the client's reached 1,024 octets, so the runner read
    none that the client compressed: the unit tests hold that path.
  - Mutations against `zig build test-connect-colibri`, 91:
    - The wait for room, 29, each `CAUGHT`: 20 in `client_websocket_space.zig`, 8 in
      `client_websocket_receive.zig`, and 1 in `client_websocket.zig`. A mutant of
      `Inbox.holds` at the buffer's last octet was `NOT CAUGHT` until its unit test.
    - The Ping and the idle timeout, 24, each `CAUGHT`, in `client_websocket_timer.zig`,
      `client_websocket_send.zig`, and the 101's handler.
    - Compression, 38: 37 `CAUGHT` and 1 `NOT CAUGHT`. 11 are in
      `client_websocket_handshake.zig`, 13 in `client_websocket_send.zig`, 6 in
      `client_websocket_space.zig`, 5 in `client_websocket_receive.zig`, and 3 in
      `client_websocket.zig`. A skip of the extension's name in the 101 changed no behaviour,
      since no parameter has that name, and went. The mutant `NOT CAUGHT` gives colibri the
      message once where its encoder took octets and wrote no frame. colibri's encoder never
      did that here: a message of 300,000 octets, in rooms of 11 to 4,096 octets, gave no such
      pass. The call keeps the second pass, since colibri's `Sent` allows it.
    - Four mutants that did not compile were written again.
  - Not mutated: the bounds of the loops, and the assertion of `init` on the request buffer's
    room, which no test can reach without a halt.
  - Not run: `tools/ci.sh`, `tools/perf_check.sh`, the interop checks, the fuzzer, and
    `tools/package_check.sh`.

- **Step 74, the WebSocket routes that the plugin writes** (decision 60 as amended on
  2026-12-20). The checks ran on 2026-12-20.
  - `zig build test-plugin` passed its 41 tests. The new one holds a service's list to each
    method whose path serves no GET, a server stream with no side effects among them, and a
    service of GET methods alone to the empty tuple.
  - `tools/generate_check.sh --write` with buf 1.74.0 wrote the list into the 16 generated
    files that hold a service, and `tools/generate_check.sh` then printed that each `gen/`
    matches buf generate.
  - `zig build test` in `examples/eliza` printed "every call answered as expected over h2, h11
    and h3" with the generated WebSocket routes in its table. Against its `zig build serve`, a
    WebSocket call of Converse with two sentences read `M`, two answers, and `S` with the
    trailer `eliza-turns`, then a Close frame with 1000. A handshake on Introduce's path read
    `S` with `unimplemented`, and one on Say's path, which serves a GET, read 400.
  - The conformance server took the generated list first. Runner v1.0.8 in server mode then
    failed the 42 cases of Unimplemented: a POST on its path read 405 where it read 404, and
    the client inferred `unknown`. The server keeps its own list, and the runner, with 16
    calls at once, passed 3989 of 3989 cases again.
  - Mutations, each `CAUGHT` against `zig build test-plugin`: entries for the GET methods
    alone, an entry for every method, entries for client streams alone, and an empty list
    written as a tuple of no lines.

- **Step 75, the owner's rulings on the WebSocket route's times and interceptors** (decision 60
  as amended on 2026-12-20). The checks ran on Linux x86-64 with Zig 0.16.0, on 2026-12-20, at
  colibri commit `d6356367`, on a machine of 4 cores.
  - `zig build test` passed 200 of 200 steps and 1011 tests, with the lint, every module's
    tests, the examples, and the check of the generated code. `zig build test-connect-colibri`
    passed 265 tests.
  - With the default of 90 seconds alone, three tests of `websocket_timer_test.zig` and the
    test of the old default failed: a deadline alone and Pings alone. They set `idle_ns` to
    null now. The streaming example and the conformance server rely on no silence of 90
    seconds.
  - Runner v1.0.8 in server mode, with 16 calls at once, passed 3989 of 3989 cases.
  - `zig build lint` scored 4535 functions, the highest at 15. `python3 tools/doc_snippets.py`
    and `tools/citations_check.sh` passed.
  - Mutations, 16, each `CAUGHT` against `zig build test-connect-colibri`: the default back to
    null, and 60 seconds in its place; `on_finish` that does not run at the idle timeout, at
    colibri's `on_finished`, at the client's Close frame, or at a failed connection; that runs
    again at colibri's `on_finished` after a Close frame, or after a Close frame that leaves
    the tunnel open; that runs before `on_call`; and seven wrong codes on the four paths. The
    first forms of two did not compile, and were written again. One fails a test through an
    assertion and not through an expectation.
  - Not run: `tools/ci.sh`, the interop checks, the fuzzer, and `tools/perf_check.sh`.

- **Step 76, the WebSocket client takes a route's times** (decision 61 as amended on
  2026-12-20). The checks ran on Linux x86-64 with Zig 0.16.0, on 2026-12-20, at colibri commit
  `d6356367`, on a machine of 4 cores, over the tree that holds steps 72 to 76.
  - `zig build test` passed, with the lint, every module's tests, the examples, and the check of
    the generated code. `zig build lint` scored 4617 functions, the highest at 15.
    `python3 tools/doc_snippets.py` and `tools/citations_check.sh` passed.
  - Runner v1.0.8 in server mode, with 16 calls at once, passed 3989 of 3989 cases, and in
    client mode 11329 of 11329.
  - Mutations, each `CAUGHT` against `zig build test-connect-colibri`: the Ping interval's
    default back to null, and the idle timeout's default back to null.
  - Not run: `tools/ci.sh`, the interop checks, the fuzzer, and `tools/perf_check.sh`.

- **Step 77, a POST stream's interceptors see the end of a call that its request ended**
  (decision 60 as amended on 2026-12-20). The checks ran on Linux x86-64 with Zig 0.16.0, on
  2026-12-20, at colibri commit `d6356367`, on a machine of 4 cores.
  - `zig build test-connect-colibri` passed 302 tests. `zig build examples` passed each
    example's check. `zig build lint` scored 4632 functions, the highest at 15.
    `python3 tools/doc_snippets.py` and `tools/citations_check.sh` passed.
  - The first form of `pull_test_support.zig`'s fixture was a function of the route table,
    which scored 35. It names another table through a pointer now, as the WebSocket fixture
    does.
  - Runner v1.0.8 in server mode, with 16 calls at once, passed 3989 of 3989 cases.
  - Mutations, each `CAUGHT` against `zig build test-connect-colibri`: no `on_finish` at
    colibri's `on_finished`; a second `on_finish` for a call that the route ended, or that
    `on_call` refused, with the assertion of `on_finish` removed too, and with it kept, where
    the assertion fails the test; `on_finish` for a call whose `on_call` did not run; and
    `deadline_exceeded` in place of `canceled`. The first form of one did not compile, and was
    written again.
  - The machine's disk filled during `zig build test`, whose link of the protovalidate
    executor failed for want of space. It did not run whole.
  - Not run: `tools/ci.sh`, the interop checks, the fuzzer, and `tools/perf_check.sh`.
  - These checks ran over step 77's first form, which gave `canceled` for each result. The
    owner's ruling on the result's code came later, and step 78's record holds its checks.

- **Step 78, an interceptor caps a call's time, and an OIDC call ends at its token's "exp"**
  (decisions 34, 35, 36 and 60 as amended on 2026-12-20). The checks ran on Linux x86-64 with
  Zig 0.16.0, on 2026-12-20, at colibri commit `d6356367`, on a machine of 4 cores.
  - `zig build test` passed, with the lint, every module's tests, the examples, and the check of
    the generated code, over the tree that holds steps 77 and 78. `zig build
    test-connect-colibri` passed 313 tests, `zig build test-oidc` 61, and the OIDC example's
    `zig build test` its check and the 2 tests of `src/expiry_test.zig`. `zig build lint` scored
    4680 functions, the highest at 15. `python3 tools/doc_snippets.py` and
    `tools/citations_check.sh` passed.
  - Three tests failed with the new rule alone, and changed with it: a function handler's
    interceptors run at `M` now, so its refusal and a connection that closes before `C` reach
    them.
  - The end-to-end test was first a test of the module `connect_zig`. The lint refused it
    there: a file of `src/` names no colibri server, and a module root imports no file outside
    its folder. The OIDC example holds it now, since its service has no stream to call.
  - Runner v1.0.8 in server mode, with 16 calls at once, passed 3989 of 3989 cases, and in
    client mode 11329 of 11329.
  - Mutations, 22, each `CAUGHT`. Against `zig build test-connect-colibri`: `on_call` that does
    not run at `M` for a function handler; a refusal at `M` that the route ignores;
    `end_after` that keeps the longer span, or that always replaces the limit; a WebSocket limit
    not set at `M`, or set with no new timer; a timer's span that ignores the limit; the limit
    judged before the deadline; a limit not counted down; `deadline_exceeded` at the limit; no
    POST timer; a POST timer for a call that `on_call` refused; a POST timer that ends a call
    that ended, which an assertion catches; another code at the POST limit; and no `on_timer` on
    the route with `next`, or on the route without it. Against `zig build test-oidc`: no
    `end_after`, which the example's tests catch too; a span without the leeway, which an
    assertion catches; a multiply that wraps; another code; a limit on an excluded path; and a
    limit for a refused token. The first form of one did not compile, and was written again.
  - Not run: `tools/ci.sh`, the interop checks, the fuzzer, and `tools/perf_check.sh`.
  - The owner's rulings of 2026-12-20 on four choices came after these checks. Three keep what
    was built. The fourth gives step 77's `on_finish` the code of colibri's `server.Result`.
    Over that change, `zig build test` passed in full, `zig build test-connect-colibri` passed
    313 tests, `zig build lint` scored 4681 functions, the highest at 15, and
    `python3 tools/doc_snippets.py` and `tools/citations_check.sh` passed. Runner v1.0.8 passed
    3989 of 3989 cases in server mode, with 16 calls at once, and 11329 of 11329 in client
    mode. The test of each result now covers `sent`, two timeouts, `peer_reset`, `closed`,
    `refused` and `program`, over each stream type and each protocol.
  - Mutations of the ruling, 8, each `CAUGHT` against `zig build test-connect-colibri`: `sent`
    that gives `canceled`; a timeout that gives `canceled`; each other cancellation that gives
    `internal`; `refused` that gives `deadline_exceeded`; `program` that gives `internal`;
    `peer_reset` that gives `internal`; `closed` that gives `deadline_exceeded`; and the result
    ignored again.

- **Step 79, the time of each echo in the browser's recording** (step 70). It ran on Linux
  arm64 with Zig 0.16.0, on 2026-12-20, at commit `c6e737b`, in OrbStack's virtual machine of
  10 cores on an Apple M1 Pro. Other work held the Mac's load average at 5.6 to 6.3. The browser
  and the server shared the machine's cores.
  - A call notes the time at which it gives each message to Buf's client, and takes the oldest
    time at each echo, since `Chat` answers in order. `page/latency.js` puts each time in a
    histogram of 145 buckets, 8 for each doubling from 4 µs. A percentile is the upper bound of
    its bucket, at most 9% above the time. Each sample holds the sum of the workers' histograms.
  - `demo.py` serves the page with cross-origin isolation, so Chrome's clock reads in steps of
    5 µs. Without it the step is 100 µs, and step 70's single call took about 104 µs an echo.
    The session's `meta.isolated` was true.
  - The view shows the p50 and the p99 of the last second beside the two rates, and a second
    chart of each sample's p99 with its p50. The summary adds each stage's p50 and p99. At the
    end, the large numbers show the least time that a stage held.
  - `python3 tools/browser_demo/demo.py record` printed "recorded 85 samples of 5 stages".
    Chrome 156 with no window ran `@connectrpc/connect-web` 2.4.1 against the example's server,
    built ReleaseSafe, on one thread, over TLS. The page read 768,847 echoes, and no call
    failed.

    | Stage | Messages a second | MiB a second | Echo p50 | Echo p99 | Server | Network process |
    | --- | --- | --- | --- | --- | --- | --- |
    | 1 call, 1 message in flight, 64 bytes | 6,397 | 0.4 | 0.15 ms | 0.23 ms | 11% | 36% |
    | 1 call, 16 in flight, 64 bytes | 55,661 | 3.4 | 0.28 ms | 0.56 ms | 36% | 95% |
    | 8 calls, 16 in flight on each, 64 bytes | 58,925 | 3.6 | 1.9 ms | 5.3 ms | 39% | 93% |
    | 8 calls, 12 in flight on each, 1,000 bytes | 47,583 | 45.4 | 1.9 ms | 4.5 ms | 49% | 89% |
    | 8 calls, 3 in flight on each, 4,000 bytes | 23,449 | 89.5 | 1.0 ms | 2.4 ms | 60% | 75% |

  - Each p50 is close to the messages in flight over the rate (Little's law). For the third
    stage, 128 messages over 58,925 a second give 2.2 ms, and the p50 was 1.9 ms. So a time
    grows with the wait behind the other messages, not with the server's work.
  - The server's thread ran at 60% of a core at most, and Chrome's network process at 75% to
    95% of one with more than one message in flight. As in step 70, the browser's side sets
    these rates.
  - `demo.py render` wrote `examples/streaming/browser.gif`, 614 KiB, and
    `examples/streaming/browser.mp4`, 871 KiB at 30 frames a second, both 28.5 s long.
    `session.json` holds one sample on each line.
  - `python3 -m unittest tools/browser_demo/demo_test.py` passed its 17 tests in the virtual
    machine, and 14 on the Mac, where 3 need `/proc`. Mutations, 12, each `CAUGHT`: 5 of
    `page/latency.js`, 5 of `page/timeline.js`, and 2 of `demo.py`. The first form of the
    percentile test did not catch a rank that rounds down, and a case of 3 times now catches it.
  - `tools/complexity_check.sh`, ruff 0.17.6's lint and format check, and
    `python3 tools/doc_snippets.py` passed.
  - Not run: `tools/ci.sh` and `zig build test`. No file of the build, of `src/`, or of an
    example's code changed.

- **Step 80, five runs, open loops, and the tail in the browser's recording** (step 79). It ran
  on Linux arm64 with Zig 0.16.0, on 2026-12-20, at commit `463fd32`, in OrbStack's virtual
  machine of 10 cores on an Apple M1 Pro. The Mac's load average was 2.6 before the runs and 4.7
  after them. A Chrome renderer outside the runs held one of the Mac's cores. The browser and
  the server shared the machine's cores.
  - A review of step 79's recording found six faults. Its end set the best rate and the best
    times of different stages side by side. It showed one run to 3 or 4 figures. Each closed
    loop's time was close to the messages in flight over the rate, so it told little more than
    the rate. The tail stopped at the p99, each stage held its warm-up, and the chart of times
    had a linear axis with no ticks.
  - Step 79's recording was the second of two runs at that commit. The first, 7 minutes before,
    gave 5,646, 42,304, 48,419, 40,312, and 20,834 messages a second in the five stages. The
    second was 13% to 32% above it, so one run does not give a rate to 3 figures.
  - `record` now runs the page five times, each with a new server and a new Chrome. The session
    holds each run's window of each stage, and the samples of the run whose peak is the median.
    The summary gives the median of each number, with the least and the most, to 2 significant
    figures.
  - Each stage runs for 10 s, and its window leaves out the first 2 s. A smoke run with a cut at
    1 s still held a slow patch at 1.0 to 1.25 s in each open loop: the p99 of the 1 s windows
    over it was 13 to 20 ms, and mostly 5 to 7 ms after it. The cause was not measured. Each
    stage starts new workers, so the warm-up of their code is a probable cause.
  - Four open loops follow the five closed loops. Their workers send 25%, 50%, 75%, and 90% of
    the rate that the third stage held in the same run, on 8 calls from 2 workers. A message's
    time counts from its due time, so a slow echo does not hide the messages behind it.
  - Each call of an open loop starts its schedule at its first echo. In the first smoke run the
    schedule started with the call, and the p99 of the first second's points was 58 to 110 ms:
    the handshakes of TLS and WebSocket. With the start at the first echo it was 2.3 to 5.6 ms.
  - A tick of a `MessageChannel`, with no pause, sends each message that is due. A diagnostic
    run measured its lag, from the due time to the moment the call gives the message to Buf's
    client: 13 to 19 µs at the p50, and 2.5 to 3.2 ms at the p99. A 1 ms `setInterval` with a
    tick at each echo, in its place, had a lag of 0.05 to 0.94 ms at the p50 and 2.2 to 5.5 ms
    at the p99. So the page keeps the tick, which takes one core for each worker of an open
    loop. Each sample of an open loop holds the histogram of the lag, and the table gives its
    p99.
  - The same diagnostic split each paced time at the send. The round trip after the send was
    0.22 to 0.76 ms at the p50 with the tick, and 0.35 to 1.5 ms with the timer. One message in
    flight on one call takes 0.15 ms. So the longer round trip is not the tick. colibri sets
    `TCP_NODELAY` on each accepted socket, and Chrome on its own, so it is not Nagle's algorithm.
  - `page/latency.js` has 16 buckets for each doubling, 289 in all, so a percentile is at most
    4.4% above the time. A session holds each histogram from its first bucket with a time to its
    last, which cut a smoke run's `session.json` from 509 KB to 224 KB. The summary adds the
    p99.9 and the longest echo.
  - The chart of times has a log axis from 0.05 ms, with a tick at each power of ten. The rate
    chart has a tick at its middle. The end gives three large numbers, each with its stage: the
    median peak with its range, the p50 and the p99 of one message in flight, and those of the
    open loop at 90% of the peak. The recording replays the run at three times its speed.
  - `python3 tools/browser_demo/demo.py record` printed "recorded 5 runs of 9 stages", each run
    369 samples, in 8 minutes. No call failed. The peaks of the five runs were 55,430, 56,434,
    59,449, 64,757, and 65,170 messages a second, and the recording replays the third. Its page
    read 3,391,316 echoes. Each window was 8.0 s long, and each open loop read what it offered,
    to 0.1% in each run.
  - The rates and the shares of a core, the median of the five runs with the least and the most:

    | Stage | Messages a second | MiB a second | Server | Network process |
    | --- | --- | --- | --- | --- |
    | 1 call, 1 message in flight, 64 bytes | 6,500 (5,700–6,800) | 0.40 (0.35–0.42) | 11% (11%–12%) | 37% (37%–38%) |
    | 1 call, 16 in flight, 64 bytes | 59,000 (59,000–61,000) | 3.6 (3.6–3.7) | 33% (33%–34%) | 94% (93%–95%) |
    | 8 calls, 16 in flight on each, 64 bytes | 59,000 (55,000–65,000) | 3.6 (3.4–4.0) | 35% (35%–37%) | 88% (83%–91%) |
    | 8 calls, 12 in flight on each, 1,000 bytes | 49,000 (47,000–52,000) | 47 (45–50) | 48% (48%–50%) | 90% (86%–90%) |
    | 8 calls, 3 in flight on each, 4,000 bytes | 26,000 (25,000–26,000) | 98 (96–99) | 61% (61%–62%) | 76% (75%–76%) |

  - The time of an echo in milliseconds, in the same form. Each open loop runs 8 calls of
    64-byte messages from 2 workers.

    | Stage | Offered a second | p50 | p99 | p99.9 | Longest | Pacer's lag, p99 |
    | --- | --- | --- | --- | --- | --- | --- |
    | 1 call, 1 in flight | – | 0.15 (0.15–0.17) | 0.23 (0.21–0.28) | 0.94 (0.69–1.2) | 3.4 (2.8–5.5) | – |
    | 1 call, 16 in flight | – | 0.25 (0.25–0.26) | 0.51 (0.49–0.54) | 3.8 (3.6–4.3) | 6.9 (6.3–8.2) | – |
    | 8 calls, 16 in flight on each | – | 2.0 (1.9–2.3) | 4.7 (4.5–4.7) | 7.5 (7.2–7.8) | 14 (12–14) | – |
    | Paced at 25% of the peak | 15,000 (14,000–16,000) | 0.98 (0.86–1.1) | 5.5 (5.3–5.8) | 8.2 (7.8–8.6) | 12 (9.7–13) | 2.8 (2.7–2.8) |
    | Paced at 50% | 30,000 (28,000–33,000) | 0.43 (0.16–1.1) | 5.8 (4.5–6.6) | 11 (7.2–19) | 14 (12–21) | 2.8 (2.4–2.9) |
    | Paced at 75% | 45,000 (42,000–49,000) | 0.25 (0.21–0.26) | 5.5 (5.1–6.3) | 9.3 (8.2–10) | 13 (13–15) | 2.5 (2.3–2.7) |
    | Paced at 90% | 54,000 (50,000–59,000) | 0.51 (0.29–1.0) | 7.2 (6.0–10) | 12 (9.3–13) | 15 (14–18) | 2.7 (2.5–3.2) |

  - One call with 16 messages in flight held 59,000 to 61,000 messages a second. The third
    stage's 8 calls held the same median, with a wider range: 55,000 to 65,000. Chrome's network
    process ran at 83% to 95% of a core in both, and connect-zig's thread at 33% to 37%. As in
    step 79, the browser's side sets these rates.
  - The closed loops' times still follow Little's law. For the third stage, 128 messages over
    59,449 a second give 2.2 ms, and the p50 was 2.0 ms.
  - The open loops' p99 was 5.5 to 7.2 ms from 25% to 90% of the peak, and the p99 of the
    pacer's lag alone was 2.5 to 2.8 ms. One call with 16 in flight had a p99 of 0.51 ms at a
    higher rate. So the open loops show the browser's work on 8 calls in 2 workers, and no knee
    of connect-zig below 90% of the peak.
  - The open loops' p50 has two levels. It was 0.86 to 1.1 ms at 25% in each run, and 0.21 to
    0.26 ms at 75% in each run. At 50% and at 90% it was at either level: 0.16 to 1.1 ms, and
    0.29 to 1.0 ms. The cause was not measured.
  - `demo.py render` wrote `examples/streaming/browser.gif`, 1,677 KiB, and
    `examples/streaming/browser.mp4`, 1,949 KiB at 30 frames a second, both 41.5 s long. A GIF
    at 8 frames a second was 1,649 KiB, so the GIF keeps 12. `session.json` is 417 KB, and
    150 KB with `gzip -9`, where step 79's was 42 KB: the lag's histograms are 118 KB of it.
  - `python3 -m unittest tools/browser_demo/demo_test.py` passed its 22 tests in the virtual
    machine, and 19 on the Mac, where 3 need `/proc`. Mutations, 26, each compiled first and
    each `CAUGHT`: 8 of `page/latency.js`, 12 of `page/timeline.js`, and 6 of `demo.py`. A
    review of the first form of the test data found two mutations that it did not catch: a
    p99.9 that takes the p99, and a peak that takes the first stage. The data now holds slower
    echoes past the p99, and its open loops follow a stage after the first, as the page's do.
  - `tools/complexity_check.sh` and `python3 tools/doc_snippets.py` passed. In the virtual
    machine, `tools/scripts_check.sh` passed ruff 0.17.6's lint and format check, shellcheck,
    and 363 of its 364 tests. The other, a test of `tools.ci_test.DrawChartsTest`, fails there
    at commit `463fd32` too, and CI's `scripts` job passed on that commit.
  - Not run: `tools/ci.sh` and `zig build test`. No file of the build, of `src/`, or of an
    example's code changed.
  - The owner ruled on 2026-12-20, after this step's push, that the recording is the MP4 alone.
    `render` writes no GIF, `examples/streaming/browser.gif` is gone, and the example's README
    and the changelog link the MP4.
- **Step 81, the cause of the open loops' tail in the browser's recording** (step 80, the owner's
  request of 2026-12-20). Step 80 left open why the open loops took 5.5 to 7.2 ms at the p99, where
  one call with 16 messages in flight took 0.51 ms. Scratch changes to the page and a scratch
  wrapper of `demo.py` ran each test once, at commit `99223da`, in the virtual machine of step 80,
  on 2026-12-20. No file of the repository changed for them.
  - One worker with one paced call at 15,000 messages a second had a p99 of 2.3 ms. Its event
    loop stopped for about 2 ms every 107 ms, and the pauses of its echoes fell at those stops.
    8 calls in one worker gave 2.5 ms, so the count of calls is not the cause.
  - V8's trace of each collection (`--js-flags=--trace-gc --trace-gc-nvp`) showed the stops. The
    pacer ticked 141,000 times a second, and each tick posts a message event, which only a full
    collection frees. The worker ran 8.4 full collections a second, at the rate of its stops.
  - A pacer thread that sleeps in `Atomics.wait` and wakes the worker through
    `Atomics.waitAsync` cut the full collections to 0.8 a second. Its wakes came 2 to 4 ms
    late, so its p99 was 5.8 ms, and the round trip from send to echo rose from 0.15 to 0.64 ms
    at the p50. So the pacer stays a spin.
  - The closed loops stop too. At 59,000 messages a second, one call with 16 in flight ran 9.8
    young-generation collections a second, each 2.5 ms at the median. Buf's client allocated
    about 5.6 KB a message. A closed loop delays only its 16 messages at each stop, so the stops
    show at its p99.9, 3.4 to 4.5 ms in four runs, and not at its p99.
  - A worker that only spins, with no call, raised a paced worker's p99 from 2.1 to 4.3 ms, and
    three such workers raised it to 9.7 ms. The paced worker's involuntary context switches rose
    from 657 a second to 6,103 and to 18,411. Two paced workers had about 6,000 each.
  - With two paced workers, each had no echo for 1 ms or more 41% to 54% of the time. Both had
    none at once 33% to 45% of the time, where independent pauses give 18% to 29%. So a shared
    cause delays both workers.
  - A capture of the loopback device, with the kernel's timestamps, timed connect-zig's own
    part. It counted from each message's segment to its echo's segment, on each connection
    whose pairing held: 7 of 8 in the first stage, and each one in the others. pgbench on the
    Mac was paused for it, and a Chrome renderer of the Mac held most of one core:

    | Stage | Messages a second | p50, µs | p99, ms | p99.9, ms |
    |---|---|---|---|---|
    | 1 worker, 8 paced calls | 15,000 | 22 | 0.90 | 3.2 |
    | 2 workers, 4 paced calls each | 15,000 | 26 | 1.65 | 4.5 |
    | 1 call, 16 in flight | 37,000 | 18 | 0.46 | 1.5 |

  - In the same run the browser gave a p99 of 5.8 ms for the second stage, and 4.9 ms from send
    to echo. So most of the tail is in the browser, and the server adds a smaller one.
  - A C program in the same virtual machine timed the wake of a thread through an `eventfd`,
    every 67 µs. With a waker that spins, the wake took 47 µs at the p99. With a waker that
    sleeps between wakes, it took 20 µs at the p50, 597 µs at the p99, and 3.8 ms at the p99.9.
    connect-zig's thread sleeps between messages, and its tail on the wire has the same size.
  - The capture also changed the browser's numbers. With it, the second stage's p50 was 0.17 ms;
    without it, 1.0 ms in two runs. A process that keeps the machine's cores awake makes wakes
    fast. This likely explains the two levels of step 80's p50; no test isolated it.
  - So the open loops' tail comes from the browser's garbage collector and from the virtual
    machine's late wakes. connect-zig's own time was 18 to 26 µs a message at the p50. The
    recording gives no tail of connect-zig on a machine with no virtual machine.
  - The changelog and `tools/browser_demo/README.md` said that the open loops showed the
    browser's work on 8 calls, not a queue at the server. They now give the server's part and
    the two causes. No code changed.
- **Step 82, the throughput and the latency of Connect over WebSocket, tracked on each tag**
  (decision 62, the owner's request of 2026-12-20). Each tag times a bidirectional call over
  WebSocket against the previous tag's build, in the same job. Each push counts an echo's
  instructions.
  - `tools/websocket_bench_check.sh [--quick] [base]` builds the streaming example's server at
    the base tag and at HEAD, and loads each with `tools/websocket_bench/load`. `tools/ci.sh` runs
    it on each tag as `websocket-bench`, on x86-64 and on arm64. `tools/websocket_rounds.py` reads
    its log into the job's summary. `tools/websocket_chart.py` draws two charts: the messages a
    second, and the p50 and the p99.
  - `tools/chart_change.py` takes a base from the same job. A chart with one compares with it on
    any machine, and marks a change only when the rounds of the two builds do not overlap.
    `tools/charts_compare.py` writes those changes into the release's notes.
  - The first rate was half the closed loop's peak. The load's own runs on the Mac, an M1 Pro,
    put the server at 100% of its core from 25% of the peak, and the open loop's times were
    queue times of 0.4 to 3 ms. At 20,000 and 50,000 messages a second, the small p50 was 40 and
    44 µs. So the rate is 5% of the lower peak of round 0.
  - The first full run took 532 s, in an arm64 Linux container of OrbStack on the owner's Mac,
    against v0.13.0. The tree was `6ed347f` with the check's files. It marked nothing. The
    medians of 3 rounds:

    | Value | v0.13.0 | The tree |
    |---|---:|---:|
    | Small, messages a second | 1,269,226 | 1,267,358 |
    | Small, p50 at 62,949 a second, µs | 39.9 | 35.8 |
    | Small, p99, µs | 84.0 | 86.0 |
    | Medium, messages a second | 198,274 | 197,423 |
    | Medium, p50 at 9,927 a second, µs | 69.6 | 67.6 |
    | Medium, p99, µs | 111 | 111 |

  - The container was noisy. One round of the medium closed loop gave 118,937 messages a second,
    and the others about 198,000. The p99.9 moved from 120 µs to 5.2 ms. The medians held, and
    the rounds kept the mark off.
  - `bench-websocket` (`bench/websocket_main.zig`) counts one echo of each message on an open
    call in memory, with permessage-deflate off and on. `tools/perf_check.sh` counts it beside
    the other programs. Until `bench/instructions.txt` holds its rows, the check prints each
    count as new and passes.
  - The work found that a call counted its messages in a `u32`, which a long stream could fill,
    and a ReleaseSafe server then stopped. The owner ruled on 2026-12-20 that the counts become
    `u64`. Each message takes more than 1 ns, so a count reaches 2^64 only after 584 years.
  - A probe of the 1 KiB echo with permessage-deflate, on arm64 Linux under callgrind, found
    Zig 0.16's `memset`, one octet at a time, in 42% of its instructions. Most of that is the
    clear of the encoder's 32 KiB table of hash heads, which colibri starts again for each
    message. No program of this tree exported stdx's vector
    `memset`, as stdx's decision 41 asks. With the export, the echo fell from 147,878 to 91,260
    instructions, and its median from 12.0 µs to 7.0 µs. The small echo and the echoes with no
    deflate did not change. The owner ruled on 2026-12-21 that each program exports it, through
    a stdx of its own (decision 52 as kept that day).

- **Step 83, handlers that wait** (decision 63). A unary handler, a server stream's handler, and
  an interceptor's `on_call` wait for something of the program and go on later, on the program's
  own loop.
  - `src/connect_colibri/waiting/`: `waiting_calls.zig` holds the pool of `App.waiting` and
    `wake`, `waiting_call.zig` one call from its first step to its end, `waiting_route.zig` its
    callbacks, and `waiting_send.zig` the stream of a handler that waits. A transcoded route uses
    the same callbacks, for the rule that the head chose.
  - New public names of `connect_colibri`: `WaitingCalls`, `WaitingCallsOptions`, and
    `WaitingResponseStream`. New names of `Context`: `now_ns`, `deadline_ns`, `wait_token`,
    `fail`, `reserve`, and `copy`. New options of a route: `wait_ns_max`, `wait_storage_bytes`, and
    `Values`.
  - It takes colibri at the commit that holds `wake` (colibri decision 199), which no release
    holds yet.
  - colibri's `server.Event` gained `wake`, which stopped the build of `examples/std_io`, as `timer`
    did in step 68. Its switch names `.wake` now.
  - A call that waits takes 51 KiB of the pool in `examples/waiting`, whose messages have 256
    octets: most of it is the copy of the request's headers and query that each call keeps.
  - A call that does not wait costs 6 to 8 instructions more, 0.02% to 0.19% of a call of
    `bench-call`, from the second pointer of `Context`. `tools/perf_check.sh`'s gate is 2%.
  - The tests run over Connect, gRPC, gRPC-Web, a GET, and the rules of transcoding, and end a
    call in each way: its answer, an error, its deadline, a client that leaves, a full pool.
  - `examples/waiting` runs handlers that oruga wrote, in memory over h2 and h3. Its `check.sh`
    calls them with curl over TLS on h11 and h2.

- **Step 84, a verifier takes the program's `stdx.crypto` context** (decision 34 as amended on
  2026-12-26). `oidc.VerifierOptions.crypto` replaces `cpu_features`, because stdx 65483339 checks a
  signature through that value. The pins of colibri, stdx and Rotor move together, and the
  examples share the harness's `SecureRandom`. Check: `zig build test-oidc`, whose random source
  stops the test at a draw, and `zig build examples`.

- **Step 85, a server sends on an open stream at any time** (decision 33 as amended on 2026-12-27).
  `Context.handle` is the one new public name. A `next` that answered `.wait` runs again at the
  program's `wake`, and a stream may wait after its request ended, for a limited time.
  - The example found that `next` did not run after a message of the client. The unit tests had
    hidden it, because they report a `writable` that colibri does not. `pull_engine_test.zig` now
    runs a stream over colibri's own engine.
  - Checks: `pull_wake_test.zig` and `pull_engine_test.zig`; `FollowNotes` of `examples/waiting`, in
    memory over h2 and h3 in the three protocols; and `tools/interop_check.sh`, where `buf curl`
    holds its stream open and must read each note before it ends the stream.

- **Step 86, a server sends at any time over WebSocket** (decision 60 as amended on 2026-12-27). It
  adds no public name: `rpc.websocket` now takes a handler with `next`.
  - Checks: `websocket_wake_test.zig`, and `tools/interop_check.sh`, where
    `tools/websocket_follow_notes.py` reads the notes of `FollowNotes` over TLS. That
    client is written in Python from RFC 6455 and the Connect protocol, and shares no code with the
    server.

- **Step 87, a client reads a server stream as it arrives** (decision 18 as amended on 2026-12-28).
  `ClientCall.init_server_stream` is the one new public name.
  - The conformance client reads each server stream this way now. `examples/`, the interop client, and
    the fuzz property still read some of them whole, with `init`.
  - The pin of colibri moves to the commit of its Unix sockets (colibri decision 209). A handler reads
    the number that a program gave a connection with `ctx.call.context.connection_user_data()`.
  - Checks: `zig build test`; `tools/conformance_check.sh`, which printed 3989 passed for the server and
    11329 passed for the client, with 0 failed in each; `client_stream_test.zig`; the fuzz property of
    `client_fuzz_test.zig`, which now compares the two reads of a server stream; and `WatchNotes` of
    `examples/waiting`, whose second client reads each note before the deadline ends the stream.

### Work not done yet
- A start of the stdx DEFLATE encoder with no clear of its hash heads. It would save about
  4,800 more instructions (5%) and 1 µs (14%) of the 1 KiB echo, measured as an upper bound
  with a probe that kept stale heads. The design: a head at or below the stream's start names no
  candidate, as decision 60 of stdx does for Zstandard, and a full window moves the stream's
  octets to the front and lowers each head. It amends stdx's decision 11, which refused to skip
  the clear, so the owner ruled on 2026-12-21 to record it and not build it. A test must show
  that each stream's octets equal those of an encoder that `init` started.

- The WebSocket charts of step 82 in the README and `docs/benchmarks.md`. v0.14.0 drew them on
  the branch `charts`. In that run, the x86-64 runner's p99 lay near 40 µs or between 200 and
  430 µs, in each build, and the second server of each round was slow. Arm64's stayed near
  30 µs. The owner ruled on 2026-12-21 to show the charts after a fix. A probe on the branch
  `claude/websocket-p99-probe` looks for the cause.
- The tail of a browser's call to connect-zig on a Linux machine with no virtual machine. In
  OrbStack's virtual machine, a thread that sleeps wakes up to 3.8 ms late at the p99.9, and
  that sets the open loops' tail (step 81).
- For Connect over WebSocket (decisions 59, 60 and 61): the interop with connect-go, and a
  check of `tools/ci.sh` that runs connect-es. Step 70's page calls `Chat` from Chrome with
  connect-es's `@connectrpc/connect-web`, and no check runs it.
  Not built for a server or a client: the bound on a compressed message's octets that the owner
  ruled on 2026-12-20, which waits for colibri's `websocket` module (decision 61).
- Why the Go servers, ASP.NET Core and Envoy serve about half their EPYC peaks on the
  Neoverse-N2, while connect-zig serves about 90% (step 54).
- Why rest_over_grpc's extra system time a call, about 1 µs on the Neoverse-N2 and 0.5 to 0.9 µs
  on the EPYC 9V74, is about none on the EPYC 9V45 (step 63). On the 9V45, connect-zig's peak is
  0.99 to 1.06 times rest_over_grpc's, and 1.08 to 1.18 times on the other runners. The two
  servers' user time a call differs by 0.4 µs at most.
- The user time of a transcoded call. In the benchmark's server at colibri v0.26.6, colibri and
  Rotor run 65% to 77% of each call's user-space instructions, and connect-zig 10% to 18%.
  colibri's design §8 step 104 cut the read of an h11 head and closed. Its record names what
  remains: the engine's many small calls, whose cut changes the engine's design. No colibri step
  plans one yet.
- For HTTP transcoding (decision 57): a client; a route for a stream method's rule; a system
  parameter such as `$alt` or `$fields`, which the query refuses as an unknown field; and a
  timeout. http.proto names no header for a timeout, and
  vanguard-go reads `X-Server-Timeout`.
- For `oidc`, a faster check of each token. One check costs 120 to 450 routed unary calls, and
  the signature is almost all of it ("oidc's check measured"). The owner ruled on 2026-12-01
  that a verifier keeps no token it took, so each call's token is checked whole. Since
  step 84 a check runs the hashes and the kernels that the CPU's features choose. The table of
  "oidc's check measured" is from before that step.
- For `protovalidate`, a DFA that the compiler builds whole from a pattern the build knows,
  which the owner approved for stdx on 2026-11-22 (stdx's decision 86). A kept searcher builds
  its states at its first checks; such a DFA would hold them all in the binary. The module
  moves to it once stdx holds it.
- For `protovalidate`, a `unique` list longer than `compared_items_max` fails with
  `TooManyItems` (decision 47). A program that needs longer lists needs a set in storage it
  passes. No step holds that yet.
- For `protovalidate`, a zone's name in a `get` function of a timestamp, such as
  `America/Los_Angeles`, which needs the IANA time zone database (decision 47).
- For `protovalidate`, the tree of each CEL expression in the table. The compiler takes
  4.1 ms to read a rule's text, and 0.04 ms to read the same tree as a Zig literal. The plugin
  would run the grammar of `cel_grammar.zig` as a program and write each tree beside its
  text, and a table written by hand would keep its text alone. It changes what a generated
  file holds, and a tree that differs from its text needs a check, so the owner rules first.
- For `protovalidate`, the valid `Rules` of the validation benchmark, validated alone on x86-64,
  where protovalidate-buffa took 31.2 ns to connect-zig's 41.7 in run 242. On arm64 connect-zig
  took 38.7 ns to its 43.4. "Stored lists read inline", "A repeated key searched for after its
  result", and "The right side of `&&` and `||` unwrapped" took the count from 1,169
  instructions to 561. The last one took the most time: a load that waited for two stores, which
  no instruction count shows. Four changes moved the count by 3 instructions or none, or saved
  no time: `eval_side` inline and `eval_as` inline, which LLVM inlines already, the time copied
  only into a rule whose text names `now`, and no step for a macro inside no other macro, which
  counted 539 and timed within the spread of the tree's rounds.
- For `protovalidate`, `filter` and `map` over a map that bind each entry's value, as `all`,
  `exists`, and `exists_one` do ("A map's entry in a macro"). Their expressions still search
  the map for each key.
- For `protovalidate`, the parts of CEL that cel-spec's conformance suite tests and the module
  does not build: a message literal, an index the build does not know of a list or a map
  literal of two element types, `%s` of `format` of a map, a field's name in backquotes, which cel-go reads and the language definition does not hold, `timestamp`
  of an int, and the strings extension's functions but `format`. No rule of protovalidate's suite needs one. `tools/cel_conformance/known.txt`
  names each test.
- For `protovalidate`, cel-go's typing behind `dyn`. cel-go gives the result of a function on
  a dynamic value a type, and refuses `dyn(x).size() == 'a'`. This module marks the result as
  dynamic and compiles the expression. The differential check writes no such rule yet.
- The Lean model states the CEL syntax and proves no theorem. A proof that the model reads the
  text of each tree back as the tree would hold the grammar and the text to each other for
  every tree, where the vectors hold 600. The format checks of step 32, a URI of RFC 3986
  among them, have no model yet: one would follow the RFC's ABNF, with vectors as here.
- `examples/socket_server` serves every example's service but `validate`'s. A route table names
  one `.Values` type, and each example's service names its own for its interceptor. A service
  that takes the table's `.Values` as a parameter would let the table hold the fields of both.
