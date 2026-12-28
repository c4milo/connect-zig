# Using connect-zig

This guide takes a service from a `.proto` file to a server and a client. [examples/quickstart](../examples/quickstart)
holds the same steps as a project you can copy, and `tools/package_check.sh` builds it against a
fetched copy of connect-zig on each push.

## 1. Add the package

```sh
zig fetch --save git+https://github.com/c4milo/connect-zig#v0.15.0
```

Then add its one module, `connect_zig`, to your program in `build.zig` ([decision 52](decisions.md)).
Each Zig block of this guide is from a project of [examples/](../examples), most from the
quickstart:

```zig
const connect_zig = b.dependency("connect_zig", .{ .target = target, .release = optimize == .ReleaseSafe, .rotor = true });
```

```zig
module.addImport("connect_zig", connect_zig.module("connect_zig"));
```

The module names each part of the library, colibri, and the type of the CPU features your program
detects, each the copy connect-zig builds on. Your program reaches them as fields: `@import("connect_zig").connect`.

| Name | What it is |
| --- | --- |
| `protobuf` | The binary encoding and the proto3 JSON mapping, over generated structs |
| `connect` | The Connect, gRPC, and gRPC-Web rules, as functions over headers and bytes |
| `protovalidate` | The check of a message against the rules of its schema |
| `CpuFeatures` | stdx's type of the CPU features your program detects and states |
| `connect_colibri` | Routes for colibri's server, and calls for colibri's client |
| `oidc` | The check of an OpenID Connect bearer token, on a host target |
| `colibri` | colibri, whose `server`, `client`, `http` and `tls` `connect_colibri` is built on |
| `buf_validate_validate`, `google_protobuf_descriptor` | The generated code of validate.proto and descriptor.proto |

