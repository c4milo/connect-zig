#!/bin/sh
# The example's check on real sockets, which `zig build test` runs: it starts the server on port
# 0, then calls it with curl over TLS. A call that waits holds no other call back.
#
#   check.sh <waiting-server> <ca.pem>
set -eu
server_binary="$1"
ca="$2"
folder="$(mktemp -d)"
server_pid=""
trap '[ -n "${server_pid}" ] && kill "${server_pid}" 2>/dev/null; rm -rf "${folder}"' EXIT
"${server_binary}" 0 2>"${folder}/log" &
server_pid=$!
# The server's first line names its port. 100 tries of 0.1 s wait 10 s at most.
port=""
for _ in $(seq 1 100); do
    port="$(sed -n 's/^listening on port \([0-9][0-9]*\)$/\1/p' "${folder}/log")"
    [ -n "${port}" ] && break
    sleep 0.1
done
if [ -z "${port}" ]; then
    cat "${folder}/log" >&2
    echo "the server printed no port" >&2
    exit 1
fi

# call <http version> <method> <message> [curl option...]
call() {
    version="$1"
    path="$2"
    message="$3"
    shift 3
    curl -sS --max-time 10 "--${version}" --cacert "${ca}" --json "${message}" "$@" \
        "https://127.0.0.1:${port}/waiting.v1.BoardService/${path}"
}

expect() {
    if [ "$2" != "$3" ]; then
        echo "$1 read $2, and not $3" >&2
        exit 1
    fi
}

late='{"code":"deadline_exceeded","message":"the call passed its deadline"}'
for version in http1.1 http2; do
    # The board is empty in the first round, and holds one note in the second.
    if [ "${version}" = http1.1 ]; then after=0; else after=1; fi
    next=$((after + 1))
    # No note comes, so the client's timeout of 100 ms ends the call.
    expect "a late call" "$(call "${version}" WaitForNote "{\"afterId\":${after}}" -H 'connect-timeout-ms: 100')" "${late}"
    call "${version}" WaitForNote "{\"afterId\":${after}}" >"${folder}/waited" &
    waited_pid=$!
    # A client that leaves stops its handler.
    call "${version}" WaitForNote "{\"afterId\":${after}}" --max-time 0.2 >/dev/null 2>&1 || true
    if [ -s "${folder}/waited" ]; then
        echo "a call answered before its note was there" >&2
        exit 1
    fi
    note="{\"note\":{\"id\":\"${next}\",\"text\":\"over ${version}\"}}"
    expect "Publish" "$(call "${version}" Publish "{\"text\":\"over ${version}\"}")" "${note}"
    wait "${waited_pid}"
    expect "the call that waited" "$(cat "${folder}/waited")" "${note}"
done
kill "${server_pid}"
wait "${server_pid}" 2>/dev/null || true
server_pid=""
echo "waiting: curl's calls waited over h11 and h2, and each answered once its note was there"
