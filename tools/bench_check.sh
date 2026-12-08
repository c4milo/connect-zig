#!/bin/sh
# Runs the protobuf benchmark in Zig (`zig build bench`), in Go (bench/go) and, when cargo is on
# the path, in Rust (bench/rust, on Buffa). It checks that each baseline encodes each message to
# the same bytes as Zig and decodes it to the same walk sum, and that each routed call, through
# connect-go and connect-rust, answers with the same octets. It prints the tables side by side.
# `--quick` passes on to every program. It needs go on the path, or GO naming it; the Rust
# program also needs buf, or BUF naming it, for the descriptor set its build compiles.
#
# The programs run in `rounds` rounds, each in an order rotated by one, so a runner that drifts
# does not always slow the same language. Each cell of the table is the round whose time is the
# median (tools/bench_median.py). Each program checks its octets in the first round alone.
set -eu
cd "$(dirname "$0")/.."
go="${GO:-go}"
cargo="${CARGO:-cargo}"
buf="${BUF:-buf}"
quick=""
rounds=3
if [ "${1:-}" = "--quick" ]; then
    quick="--quick"
    rounds=1
fi
scratch="$(mktemp -d)"
trap 'rm -rf "${scratch}"' EXIT

# The CPU's features: the first CPU's `flags` line on x86-64, and its `Features` line on aarch64.
# Runners that report the same model have different features, so a hash of them names a machine
# better than the model does.
cpu_features="$(sed -n -e 's/^flags[[:space:]]*: //p' -e 's/^Features[[:space:]]*: //p' /proc/cpuinfo 2>/dev/null |
    head -n 1 | sha256sum | cut -c1-12)"

# The CPU's model, which the report names, so two runs' times compare only on the same kind of
# machine (docs/performance.md). lscpu names an arm64 core that /proc/cpuinfo leaves unnamed, and
# macOS has neither.
cpu_model() {
    if command -v lscpu >/dev/null 2>&1; then
        lscpu | sed -n 's/^Model name:[[:space:]]*//p' | head -n 1
    elif [ "$(uname -s)" = "Darwin" ]; then
        sysctl -n machdep.cpu.brand_string
    else
        echo "unknown"
    fi
}

# The CPU Zig builds for: its model and the features it read from this machine. On aarch64 they
# come from the CPU's ID registers, not from the model, so `-Dcpu` with the model alone builds
# other code. The line comes before the builds, so a build that fails still names its CPU.
zig_cpu="$(zig build-exe --show-builtin 2>/dev/null | sed -n '/pub const cpu/,/})/p' |
    sed -n -e 's/.*\.cpu\.\([a-z0-9_]*\),$/\1/p' -e 's/^ *\.\([a-z0-9_]*\),$/+\1/p' | tr -d '\n')"
echo "Zig CPU: ${zig_cpu}"
# Zig 0.16's native aarch64 CPU leaves out the architecture version and the model's tuning
# features, since no ID register it reads holds them. On the arm64 runner's Neoverse-N2, LLVM then
# failed to build bench-call ("fixup value out of range"), and built it with `v8a` and
# `use_postra_scheduler` back. So on aarch64 Linux the benchmarks build for the detected model,
# with the features LLVM gives it.
cpu_option=""
if [ "$(uname -s)-$(uname -m)" = "Linux-aarch64" ]; then
    cpu_option="-Dcpu=${zig_cpu%%+*}"
    echo "Zig builds for: ${zig_cpu%%+*}, the model's features"
fi
# Go builds for the highest level of this CPU that it names, as Zig and Rust build for the CPU.
. tools/host_cpu.sh
go_build="$(go_level)"
(cd bench/go && env ${go_build:+"${go_build}"} "${go}" build -o "${scratch}/bench-go" .)
baselines="go"
if command -v "${cargo}" >/dev/null 2>&1; then
    "${buf}" build bench/proto --as-file-descriptor-set -o "${scratch}/bench.binpb"
    # Cargo's build lives outside the repository, as interop/rust/run.sh keeps its own. It runs
    # from bench/rust, whose .cargo/config.toml builds for this machine's CPU, as Zig does.
    # The build targets this machine's CPU, and CI caches the directory across runners, so the
    # directory is named for the CPU's features: a build from a CPU with other features stops on
    # an instruction this one lacks (SIGILL), as a build script did on CI run 62.
    target="${XDG_CACHE_HOME:-${HOME}/.cache}/connect-zig/bench-rust-target-${cpu_features}"
    (cd bench/rust && BENCH_DESCRIPTORS="${scratch}/bench.binpb" CARGO_TARGET_DIR="${target}" \
        "${cargo}" build --quiet --locked --release)
    bench_rust="${target}/release/bench-rust"
    baselines="go rust"
else
    echo "cargo is not on the path: the Rust columns read absent" >&2
fi

