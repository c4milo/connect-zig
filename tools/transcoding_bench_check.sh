#!/bin/sh
# The transcoding benchmark (design §8 step 52, decision 58): six HTTP transcoders, each on one
# core, over HTTP/1.1 in cleartext. connect-zig's routes on colibri.Server
# (tools/transcoding_bench/zig); vanguard-go on connect-go, and grpc-gateway with its handlers in
# the same process (tools/transcoding_bench/go); ASP.NET Core's gRPC JSON transcoding on Kestrel
# (tools/transcoding_bench/aspnet); Envoy's grpc_json_transcoder, whose upstream is the Go
# program's connect-go server on cores of its own; and rest_over_grpc over a tonic service, on
# hyper (tools/transcoding_bench/rust, step 59). Each holds the books of examples/transcoding,
# with the same rules, and answers the three calls of
# tools/transcoding_bench/transcoding_bench_calls.py.
#
#   tools/transcoding_bench_check.sh [quick] > report.md
#
# Each round starts each server again, in an order that turns by one each round, and sends each
# call once, with a list call that reaches the limit of page_size (step 62): the check fails unless
# each answer is status 200 with the call's message. Then h2load sends each call for 15 s as fast
# as the server answers, so that each server runs in its steady state: ASP.NET Core served about
# 45,000 calls a second for 25 s, then about 185,000, as .NET's tiered JIT compiled its code again
# (decision 58 as amended). Then, for each call, in an order that turns by one each round:
#
# - the peak: h2load sends the call on 64 connections as fast as the server answers, for 5 s
#   more, then for 10 s that count;
# - the climb, after three rounds of peaks and the same warm load: oha sends the call at fixed
#   rates, shares of the server's median peak, with its latency correction, 5 s a step, until a
#   step fails (tools/transcoding_bench/transcoding_bench_step.py). oha asks for no coding: by
#   default it asks for gzip, and connect-go then compresses each answer.
#
# The report (tools/transcoding_bench/transcoding_bench_report.py) gives the median of three rounds,
# with each round, and flags a result that breaks a rule of the method
# (transcoding_bench_method.py). The times report and never gate. `quick` runs one round of short
# runs, to try the check.
#
# It runs on Linux, where /proc gives a process's CPU time and peak memory. It needs h2load
# (nghttp2-client), buf, go, cargo, python3 and curl; H2LOAD and BUF name the first two. It
# downloads Envoy and oha, each pinned by SHA-256, and the .NET SDK, pinned by the SHA-512 that
# Microsoft states, into a cache, unless ENVOY, OHA and DOTNET name them. It builds connect-zig's
# server with -Drelease, the Go program, the ASP.NET Core program and the Rust program, each
# unless TRANSCODING_BENCH_ZIG, TRANSCODING_BENCH_GO, TRANSCODING_BENCH_ASPNET and
# TRANSCODING_BENCH_RUST name a build.
set -eu
cd "$(dirname "$0")/.."
export PYTHONDONTWRITEBYTECODE=1
envoy_version="1.40.2"
oha_version="1.17.0"
dotnet_version="11.0.100"
# The digest of each download, as GitHub states it for Envoy's and oha's release assets, and as
# .NET's release notes (release-metadata/11.0/releases.json) state it for the SDK.
case "$(uname -m)" in
    x86_64)
        envoy_arch=x86_64 oha_arch=amd64 dotnet_rid=linux-x64
        envoy_sha256=1d64506e25c1844f146162ddb2ece7010fa4e784faddb40a079021491f1f03cc
        oha_sha256=85c6eb98066b8c8bd513b2dd96fafd8f9863249ea653606bae1ca2e3a75c43d2
        dotnet_sha512=1bec9cca2ec689b1e80245b84f2b53c9441d1aa6daccf2ceb27490768bffa95954fa585bd275def31069d874d543d9ba9e6591fe9ade2dbd9f34ec5c0fd0050c
        ;;
    aarch64)
        envoy_arch=aarch_64 oha_arch=arm64 dotnet_rid=linux-arm64
        envoy_sha256=b9d6d1e06dd5838a3506de9f4deebad3de9a2ce6cadb87cd76222ca286213baf
        oha_sha256=0b360c858f6277a5fca691d38adbd2dbc8c344d049ddf1a12fee8a762351ea24
        dotnet_sha512=cfa248bb1377606e868602fb5b4d66fa16b7546156593937d1982f7f2142e6ded76d71c4a26efdab99f87c46ab40c3c672ab1b57ef7fa25449efe5b140a55af4
        ;;
    *)
        echo "transcoding_bench: no Envoy for $(uname -s) $(uname -m); run it on Linux" >&2
        exit 2
        ;;
