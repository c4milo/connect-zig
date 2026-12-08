#!/bin/sh
# Sends the requests of tools/transcoding_differential/requests.txt to the transcoding example's
# library service and its covers on connect-zig and on vanguard-go, connectrpc's transcoder, and
# compares each status and each body: JSON, or the octets of a raw body with its Content-Type
# (decision 57, design §8 steps 47 and 66).
#
#   tools/transcoding_differential_check.sh
#
# connect-zig's side is the socket server, zig-out/bin/eliza-server, over TLS under the test
# identity. The reference is tools/transcoding_differential/reference: the same service in Go, on
# vanguard-go v0.6.0 and connect-go v2, in cleartext.
# tools/transcoding_differential/transcoding_compare.py sends each request to both servers and
# compares the two answers. A request whose answers differ on purpose is in the list with its
# reason. It needs buf, or BUF naming it, go and python3.
set -eu
cd "$(dirname "$0")/.."
buf="${BUF:-buf}"
export GOFLAGS=-mod=readonly
zig build
work="$(mktemp -d)"
zig_server=""
reference=""
trap 'kill ${zig_server} ${reference} 2>/dev/null || true; wait 2>/dev/null || true; rm -rf "${work}"' EXIT
# The Go plugins and the reference, built at the versions that go.mod pins.
(
    cd tools/transcoding_differential/reference
    go build -o "${work}/protoc-gen-go" google.golang.org/protobuf/cmd/protoc-gen-go
    go build -o "${work}/protoc-gen-connect-go" connectrpc.com/connect/v2/cmd/protoc-gen-connect-go
    PATH="${work}:${PATH}" "${buf}" generate
    go build -o "${work}/reference" .
)
# Port 0: the kernel picks a free port, which each server prints.
zig-out/bin/eliza-server 0 >"${work}/zig.log" 2>&1 &
zig_server=$!
"${work}/reference" >"${work}/reference.log" 2>&1 &
reference=$!
# Prints the port that the server whose log is $1 listens on.
port_of() {
    for _ in $(seq 1 50); do
        port="$(sed -n 's/^listening on port \([0-9]*\)$/\1/p' "$1")"
        if [ -n "${port}" ]; then
            echo "${port}"
            return 0
        fi
        sleep 0.1
    done
    echo "a server printed no port" >&2
    cat "$1" >&2
    return 1
}
zig_port="$(port_of "${work}/zig.log")"
reference_port="$(port_of "${work}/reference.log")"
python3 -B tools/transcoding_differential/transcoding_compare.py tools/transcoding_differential/requests.txt \
    "https://127.0.0.1:${zig_port}" examples/harness/tls/ca.pem "http://127.0.0.1:${reference_port}"