# One language's program in a round, into `<language>-<round>.md`; the first round also writes
# the octets each check compares.
run_bench() {
    write=""
    [ "$2" -eq 1 ] && write="--write ${scratch}/$1"
    # shellcheck disable=SC2086 # write holds an option and its path, which split into two words
    case "$1" in
        zig) zig build bench ${cpu_option:+"${cpu_option}"} -- ${quick} ${write} ;;
        go) "${scratch}/bench-go" ${quick} ${write} ;;
        rust) "${bench_rust}" ${quick} ${write} ;;
    esac >"${scratch}/$1-$2.md"
}
for round in $(seq 1 "${rounds}"); do
    # The languages rotated left by one more each round: zig go rust, then go rust zig.
    order="$(echo "zig ${baselines}" | awk -v by="$((round - 1))" \
        '{ for (i = 0; i < NF; i++) printf "%s ", $((i + by) % NF + 1) }')"
    for language in ${order}; do
        echo "bench: round ${round}, ${language}" >&2
        run_bench "${language}" "${round}"
    done
done
for language in zig go rust; do
    if [ -f "${scratch}/${language}-1.md" ]; then
        python3 tools/bench_median.py "${scratch}/${language}"-*.md >"${scratch}/${language}.md"
    else
        : >"${scratch}/${language}.md"
    fi
done

status=0
for baseline in ${baselines}; do
    label="Go"
    [ "${baseline}" = "rust" ] && label="Rust"
    # Each message's encoding and walk sum, then each routed call's reply (bench/call.zig).
    files=""
    for message in small medium large deep varints strings tree packed; do
        files="${files} ${message}.bin ${message}.sum"
    done
    for message in small medium; do
        files="${files} ${message}.connect.reply ${message}.grpc.reply"
    done
    for file in ${files}; do
        if cmp -s "${scratch}/zig/${file}" "${scratch}/${baseline}/${file}"; then
            echo "${file}: Zig and ${label} match"
        else
            echo "${file}: Zig and ${label} differ" >&2
            status=1
        fi
    done
done
# Each row the Zig table must hold: every operation of every message, and each routed call. A
# program that wrote over another's output would leave rows out, as bench/call_main.zig did from
# CI's run 141 to run 159: Zig 0.16's `File.writer` writes a file from its start.
expected_rows() {
    for message in small medium large deep varints strings tree packed; do
        for operation in "binary encode" "binary decode" "binary decode+walk" \
            "JSON encode" "JSON decode" "JSON decode+walk"; do
            echo "| ${message} | ${operation} |"
        done
    done
    for message in small medium; do
        echo "| ${message} | Connect unary call |"
        echo "| ${message} | gRPC unary call |"
    done
    # The small message's call in each larger route table (bench/constants.zig, call_route_counts).
    for routes in 16 256; do
        echo "| small | Connect unary call, ${routes} routes |"
        echo "| small | gRPC unary call, ${routes} routes |"
    done
    # The transcoding benchmark's calls (bench/transcoded.zig).
    for operation in get list create; do
        echo "| library | transcoded ${operation} |"
    done
}
missing="$(expected_rows | while IFS= read -r row; do
    grep -qF "${row}" "${scratch}/zig.md" || echo "${row}"
done)"
if [ -n "${missing}" ]; then
    echo "the Zig table lacks these rows:" >&2
    echo "${missing}" >&2
    status=1
fi
echo
echo "Machine: $(uname -m), $(cpu_model), $(getconf _NPROCESSORS_ONLN 2>/dev/null || echo "?") CPUs, features ${cpu_features}"
echo "Builds: Zig and Rust for this CPU, Go with ${go_build:-its defaults}."
echo "Rounds: ${rounds}, each in an order rotated by one; each time is the median round's."
echo

# Each table row is "| message | operation | bytes | ns/op | MB/s |". The Zig row and the Go and
# Rust rows with the same message and operation make one row here. A baseline with no such row
# shows "absent" in its cells.
awk -F' [|] ' '
    FNR == 1 { file++ }
    !/^[|] [a-z]/ || /^[|] message/ { next }
    {
        sub(/^[|] /, "", $1)
        sub(/ [|]$/, "", $5)
        key = $1 "|" $2
        if (file == 1) order[++rows] = key
        bytes[file, key] = $3; ns[file, key] = $4; rate[file, key] = $5
    }
    function cell(table, file, key) {
        return ((file, key) in table) ? table[file, key] : "absent"
    }
    function ratio(file, key) {
        if (!((file, key) in ns) || ns[1, key] <= 0) return "absent"
        return sprintf("%.2f", ns[file, key] / ns[1, key])
    }
    END {
        print "| message | operation | Zig bytes | Go bytes | Rust bytes | Zig ns/op | Go ns/op | Rust ns/op | Zig MB/s | Go MB/s | Rust MB/s | Go time / Zig time | Rust time / Zig time |"
        print "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |"
        for (i = 1; i <= rows; i++) {
            key = order[i]
            split(key, part, "|")
            printf "| %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s |\n", part[1], part[2],
                bytes[1, key], cell(bytes, 2, key), cell(bytes, 3, key),
                ns[1, key], cell(ns, 2, key), cell(ns, 3, key),
                rate[1, key], cell(rate, 2, key), cell(rate, 3, key),
                ratio(2, key), ratio(3, key)
        }
    }
' "${scratch}/zig.md" "${scratch}/go.md" "${scratch}/rust.md"
exit "${status}"
