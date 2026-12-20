# connect-zig

[![CI](https://github.com/c4milo/connect-zig/actions/workflows/main.yml/badge.svg)](https://github.com/c4milo/connect-zig/actions/workflows/main.yml)
[![License: Apache-2.0](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)
[![Zig 0.16](https://img.shields.io/badge/zig-0.16.0-f7a41d.svg)](https://ziglang.org/download/#release-0.16.0)
[![Connect conformance: 3,714 of 3,714 server cases, 10,711 of 10,711 client cases](https://img.shields.io/badge/connect_conformance-passing-brightgreen.svg)](https://github.com/c4milo/connect-zig/actions/runs/44007655863)
[![Line coverage: 97.7%](https://img.shields.io/badge/line_coverage-97.7%25-brightgreen.svg)](https://github.com/c4milo/connect-zig/actions/runs/44007655863)

**[Connect RPC](https://connectrpc.com/) for Zig.** Write a `.proto` file, run `buf generate`,
and serve the same handlers to Connect, gRPC, and gRPC-Web clients, in binary protobuf or JSON.

- **Conformant.** It passes every case of [connectrpc's conformance
  suite](https://github.com/connectrpc/conformance) v1.0.8, server and client.
- **No allocator and no hidden I/O.** Every buffer is yours, and the core reads no clock.
- **Fast.** An OpenTelemetry receiver on connect-zig takes more spans a second than one on
  connect-go, connect-rust, or the OpenTelemetry Collector. See [Performance](#performance).
- **HTTP from [colibri](https://github.com/c4milo/colibri):** HTTP/1.1, HTTP/2, and HTTP/3 (h11,
  h2, and h3), in cleartext or over TLS.

## Try it

You need [Zig 0.16.0](https://ziglang.org/download/#release-0.16.0) and curl 7.82 or later. Start
the example server:

```sh
git clone https://github.com/c4milo/connect-zig && cd connect-zig
zig build run-eliza-server -- 8080
```

When it prints `listening on port 8080`, call [ELIZA](https://en.wikipedia.org/wiki/ELIZA) from a
second terminal:

```sh
curl --cacert examples/harness/tls/ca.pem --json '{"sentence":"I feel tired"}' \
  https://localhost:8080/connectrpc.eliza.v1.ElizaService/Say
```

```json
{"sentence":"You said \"I feel tired\". How does that make you feel?"}
```

With the [Buf CLI](https://buf.build/docs/cli/), `buf curl` calls it in any protocol: set
`--protocol` to `connect`, `grpc`, or `grpcweb`, and add `--http3` for h3:

```sh
buf curl --cacert examples/harness/tls/ca.pem --protocol grpc --schema examples/eliza/proto \
  -d '{"name":"Ada"}' https://localhost:8080/connectrpc.eliza.v1.ElizaService/Introduce
```

## What's inside

| Module | What it does |
| --- | --- |
| `protobuf` | The binary encoding and the proto3 JSON mapping, over generated structs. |
| `connect` | The Connect, gRPC, and gRPC-Web rules, as functions over headers and bytes. |
| `connect_colibri` | Routes for colibri's server, and calls for colibri's client. Programs import it as `rpc`. |
| `protovalidate` | Checks a message against the [protovalidate](https://github.com/bufbuild/protovalidate) rules of its schema. |
| `oidc` | Checks an OpenID Connect bearer token, with a server interceptor that requires one. |
| `protoc-gen-connect-zig` | The plugin `buf generate` runs to write your `.pb.zig` files. |

Each protocol supports the same features:

| | Connect | gRPC | gRPC-Web |
| --- | :---: | :---: | :---: |
| Server: unary, all streams | ✅ | ✅ | ✅ |
| Client: unary, all streams | ✅ | ✅ | ✅ |
| Proto and JSON codecs | ✅ | ✅ | ✅ |
| gzip, zstd, and brotli both ways | ✅ | ✅ | ✅ |
| Unary GET for `NO_SIDE_EFFECTS` | ✅ | n/a[^get] | n/a[^get] |
| Full-duplex bidirectional streams, server and client, over h2 and h3[^duplex] | ✅ | ✅ | ✅ |
| Client and bidirectional streams over WebSocket, server and client[^websocket] | ✅ | n/a | n/a |
| Interceptors, server and client | ✅ | ✅ | ✅ |
| Error details | ✅ | ✅ | ✅ |

[^get]: The Connect protocol defines Unary-Get. gRPC's HTTP/2 spec requires `:method POST`, and
    gRPC-Web keeps that request shape.
[^duplex]: Over h11 a stream is half-duplex: the whole request goes before the response is read.
[^websocket]: A browser's `fetch` sends no request stream, so the Connect protocol carries such a
    call over one WebSocket connection, which opens over h11.
    [docs/guide.md](docs/guide.md#from-a-browser-over-websocket) shows the route, and the
    client's call.

A method with a `google.api.http` rule also answers plain HTTP paths with JSON, through HTTP
transcoding, from the same handler and behind the same interceptors.
[HTTP transcoding](#http-transcoding) shows a rule and its call.

The protobuf runtime reads proto2, proto3, and editions 2023 and 2024, with every well-known type
and its JSON form. A message keeps the fields its schema does not know.

## Quick start

[examples/quickstart](examples/quickstart) holds these steps as a project, GreetService, and each
Zig block below is from it. [docs/guide.md](docs/guide.md) explains each step in full.

### 1. Add the package

```sh
zig fetch --save git+https://github.com/c4milo/connect-zig#v0.12.0
```

Then add its one module to your program in `build.zig`. It names the library, colibri, and the
type of the CPU features your program detects, each the copy connect-zig builds on:

```zig
const connect_zig = b.dependency("connect_zig", .{ .target = target, .release = optimize == .ReleaseSafe, .rotor = true });
```

```zig
module.addImport("connect_zig", connect_zig.module("connect_zig"));
```

A program that codes messages, or runs the protocol on an HTTP library of its own, passes
`.colibri = false`: the same module, without colibri, links no TLS library.
[examples/std_http](examples/std_http) serves ELIZA that way on `std.http.Server`.

### 2. Generate code

Install the plugin, and point `buf.gen.yaml` at it:

```zig
const plugin = b.addInstallArtifact(connect_zig.artifact("protoc-gen-connect-zig"), .{});
b.step("plugin", "Install connect-zig's protoc plugin to zig-out/bin").dependOn(&plugin.step);
```

```yaml
version: v2
plugins:
  - local: zig-out/bin/protoc-gen-connect-zig
    out: gen
```

Run `zig build plugin`, then `buf generate`. Each `.proto` file gives one `<file>.pb.zig` module,
which imports `connect_zig` too:

```zig
const greet = b.createModule(.{ .root_source_file = b.path("gen/greet/v1/greet.pb.zig"), .target = target, .optimize = optimize });
greet.addImport("connect_zig", connect_zig.module("connect_zig"));
```

### 3. Write a handler

The server reads each part of the library from the one module:

```zig
const connect_zig = @import("connect_zig");
const CpuFeatures = connect_zig.CpuFeatures;
const connect = connect_zig.connect;
const rpc = connect_zig.connect_colibri;
```

A handler fills the response and returns `null`, or returns the error the client reads:

```zig
/// Greet answers a name with a greeting. The handler of each method has the method's name.
pub fn greet(app: *App, _: *rpc.Context, request: *const rpc.Request(greet_v1.GreetRequest), response: *rpc.Response(greet_v1.GreetResponse)) ?connect.RpcError {
    if (request.message.name.len == 0) return .{ .code = .invalid_argument, .message = "name someone" };
    response.message.greeting = std.fmt.bufPrint(&app.text, "Hello, {s}", .{request.message.name}) catch {
        return .{ .code = .resource_exhausted, .message = "name too long" };
    };
    return null;
}
```

Streams take a `RequestStream` or a `ResponseStream` in place of the request or the response.

### 4. Route it and serve it

The routes share one context, your `App`. It holds your program's state, and a field for the CPU
features:

```zig
/// The CPU features the routes read and write each message with, stdx's type. The program
/// detects them once, as it starts.
cpu_features: CpuFeatures,
```

```zig
// The program detects the CPU's features once, as it starts.
state.app = .{ .cpu_features = .detect() };
```

A generated service's `Routes` lists each method as a route of colibri's `server.Router`, for every
protocol and codec. `Service` is `greet_v1.GreetService`, and each size is a constant of the
program:

```zig
const route_options: rpc.RouteOptions = .{ .message_bytes = constants.message_bytes };

const Router = server.Router(App, .{
    .error_handler = on_error,
    .routes = Service.Routes(rpc, App, @This(), route_options).routes,
}, .{ .requests = constants.requests, .request_body_bytes = constants.body_bytes, .response_buffer_bytes = constants.response_bytes, .request_header_bytes = 0 });
```

`colibri.Server` serves the router: h11, h2, and h3 with a certificate, and h11 and h2 in cleartext
without one.

### 5. Call it

colibri's HTTP client sends each request, and `connect.Client` builds it. Make the client once:

```zig
state.client = .{ .cpu_features = .detect() };
```

A call is a `connect_colibri.ClientCall(method, .{})`:

```zig
const GreetCall = rpc.ClientCall(Service.greet, .{});
```

Its `init` takes the client, a context, the call's options, the request messages, and the buffers
of your program. The options' `.protocol` picks Connect, gRPC, or gRPC-Web:

```zig
try self.call.init(shared, {}, options, &.{.{ .name = name }}, &buffers);
```

`running` is colibri's HTTP client, `colibri.Client(.{}, .private)`. It sends a call in Connect
and a call in gRPC:

```zig
try state.greet_connect.init(&state.client, &.{});
try state.greet_grpc.init(&state.client, &.{ .protocol = .grpc });
_ = try running.request(&state.greet_connect.call.request, &state.greet_connect.call.response);
_ = try running.request(&state.greet_grpc.call.request, &state.greet_grpc.call.response);
try running.run();
```

Once the HTTP client reports a call finished, the call reads its answer into storage of your
program:

```zig
var response = greet.call.read(state.reading.storage());
const answer = try response.next(greet_v1.GreetResponse) orelse return error.CallWrong;
```

[examples/](examples) holds fifteen projects to copy.

## HTTP transcoding

connect-zig serves HTTP transcoding, which the comments of
[google/api/http.proto](docs/specs/google/api/http.proto) call gRPC transcoding. A method with a
`google.api.http` rule also answers plain HTTP with JSON. The schema states the rule, as in
[examples/transcoding](examples/transcoding):

```proto
rpc GetBook(GetBookRequest) returns (Book) {
  option (google.api.http) = {
    get: "/v1/{name=shelves/*/books/*}"
    additional_bindings {get: "/v1/books/{name=**}"}
  };
}
```

The plugin writes the rule on the method, and the generated `Routes` lists a route for it. Your
program does not change. One handler answers Connect, gRPC, gRPC-Web, and transcoded calls,
behind the same interceptors. Start the example with `zig build serve`, and call it from its folder:

```sh
curl --cacert ../harness/tls/ca.pem https://127.0.0.1:8443/v1/shelves/1/books/dune
```

The path fills the field `name`, and the answer is the message in JSON:

```json
{"name":"shelves/1/books/dune","title":"Dune","author":"Frank Herbert","pages":412,"genre":"GENRE_FICTION"}
```

- The query fills each field that the path does not name. `body` reads the message, or one
  field of it, from the JSON body. `response_body` names the one field that the answer holds.
- An error is a `google.rpc.Status` in JSON, under the HTTP status of its code.
- HTTP transcoding serves unary methods, over h11, h2, and h3.

[The guide](docs/guide.md#8-http-transcoding) describes each part of a rule. Two checks hold the
routes to other implementations: [vanguard-go](https://github.com/connectrpc/vanguard-go) answers
the same requests, and Google's generated REST client calls the routes
([tools/transcoding_showcase](tools/transcoding_showcase)).
[docs/transcoding.md](docs/transcoding.md) lists each form that a rule can take, with its tests.

A benchmark loads the routes beside five other transcoders, each on one core, over HTTP/1.1 in
cleartext ([docs/benchmarks.md](docs/benchmarks.md#http-transcoding)):

![Bars of the peak calls a second of connect-zig, vanguard-go, grpc-gateway, ASP.NET Core, Envoy, and rest_over_grpc, each on one core, for three transcoded calls, on arm64](https://raw.githubusercontent.com/c4milo/connect-zig/charts/transcoding-vs-others-arm64.svg)

## Encode and decode messages

A `protobuf.Decoder` and a `protobuf.Encoder` each hold one call, for the binary encoding and for
proto3 JSON. You write every option at the call, and the compiler refuses one that is missing or
unknown ([decision 53](docs/decisions.md)). From
[examples/protobuf_messages](examples/protobuf_messages):

```zig
const decoder: proto.Decoder = .init(.detect());
const encoder: proto.Encoder = .init(decoder.cpu_features);
```

```zig
// Binary: `encode` writes into the program's buffer and returns the bytes it wrote.
const bytes = try encoder.encode(kitchen.Tree, &tree, &state.binary, .{ .format = .binary });
// A decode with `.storage` reads the elements of each repeated field into it once, for a program
// that reads every field. With `.storage = null` they stay in `bytes`, and each read parses them
// again.
const decoded = try decoder.decode(kitchen.Tree, bytes, .{ .format = .binary, .storage = &state.storage, .storage_usage = null });
```

```zig
// JSON: field names in lowerCamelCase, 64-bit integers as strings, a Timestamp as RFC 3339.
const json = try encoder.encode(kitchen.Tree, &decoded, &state.text, .{ .format = .json, .any_types = &.{} });
std.debug.print("json: {s}\n", .{json});
// A JSON read writes the binary form into `from_json`, and the strings then point into it.
const read = try decoder.decode(kitchen.Tree, json, .{
    .format = .json,
    .json = .{ .binary = &state.from_json, .tokens = &state.tokens },
    .storage = null,
    .storage_usage = null,
    .any_types = &.{},
});
```

- `.format`: `.binary` or `.json`.
- `.storage`: `null`, or a buffer that each repeated field's elements are read into once, for a
  program that reads every field. With `null`, a list stays in the input, and each read of it
  parses it again.
- `.storage_usage`: `null`, or a `protobuf.StorageUsage` that the decode fills: the octets it took
  of `.storage`, and whether a list found no room.
- `.json`, for a JSON decode: the buffer the text's binary encoding goes into, and room for one
  token.
- `.any_types`, for JSON: the types an `Any` may name besides the well-known types.

A decode copies no string. Strings and bytes point into the input, or into `.json.binary`, which
must outlive the message.

## Validate requests

The `protovalidate` module checks each request against its schema's
[protovalidate](https://github.com/bufbuild/protovalidate) rules:

1. Add rules to your schema:

   ```proto
   import "buf/validate/validate.proto";

   message User {
     string email = 1 [(buf.validate.field).string.email = true];
     int32 age = 2 [(buf.validate.field).int32 = {gte: 18, lt: 150}];
   }
   ```

2. Add the interceptor, which reads your `App`'s `cpu_features`. From
   [examples/validate](examples/validate):

   ```zig
   /// The interceptor's sizes: room for about 16 violations of a message.
   const validation: protovalidate.InterceptorOptions = .{};

   /// What each call keeps for itself (decision 35): what the error of a refused message points
   /// to, until the reply is written. `protovalidate.Interceptor` reads it by this name.
   pub const Values = struct {
       protovalidate: protovalidate.InterceptorRoom(connect, validation) = .{},
   };

   /// Checks each request message of the service. It takes the `connect` module the program builds
   /// with, since `protovalidate` imports none.
   const Validate = protovalidate.Interceptor(connect, Values, validation);

   /// The route options of each method: room for a message and a JSON token of the longest text,
   /// and `Validate` around the handler.
   pub const route_options: rpc.RouteOptions = .{
       .message_bytes = constants.message_len_max,
       .token_bytes = constants.message_len_max,
       .interceptors = &.{Validate},
   };
   ```

A message that breaks a rule gets `invalid_argument`, with each violation in an error detail. The
rules compile with your program, CEL included, and nothing interprets them at run time.
[docs/protovalidate.md](docs/protovalidate.md) has the details.

## Require a bearer token

The `oidc` module checks an OpenID Connect JWT signed with RS256, ES256, or EdDSA. Your program
passes the provider's keys and the time. One interceptor requires a token on every method but
those you exclude. From [examples/oidc](examples/oidc), which excludes its method Status:

```zig
const Auth = oidc.Interceptor(Values, .{ .exclude = &.{AccountService.status.path()} });
```

[docs/guide.md](docs/guide.md) shows the rest.

## Performance

The benchmark loads an OpenTelemetry (OTLP) receiver on one core, over TLS and h2, with a gateway
core's traffic for 33,000 servers. Each bar is the highest rate held with p99 under 100 ms, the
median of three rounds. The row beside a bar is that server's latency distribution at the highest
rate that every server held:

![Bars of the spans a second one core holds with p99 under 100 ms over TLS, the median of three rounds with their range, and each server's latency distribution at the highest rate that every server held, on arm64, for connect-zig, connect-go, connect-rust, the OpenTelemetry Collector, and Vector](https://raw.githubusercontent.com/c4milo/connect-zig/charts/fullstack-arm64.svg)

CI runs the benchmarks on each tag and attaches the charts to the tag's
[release](https://github.com/c4milo/connect-zig/releases). Each chart names its run, and the version and the commit it measured.
[docs/benchmarks.md](docs/benchmarks.md) holds every chart and the method: the codec, a routed
call, validation, HTTP transcoding, and the receivers with protovalidate and with compression.

## How it is tested

- [connectrpc's conformance suite](https://github.com/connectrpc/conformance): all 3,714 server
  cases over h11 and h2, and all 10,711 client cases over h11, h2, and h3.
- [Google's protobuf conformance suite](https://github.com/protocolbuffers/protobuf/tree/main/conformance):
  5,707 cases pass, and a list names the 35 that fail, with reasons.
- [protovalidate's conformance suite](https://github.com/bufbuild/protovalidate/blob/main/docs/conformance.md):
  all 2,872 cases.
- Interop with clients and servers in Go, TypeScript, Python, and Rust, in every protocol.
- HTTP transcoding against [vanguard-go](https://github.com/connectrpc/vanguard-go), connectrpc's
  transcoder: 73 requests to one service on both. 61 get the same status and the same JSON, and a
  list gives the reason for each of the other 12.
- HTTP transcoding with Google's generated Go client, against the `Compliance` service of
  [gapic-showcase](https://github.com/googleapis/gapic-showcase): the 53 calls of Google's
  compliance suite over h11, h2, and h3. 51 pass, and a list gives the reason for the other 2.
- Fuzz properties at each parser of network input: the binary and JSON codecs, the code the
  plugin generates, the three protocols' headers, envelopes, and bodies, bearer tokens, CEL's
  conversions, and protovalidate's rules on a decoded message. Each holds a parser to a reference
  written from its rule, or what a writer writes to what a reader reads. CI fuzzes each one on
  every push, and for longer on each tag.
- Mutation tests: each check was broken on purpose, and a test failed each time.

[docs/testing.md](docs/testing.md) lists every check and how to run it.

## Known limits

- A function handler writes its whole stream in one call; a long stream needs a type handler.
- The library does not report a missing `required` field.
- HTTP transcoding serves unary methods alone, and connect-zig has no client for it. A path with
  `%2F` in a segment matches no route.
- A server stream cannot yet wait for your program's own events once its request has ended
  ([colibri issue 130](https://github.com/c4milo/colibri/issues/130)).

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) and [SECURITY.md](SECURITY.md).
[docs/design.md](docs/design.md) describes the design, [docs/decisions.md](docs/decisions.md) each
choice, and [CHANGELOG.md](CHANGELOG.md) each release.

## License

connect-zig is licensed under the [Apache License 2.0](LICENSE).