esac
h2load="${H2LOAD:-h2load}"
buf="${BUF:-buf}"
servers="connect-zig vanguard-go grpc-gateway aspnet envoy rest_over_grpc"
# 64 connections, each with one call in flight, as HTTP/1.1 allows.
connections=64
rounds=3 settle_seconds=15 warm_seconds=5 peak_seconds=10 step_seconds=5
if [ "${1:-}" = quick ]; then
    rounds=1 settle_seconds=2 warm_seconds=2 peak_seconds=3 step_seconds=2
elif [ -n "${1:-}" ]; then
    echo "transcoding_bench: no mode named $1" >&2
    exit 2
fi
zig_port=18181
vanguard_port=18182
gateway_port=18183
aspnet_port=18184
envoy_port=18185
upstream_port=18186
rust_port=18187
# The server and the load on separate physical cores, as tools/fullstack/placement.py places
# them, and Envoy's upstream on the CPUs left
# (tools/transcoding_bench/transcoding_bench_placement.py).
read -r server_cpu load_cpus core_threads upstream_cpus <<PLACEMENT
$(python3 tools/transcoding_bench/transcoding_bench_placement.py)
PLACEMENT
if [ "${server_cpu}" != - ]; then
    server_pin="taskset -c ${server_cpu}" load_pin="taskset -c ${load_cpus}"
    upstream_pin="taskset -c ${upstream_cpus}" load_threads=2
    placement="each server on CPU ${server_cpu}, with ${core_threads} thread(s) a core; the load on CPUs ${load_cpus}; Envoy's upstream on CPUs ${upstream_cpus}"
else
    server_pin="" load_pin="" upstream_pin="" load_threads=1
    placement="no core pinned: the machine has fewer than 4 CPUs"
fi

cache="${XDG_CACHE_HOME:-${HOME}/.cache}/connect-zig"
# Downloads a program into the cache once, checked by its SHA-256, and prints its path.
fetch() {
    dir="${cache}/$1"
    if [ ! -x "${dir}/program" ]; then
        mkdir -p "${dir}"
        curl -sSfL --retry 3 -o "${dir}/download" "$2"
        echo "$3  ${dir}/download" | sha256sum -c - >&2
        mv "${dir}/download" "${dir}/program"
        chmod 0755 "${dir}/program"
    fi
    echo "${dir}/program"
}
envoy="${ENVOY:-$(fetch "envoy-${envoy_version}-${envoy_arch}" \
    "https://github.com/envoyproxy/envoy/releases/download/v${envoy_version}/envoy-${envoy_version}-linux-${envoy_arch}" \
    "${envoy_sha256}")}"
oha="${OHA:-$(fetch "oha-${oha_version}-${oha_arch}" \
    "https://github.com/hatoo/oha/releases/download/v${oha_version}/oha-linux-${oha_arch}" \
    "${oha_sha256}")}"
