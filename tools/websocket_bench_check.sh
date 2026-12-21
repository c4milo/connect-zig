#!/bin/sh
# Times Connect over WebSocket in two builds of the streaming example's server, the previous tag's
# and this commit's, in turns on one machine (docs/benchmarks.md, "Connect over WebSocket";
# decision 62). Each build serves Chat, a bidirectional call, over TLS, and
# tools/websocket_bench/load calls it in two ways:
#
# - throughput: a closed loop of `connections` calls, each with a fixed count of messages in
#   flight;
# - latency: an open loop at a fixed rate, timed from each message's planned instant.
#
#   tools/websocket_bench_check.sh [--quick] [base]
#
# The base is the newest v* tag that HEAD's parent reaches, as tools/charts_previous.sh finds it,
# or the tag that the argument names. First the load's own checks run: gofmt, go vet and its
# tests. Round 0 runs the closed loop of each build once: it warms the machine, and 5% of the
# lower peak of the two builds sets the rate of each latency run. Then `rounds` rounds run both
# builds, and the order of the two builds flips each round. The script prints the log's head with
# the rates, a row for each round, build and message, then tools/websocket_rounds.py's summary.
# `--quick` runs one short round, a smoke test.
#
# It needs zig, go, and git with the tags. The base's tree comes from `git archive`, so a run that
# stops leaves nothing in the repository. Where the machine has 4 CPUs or more, taskset pins the
# server and the load to their own cores (tools/fullstack/placement.py).
set -eu
cd "$(dirname "$0")/.."
root="$(pwd)"
go="${GO:-go}"
rounds=3
seconds=10
warm_seconds=2
if [ "${1:-}" = "--quick" ]; then
    rounds=1 seconds=2 warm_seconds=1
    shift
fi
base="${1:-$(git describe --tags --abbrev=0 --match 'v*' HEAD^ 2>/dev/null || true)}"
if [ -z "${base}" ]; then
    echo "websocket_bench_check.sh: no v* tag comes before HEAD; name a base" >&2
    exit 1
fi
# The calls at once, which the streaming example's router holds at most (examples/streaming/src/
# constants.zig, `requests`).
connections=8
# The octets of each message's text, by message. The handler's echo adds 6 octets, and the
# longest text it writes is 4,096 octets (examples/streaming/src/service/constants.zig).
small=64
medium=1024
messages="small medium"
# The messages each call keeps in flight, by message: `in_flight` in the closed loop, and
# `window` at most in the open loop. A message that finds the window full waits, and its time
# still counts from its planned instant. The echoes on their way must fit in the call's response
# memory: the load allows (16384 - 1024) / the echo's wire length at most. 16,384 octets is
# `response_bytes` (examples/streaming/src/constants.zig), and the load keeps 1,024 of them for
# the 101's header lines, the M message and a Pong. That bound is 204 for small and 14 for medium.
small_in_flight=16 small_window=64
medium_in_flight=12 medium_window=12
work="$(mktemp -d)"
cleanup() {
    [ -z "${server_pid:-}" ] || kill "${server_pid}" 2>/dev/null || true
    rm -rf "${work}"
}
trap cleanup EXIT

# The load's own checks, before any build: gofmt lists no file, go vet finds nothing, and the
# tests pass. Their output goes to standard error, since standard output is the log.
(
    cd tools/websocket_bench/load
    unformatted="$("$("${go}" env GOROOT)/bin/gofmt" -l .)"
    if [ -n "${unformatted}" ]; then
        echo "websocket_bench_check.sh: gofmt changes these files of tools/websocket_bench/load:" >&2
        echo "${unformatted}" >&2
        exit 1
    fi
    "${go}" vet ./...
    "${go}" test ./... >&2
)

# Builds the streaming example's server of the tree $1 into the prefix $2, in ReleaseSafe, as
# tools/browser_demo builds it.
build_server() {
    (cd "$1/examples/streaming" && zig build -Drelease -p "$2" >&2)
}
if ! git rev-parse --verify --quiet "${base}^{commit}" >/dev/null; then
    echo "websocket_bench_check.sh: ${base} names no commit" >&2
    exit 1
fi
mkdir "${work}/base-tree"
git archive "${base}" | tar -x -C "${work}/base-tree"
build_server "${work}/base-tree" "${work}/base"
build_server "${root}" "${work}/change"
. tools/host_cpu.sh
go_build="$(go_level)"
(cd tools/websocket_bench/load && env ${go_build:+"${go_build}"} "${go}" build -o "${work}/load" .)

# The server on one core and the load on two others, which share no core with it, as
# tools/fullstack_check.sh places them.
read -r server_cpu load_cpus core_threads <<PLACEMENT
$(python3 tools/fullstack/placement.py)
PLACEMENT
pin_server="" pin_load=""
if [ "${server_cpu}" != "-" ]; then
    pin_server="taskset -c ${server_cpu}" pin_load="taskset -c ${load_cpus}"
    placement="each server on CPU ${server_cpu}, with ${core_threads} thread(s) a core; the load on CPUs ${load_cpus}"
else
    placement="no core pinned: the machine has fewer than 4 CPUs"
fi

