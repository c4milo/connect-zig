#!/bin/sh
# A probe of the branch claude/websocket-p99-probe alone, not for main. In the tag run of v0.14.0,
# the x86-64 runner's WebSocket p99 split in two: near 40 µs, or 200 to 430 µs, in both builds.
# The second server of each round was slow each time. This probe runs HEAD's streaming server in
# 12 lifetimes, in blocks of 3 that alternate two placements:
#
# - A: tools/fullstack/placement.py's, the server beside CPU 0, which runs the scripts;
# - B: the server on a core away from CPU 0, its sibling idle; the load on two other CPUs.
#
# Each lifetime runs the bench's sequence: each message's closed loop, then its open loop. Around
# each open loop it records each CPU's busy, steal and softirq share, the server's time on the run
# queue, and the four other processes that took the most CPU time.
set -eu
cd "$(dirname "$0")/.."
root="$(pwd)"
# The split showed on an AMD EPYC 9V45 alone, so the probe runs there alone and stops at once on
# any other model.
model="$(lscpu | sed -n 's/^Model name:[[:space:]]*//p' | head -n 1)"
case "${model}" in
    *"AMD EPYC 9V45"*) ;;
    *)
        echo "Machine: ${model}, $(uname -m): not the AMD EPYC 9V45, so the probe stops"
        exit 0
        ;;
esac
go="${GO:-go}"
seconds=10 warm_seconds=2 connections=8
small=64 medium=1024
small_in_flight=16 small_window=64
medium_in_flight=12 medium_window=12
work="$(mktemp -d)"
cleanup() {
    [ -z "${server_pid:-}" ] || kill "${server_pid}" 2>/dev/null || true
    rm -rf "${work}"
}
trap cleanup EXIT

(cd examples/streaming && zig build -Drelease -p "${work}/change" >&2)
(cd tools/websocket_bench/load && "${go}" build -o "${work}/load" .)

echo "Machine: $(lscpu | sed -n 's/^Model name:[[:space:]]*//p' | head -n 1), $(uname -m)," \
    "$(nproc) CPUs, kernel $(uname -r)"
printf 'Siblings:'
for cpu in /sys/devices/system/cpu/cpu[0-9]*; do
    printf ' %s=%s' "${cpu##*/}" "$(cat "${cpu}/topology/thread_siblings_list")"
done
echo
echo "Load average before: $(cat /proc/loadavg)"
echo "Busiest processes before:"
ps -eo pid,psr,pcpu,comm --sort=-pcpu | head -n 8

read -r a_server a_load _ <<EOF
$(python3 tools/fullstack/placement.py)
EOF
read -r b_server b_load <<EOF
$(python3 -c '
root = "/sys/devices/system/cpu"
def cpus(text):
    found = []
    for part in text.strip().split(","):
        low, _, high = part.partition("-")
        found += range(int(low), int(high or low) + 1)
    return found
online = cpus(open(root + "/online").read())
core0 = cpus(open(root + "/cpu0/topology/thread_siblings_list").read())
server = min(cpu for cpu in online if cpu not in core0)
core = cpus(open(root + "/cpu%d/topology/thread_siblings_list" % server).read())
print(server, ",".join(str(cpu) for cpu in [cpu for cpu in online if cpu not in core][:2]))
')
EOF
echo "Placement A: server on CPU ${a_server}, load on CPUs ${a_load}"
echo "Placement B: server on CPU ${b_server}, load on CPUs ${b_load}"

# Starts the server on CPU $1, and sets `server_pid` and `port`.
start_server() {
    log="${work}/server.log"
    taskset -c "$1" "${work}/change/bin/streaming-server" 0 >"${log}" 2>&1 &
    server_pid=$!
    port=""
    for _ in $(seq 300); do
        port="$(sed -n 's/^listening on port \([0-9]*\)$/\1/p' "${log}")"
        [ -z "${port}" ] || return 0
        kill -0 "${server_pid}" 2>/dev/null || break
        sleep 0.1
    done
    echo "websocket_probe.sh: the server printed no port:" >&2
    cat "${log}" >&2
    exit 1
}

stop_server() {
    kill "${server_pid}"
    wait "${server_pid}" 2>/dev/null || true
    server_pid=""
}

field() {
    printf '%s\n' "$1" | tr ' ' '\n' | sed -n "s/^$2=//p" | head -n 1
}

settings_of() {
    case "$1" in
        small) size="${small}" in_flight="${small_in_flight}" window="${small_window}" ;;
        medium) size="${medium}" in_flight="${medium_in_flight}" window="${medium_window}" ;;
    esac
}

# Runs the load on CPUs $1 in mode $2 at the rate $3.
load() {
    taskset -c "$1" "${work}/load" -addr "127.0.0.1:${port}" \
        -ca "${root}/examples/harness/tls/ca.pem" -mode "$2" -size "${size}" \
        -connections "${connections}" -in-flight "${in_flight}" -window "${window}" \
        -rate "${3:-0}" -warmup "${warm_seconds}s" -duration "${seconds}s"
}

# The rates: 5% of one closed loop of each message, on placement A, as the bench's round 0 sets.
start_server "${a_server}"
for message in small medium; do
    settings_of "${message}"
    peak="$(field "$(load "${a_load}" throughput)" messages_per_second)"
    awk -v peak="${peak}" 'BEGIN { printf "%.0f\n", peak * 0.05 }' >"${work}/rate-${message}"
    echo "Rate of ${message}: $(cat "${work}/rate-${message}")/s, 5% of ${peak}/s"
done
stop_server

echo
echo "| n | at | placement | message | p50 µs | p99 µs | p99.9 µs | max µs | own late p99.9 µs | late share | server | CPUs: busy/steal/softirq | other processes |"
echo "| --- | --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- | --- | --- |"
n=0
for placement in A B A B; do
    if [ "${placement}" = A ]; then server_cpu="${a_server}" load_cpus="${a_load}"; else server_cpu="${b_server}" load_cpus="${b_load}"; fi
    for _ in 1 2 3; do
        n=$((n + 1))
        start_server "${server_cpu}"
        for message in small medium; do
            settings_of "${message}"
            load "${load_cpus}" throughput >/dev/null
            python3 tools/websocket_probe_stats.py snap "${server_pid}" "${work}/before"
            at="$(date -u +%H:%M:%S)"
            output="$(load "${load_cpus}" latency "$(cat "${work}/rate-${message}")")"
            python3 tools/websocket_probe_stats.py snap "${server_pid}" "${work}/after"
            counters="$(python3 tools/websocket_probe_stats.py diff "${work}/before" "${work}/after" "${server_pid}" "${load_cpus}")"
            echo "| ${n} | ${at} | ${placement} | ${message} | $(field "${output}" p50_us) | $(field "${output}" p99_us) |" \
                "$(field "${output}" p999_us) | $(field "${output}" max_us) | $(field "${output}" own_late_p999_us) |" \
                "$(field "${output}" late_share) | ${counters} |"
        done
        stop_server
    done
done
echo
echo "Load average after: $(cat /proc/loadavg)"