dotnet="${DOTNET:-}"
if [ -z "${dotnet}" ]; then
    dir="${cache}/dotnet-sdk-${dotnet_version}-${dotnet_rid}"
    if [ ! -x "${dir}/dotnet" ]; then
        mkdir -p "${dir}"
        curl -sSfL --retry 3 -o "${dir}.tar.gz" \
            "https://builds.dotnet.microsoft.com/dotnet/Sdk/${dotnet_version}/dotnet-sdk-${dotnet_version}-${dotnet_rid}.tar.gz"
        echo "${dotnet_sha512}  ${dir}.tar.gz" | sha512sum -c - >&2
        tar -xzf "${dir}.tar.gz" -C "${dir}"
        rm -f "${dir}.tar.gz"
    fi
    dotnet="${dir}/dotnet"
fi
export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1 DOTNET_SKIP_FIRST_TIME_EXPERIENCE=1
# The SDK runs without ICU, which a small Linux image lacks. The server needs none
# (InvariantGlobalization in its project).
export DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1

# The Go program, with the plugins and the modules its go.mod pins, built for this machine's CPU
# as tools/fullstack's receivers are (tools/host_cpu.sh), in the cache.
. tools/host_cpu.sh
go_server="${TRANSCODING_BENCH_GO:-}"
if [ -z "${go_server}" ]; then
    bin="${cache}/transcoding-bench-go-$(sha256sum tools/transcoding_bench/go/go.sum | cut -c1-12)-$(host_features)"
    mkdir -p "${bin}"
    (
        cd tools/transcoding_bench/go
        export GOFLAGS=-mod=readonly
        for plugin in google.golang.org/protobuf/cmd/protoc-gen-go \
            connectrpc.com/connect/v2/cmd/protoc-gen-connect-go \
            google.golang.org/grpc/cmd/protoc-gen-go-grpc \
            github.com/grpc-ecosystem/grpc-gateway/v2/protoc-gen-grpc-gateway; do
            go build -o "${bin}/${plugin##*/}" "${plugin}"
        done
        PATH="${bin}:${PATH}" "${buf}" generate
        go_build="$(go_level)"
        env ${go_build:+"${go_build}"} go build -o "${bin}/transcoding-bench-go" .
    ) >&2
    go_server="${bin}/transcoding-bench-go"
fi
# The ASP.NET Core program in Release, with the packages its lock file pins. The build keeps no
# MSBuild node and no compiler server, which would stay alive beside the servers.
aspnet_dll="${TRANSCODING_BENCH_ASPNET:-}"
if [ -z "${aspnet_dll}" ]; then
    bin="${cache}/transcoding-bench-aspnet-$(sha256sum tools/transcoding_bench/aspnet/packages.lock.json | cut -c1-12)"
    NUGET_PACKAGES="${cache}/nuget" "${dotnet}" publish tools/transcoding_bench/aspnet/TranscodingBench.csproj \
        -c Release -o "${bin}" -p:RestoreLockedMode=true -p:UseSharedCompilation=false \
        -nodeReuse:false --nologo -v quiet >&2
    aspnet_dll="${bin}/TranscodingBench.dll"
fi
# The Rust program in release, with the crates its Cargo.lock pins, built for this machine's CPU
# as the Go program is. Its build reads the schema's descriptors, Google's annotations among them.
rust_server="${TRANSCODING_BENCH_RUST:-}"
if [ -z "${rust_server}" ]; then
    target="${cache}/transcoding-bench-rust-target-$(host_features)"
    mkdir -p "${target}"
    # The descriptors move only when the schema does, so Cargo builds the crate again only then.
    # The benchmark serves library.proto alone, with its imports, and not covers.proto.
    "${buf}" build examples/transcoding/proto --path examples/transcoding/proto/library/v1/library.proto \
        --as-file-descriptor-set -o "${target}/library.new.binpb"
    cmp -s "${target}/library.new.binpb" "${target}/library.binpb" ||
        mv "${target}/library.new.binpb" "${target}/library.binpb"
    RUSTFLAGS="${rust_native}" LIBRARY_DESCRIPTORS="${target}/library.binpb" CARGO_TARGET_DIR="${target}" \
        cargo build --quiet --locked --release --manifest-path tools/transcoding_bench/rust/Cargo.toml >&2
    rust_server="${target}/release/transcoding-bench-rust"