# Starts the server of build $1, and sets `server_pid` and `port`.
start_server() {
    log="${work}/$1-server.log"
    ${pin_server} "${work}/$1/bin/streaming-server" 0 >"${log}" 2>&1 &
    server_pid=$!
    port=""
    # Bounded: 300 waits of 0.1 s.
    for _ in $(seq 300); do
        port="$(sed -n 's/^listening on port \([0-9]*\)$/\1/p' "${log}")"
        [ -z "${port}" ] || return 0
        kill -0 "${server_pid}" 2>/dev/null || break
        sleep 0.1
    done
    echo "websocket_bench_check.sh: the $1 build printed no port:" >&2
    cat "${log}" >&2
    exit 1
}

stop_server() {
    kill "${server_pid}"
    wait "${server_pid}" 2>/dev/null || true
    server_pid=""
}

# The value of the key $2 in the load's output $1, as `key=value`.
field() {
    printf '%s\n' "$1" | tr ' ' '\n' | sed -n "s/^$2=//p" | head -n 1
}

# Runs the load against build $1 in mode $2 with the settings of `settings_of`, and the rate $3
# in mode `latency`, and prints the load's output.
load() {
    tree="${root}"
    [ "$1" = change ] || tree="${work}/base-tree"
    ${pin_load} "${work}/load" -addr "127.0.0.1:${port}" -ca "${tree}/examples/harness/tls/ca.pem" \
        -mode "$2" -size "${size}" -connections "${connections}" -in-flight "${in_flight}" -window "${window}" \
        -rate "${3:-0}" -warmup "${warm_seconds}s" -duration "${seconds}s"
}

# Sets `size`, `in_flight` and `window` to the values of message $1.
settings_of() {
    case "$1" in
        small) size="${small}" in_flight="${small_in_flight}" window="${small_window}" ;;
        medium) size="${medium}" in_flight="${medium_in_flight}" window="${medium_window}" ;;
    esac
}

# Runs round $1 of build $2: each message's closed loop, and after round 0 its open loop.
run_build() {
    start_server "$2"
    for message in ${messages}; do
        settings_of "${message}"
        output="$(load "$2" throughput)"
        rate_cell="–" p50="–" p99="–" p999="–"
        throughput="$(field "${output}" messages_per_second)"
        if [ "$1" -eq 0 ]; then
            printf '%s\n' "${throughput}" >"${work}/peak-$2-${message}"
        else
            rate_cell="$(cat "${work}/rate-${message}")"
            output="$(load "$2" latency "${rate_cell}")"
            p50="$(field "${output}" p50_us)" p99="$(field "${output}" p99_us)" p999="$(field "${output}" p999_us)"
        fi
        echo "| $1 | $2 | ${message} | ${throughput} | ${rate_cell} | ${p50} | ${p99} | ${p999} |"
    done
    stop_server
}

# Prints the log's head, then a row for each round, build and message. Round 0 runs first, since
# the head names the rates that it sets.
measure() {
    run_build 0 base >"${work}/round-0"
    run_build 0 change >>"${work}/round-0"
    # 5% of the lower peak of the two builds. On the Mac the open loop's knee lay near 12% of the
    # closed loop's peak: each write of the open loop carries few messages, and the server pays
    # for each write. At 25% and 50% the server's core was full, and the times were its queue's.
    rates=""
    for message in ${messages}; do
        awk '{ if (low == "" || $1 < low) low = $1 } END { printf "%.0f\n", low * 0.05 }' \
            "${work}/peak-base-${message}" "${work}/peak-change-${message}" >"${work}/rate-${message}"
        rates="${rates:+${rates}, }${message} $(cat "${work}/rate-${message}")/s"
    done
    machine="$(lscpu 2>/dev/null | sed -n 's/^Model name:[[:space:]]*//p' | head -n 1)"
    [ -n "${machine}" ] || machine="$(sysctl -n machdep.cpu.brand_string 2>/dev/null || echo unknown)"
    echo "Machine: ${machine}, $(uname -m)"
    echo "Base: ${base}, commit $(git rev-parse --short "${base}^{commit}"); change: commit $(git rev-parse --short HEAD)"
    echo "Messages: small ${small} octets, medium ${medium} octets of text, protobuf binary codec"
    echo "Load: tools/websocket_bench/load, $("${go}" version | cut -d' ' -f3); ${connections} calls;" \
        "in flight on each, in the closed loop and at most in the open loop: small ${small_in_flight}" \
        "and ${small_window}, medium ${medium_in_flight} and ${medium_window};" \
        "${warm_seconds} s of warm-up, then ${seconds} s"
    echo "Rates: ${rates} in the open loop, 5% of the lower peak of round 0"
    echo "Placement: ${placement}"
    echo
    echo "| round | build | message | messages/s | rate /s | p50 µs | p99 µs | p99.9 µs |"
    echo "| --- | --- | --- | ---: | ---: | ---: | ---: | ---: |"
    cat "${work}/round-0"
    for round in $(seq "${rounds}"); do
        if [ $((round % 2)) -eq 1 ]; then
            run_build "${round}" base
            run_build "${round}" change
        else
            run_build "${round}" change
            run_build "${round}" base
        fi
    done
}

measure >"${work}/log"
cat "${work}/log"
echo
python3 tools/websocket_rounds.py "${work}/log"