Do not add colibri to your own `build.zig.zon`: a second copy fails the build with a file in two
modules ([decision 39](decisions.md)). A program that calls a server over TLS adds stdx, for the
context of section 5, at the commit and hash connect-zig's `build.zig.zon` pins, and asks it for
`.target`, `.release` and `.crypto = true`. Zig then builds one stdx for both
([decision 34](decisions.md)). `.rotor = true` builds `colibri.Server`
and `colibri.Client` on [Rotor](https://github.com/c4milo/rotor), colibri's event loop. Without
it, your program drives colibri's engine and pool on its own loop ([decision 32](decisions.md)).

connect-zig probes no CPU. Your program detects its CPU's features once, as it starts, with
`CpuFeatures.detect()`, and states them in a field of its routes' context.

A program that codes messages, checks them, or runs the protocol on an HTTP library of its own
passes `.colibri = false`. Its module then holds no `connect_colibri`, `oidc` or colibri module,
and the program links no chapulin. [examples/std_http](../examples/std_http) serves ELIZA so on
`std.http.Server`, and [examples/protobuf_messages](../examples/protobuf_messages) codes messages
with no RPC.

A program that takes `connect_zig` with colibri links
[chapulin](https://github.com/c4milo/chapulin), the TLS library under colibri, through stdx's
`crypto` module. A failed chapulin assertion panics with its condition and its source line. A
program that reports it its own way declares `pub fn chapulinAssertFail(condition: [*:0]const u8,
file: [*:0]const u8, line: c_int) noreturn` in its root file, and chapulin calls it. Do not export
`ch_assert_fail` yourself: chapulin defines it, and a second definition fails the link. A program
that names stdx beside connect-zig asks it for `.target`, `.release` and `.crypto = true`, as
connect-zig and colibri do, so the program builds one stdx ([decision 34](decisions.md)).

On Linux, Zig 0.16's `memset` stores one octet at a time, and it serves every `memset` of your
program, such as each clear of a buffer whose length is known only at run time. stdx gives a
vector `memset`, which your program exports from its root file. connect-zig cannot export it for
you: a library that exports `memset` collides with its program's
([decision 52](decisions.md)). Add stdx at the commit and hash connect-zig's `build.zig.zon`
pins, and ask it for connect-zig's options: `.crypto = true`, or `.crypto = false` with
`.colibri = false`. [examples/streaming](../examples/streaming) does so:

```zig
const stdx = b.dependency("stdx", .{ .target = target, .release = release, .crypto = true });
```

```zig
exe.root_module.addImport("stdx", stdx.module("stdx"));
```

```zig
const platform = @import("stdx").platform;

comptime {
    // Zig 0.16's memset stores one octet at a time on Linux, so the program exports stdx's
    // vector memset in its place (stdx's decision 41 as amended).
    if (platform.memset_applies) @export(&platform.memset, .{ .name = "memset" });
}
```

`memset_applies` holds on Linux under Zig 0.16 alone, so the export does nothing on macOS. In
`bench-websocket`, connect-zig's in-memory WebSocket benchmark, on arm64 Linux, it cut a 1 KiB
echo with permessage-deflate from 12.0 µs to 7.0 µs.

## 2. Generate code

Install the plugin from your `build.zig` in a step of its own, since your program imports the
code it writes:

```zig
const plugin = b.addInstallArtifact(connect_zig.artifact("protoc-gen-connect-zig"), .{});
b.step("plugin", "Install connect-zig's protoc plugin to zig-out/bin").dependOn(&plugin.step);
```

Then point `buf.gen.yaml` at it:

```yaml
version: v2
plugins:
  - local: zig-out/bin/protoc-gen-connect-zig
    out: gen
```

Run `zig build plugin`, then `buf generate`, then `zig build`. Each `.proto` file gives one
`<file>.pb.zig`. A message becomes a struct with a `FieldNumber` enum, an enum a non-exhaustive
`enum(i32)`, and each RPC a `connect.Method`. Give your program each
generated file as a module, with the modules its header names: `connect_zig`, and the modules of
the files it imports.

```zig
const greet = b.createModule(.{ .root_source_file = b.path("gen/greet/v1/greet.pb.zig"), .target = target, .optimize = optimize });
greet.addImport("connect_zig", connect_zig.module("connect_zig"));
```

```zig
module.addImport("greet_v1", greet);
```

> [!TIP]
> A generated file imports other generated files by module name. The module of
> `kitchen/v1/shared.proto` is `kitchen_v1_shared`.

## 3. Write a handler

Your program reads each part of the library from the module:

```zig
const connect_zig = @import("connect_zig");
const CpuFeatures = connect_zig.CpuFeatures;
const connect = connect_zig.connect;
const rpc = connect_zig.connect_colibri;
```

A handler takes the call's context, its request, and its response, as connect-go splits them. It
fills its response and returns `null`, or returns the error the client reads:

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

- `ctx` is the call: `path()`, `protocol()`, `codec()`, `timeout_ns()`, the counts `received()`
  and `sent()`, and `values(T)`, your own values for this call.
- `request` holds the message, and `header(name)`, `headers()`, and `query()`.
- `response` holds the message to fill, and `add_header` and `add_trailer`.

Each stream type takes the request and the response that fit it:

| Stream type | Handler takes |
| --- | --- |
| Unary | `*const Request(Req)`, `*Response(Res)` |
| Server stream | `*const Request(Req)`, `*ResponseStream(Res)`, which sends each message |
| Client stream | `*RequestStream(Req)`, which reads each message, `*Response(Res)` |
| Bidirectional | `*RequestStream(Req)`, `*ResponseStream(Res)` |

A function handler takes a client stream whole. To answer each message as it arrives, write the
handler as a type with `on_message` and `on_end`: over h2 the stream is then full-duplex.

An interceptor is a type that a route lists in its options. Its `on_call(app, ctx, request,
response)` runs before the handler and may refuse the call, and `on_finish(app, ctx, response,
failure)` sees the outcome. Its request and response, `rpc.AnyRequest` and `rpc.AnyResponse`,
hold the headers, the query, and the trailers, with no message. The interceptor of
[examples/errors](../examples/errors) writes the counts of messages each call read and wrote as
trailers, from its `on_finish`. A type handler's call runs across callbacks, so its request can
end first: the client goes away, or one of colibri's timeouts ends it. `on_finish` still runs
once then, when `on_call` ran: with `deadline_exceeded` for a timeout of colibri, with `internal`
when colibri's error handler answered an error of the route, and with `canceled` otherwise.
Nothing goes to the client, so the outcome it returns and the trailers it adds are dropped.

`on_call` may also cap the time that a stream runs: `ctx.end_after(span_ns, failure)` ends the
call `span_ns` nanoseconds after the event that `on_call` runs in, with `failure`, unless it
ended first. The route takes no clock, so the interceptor computes the span from yours. The
stream's end carries `failure`: Connect's end-of-stream message, gRPC's trailers, or the `S`
message over WebSocket. A unary call and a function handler's call end in the callback of
their `on_call`, so the cap changes nothing for them. Of two caps the shorter stands.

```zig
/// Writes the counts of messages the call read and wrote as trailers. The trailers go out as
/// soon as `on_finish` returns, so one storage serves every call.
fn count_finish(storage: *Storage, ctx: *rpc.Context, response: *rpc.AnyResponse, failure: ?connect.RpcError) ?connect.RpcError {
    // A u64 has at most `count_len_max` digits, so each count fits.
    const received = std.fmt.bufPrint(&storage.received_digits, "{d}", .{ctx.received()}) catch unreachable;
    const sent = std.fmt.bufPrint(&storage.sent_digits, "{d}", .{ctx.sent()}) catch unreachable;
    response.add_trailer(received_trailer, received) catch {};
    response.add_trailer(sent_trailer, sent) catch {};
    return failure;
}
```

### A handler that waits

A handler may wait for something of your program, such as a row of a database, while the same
event loop serves other calls ([decision 63](decisions.md)). It then returns `!void`, and marks
each wait. From [examples/waiting](../examples/waiting):

```zig
pub fn wait_for_note(app: *App, ctx: *rpc.Context, request: *const rpc.Request(waiting.WaitForNoteRequest), response: *rpc.Response(waiting.WaitForNoteResponse)) !void {
    if (request.message.after_id < 0) return ctx.fail(.{ .code = .invalid_argument, .message = "after_id is negative" });
    app.readers += 1;
    defer app.readers -= 1;
    const note = try await(board.NextNote{ .app = app, .token = ctx.wait_token(), .after_id = request.message.after_id });
    response.message = .{ .note = .{ .id = note.id, .text = try ctx.copy(note.text()) } };
}
```

1. The generator [oruga](https://github.com/c4milo/oruga) turns the file into state machines
   while your program builds. Your `build.zig` calls it for each file with such handlers, as the
   example's does. You can also write the state machine by hand.
2. Your `App` holds the calls that wait, in a field `waiting`:
   `rpc.WaitingCalls(.{ .calls = 8, .call_bytes = 52 * 1024 })`. When `call_bytes` is too small,
   the build stops and names the count.
3. What a handler waits for is a struct with `WaitResult`, `wait_poll`, and `wait_stop`. It keeps
   `ctx.wait_token()`. When the answer is there, your loop calls
   `app.waiting.wake(app, server, token, now_ns)`, where `server` is your `colibri.Server`.

- **Deadline.** A unary call ends after 60 s and a stream after 1 hour, or after the route's
  `wait_ns_max`. A client's shorter timeout stands. The client reads `deadline_exceeded` at once.
- **Cleanup.** At the deadline, or when the client leaves, the wait ends with `error.Stopped`. Each
  `defer` and `errdefer` then runs, and may wait too, as a rollback does.
- **Errors.** Return `ctx.fail(.{ .code = .not_found })` for an error that the client reads. Each
  other error reaches it as `internal`, with no name.
- **Replies.** The route writes the reply after the handler ended, so a string of a row or of a
  local goes through `ctx.copy`, and a list through `ctx.reserve(T, count)`. The route's
  `wait_storage_bytes` bounds both.
- **Streams.** A server stream takes an `*rpc.WaitingResponseStream(Res)`, and waits for each
  `stream.send(&message)`. A client that reads slowly holds the handler back.
- **Values.** Set the route option `Values` to the route table's `.Values`, and `ctx.values` works
  in a call that waits.
- **Interceptors.** `on_call` may wait too, as for a session in a database.

A handler of a client stream or a bidirectional stream, a type handler, and a call over WebSocket
do not use `await`. A type handler with `next` waits as the next section shows.

### Send on an open stream at any time

A server can send on a stream while its client sends nothing, such as when a row changes. Write the
handler as a type with `next`, which gives one message at a time ([decision 33](decisions.md)):

- `State` holds the fields of one call.
- A bidirectional stream declares `on_message` and `on_end`, which run for each message of the client
  and at the end of its request. A server stream declares `on_request`, which takes its one request.
- `next` gives the stream's next message.

This `next` is from [examples/waiting](../examples/waiting), where `board.follow` keeps the handle:

```zig
pub fn next(app: *App, ctx: *rpc.Context, state: *State, response: *rpc.Response(waiting.FollowNotesResponse)) rpc.Next {
    if (state.is_input_ended) return .end;
    const after_id = state.after_id orelse return .wait;
    state.note = app.board.after(after_id) orelse {
        app.board.follow(ctx.handle());
        return .wait;
    };
    state.after_id = state.note.id;
    response.message = .{ .note = .{ .id = state.note.id, .text = state.note.text() } };
    return .message;
}
```

1. Answer `.message` when the response holds a message, `.wait` when there is none yet, `.end` to end
   the stream with success, and `.failure` for an error.
2. Before you answer `.wait`, keep `ctx.handle()` in your program.
3. When there is something to send, call `wake(handle)` of your `colibri.Server`, on the server's
   thread. Another call's handler may do so. The route then calls `next` again, once even after
   several wakes. `wake` returns false when the call has ended.

The route of a bidirectional stream also calls `next` when the call starts, before the client's
first message, and after each message of the client. So a `next` that needs that message answers
`.wait` until `on_message` has run.

- **Time limit.** Once the request has ended, the stream ends with `deadline_exceeded` 1 hour after its
  first `.wait`. The route's `wait_ns_max` replaces the hour. A client's timeout that ends sooner
  stands, and so does an interceptor's `end_after`. While the client can still send, only `end_after`
  applies.
- **Idle client.** While the request is open, colibri ends it after about 20 s when the client sends
  less than 1,024 octets a second, and after 300 s in any case. To turn both limits off, set
  `.timeouts = .{ .body_rate_min = null, .body_ns = null }` in your server's `engine` configuration.
  Over h3, a connection with no packets also closes after 30 s, unless the client sends PING frames
  or you raise `idle_timeout_ms`.
- **WebSocket.** The handler of a bidirectional stream also works with `rpc.websocket`, with no change.
  The route does not call `next` before the client's metadata message arrives. The call ends at the
  `deadline_ns` of [`rpc.WebSocket`](#from-a-browser-over-websocket), 1 hour by default, or at the
  client's timeout or an interceptor's `end_after` when that is sooner. `wait_ns_max` and the two
  limits of an idle client above do not apply. When no byte arrives from the client for `idle_ns`, 90
  seconds by default, and no frame that waited for space leaves, the route cancels the call. The
  answer to a Ping counts. While a message waits because the client reads slowly, the server reads
  nothing from that client. So a `next` that always has a message can delay the client's messages,
  and the end of its stream, until the call ends.

## 4. Route it

The routes share one context, your `App`. It holds your program's state, and the CPU features
your program detected: each route reads and writes its messages with them. An `App` with no
field `cpu_features` stops the build. ELIZA's `App` holds the CPU features and its service's
storage:

```zig
/// What the routes read: ELIZA's storage.
pub const App = struct {
    /// The CPU features the routes read and write each message with, stdx's type. The program
    /// detects them once, as it starts.
    cpu_features: CpuFeatures,
    eliza: service.Storage = .{},
};
```

Each generated service has a `Routes` function. It lists every method as a route of colibri's
`server.Router`, with the handler of the same name. A unary method with no side effects is a GET
too, and a method with no handler fails to compile. One route answers every protocol and codec.
`message_bytes` is the longest message a method reads or writes:

```zig
const route_options: rpc.RouteOptions = .{ .message_bytes = constants.message_bytes };

const Router = server.Router(App, .{
    .error_handler = on_error,
    .routes = Service.Routes(rpc, App, @This(), route_options).routes,
}, .{ .requests = constants.requests, .request_body_bytes = constants.body_bytes, .response_buffer_bytes = constants.response_bytes, .request_header_bytes = 0 });
```

The router holds the memory of each call it answers at once, and gives no size a default:

- `request_body_bytes` holds a request body, which the route reads in place at its end. A longer
  body gets 413.
- `response_buffer_bytes` holds a reply with its headers. A longer reply gets 500.
- `request_header_bytes` is 0, since each route reads its header at the head.

Set the first two above the routes' `message_bytes`. Each call also holds storage of 4 times
`message_bytes`, into which a binary request's repeated fields are read once ([decision 37](decisions.md)).
A decoded message takes more space than its octets. A request whose lists do not fit is still
answered, but each read of such a list parses it again: give your context a field
`messages_past_storage: u64` to count them, and raise the route's `storage_bytes` when it grows.
Each call also holds two buffers of `message_bytes` for its reply. A method whose replies are
short sets `reply_bytes` to the longest it writes, and each call then holds that instead.
`rpc.Refusals` answers 405 with an Allow header to a method Connect does not serve, such as
DELETE, as connect-go does. ELIZA's table adds the generated WebSocket routes and its refusals
after the service's routes:

```zig
/// ELIZA's routes, over HTTP and over WebSocket. A method Connect does not serve gets 405, on
/// every path of the table.
pub const Router = server.Router(App, .{
    .error_handler = on_error,
    .routes = service.Service(App).routes ++ service.Service(App).websocket_routes ++ rpc.Refusals(App, eliza.ElizaService.say).routes,
}, .{ .requests = constants.requests, .response_buffer_bytes = constants.response_bytes, .request_body_bytes = constants.body_bytes, .request_header_bytes = 0 });
```

To give methods options of their own, list each route by hand with
`rpc.post(App, Service.say, say, options)` and `rpc.get`.

`colibri.Server` serves the router on Rotor. A program declares what it holds:

```zig
const Server = colibri.Server(.{ .tcp_connections = constants.tcp_connections, .quic_connections = constants.quic_connections });

/// All the program holds, which `main` allocates once before the first call (decision 42).
const State = struct {
    http_server: Server,
    router: Router,
    app: App,
    chain_pem: [constants.pem_len_max]u8,
    key_pem: [constants.pem_len_max]u8,
    /// The TLS session of each TCP connection: about 132 KB each (colibri decisions 167 and 176).
    tls_buffer: [server.Config.tls_buffer_len(constants.tcp_connections)]u8,
};
```

It allocates the `State` once, at the start, and starts the router and the `App`:

```zig
// Not `create`, which fills all of State with the undefined pattern and so makes
// each of its pages resident at the start (decision 48).
const state_memory = init.arena.allocator().rawAlloc(@sizeOf(State), .of(State), @returnAddress()) orelse
    return error.OutOfMemory;
const state: *State = @ptrCast(@alignCast(state_memory));
state.router.init();
// The program detects the CPU's features once, as it starts.
state.app = .{ .cpu_features = .detect() };
```

It makes one `stdx.crypto` context of those features and the system's entropy, which each TLS session
draws its secrets from. `SecureRandom` wraps `io.randomSecure`, in
[examples/quickstart](../examples/quickstart/src/secure_random.zig):

```zig
var secure: SecureRandom = .{ .io = init.io };
_ = stdx.platform.set_data_independent_timing(state.app.cpu_features, true);
const crypto = stdx.crypto.init(state.app.cpu_features, secure.random());
```

Then it reads its certificate chain and key into `chain_pem` and `key_pem`, and serves:

```zig
// The Unix time when the server starts, which its TLS session tickets carry.
const unix_seconds: u64 = @intCast(@max(std.Io.Clock.real.now(init.io).toSeconds(), 0));
try state.http_server.init(&.{
    .port = port,
    .identity = .{ .chain = chain, .key = key },
    .crypto = crypto,
    .unix_seconds = unix_seconds,
    .engine = .{ .tls_buffer = &state.tls_buffer, .cpu_features = state.app.cpu_features },
}, &state.router, &state.app);
defer state.http_server.deinit();
std.debug.print("listening on port {d}\n", .{state.http_server.port()});
try state.http_server.run();
```

Take the `State` from `rawAlloc`, not from `create`. In Debug and ReleaseSafe, `create` writes
the undefined pattern over all of it, so each of its pages is in memory before the first
connection: 318 MiB of the OTLP sink's 331 MB. With `rawAlloc`, a page takes memory only when
the program first writes it, and the sink starts in 6 MiB ([decision 48](decisions.md)).

`init` starts the router where it lies. `state.router = .{}` would copy the router's whole
default value, which the program's image then holds: in the OTLP sink of the benchmarks, 155 MB.

It serves h11 and h2 over TLS on a TCP socket, and h3 on the UDP socket of the same port.
`chain` and `key` are your certificate chain and its key, as PEM text. The server makes its TLS
sessions' `stdx.crypto` context of the engine's CPU features and the system's entropy; `.crypto`
gives it one of your own (colibri decision 175). `tls_buffer` holds the TLS session of each TCP
connection over TLS, about 132 KB each, for as many connections as it serves at once. With no `identity`, it serves
h11 and h2 in cleartext and no h3, and needs no `tls_buffer`.

`.engine` states the CPU features a second time, and has no default for them: colibri's engine
codes HTTP content codings with them, as your routes code each message with the `App`'s. Give
both the one value your program detected.

## 5. Call it

Two clients make a call. colibri's `client.ConnectionPool` is the HTTP client: it opens each
connection and sends each request. `connect.Client` is Connect's part, which your calls share.
It opens no connection. It holds the CPU features your program detected, and the codecs it
placed in `.encoders` and `.decoders`, none by default, and it builds each request for the
pool. Make it once, as the program starts. A program that serves too gives it the features of
its `App`:

```zig
state.client = .{ .cpu_features = state.app.cpu_features };
```

A client call is a `connect_colibri.ClientCall(method, .{})`:

```zig
const GreetCall = rpc.ClientCall(Service.greet, .{});
```

Its `init` takes the client first, then a context, the call's options, the request messages, and
the buffers of your program. It writes a request for colibri's `client.ConnectionPool`:

```zig
try self.call.init(shared, {}, options, &.{.{ .name = name }}, &buffers);
```

The options' `.protocol` picks Connect (the default), gRPC, or gRPC-Web, and the rest of the call
stays the same. On Rotor, `colibri.Client(.{})` holds the pool. The quickstart's
`running` is one, and it sends a call in Connect and a call in gRPC:

```zig
try state.greet_connect.init(&state.client, &.{});
try state.greet_grpc.init(&state.client, &.{ .protocol = .grpc });
_ = try running.request(&state.greet_connect.call.request, &state.greet_connect.call.response);
_ = try running.request(&state.greet_grpc.call.request, &state.greet_grpc.call.response);
try running.run();
```

Once the pool reports a call finished, the call reads the response the pool filled in. A failed
call holds its error in `response.failure`:

```zig
var response = greet.call.read(state.reading.storage());
const answer = try response.next(greet_v1.GreetResponse) orelse return error.CallWrong;
if (response.failure != null) return error.CallWrong;
```
 Over TLS, the pool's configuration
names what it trusts, and holds the program's one `stdx.crypto` context: the CPU features it
detected, and a source of secure randomness, which each TLS session draws its secrets from
(colibri decision 175). [examples/quickstart](../examples/quickstart) makes its source of
`io.randomSecure`, and trusts the CA of a PEM file:

```zig
// One `stdx.crypto` context of the features the program detected and the system's entropy,
// which each TLS value holds (colibri decision 175). On arm64 the thread sets PSTATE.DIT where
// the core has FEAT_DIT, and stdx then states its timing; on x86-64 stdx states it for every
// core. Under that statement the sessions may run AES-GCM.
var secure: SecureRandom = .{ .io = init.io };
_ = stdx.platform.set_data_independent_timing(state.client.cpu_features, true);
const crypto = stdx.crypto.init(state.client.cpu_features, secure.random());
const ca = try std.Io.Dir.cwd().readFile(init.io, ca_path, &state.ca_pem);
// The client judges the server's chain at this instant (RFC 5280 §4.1.2.5).
const unix_seconds: u64 = @intCast(@max(std.Io.Clock.real.now(init.io).toSeconds(), 0));
const anchors = try tls.pem.anchors(ca, &state.anchor_der, &state.anchor_storage);
const trust: tls.Trust = .{ .web_pki = .{ .anchors = anchors, .server_name = server_name } };
```

The pool's configuration takes `tls_client`, which is `.{ .trust = trust, .crypto = crypto }`:

```zig
try running.init(&.{
    .destination = .{ .addresses = &addresses, .port = port },
    .pool = .{
        .tls = tls_client,
        .authority = server_name,
        .protocols = round.protocols,
        .cpu_features = state.client.cpu_features,
    },
    .unix_seconds = unix_seconds,
}, &state.handler);
```

The pool's configuration states the CPU features too, with no default: colibri decodes HTTP
content codings with them. Give it the value your `connect.Client` holds.

A client or bidirectional stream can stream both ways: `init_stream` builds the call, and its
`Sender` sends each message while the program reads each answer as it arrives.
[examples/streaming](../examples/streaming) shows the pool's events for such a call.

A server stream sends one message. `init` builds a call that reads the whole response at the end. To
read each answer as it arrives, build the call with `init_server_stream`, which takes the message:

```zig
try watcher.call.init_server_stream(shared, {}, &.{ .protocol = .grpc, .timeout_ns = timeout_ns }, &.{});
```

The line is from [examples/waiting](../examples/waiting), whose `Call` adds the call's buffers as the last
argument. `Buffers.piece` must not be empty. The call then gets the same events as the streams above, but
no `body_taken`, because it has no `Sender`.

To run a streamed call on a Rotor reactor that your program owns, use an attached `colibri.Client`:
`const HttpClient = colibri.Client(.{ .reactor = .attached });`. Name it in the options of the call,
as `.pool = HttpClient`. The client's handler then declares these four functions:

| Function | What it calls |
| --- | --- |
| `on_headers` | `call.on_headers(storage)` |
| `on_body` | `call.on_body(piece.len)`, then `call.reader.next(Message)` until it returns null |
| `on_body_taken` | `call.on_body_taken()`, which can fail when the call has ended. A server stream does not need it |
| `on_finished` | `call.read(storage)`, then `next(Message)` on that response until it returns null. Its `failure` is then the call's error, or null |

`call.on_body` gives the piece back to the client, so your handler does not call `release_body`.
`call.start(&http_client)` starts the call. After the client's `shutdown`, it returns `error.ShutDown`.

A client call lists interceptors of its own in its options. `on_request(context, request)` may
add headers, and `on_response(context, response)` sees each response's head. `context` is the
value that `init` takes, of the type the options name as `Context` ([decision 44](decisions.md)). A `*State`
lets an interceptor count what it sees. A call with no context passes `{}`.

## 6. Require a bearer token

The `oidc` module checks a JWT that an OpenID Connect provider signed with RS256, ES256, or
EdDSA. It does no I/O and reads no clock: your program fetches the provider's JWK Set and passes
its text and the time. It is a field of the module, as the others are. Each block below is from
[examples/oidc](../examples/oidc). Your `App` holds the verifier, in a field `oidc`:

```zig
/// What the routes read: the verifier of the account service's bearer tokens, which
/// `service.start` starts before the first call (decision 34). `oidc.Interceptor` reads it by
/// this name.
pub const App = struct {
    /// The CPU features the routes read and write each message with, stdx's type. The program
    /// detects them once, as it starts.
    cpu_features: CpuFeatures,
    oidc: oidc.Verifier = undefined,
};
```

The program starts the verifier before the server takes a call. The verifier checks each signature
with `crypto`, the program's one `stdx.crypto` context, and reads each JSON text with its CPU
features:

```zig
pub fn start(verifier: *oidc.Verifier, keys_text: []const u8, unix_seconds: i64, crypto: stdx.crypto.Context) !void {
    try verifier.init(&.{ .issuer = issuer.name, .audience = audience, .leeway_s = constants.leeway_s, .crypto = crypto });
    errdefer verifier.deinit();
    try verifier.set_keys(keys_text);
    verifier.set_time(unix_seconds);
}
```

It calls `set_keys` again when `keys_stale()` says a token named a key the verifier does not hold,
and `set_time` when its clock moves. Each call keeps its own claims in its values, and the
interceptor refuses a call with no valid token, but on the paths you exclude. A stream that a
token let in ends when the token expires, at its "exp" and the verifier's leeway, with
`unauthenticated` and "token expired during the call": the interceptor caps the call with
`ctx.end_after`, from the time you last passed `set_time`. A call on an excluded path has no
such end:

```zig
/// What each call keeps for itself (decision 35): the claims of its token, or null on a path
/// the interceptor excludes.
pub const Values = struct {
    oidc: ?oidc.Claims = null,
};

/// Refuses a call with no valid bearer token as `unauthenticated`. A generated `Routes` gives
/// one interceptor list to each method of the service, so the one public method is excluded
/// here, by its path.
const Auth = oidc.Interceptor(Values, .{ .exclude = &.{AccountService.status.path()} });

/// The route options of each method: space for a message and a JSON token of the longest text,
/// and `Auth` around the handler.
pub const route_options: rpc.RouteOptions = .{
    .message_bytes = constants.message_len_max,
    .token_bytes = constants.message_len_max,
    .interceptors = &.{Auth},
};
```

The route table names the type of each call's values:

```zig
pub const Router = server.Router(App, .{
    .error_handler = on_error,
    // What each call keeps for itself: the claims `Auth` reads (decision 35).
    .Values = service.Values,
    .routes = service.Service(App).routes ++ rpc.Refusals(App, account.AccountService.status).routes,
}, .{ .requests = constants.requests, .response_buffer_bytes = constants.response_bytes, .request_body_bytes = constants.body_bytes, .request_header_bytes = 0 });
```

A callback of a call behind the interceptor reads the claims. `holds` finds a value in an array,
or one equal to it:

```zig
/// Whoami answers with what the caller's token states.
fn whoami_in(ctx: *rpc.Context, response: *rpc.Response(account.WhoamiResponse)) ?connect.RpcError {
    // `Auth` let the call through, so its values hold the token's claims. They last as long as
    // the call, so the response may point into them.
    const claims = if (ctx.values(Values).oidc) |*claims| claims else return .{ .code = .internal, .message = "no claims" };
    response.message.subject = claims.subject();
    response.message.admin = claims.holds("roles", "admin") catch false;
    // A lookup's string stays valid until the next lookup on the same claims, so it comes last.
    response.message.email = (claims.string("email") catch null) orelse "";
    return null;
}
```

The verifier checks the signature with the key the token names, then the issuer, the audience,
`exp`, and `nbf` ([decision 34](decisions.md)). A call with no valid token gets `unauthenticated` and a
`WWW-Authenticate: Bearer` header. On an excluded path, `oidc` stays null. `oidc` checks
signatures with chapulin, which colibri already links through stdx, so it adds no second crypto
library.

The route table's `.Values` serves any interceptor: it is a struct you declare, and each call
starts with its defaults ([decision 35](decisions.md)). One table names one type for all its routes, so a table
that joins services declares one struct with the fields of each.

A program with a [SPIFFE](https://spiffe.io) identity shows a JWT-SVID, which the same verifier
checks. Start it with `.tokens = .jwt_svid` and no `issuer`, and give `set_keys` the bundle that the
trust domain publishes. `claims.subject()` is then the SPIFFE ID, such as
`spiffe://example.org/ns/shop/sa/deploy`. The keys verify each program of the trust domain, so
compare the ID before you let the call in. `set_audience` replaces the audience between two calls,
for a service that has one for each customer.

## 7. Validate a message

The `protovalidate` module checks a message against the rules its schema states.
[protovalidate.md](protovalidate.md) is its guide.

## 8. HTTP transcoding

A method with a `google.api.http` rule also answers plain HTTP with JSON, through HTTP
transcoding ([decision 57](decisions.md)). The schema states the rule:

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
behind the same interceptors:

```sh
curl https://localhost:8443/v1/shelves/1/books/dune
```

- The path fills the fields that its variables name. The query fills each other field.
- `body: "*"` reads the whole request from the JSON body. `body: "book"` reads one field from it.
- `response_body` names the one field that the reply's body holds.
- An error is a `google.rpc.Status` in JSON, under the HTTP status of its code.
- `ctx.protocol()` gives `.http` for such a call. Each protocol runs over HTTP, but `.http` names
  a call through a `google.api.http` rule alone.

> [!IMPORTANT]
> HTTP transcoding serves unary methods alone. A request for a rule with a body states
> `content-type: application/json`. [examples/transcoding](../examples/transcoding) shows each kind
> of rule, and lists what HTTP transcoding leaves out.

## Streams

> [!IMPORTANT]
> A function handler writes its whole stream in one call, so the router's response memory bounds
> it ([decision 12](decisions.md)). A long stream takes a type handler with `next`, which gives one message at a
> time ([decision 33](decisions.md)). It can also
> [send while the client sends nothing](#send-on-an-open-stream-at-any-time). Over h11 both sides of a stream are half-duplex.

### From a browser, over WebSocket

A browser's `fetch` sends no request stream. So Connect carries a client-streaming or a
bidirectional call from a browser over one WebSocket connection, which the GET of the method's
path opens ([the protocol's "WebSocket Streaming RPCs"](https://connectrpc.com/docs/protocol/)).
connect-es v2.4.0 calls a service that way. `rpc.websocket` is the route, and it takes the
handler of the method's POST route ([decision 60](decisions.md)):

```zig
pub const websocket_routes = .{
    rpc.websocket(App, StreamingService.chat, Chat, counted),
    rpc.websocket(App, StreamingService.sum, Sum, route_options),
};
```

A generated service writes the list too: its `Routes(rpc, App, Handlers, options)` holds
`websocket_routes`, the route of each method whose path serves no GET. A unary call and a server
stream there answer the handshake with `unimplemented`. The eliza example serves that list. The
streaming example writes its own, since its Chat runs behind an interceptor that its Sum does not,
and `Routes` takes one set of options. A function handler such as Converse's takes its whole
request over WebSocket, in `RouteOptions.request_bytes`, which holds one message by default.

The table joins them to the other routes. `rpc.Refusals` then names a method whose GET no route
serves:

```zig
pub const Router = server.Router(App, .{
    .error_handler = on_error,
    .routes = service.Service(App).routes ++ service.Service(App).websocket_routes ++ rpc.Refusals(App, streaming.StreamingService.countdown).routes,
}, .{ .requests = constants.requests, .response_buffer_bytes = constants.response_bytes, .request_body_bytes = constants.body_bytes, .request_header_bytes = 0 });
```

An `App` may hold a field `websocket: rpc.WebSocket`, whose fields each have a default:

- `origins` names each origin whose pages may call, beside the server's own. A handshake from
  any other origin gets 403.
- `allowed_metadata` names each header that a call may send. It is empty by default, as the
  protocol requires: a browser cannot set the headers of a handshake, so a call's headers
  arrive in its first message, and the server reads the keys it names alone. The interceptors'
  `on_call` runs with them, at that first message, for every handler. A refusal there ends the
  stream at once, before a message of the call reaches the handler. So a bearer token that
  `oidc.Interceptor` checks goes in `allowed_metadata` as `authorization`.
- `deflate` holds the storage of permessage-deflate, the one compression over WebSocket: a pool
  of decoders, and one encoder for each loop. With null, the routes compress nothing.
- `deadline_ns` is the longest a call runs, one hour by default. A call's deadline is the
  shorter of it and of the client's.
- `ping_interval_ns` is the interval of the Ping frames that keep an idle connection open, 30
  seconds by default, or null for none.
- `idle_ns` is a call's idle timeout, 90 seconds by default, three Ping intervals, or null for
  none. When no byte of the client's arrives for that long, and no frame that waited for space
  leaves, the route cancels the call and closes with 1011, with no end of the stream. The route
  reads no clock, so it closes a quarter of `idle_ns` late at most. A `ping_interval_ns` under it keeps a client that answers each Ping
  open. A route with no Pings and the default closes a quiet client after 90 seconds, so set
  both to null for a call whose client may say nothing for longer.
- `close_wait_ns` is how long a route waits for the client's Close frame after its own, 5
  seconds by default.

A call over WebSocket can end with no end of the stream: its idle timeout passes, the client
closes the connection, or the client breaks a rule of RFC 6455. The interceptors' `on_finish`
still runs once, when their `on_call` ran, with `unavailable`, `canceled`, or the error of the
broken rule. Nothing goes to the client then, so the outcome it returns and the trailers it adds
are dropped.

> [!IMPORTANT]
> A WebSocket connection opens over h11 alone, and carries one call. The router's
> `response_buffer_bytes` holds the header lines of the 101 and 4,096 bytes at least.

### Calling over WebSocket

A program whose network carries HTTP/1.1 alone calls a client stream or a bidirectional stream
the same way, and gets a full-duplex stream over h11. `rpc.ClientWebSocketCall` is the call
([decision 61](decisions.md)), on a pool whose protocols are h11 alone:

```zig
const Call = rpc.ClientWebSocketCall(streaming.StreamingService.chat, .{});
```

`init` takes the options of the call's tunnel, the call's memory, and the program's random
source: a cryptographically secure one, since the library reads no random source. The call
takes the nonce of its handshake and the masking key of each frame from it. The options,
`rpc.ClientWebSocketOptions`, name a Ping interval, 30 seconds by default, an idle timeout, 90
seconds by default, as a route's, and `deflate`, the storage of permessage-deflate, null by
default. `deflate` has the type of a route's `deflate`: a pool of decoders, and an encoder. The
call reads no clock: arm a timer with the span that `timer_ns` names, and call `on_timer` when
it fires, or the call sends no Ping and keeps no idle timeout.

```zig
const random: rpc.ClientWebSocketRandom = .{ .context = chat, .fill_fn = fill_random };
try chat.call.init(shared, {}, &.{ .codec = .json }, &.{}, random, &.{
    .request = .{
        .body = &chat.request_frames,
        .scratch = .{ .message = &chat.request_message, .work = &chat.request_work, .tokens = &.{} },
        .values = &chat.target,
    },
    .headers = &chat.response_headers,
    .body = &chat.response_messages,
    .piece = &chat.piece,
    .metadata = &chat.metadata,
    .metadata_entries = &chat.metadata_entries,
});
try chat.call.start(rounds.pool());
```

The program then passes each event of the exchange on, as for a streamed `ClientCall`. From
the `headers` event on, the call's `Sender` writes each message, and `reader.next` reads each
answer that arrived whole. Once it read, the program calls `on_read`: an answer that the
response buffer had no space for then arrives, and `on_read` returns true, so the program reads
again.

```zig
switch (event) {
    // The server's 101 arrived, so the tunnel is open: the first line goes.
    .headers => {
        chat.call.on_headers(chat.reading.storage());
        try chat.send_next();
    },
    .body_taken => try chat.call.on_body_taken(),
    .body => |piece| {
        chat.call.on_body(piece.len);
        try chat.read_answers();
    },
    .finished => chat.ended = true,
    else => return error.CallWrong,
}
```

After the `finished` event, `read` gives each message that is left, and then the call's
outcome. The response's headers are in the call's `metadata` once the server's first message
arrived, and its trailers are in the response's `metadata`.

> [!IMPORTANT]
> `send` before the `headers` event returns `TunnelNotOpen`. `cancel` ends a call that runs,
> with the error that the program names: `canceled`, or `deadline_exceeded` for a deadline that
> the program's own timer keeps, since the call reads no clock. With a Ping interval or an idle
> timeout, the program arms a timer with the span that `timer_ns` names, from the `headers`
> event on, and calls `on_timer` when it fires. A server that sends nothing for the idle
> timeout fails the call with `unavailable`. With `deflate`, the call offers permessage-deflate
> with no context takeover either way. It inflates each compressed answer into its response
> buffer, which needs one byte of space past the answer. It compresses each message of 1,024
> bytes or more while its encoder is free. A server that accepts the offer without both
> parameters fails the call with `internal`. The request buffer holds 90 bytes at least, the
> call's longest Close frame. An answer that the response buffer has no space for waits, and
> colibri reads no more of the connection until the program read and called `on_read`. An answer
> longer than the whole buffer fails the call with `resource_exhausted`.
> [examples/streaming](../examples/streaming) calls Chat this way.

## Protobuf editions

Editions 2023 and 2024 follow [protobuf.dev's editions
overview](https://protobuf.dev/editions/overview/): field presence, packed and expanded repeated
fields, delimited messages, closed enums, and `utf8_validation`. The library does not report a
missing required field ([decision 23](decisions.md)).

## More examples

[examples/](../examples) holds fifteen projects, each a Zig project you can copy ([decision 41](decisions.md)). They
range from generated messages to streaming, interceptors, error details, bearer tokens, a
GitHub-style API, transcoded routes, an OpenTelemetry trace receiver, and a socket server. Each
checks itself with `zig build test`, and serves its service with `zig build serve` for curl and
`buf curl`. [examples/std_io](../examples/std_io) runs with no Rotor: it drives colibri's engine
over Zig's `std.Io`. [examples/README.md](../examples/README.md) says where to start.
