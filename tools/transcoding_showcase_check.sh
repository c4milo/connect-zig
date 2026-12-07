#!/bin/sh
# Calls the Compliance service of gapic-showcase on connect-zig with the Go REST client that
# Google's generator wrote for it, over the 53 calls of gapic-showcase's compliance suite
# (decision 57, design §8 step 48).
#
#   tools/transcoding_showcase_check.sh
#
# connect-zig's side is zig-out/bin/showcase-server, over TLS under the test identity. The client
# is tools/transcoding_showcase/client, on gapic-showcase v0.45.0. It runs the suite over HTTP/1.1,
# over HTTP/2, and over HTTP/3 with quic-go's transport, and requires each answer to hold the
# request that the client sent. A call that
# fails on purpose is in tools/transcoding_showcase/known_failing.txt with its reason. The script
# runs the client's unit tests first. It needs go.
set -eu
cd "$(dirname "$0")/.."
export GOFLAGS=-mod=readonly
zig build
work="$(mktemp -d)"
server=""
trap 'kill ${server} 2>/dev/null || true; wait 2>/dev/null || true; rm -rf "${work}"' EXIT
# The client's own tests, then the client, built at the versions that go.mod pins.
(cd tools/transcoding_showcase/client && go test ./... && go build -o "${work}/client" .)
# Port 0: the kernel picks a free port, which the server prints.
zig-out/bin/showcase-server 0 >"${work}/server.log" 2>&1 &
server=$!
port=""
for _ in $(seq 1 50); do
    port="$(sed -n 's/^listening on port \([0-9]*\)$/\1/p' "${work}/server.log")"
    [ -z "${port}" ] || break
    sleep 0.1
done
if [ -z "${port}" ]; then
    echo "the server printed no port" >&2
    cat "${work}/server.log" >&2
    exit 1
fi
"${work}/client" "https://127.0.0.1:${port}" examples/harness/tls/ca.pem tools/transcoding_showcase/known_failing.txt