fi
zig_server="${TRANSCODING_BENCH_ZIG:-}"
if [ -z "${zig_server}" ]; then
    zig build transcoding-bench-server -Drelease >&2
    zig_server=zig-out/bin/transcoding-bench-server
fi

work="$(mktemp -d)"
server_pid=""
upstream_pid=""
trap 'stop; rm -rf "${work}"' EXIT
# Envoy reads the schema's descriptors, Google's annotations among them. Its transcoder takes a
# `response_body` only for a field of type google.api.HttpBody, and refuses to start with
# ListBooks' rule. So Envoy reads a copy of the schema without that one line, and serves no list
# call (`skip_reason`).
schema=examples/transcoding/proto/library/v1/library.proto
cp -R examples/transcoding/proto "${work}/envoy-proto"
sed '/^ *response_body: "books"$/d' "${schema}" >"${work}/envoy-proto/library/v1/library.proto"
if [ "$(wc -l <"${schema}")" -ne "$(($(wc -l <"${work}/envoy-proto/library/v1/library.proto") + 1))" ]; then
    echo "transcoding_bench: ${schema} holds no line response_body: \"books\" to remove for Envoy" >&2
    exit 1
fi
"${buf}" build "${work}/envoy-proto" --path "${work}/envoy-proto/library/v1/library.proto" -o "${work}/library.binpb"
python3 tools/transcoding_bench/transcoding_bench_calls.py write "${work}"
calls="$(python3 tools/transcoding_bench/transcoding_bench_calls.py names)"
. tools/transcoding_bench/servers.sh
. tools/transcoding_bench/transcoding_bench_order.sh
: >"${work}/results"

# Why server $1 serves no call $2, or nothing when it serves it.
skip_reason() {
    case "$1 $2" in
        "envoy list") echo "its transcoder takes response_body only for a field of type google.api.HttpBody" ;;
    esac
}

# The calls that server $1 does not serve.
skipped_of() {
    for call in ${calls}; do
        [ -z "$(skip_reason "$1" "${call}")" ] || printf '%s ' "${call}"
    done
}

# h2load's calls of one call to one server for $3 seconds, with its report on standard output,
# and its log of each call in $4 when given.
peak_load() {
    server_port="$(port_of "$1")" path="$(cat "${work}/$2.path")"
    if [ -f "${work}/$2.json" ]; then
        ${load_pin} "${h2load}" --h1 -D "$3" -c "${connections}" -m 1 -t "${load_threads}" \
            -d "${work}/$2.json" -H 'content-type: application/json' ${4:+"--log-file=$4"} \
            "http://127.0.0.1:${server_port}${path}"
    else
        ${load_pin} "${h2load}" --h1 -D "$3" -c "${connections}" -m 1 -t "${load_threads}" \
            ${4:+"--log-file=$4"} "http://127.0.0.1:${server_port}${path}"
    fi
}

