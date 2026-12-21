# Benchmarks

How connect-zig's benchmarks are measured, with their charts. CI runs the benchmarks on each tag,
attaches the charts they draw to the tag's GitHub release, and writes them to the branch `charts`
(decision 44). This page shows them from that branch, which holds the latest tag's. Each chart names
the run and the commit that drew it, and that run's summary holds every table, the x86-64 results
included.

Each chart also compares connect-zig's bars with the previous tag's. A dashed line crosses a bar
at the previous tag's value, and ▲ or ▼ after its label marks a value 5% or more better or worse.
A chart whose CPU model differs from the previous tag's marks nothing, since its times do not
compare. A full-stack bar's change counts against connect-rust's change in the same job, and a
transcoding bar's against vanguard-go's, so a runner that is slower for every server marks nothing.
The release's notes and the run's summary list the same changes as a table. A time compares only
with times of the same job on the same machine, as [performance.md](performance.md) asks.

## The codec

![Bars of the speed of connect-zig and of Buffa, connect-rust's codec, in multiples of Go's protobuf runtime, connect-go's codec, on arm64](https://raw.githubusercontent.com/c4milo/connect-zig/charts/speed-vs-go-arm64.svg)

`zig build bench` times binary and JSON encoding and decoding of eight messages.
`tools/bench_check.sh` runs the same inputs through Go's `google.golang.org/protobuf` v1.36.12 and
Buffa, and checks that each writes the same bytes. It runs three rounds in a rotated order, and
each cell is the median round. A bar is a speed in multiples of Go's, so a longer bar is faster.

Each decode the chart draws reads every field. Go and Buffa build the whole message, while
connect-zig parses a repeated field when it is read, so connect-zig decodes both with
`.storage` (decision 37).

## Request routing

![Bars of the speed of a routed unary call through connect-zig and connect-rust, in multiples of connect-go's, on arm64](https://raw.githubusercontent.com/c4milo/connect-zig/charts/call-vs-go-arm64.svg)

`bench/call.zig` runs one unary call in memory through each library's router, route, protocol,
and codec, with no socket, TLS, or HTTP/2 framing. Each program builds its request once and times
the calls alone. connect-go's router is an `http.ServeMux`.

The small message's call also runs in tables of 16 and 256 routes. colibri searches each path
segment, so connect-zig's call grows with the table. The run's summary holds those times.

## OpenTelemetry trace ingestion

An OTLP receiver on one core, over TLS and h2, takes the traffic of one gateway core for 33,000
servers.

![Bars of the spans a second one core holds with p99 under 100 ms over TLS, the median of three rounds with their range, and each server's latency distribution at the highest rate that every server held, on arm64](https://raw.githubusercontent.com/c4milo/connect-zig/charts/fullstack-arm64.svg)

<details>
<summary>The same on x86-64.</summary>

![Bars of the spans a second one core holds with p99 under 100 ms over TLS, the median of three rounds with their range, and each server's latency distribution at the highest rate that every server held, on x86-64](https://raw.githubusercontent.com/c4milo/connect-zig/charts/fullstack.svg)

</details>

`tools/fullstack_check.sh` loads these servers with the same OTLP exports:

- connect-zig's OTLP receiver, `tools/otlp_sink`.
- The [OpenTelemetry Collector](https://opentelemetry.io/docs/collector/) v0.165.0, with its OTLP
  receiver and `nop` exporter.
- [Vector](https://vector.dev/) v0.62.0, with its `opentelemetry` source and `blackhole` sink. Its
  gRPC listener speaks TLS 1.2 alone.
- [Rotel](https://github.com/streamfold/rotel) v0.2.7, with its OTLP receiver and `blackhole`
  exporter. Its receiver has no TLS.
- [connect-go](https://github.com/connectrpc/connect-go) v1.18.1 and
  [connect-rust](https://github.com/connectrpc/connect-rust) v0.9.1, in `tools/fullstack/`.

Each server decodes and checks every span, counts it, and drops it, on one core.

The load, `tools/fullstack/load`, holds 516 connections across the climb. 70%, 25%, and 5% of them
send gzip exports of 16, 128, and 512 spans, from 32 versions of each. It sends on a fixed
schedule, and a call's latency counts from its scheduled instant. Each step lasts 10 s. The rate
climbs until p99 passes 100 ms, a call is refused, or the server takes less than 95% of the spans.
Each server runs three rounds on new processes, in a rotated order. A bar is the median round, and
its whisker spans the three rounds.

The row beside a bar is that server's latency distribution at one rate: the highest rate at which
every server of the chart held its step. The first round alone climbs every server through the
same rates, so a row counts the calls of one step of that round. Each call counts in a bin of 1/20
of a decade of its time, and a bin is as high as its share of the row's calls. A solid line stands
at the row's p50, a dotted line at its p99, and a dashed line at the limit of 100 ms. `core` is the
share of its core that the server ran in that step. Where no rate is one that every server held,
the chart draws the lowest rate of the climb and says so.

The run's summary also gives the highest rate each server held with p99 at or under 10 ms, the
CPU time a span and the peak memory, the climbs in cleartext h2 beside Rotel
(`fullstack-cleartext`), and the calls a second of `fullstack-peak`, which loads each server over
TLS as fast as it answers. "connect-go, 320 MiB" in it runs with `GOGC=off` and
`GOMEMLIMIT=320MiB`, about connect-zig's memory.

The limits of these measurements:

- Every server and the load run on one machine, over its loopback device.
- An x86-64 runner's CPU model changes from job to job. Compare a number only with the numbers of
  its own table.
- On x86-64 the server's CPU shares its physical core with the CPU that runs the scripts.
- A rate held lasts 10 s. The run's summary says whether each server held its median rate for a
  step of 60 s.
- A latency distribution is one step of 10 s of the first round, so its p99 has no range over the
  rounds. The slowest server of a chart sets the rate, so the other rows show servers far under the
  rates they hold. The run's summary gives the same counts for each step of each server's first
  climb.
- connect-zig's sink holds 64 calls at once and answers 503 past them. More connections or exports
  over 256 KiB need larger limits.
- Vector and Rotel do not set `TCP_NODELAY`, so their p99 stays near 40 ms at low rates. The climb
  runs them as they ship.

### Validating every span

Each Connect receiver runs again over TLS and checks every span against OTLP's span rules, in
`tools/fullstack/validate`, two of them CEL.

![Bars of the spans a second one core holds over TLS with p99 under 100 ms, for each Connect receiver without and with protovalidate, the median of three rounds, and each receiver's latency distribution at the highest rate that every receiver held, on arm64](https://raw.githubusercontent.com/c4milo/connect-zig/charts/fullstack-validate-arm64.svg)

connect-zig uses `protovalidate.Interceptor` (`zig build otlp-sink-validate`), connect-go
[protovalidate-go](https://github.com/bufbuild/protovalidate-go) v1.4.1, and connect-rust
[protovalidate-buffa](https://github.com/mathematic-inc/protovalidate-buffa) 0.8.0. Before each
climb, the check sends an export that breaks a rule, and fails when a validating receiver takes it.

### With compression

The three Connect receivers take the production model's exports over TLS, uncompressed and in
gzip, zstd, and brotli.

![Bars of the spans a second each Connect receiver holds over TLS with exports in gzip, zstd, and brotli, as a share of the same receiver with uncompressed exports in the same round, and of its calls a second at peak, on arm64](https://raw.githubusercontent.com/c4milo/connect-zig/charts/fullstack-compression-arm64.svg)

`tools/fullstack/compression.sh` runs three rounds of each coding. stdx writes gzip at its default
level, and zstd and brotli at level 1. Each receiver decodes with its library's own decoders. A
bar is a share of the same receiver uncompressed in the same round, so bars of two libraries do
not compare. The octets of each class's first export:

| Export | Uncompressed | gzip | zstd | brotli |
| --- | ---: | ---: | ---: | ---: |
| 16 spans | 7,984 | 2,454 (3.3×) | 2,527 (3.2×) | 2,500 (3.2×) |
| 128 spans | 61,353 | 9,332 (6.6×) | 9,646 (6.4×) | 9,228 (6.6×) |
| 512 spans | 233,192 | 30,976 (7.5×) | 31,101 (7.5×) | 29,933 (7.8×) |

The limits of these measurements:

- Compare a share only within its table.
- No OpenTelemetry exporter sends brotli.

## Validation

One decode of a request message and one validation of it, through five implementations.

![Bars of the speed of a decode with a validation through connect-zig, protovalidate-buffa, prost-protovalidate, and protovalidate-es, in multiples of protovalidate-go's, on arm64](https://raw.githubusercontent.com/c4milo/connect-zig/charts/validate-vs-go-arm64.svg)

`tools/validate_compare_check.sh` times five implementations on one schema,
`bench/validate/proto`, and fails when two give one message different verdicts:

| Implementation | Language | How it checks a rule |
| --- | --- | --- |
| connect-zig's `protovalidate` | Zig | Code the compiler makes from each rule, CEL included (decision 47) |
| [protovalidate-go](https://github.com/bufbuild/protovalidate-go) v1.4.1 | Go | Rules read from descriptors, CEL run by cel-go |
| [protovalidate-es](https://github.com/bufbuild/protovalidate-es) 1.3.0 | TypeScript on Node.js | Rules read from descriptors, CEL run by an interpreter |
| [protovalidate-buffa](https://github.com/mathematic-inc/protovalidate-buffa) 0.8.0 | Rust | Rust code its plugin writes from each rule |
| [prost-protovalidate](https://github.com/zs-dima/prost-protovalidate) 0.6.1 | Rust | Rules read through prost-reflect, CEL run by an interpreter |

`Small` has three fields with one standard rule each. `Medium` is a typical API request, with two
CEL rules and a standard rule of each kind. `Rules` holds CEL rules alone.
`bench/validate/cases` holds a valid and an invalid message of each. Each program keeps one
validator and times the median of 11 batches of about 20 ms. connect-zig decodes with
`.storage` (decision 37).

The run's summary holds the nanoseconds of each case, with the decode and without it, on both
machines.

## Connect over WebSocket

A bidirectional call, the streaming example's Chat, over WebSocket and TLS (decision 62). Since
v0.14.0, each tag draws two charts for each runner on the branch `charts`: the messages a second,
and the p50 and the p99. This page does not show them yet. In v0.14.0's run, the x86-64 runner's
p99 lay near 40 µs or between 200 and 430 µs, in each build (design.md, "Work not done yet").

`tools/websocket_bench_check.sh` builds the streaming example's server at the previous tag and at
the tag. `tools/websocket_bench/load`, a Go program of its own, loads each build on 8 calls.

- The messages: a chat message of 64 octets of text, and one of 1 KiB, in protobuf's binary
  codec. Each call keeps 16 small messages or 12 medium ones in flight in the closed loop.
- Round 0 runs the closed loop on each build. It warms the runner, and 5% of the lower peak sets
  the rate of the open loop.
- Three rounds follow, and the order of the two builds flips each round. Each round runs each
  build's closed loop and open loop, each for 10 s after 2 s of warm load. The open loop times
  each echo from its message's planned instant.
- Each bar is the tag's median of the three rounds, and its whisker spans them. A dashed line
  marks the previous tag's median in the same job.
- ▲ or ▼ marks a median that moved 5% or more when each of its rounds lies past each round of the
  previous tag. So a runner's spread marks nothing, and the CPU model does not matter. The times
  report and never gate.
- `tools/perf_check.sh` counts the instructions of each echo on each push, and fails at 2% more.

## HTTP transcoding

The transcoding example's library on six transcoders, each on one core, over HTTP/1.1 in cleartext
(decision 58).

![Bars of the peak calls a second of connect-zig, vanguard-go, grpc-gateway, ASP.NET Core, Envoy, and rest_over_grpc, each on one core, for three transcoded calls, on arm64](https://raw.githubusercontent.com/c4milo/connect-zig/charts/transcoding-vs-others-arm64.svg)

`tools/transcoding_bench_check.sh` serves `examples/transcoding`'s library on each server, with the
same rules and the same five books:

| Server | Language | How it transcodes |
| --- | --- | --- |
| connect-zig's routes | Zig | Routes that the plugin writes from each rule, on `colibri.Server` |
| [vanguard-go](https://github.com/connectrpc/vanguard-go) v0.6.0 | Go | A handler in front of connect-go, which reads the rules from the descriptors |
| [grpc-gateway](https://github.com/grpc-ecosystem/grpc-gateway) v2.34.0 | Go | Go code that its plugin writes from each rule, which calls the handlers in the same process |
| [ASP.NET Core](https://learn.microsoft.com/aspnet/core/grpc/json-transcoding)'s gRPC JSON transcoding 11.0.1 | C# | Kestrel's endpoints, made from the rules when the program starts |
| [Envoy](https://www.envoyproxy.io)'s `grpc_json_transcoder` v1.40.2 | C++ | A proxy's filter that reads a descriptor set, in front of a gRPC server |
| [rest_over_grpc](https://github.com/microsoft/oxidizer/tree/main/crates/rest_over_grpc) 0.3.2 | Rust | Routes that its build script writes from each rule, which call a tonic service in the same process, on hyper |

- The calls: a GET whose path fills a variable of several segments, and a GET whose query fills
  two fields, with a `response_body`. Then a POST whose body is one field, and whose query fills
  another.
- Each round sends each call once to each server first, and requires status 200 and the same
  message as JSON. The times report and never gate.
- The probe also sends a list call with `pageSize=1` on shelf 1, and requires Dune alone. No call
  of the load reaches the limit of `page_size`, since the list call's filter matches one book.
- Each server takes 15 s of saturated load of each call after it starts, before the check
  measures it. ASP.NET Core serves about a quarter of its steady rate for its first 25 s, until
  .NET's tiered JIT compiles its code again.
- The peak: h2load with `--h1` on 64 connections, for 10 s after 5 s of warm load. The order of
  the servers and the order of the calls turn by one each round. The chart draws the median of
  three rounds, with a dot for each round. connect-zig's label gives the median of its ratios
  over the fastest other server of each round, with their range. The chart marks with † a result
  that the report flags.
- The report flags a result that breaks a rule of the method: a peak whose core ran less than
  90% of each second, and a peak whose two halves differ by more than 10%.
- The climb: oha sends each call at shares of the peak, 5 s a step, with its latency correction,
  until p99 passes 100 ms. The run's summary gives the highest rate that each server holds.
- A rate held can pass the peak. oha paces its calls with tokio's timer, whose resolution is
  1 ms, so its calls arrive in a burst each millisecond. A burst costs a server less CPU a call
  than h2load's closed loop: up to 22% less on arm64, and up to 7% less on x86-64. In a run on
  arm64, vanguard-go held 1.27 times its peak of get (design §8 step 57).
- Each handler does almost no work. CreateBook answers the book that it names, and does not keep
  it. So a call costs the HTTP server, the router, and the transcoder.
- The run's summary gives each server's CPU time a call at its peak, then its user time and its
  system time. On CI's runners, the kernel holds most of each call of connect-zig and
  rest_over_grpc: 5.4 to 6.7 µs of system time, against 1.1 to 3.8 µs of user time. connect-zig's
  lead over rest_over_grpc is mostly system time (design §8 step 63).
- GitHub chooses the CPU of an x86-64 runner, and the ratio of the two fastest servers depends on
  it. connect-zig's peak was 1.09 to 1.12 times rest_over_grpc's on a Xeon 6975P-C, 1.08 to 1.17
  times on an EPYC 9V74, and 0.99 to 1.06 times on an EPYC 9V45. The chart's line of the run
  names the CPU.
- Envoy runs on one core, and sends each call over gRPC to connect-go on cores of its own, with
  one P (`GOMAXPROCS=1`). With six, the upstream's goroutines woke each other on other CPUs, and
  Envoy's core waited for them. Its transcoder takes a `response_body` only for a field of type
  `google.api.HttpBody`, so Envoy serves no list call.
- rest_over_grpc runs on one thread, tokio's current-thread runtime. hyper serves each connection
  with TCP_NODELAY, as Go's `net/http` and Kestrel do by default. pbjson writes the JSON.
