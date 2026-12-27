# How connect-zig is checked

Each check below is a script or a build step that CI runs as a job of its own, on each push and
pull request. The benchmarks run on each tag instead (decision 44), and
[performance.md](performance.md) describes them. A long pass of the fuzzer runs on each tag too
(decision 54). `tools/ci.sh` runs them all, as CI does, and writes a report.

- `zig build test` runs the lint, every module's tests, and the examples. Each check in the
  library was broken on purpose to prove a test catches it. The examples run a client against
  the server in memory over h11, h2, and h3.
- `tools/doc_snippets.py` requires each Zig block of the README, the guide, and every other
  document a reader follows to be an excerpt of code that `zig build test` runs: a file of `src/`
  or of an example ([decision 55](decisions.md)). So no document shows code that no longer
  compiles.
- `tools/fuzz_check.sh` runs Zig's fuzzer over each module's fuzz properties
  ([decision 54](decisions.md)): 50K runs of each property on each push, and 500K on each tag.
  A property holds a parser of network input to a reference written from its rule, or holds what
  a writer writes to what the reader reads back. The code the plugin writes keeps its values
  through a round trip, and protovalidate gives a message one verdict whatever form its bytes
  took. The script fails a module when a property fails,
  and prints the input that failed in hex. Each job starts from the inputs that the last job of
  its check kept.