# One peak of a server and a call in round $3: a line of the results, or a failure.
peak_measure() {
    peak_load "$1" "$2" "${warm_seconds}" >"${work}/warm.txt"
    # h2load appends to its log, so each run starts with none.
    rm -f "${work}/calls.log"
    before="$(cpu_split "${server_pid}")"
    up_before="$([ -z "${upstream_pid}" ] || cpu_ticks "${upstream_pid}")"
    peak_load "$1" "$2" "${peak_seconds}" "${work}/calls.log" >"${work}/load.txt"
    after="$(cpu_split "${server_pid}")"
    up_after="$([ -z "${upstream_pid}" ] || cpu_ticks "${upstream_pid}")"
    # The server's user and system ticks during the peak (design §8 step 64).
    spent="$(printf '%s\n%s\n' "${before}" "${after}" |
        awk 'NR == 1 { user = $1; kernel = $2 } NR == 2 { print $1 - user, $2 - kernel }')"
    # "requests: <total> total, <started> started, <done> done, <succeeded> succeeded,
    # <failed> failed, <errored> errored, <timeout> timeout", and the count of each class of
    # status.
    wrong="$(awk '/^requests:/ { print $10 + $12 + $14 } /^status codes:/ { print $5 + $7 + $9 }' \
        "${work}/load.txt" | awk '{ sum += $1 } END { print sum + 0 }')"
    answered="$(awk '/^status codes:/ { print $3 }' "${work}/load.txt")"
    if [ "${wrong}" -ne 0 ] || [ "${answered:-0}" -eq 0 ]; then
        echo "transcoding_bench: $1, $2: ${wrong} calls failed or were not answered 2xx" >&2
        cat "${work}/load.txt" >&2
        return 1
    fi
    # h2load's log holds a line for each call: its start, its status, and its microseconds.
    latency="$(cut -f3 "${work}/calls.log" | sort -n | awk '
        { at[NR] = $1 }
        END { print at[rank(50)], at[rank(99)] }
        # The nearest rank: the smallest value at or above p percent of the calls.
        function rank(p, place) {
            place = int(NR * p / 100)
            return place < NR * p / 100 ? place + 1 : place
        }')"
    rate="$(awk '/^finished in/ { print $4 }' "${work}/load.txt")"
    upstream_ticks=-1
    [ -z "${up_before}" ] || upstream_ticks=$((up_after - up_before))
    # The calls that started in each half of the round, from the start of each call in
    # microseconds since the epoch: a server that changes its speed during the round is not in
    # its steady state.
    halves="$(cut -f1 "${work}/calls.log" | sort -n | awk '
        { at[NR] = $1 }
        END {
            middle = at[1] + (at[NR] - at[1]) / 2
            for (i = 1; i <= NR; i++) if (at[i] < middle) first++
            print first + 0, NR - first
        }')"
    echo "peak $3 $1 $2 ${rate} ${answered} ${latency} $(echo "${spent}" | awk '{ print $1 + $2 }') ${upstream_ticks} $(peak_kb "${server_pid}") ${halves} ${spent}"
}

# Saturated load of each call that server $1 serves, in the order of round $2, after it starts and
# before the check measures it: .NET's tiered JIT compiles its code again about 30 s after its
# process starts (decision 58 as amended).
settle() {
    for call in $(of_round "$2" "${calls}"); do
        [ -n "$(skip_reason "$1" "${call}")" ] || peak_load "$1" "${call}" "${settle_seconds}" >"${work}/settle.txt"
    done
}

# The climb of a server and a call in round $3: a line of the results for each step.
climb() {
    server_port="$(port_of "$1")" path="$(cat "${work}/$2.path")"
    peak="$(python3 tools/transcoding_bench/transcoding_bench_report.py peak "${work}/results" "$1" "$2")"
    # A server with no peak of the call failed it, and the check fails already.
    [ -n "${peak}" ] || return 0
    # The server started again for its climbs, and took its 15 s of each call (settle). The peak's
    # warm load runs too, so that each step finds the server as the peak found it.
    peak_load "$1" "$2" "${warm_seconds}" >"${work}/warm.txt"
    sleep 1
    while rate="$(python3 tools/transcoding_bench/transcoding_bench_step.py next "${work}/results" "$3" "$1" "$2" "${peak}")" &&
        [ -n "${rate}" ]; do
        busy_before="$([ -z "${load_pin}" ] || cpu_busy "${load_cpus}")"
        before="$(cpu_ticks "${server_pid}")"
        if [ -f "${work}/$2.json" ]; then
            ${load_pin} "${oha}" --no-tui --output-format json -z "${step_seconds}s" -q "${rate}" \
                --latency-correction --disable-compression -c "${connections}" --wait-ongoing-requests-after-deadline \
                -m POST -D "${work}/$2.json" -T application/json \
                "http://127.0.0.1:${server_port}${path}" >"${work}/step.json"
        else
            ${load_pin} "${oha}" --no-tui --output-format json -z "${step_seconds}s" -q "${rate}" \
                --latency-correction --disable-compression -c "${connections}" --wait-ongoing-requests-after-deadline \
                "http://127.0.0.1:${server_port}${path}" >"${work}/step.json"
        fi
        after="$(cpu_ticks "${server_pid}")"
        load_share=-1
        if [ -n "${busy_before}" ]; then
            load_share="$(echo "${busy_before} $(cpu_busy "${load_cpus}")" |
                awk '{ print ($4 > $2) ? ($3 - $1) / ($4 - $2) : 0 }')"
        fi
        step="$(python3 tools/transcoding_bench/transcoding_bench_step.py measure "${work}/step.json" "${rate}" \
            "${step_seconds}" "${load_share}")"
        echo "step $3 $1 $2 ${rate} ${step} $((after - before))" >>"${work}/results"
        # A step that failed may leave calls in the server's queue.
        case "${step}" in *pass*) ;; *) sleep 1 ;; esac
    done
}

