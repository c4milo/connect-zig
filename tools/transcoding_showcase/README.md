# The transcoding showcase check

`tools/transcoding_showcase_check.sh` calls connect-zig's transcoded routes with a client that
Google wrote ([decision 57](../../docs/decisions.md); design §8 step 48).

[gapic-showcase](https://github.com/googleapis/gapic-showcase) is the API that each of Google's
client generators proves its code against. Its `Compliance` service holds a `google.api.http`
rule of each kind. Its compliance suite holds 53 calls: 12 requests, each through the methods of
its group. A call sends a message in a body, in a query, or in a path.

The check serves the service on connect-zig, and calls it with the Go REST client that Google's
generator wrote for it. The server answers each request with the message it read. A call passes
when that message equals the one the client sent, as Google's own check of a generator requires.

## What the folder holds

| Path | What it is |
| --- | --- |
| `proto/` | A copy of `compliance.proto` from gapic-showcase v0.45.0, with its license |
| `gen/` | The Zig code that `tools/generate_check.sh` writes from `proto/` |
| `main.zig`, `compliance.zig` | `showcase-server`: the service on `colibri.Server`, over TLS |
| `client/` | The Go program that runs the suite through Google's client, and its tests |
| `known_failing.txt` | The calls that fail on purpose, each with its reason and its status |

`compliance.proto` is under the Apache 2.0 license in
[LICENSE](proto/google/showcase/LICENSE). The copy has no change. The Go client reads the suite
from the gapic-showcase module that `client/go.mod` pins, so the tree holds no copy of it.

## Run it

```sh
tools/transcoding_showcase_check.sh
```

It needs go. It runs the client's unit tests, then the suite over HTTP/1.1, over HTTP/2, and over
HTTP/3. Go's standard client holds no HTTP/3, so the h3 run sends Google's client through the
transport of [quic-go](https://github.com/quic-go/quic-go). The check prints one line for each
call and one total for each HTTP version:

```text
h3: 53 calls: 51 passed, 2 listed, 0 failed
```

To call the server by hand, start it with `zig build run-showcase-server -- 8443`.

## The calls that fail on purpose

Two calls of the 53 fail against connect-zig, and `known_failing.txt` gives the reason of each.
The check fails when a call of the list passes, or fails with another status.

- Google's Go client writes a path value with each "/" that the value holds. One request holds a
  "/" in the value of a variable of one segment. http.proto says that such a variable takes one
  segment, so connect-zig answers 404. Google's showcase server takes the path, because it
  matches each variable with a pattern that takes a "/".
- Google's Go client writes the path of a method's first rule alone. One request fits the
  method's second rule and not the first. Google's showcase server refuses that call too.