- `tools/line_coverage_check.sh` runs each module's tests under kcov ([decision 43](decisions.md)). On CI's
  [run 160](https://github.com/c4milo/connect-zig/actions/runs/44007655863) they ran 97.7% of
  the library's 8604 lines. That run came before the `protovalidate` module.
- `tools/conformance_check.sh` runs the [connectrpc conformance
  suite](https://github.com/connectrpc/conformance) v1.0.8. The server passes all 3989 cases,
  over h11 and h2: 97 of them are the suites of Connect over WebSocket, which run over h11. The
  client passes all 11329, over h11, h2, and h3, in cleartext and over TLS: 132 of them are the
  client suites of Connect over WebSocket, in cleartext and over TLS. No case is listed as
  known to fail or as flaky. [Design §8 steps 68 and 69](design.md) record the runs that
  counted them. Each half's job
  summary holds a table of its cases by HTTP version, protocol, TLS, and reference peer.
- `tools/protobuf_conformance_check.sh` runs [Google's protobuf conformance
  suite](https://github.com/protocolbuffers/protobuf/tree/main/conformance) in binary and JSON,
  for proto3, proto2, and edition 2023. 5707 cases pass, and
  `conformance/protobuf_known_failing.txt` lists each of the 35 that fail, with its reason.
- protovalidate's conformance suite, a Lean model of the CEL syntax, a comparison with cel-go on
  random rules, the compiler's time, and a fuzzer check the `protovalidate` module.
  [protovalidate.md](protovalidate.md), "How it is checked", says what each one does.
- `tools/coverage_check.sh` converts every protobuf type with connect-zig and with Go's runtime,
  between binary and JSON both ways, and requires the same message.
- `tools/interop_languages_check.sh` calls the server from [clients in Go, TypeScript, Python,
  and Rust](../interop), 758 calls. `tools/interop_servers_check.sh` calls their servers with
  connect-zig's client, 831 calls. Each covers every protocol, codec, stream shape, and error.
- `tools/interop_check.sh` calls the example servers with `buf curl` and curl, and with
  OpenTelemetry's Go SDK, which exports spans to the example trace receiver. curl also calls the
  transcoded routes of the library service over h11 and h2.
- `tools/transcoding_differential_check.sh` sends the 73 requests of
  `tools/transcoding_differential/requests.txt` to the library service on connect-zig and on
  [vanguard-go](https://github.com/connectrpc/vanguard-go) v0.6.0, connectrpc's HTTP transcoder
  ([decision 57](decisions.md)). It requires the same status and the same JSON of each answer,
  and for an error the same status and the same code. 61 requests get the same answers. The list
  gives a reason for each of the other 12, and the check fails when such a request gets the same
  answers. For 5 of the 12 the bodies alone differ, and the check requires the same status. No
  official conformance suite exists for gRPC transcoding.
- `tools/transcoding_showcase_check.sh` calls connect-zig with a REST client that Google wrote
  ([decision 57](decisions.md)). It serves the `Compliance` service of
  [gapic-showcase](https://github.com/googleapis/gapic-showcase) v0.45.0, the API that each of
  Google's client generators proves its code against. Google's generated Go client runs the 53
  calls of gapic-showcase's compliance suite, over h11, h2, and h3. A call sends a message in a
  body, in a query, or in a path, and passes when the answer holds the same message. 51 calls
  pass. `tools/transcoding_showcase/known_failing.txt` gives the reason of the other 2, and the
  check fails when one of them passes.
- [transcoding.md](transcoding.md) lists each form that a `google.api.http` rule can take, what
  connect-zig does with it, and its tests. `tools/citations_check.sh` requires each of those tests
  to exist.
- `tools/package_check.sh` builds `examples/quickstart` against connect-zig as `zig fetch` keeps
  it, and calls it over TLS on h11, h2, and h3.
- `tools/perf_check.sh` counts each benchmark operation's instructions under callgrind, and
  fails past 2% above `bench/instructions.txt`. Counts do not move with a shared runner's load.
- `tools/scripts_check.sh` lints each Python and shell script of the tree. It runs ruff's lint and
  format check under `ruff.toml`, and ShellCheck under `.shellcheckrc`. It skips the code that
  other projects or a generator wrote. It downloads ruff and ShellCheck, each pinned by version
  and SHA-256, unless `RUFF` and `SHELLCHECK` name installed ones. `ruff format` rewrites a file
  that the format check refuses. Then it runs `tools/scripts_test.sh`: the unit tests of the
  scripts, each a file `<script>_test.py` beside its script, under Python's `unittest`. They
  cover the climbs, the steps, and the reports of the full stack, the benchmark's median, and the
  reading of each chart. A test of a shell script sources it in sh: production.sh's climbs run
  there against a stub step. Each chart's test also draws it, from a log that GitHub wrote too, and
  `tools/chart_text.py` finds what a reader would see wrong: a text past an edge, over another
  text, or over a bar, two tick labels closer than the chart allows, or a mark on a label that the
  subtitle does not explain. Each rule a test covers was broken on purpose to prove the test
  catches it.
- `tools/complexity_check.sh` holds each function of the Python, Go, Rust, and JavaScript of
  `bench/` and `tools/` to cognitive complexity 15, as `zig build lint` holds the Zig. It also
  refuses control flow at a Python module's top level, where no function's score counts it.

Each job writes its results to its summary. The tests and the comparison with Go and Rust run a
second time on an arm64 runner.

## Run the checks

Each script names what it needs: buf, Go, Node.js, Python, cargo, or valgrind.

```sh
tools/ci.sh               # every check below, as CI runs them
zig build test            # the lint, every module's tests and the examples
tools/package_check.sh    # a project that fetches connect-zig builds against it
tools/generate_check.sh   # buf generate still writes each gen/
tools/interop_check.sh    # buf curl, curl and OpenTelemetry's SDK against the example servers
tools/transcoding_differential_check.sh  # the transcoding example's requests on connect-zig and on vanguard-go
tools/transcoding_showcase_check.sh      # Google's compliance suite, with Google's Go REST client
tools/coverage_check.sh   # every protobuf type against Go's runtime
tools/conformance_check.sh  # the connectrpc conformance suite against the server and client
tools/protovalidate_conformance_check.sh  # protovalidate's conformance harness
tools/interop_languages_check.sh  # Go, TypeScript, Python and Rust clients against the server
tools/interop_servers_check.sh    # the client against Go, TypeScript, Python and Rust servers
tools/perf_check.sh       # instructions of each benchmark operation against the baseline
tools/bench_check.sh      # the benchmark beside Go's and Rust's
tools/transcoding_bench_check.sh # the transcoded routes beside five other transcoders, one core each, on Linux
tools/scripts_check.sh    # ruff and ShellCheck over the Python and shell scripts, then their tests
tools/scripts_test.sh     # the unit tests of the Python and shell scripts alone
tools/complexity_check.sh # cognitive complexity 15 over the Python, Go, Rust and JavaScript
```