status=0
for part in peak climb; do
    for round in $(seq 1 "${rounds}"); do
        for server in $(of_round "${round}" "${servers}"); do
            echo "transcoding_bench: ${part}, round ${round}, ${server}" >&2
            start "${server}" || { stop; status=1; continue; }
            # shellcheck disable=SC2046 # one call's name a word
            if ! python3 tools/transcoding_bench/transcoding_bench_calls.py probe "${server}" "$(port_of "${server}")" \
                $(skipped_of "${server}"); then
                stop
                status=1
                continue
            fi
            settle "${server}" "${round}"
            for call in $(of_round "${round}" "${calls}"); do
                reason="$(skip_reason "${server}" "${call}")"
                if [ -n "${reason}" ]; then
                    [ "${part}.${round}" != peak.1 ] || echo "skip ${server} ${call} ${reason}" >>"${work}/results"
                    continue
                fi
                if [ "${part}" = peak ]; then
                    peak_measure "${server}" "${call}" "${round}" >>"${work}/results" || status=1
                else
                    climb "${server}" "${call}" "${round}"
                fi
            done
            stop
        done
    done
done

commit="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
# A module's version in the Go program's go.mod.
go_module() { awk -v name="$1" '$1 == name { print $2 }' tools/transcoding_bench/go/go.mod; }
go_text="$(cd tools/transcoding_bench/go && go version | cut -d' ' -f3)"
aspnet_text="$(awk -F'"' '/Microsoft.AspNetCore.Grpc.JsonTranscoding/ { print $4 }' tools/transcoding_bench/aspnet/TranscodingBench.csproj)"
# A crate's version in the Rust program's Cargo.lock.
rust_crate() { awk -v name="name = \"$1\"" '$0 == name { getline; gsub(/"/, "", $3); print $3 }' tools/transcoding_bench/rust/Cargo.lock; }
rust_text="rest_over_grpc $(rust_crate rest_over_grpc) on tonic $(rust_crate tonic) and hyper $(rust_crate hyper), with $(rustc --version | cut -d' ' -f1-2)"
[ -n "${TRANSCODING_BENCH_RUST:-}" ] || rust_text="${rust_text}, built with LTO and target-cpu=native"
versions="connect-zig ${commit}; vanguard-go $(go_module connectrpc.com/vanguard) on connect-go $(go_module connectrpc.com/connect/v2) and grpc-gateway $(go_module github.com/grpc-ecosystem/grpc-gateway/v2), with ${go_text}; ASP.NET Core's transcoding ${aspnet_text} on .NET SDK ${dotnet_version}; Envoy ${envoy_version}; ${rust_text}"
python3 tools/transcoding_bench/transcoding_bench_report.py report "${work}/results" "$(getconf CLK_TCK)" \
    "$("${h2load}" --version | head -1)" "oha ${oha_version}" "${versions}" "${placement}" \
    "${rounds}" "${connections}" "${peak_seconds}" "${step_seconds}"
exit "${status}"
