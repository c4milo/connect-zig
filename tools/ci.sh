#!/bin/sh
# Every check of this repository, in the order a person runs them (CLAUDE.md, Commands). CI runs
# this script, so CI and a person run the same thing.
#
#   tools/ci.sh [report.md]                 every check, then exit 1 if any failed
#   tools/ci.sh --only <check> [report.md]  one check
#   tools/ci.sh --list                      the checks' names, as a JSON array
#   tools/ci.sh --matrix push|tag           the jobs of CI's matrix, as a JSON array
#
# The report gets a line for each check, and the tables of the checks that write one: interop
# across languages in both directions, the costs, the full stack, the instruction counts and the
# conformance totals. CI publishes it as the job's summary, and the workflow runs each job of
# `--matrix` as a job of its own, so each shows apart in GitHub.
set -eu
cd "$(dirname "$0")/.."
checks="format citations doc-snippets scripts complexity commits test fuzz fuzz-long release package bench costs bench-compare fullstack fullstack-peak fullstack-cleartext fullstack-compression fullstack-compression-cleartext perf generated interop interop-languages interop-servers transcoding-differential transcoding-showcase transcoding-bench websocket-bench coverage line-coverage conformance protobuf-conformance protovalidate-conformance cel-differential cel-conformance cel-grammar compile-time validate-compare lean"
# The checks that time connect-zig against other servers and libraries, and draw its charts. CI
# runs them on a tag alone, and its job `charts` attaches what they drew to the tag's release
# (decision 44 as amended on 2026-11-25). Every other check runs on each push and pull request.
benchmarks="bench-compare fullstack fullstack-peak fullstack-cleartext fullstack-compression fullstack-compression-cleartext validate-compare transcoding-bench websocket-bench"
# The checks that run on a tag alone: the benchmarks, and the long pass of the fuzzer, which a job
# of each push has no time for (decision 54). Every other check runs on each push and pull request.
# The branch claude/u64-count-probe runs its probe alone.
tag_checks="perf"
# The checks that run a second time on an arm64 runner: `test` because an aarch64 Linux link can
# fail where x86-64's passes, the next three, `transcoding-bench` and `websocket-bench` for the
# arm64 charts, and `validate-compare` for its hardware counters, which GitHub's x86-64 runners
# do not expose.
arm64_checks="test bench-compare fullstack fullstack-compression validate-compare transcoding-bench websocket-bench"
x86_64_runner="ubuntu-26.04"
arm64_runner="ubuntu-26.04-arm"

# Whether the check $1 is one of the words of $2.
is_one_of() {
    case " $2 " in
        *" $1 "*) return 0 ;;
    esac
    return 1
}

# The jobs of CI's matrix for the event $1: `push` holds every check but those of `tag_checks`, and
# `tag` those alone. Each check runs on x86-64, and the ones of `arm64_checks` on arm64 too.
print_matrix() {
    case "$1" in
        push | tag) ;;
        *)
            echo "ci.sh: --matrix takes push or tag, not '$1'" >&2
            return 2
            ;;
    esac
    printf '['
    separator=""
    for check in ${checks}; do
        event=push
        is_one_of "${check}" "${tag_checks}" && event=tag
        [ "${event}" = "$1" ] || continue
        printf '%s{"check":"%s","runner":"%s"}' "${separator}" "${check}" "${x86_64_runner}"
        separator=","
        is_one_of "${check}" "${arm64_checks}" || continue
        printf ',{"check":"%s","runner":"%s"}' "${check}" "${arm64_runner}"
    done
    printf ']\n'
}

only=""
case "${1:-}" in
    --list)
        printf '['
        separator=""
        for check in ${checks}; do
            printf '%s"%s"' "${separator}" "${check}"
            separator=","
        done
        printf ']\n'
        exit 0
        ;;
    --matrix)
        print_matrix "${2:-}"
        exit $?
        ;;
    --only)
        only="$2"
        shift 2
        ;;
esac
report="${1:-/dev/null}"
# The tables a check writes go to the report too.
export INTEROP_REPORT="${report}"
export PERF_REPORT="${report}"
export CONFORMANCE_REPORT="${report}"
export FUZZ_REPORT="${report}"
failed=""

# Writes a check's table to the report and passes: the check reports and never gates. A row
# marked "suspect" becomes a warning in GitHub's summary.
report_only() {
    printf '%s\n\n' "$2" | tee -a "${report}"
    if [ -n "${GITHUB_ACTIONS:-}" ] && printf '%s\n' "$2" | grep -q suspect; then
        echo "::warning title=$1::the $1 report holds a suspect row; its summary says which"
    fi
    return 0
}

# Draws the README's charts of a check from its output (the first argument), into `charts`. Each
# chart names its run: GitHub's run number in CI, or "local". An arm64 runner's charts take the
# README's "-arm64" names. CI uploads `charts` with the run, and on a tag its job `charts` attaches
# each one to the tag's release (tools/charts_release.sh, decision 44 as amended). With
# CHARTS_PREVIOUS naming a folder of the previous tag's files of values (tools/charts_previous.sh),
# each chart marks what changed since that tag (tools/chart_change.py). A chart that does not draw
# is a warning: the check measured what it must.
charts="ci-charts"
draw_charts() {
    mkdir -p "${charts}"
    # The loop below sets the positional parameters to each chart's own arguments.
    drawn_check="$2"
    log="${charts}/$2.log"
    printf '%s\n' "$1" >"${log}"
    run_name="${GITHUB_RUN_NUMBER:-local}"
    commit="$(git rev-parse --short HEAD)"
    # The version each chart names under its title (tools/chart_version.py).
    version="$(tools/version.sh)"
    suffix=""
    [ "$(uname -m)" = aarch64 ] && suffix="-arm64"
    case "$2" in
        bench-compare) drawings="speed_chart:speed-vs-go call_chart:call-vs-go routes_chart:call-routes" ;;
        validate-compare) drawings="validate_chart:validate-vs-go" ;;
        fullstack) drawings="fullstack_chart:fullstack:tls fullstack_chart:fullstack-validate:validate" ;;
        fullstack-compression) drawings="compression_chart:fullstack-compression:tls" ;;
        transcoding-bench) drawings="transcoding_chart:transcoding-vs-others" ;;
        websocket-bench) drawings="websocket_chart:websocket-throughput:throughput websocket_chart:websocket-latency:latency" ;;
        *) drawings="" ;;
    esac
    for drawing in ${drawings}; do
        script="${drawing%%:*}" rest="${drawing#*:}"
        name="${rest%%:*}" transport=""
        [ "${rest}" = "${name}" ] || transport="${rest#*:}"
        out="${charts}/${name}${suffix}.svg"
        previous="${CHARTS_PREVIOUS:-}/${name}${suffix}.json"
        set -- "${out}"
        [ -z "${CHARTS_PREVIOUS:-}" ] || [ ! -f "${previous}" ] || set -- "${out}" --previous "${previous}"
        if ! python3 "tools/${script}.py" "${log}" "${run_name}" "${commit}" "${version}" ${transport:+"${transport}"} "$@" >&2; then
            echo "ci: tools/${script}.py drew no ${name}${suffix}.svg" >&2
            [ -z "${GITHUB_ACTIONS:-}" ] || echo "::warning title=${drawn_check}::tools/${script}.py drew no ${name}${suffix}.svg"
        fi
    done
}

# Runs one check by name.
check() {
    case "$1" in
        format) zig fmt --check build.zig build src tools examples bench conformance ;;
        # The specifications of docs/specs as their publishers wrote them, and each citation of
        # one in the code (docs/specs/README.md).
        citations) tools/citations_check.sh ;;
        # Each Zig block of the documents a reader follows is an excerpt of code that runs: a
        # tracked file of `src/` or of a project of `examples/` (decision 55).
        doc-snippets) python3 tools/doc_snippets.py ;;
        # ruff's lint and format check over the Python scripts, and shellcheck over the shell
        # scripts, each tool pinned by version and SHA-256, then the scripts' unit tests
        # (docs/testing.md).
        scripts) tools/scripts_check.sh ;;
        # Cognitive complexity 15 over the Python, Go, Rust, and JavaScript of bench/ and tools/,
        # the limit of the Zig (decision 49).
        complexity) tools/complexity_check.sh ;;
        # The commit messages of the change: origin/main..HEAD, or COMMIT_RANGE as CI sets it.
        commits) zig build install-commit-lint && zig-out/bin/commit_lint --range "${COMMIT_RANGE:-origin/main..HEAD}" ;;
        # The lint, every module's tests, the examples and the hook check.
        test) zig build test --summary all ;;
        # Zig's fuzzer over each module's fuzz properties, from the inputs that the CI cache kept of
        # the check's last run (decision 54). `fuzz-long` runs on a tag alone, with ten times the
        # runs of each property.
        fuzz) tools/fuzz_check.sh 50K ;;
        fuzz-long) tools/fuzz_check.sh 500K ;;
        release) zig build -Drelease ;;
        # A project that fetches connect-zig as a package builds against it.
        package) tools/package_check.sh ;;
        # The benchmark's smoke run: every operation on every message, a few short batches each.
        # The full run, and the comparison with Go, is tools/bench_check.sh.
        bench) zig build bench -- --quick ;;
        # The costs table of docs/performance.md, timed on this runner: the table goes to the report.
        # It reports and never gates, since a shared runner can time any row badly.
        costs) report_only costs "$(zig build costs 2>&1)" ;;
        # Go's runtime and Rust's Buffa beside connect-zig's on the same inputs: the README's
        # table comes from one such run. The times report and never gate; the octets of every
        # runtime must match.
        bench-compare) compare="$(tools/bench_check.sh 2>&1)" && compare_status=0 || compare_status=$?
            report_only bench-compare "${compare}"
            draw_charts "${compare}" bench-compare
            return "${compare_status}" ;;
        # Whole servers over TLS and h2, connect-zig's OTLP sink beside OpenTelemetry's Collector
        # (decision 44). The times report and never gate; every span must arrive. The peak and the
        # climbs in cleartext h2 are jobs of their own, which the 90 minutes of a job hold, and
        # draw no chart.
        fullstack) full="$(tools/fullstack_check.sh production)" && full_status=0 || full_status=$?
            report_only fullstack "${full}"
            draw_charts "${full}" fullstack
            return "${full_status}" ;;
        fullstack-peak | fullstack-cleartext)
            part=peak
            [ "$1" = fullstack-peak ] || part=production-cleartext
            full="$(tools/fullstack_check.sh "${part}")" && full_status=0 || full_status=$?
            report_only "$1" "${full}"
            return "${full_status}" ;;
        # The Connect receivers with exports in gzip, zstd and brotli, over TLS and in cleartext,
        # each a job of its own, which the 90 minutes of a CI job hold (decision 46 as amended).
        # The chart of the climbs in cleartext is no longer drawn.
        fullstack-compression | fullstack-compression-cleartext)
            part="compression${1#fullstack-compression}"
            full="$(tools/fullstack_check.sh "${part}")" && full_status=0 || full_status=$?
            report_only "$1" "${full}"
            draw_charts "${full}" "$1"
            return "${full_status}" ;;
        perf) tools/utf8_probe/utf8_probe.sh ;;
        generated) tools/generate_check.sh ;;
        interop) tools/interop_check.sh ;;
        interop-languages) tools/interop_languages_check.sh ;;
        interop-servers) tools/interop_servers_check.sh ;;
        # The transcoding example's requests on connect-zig and on vanguard-go, connectrpc's
        # transcoder: each status and each JSON body (decision 57).
        transcoding-differential) tools/transcoding_differential_check.sh ;;
        # gapic-showcase's compliance suite, with Google's generated Go REST client against
        # the Compliance service on connect-zig (decision 57).
        transcoding-showcase) tools/transcoding_showcase_check.sh ;;
        # The transcoding example's library on connect-zig and on five other transcoders, each on
        # one core, over HTTP/1.1 in cleartext (decision 58). The times report and never gate; every
        # server must answer each call with the same JSON.
        transcoding-bench) transcoding="$(tools/transcoding_bench_check.sh)" && transcoding_status=0 || transcoding_status=$?
            report_only transcoding-bench "${transcoding}"
            draw_charts "${transcoding}" transcoding-bench
            return "${transcoding_status}" ;;
        # Connect over WebSocket in the previous tag's build and in this commit's, in turns on one
        # runner (decision 62). Its charts compare with that build, not with the previous tag's files.
        websocket-bench) websocket="$(tools/websocket_bench_check.sh)" && websocket_status=0 || websocket_status=$?
            report_only websocket-bench "${websocket}"
            draw_charts "${websocket}" websocket-bench
            return "${websocket_status}" ;;
        coverage) tools/coverage_check.sh ;;
        # Each module's share of lines that its tests run, under kcov: the README's badge takes the
        # total from this report.
        line-coverage) lines="$(tools/line_coverage_check.sh 2>&1)" && lines_status=0 || lines_status=$?
            echo "${lines}"
            report_only line-coverage "$(echo "${lines}" | grep '\[coverage\]')"
            return "${lines_status}" ;;
        conformance) tools/conformance_check.sh ;;
        # Google's protobuf conformance suite, in binary and JSON (decision 38).
        protobuf-conformance) tools/protobuf_conformance_check.sh ;;
        # protovalidate's conformance harness, against the rules the library checks (decision 47).
        protovalidate-conformance) tools/protovalidate_conformance_check.sh ;;
        # Random CEL rules over random messages: this library's verdicts against those of
        # protovalidate-go, which runs cel-go (decision 47).
        cel-differential) tools/cel_differential_check.sh 1 2 3 ;;
        # cel-spec's conformance suite, against the code a rule's expression compiles into.
        cel-conformance) tools/cel_conformance_check.sh ;;
        # The CEL grammar against cel-go's parser, text by text, over the Lean model's vectors and
        # random texts (decision 56).
        cel-grammar) tools/cel_grammar_check.sh 1 2 3 ;;
        # What a schema's CEL rules cost the compiler, against bench/compile_time.txt.
        compile-time) tools/compile_time_check.sh ;;
        # protovalidate's implementations in Zig, Go, Node.js and Rust on one schema: the times
        # report and never gate; every verdict must match (docs/benchmarks.md, "Validation").
        validate-compare) validate="$(tools/validate_compare_check.sh 2>&1)" && validate_status=0 || validate_status=$?
            report_only validate-compare "${validate}"
            draw_charts "${validate}" validate-compare
            return "${validate_status}" ;;
        # The Lean model of the CEL syntax, and the vectors a unit test replays against the Zig
        # grammar (spec/README.md).
        lean) tools/lean_check.sh ;;
        *)
            echo "no check named $1" >&2
            return 2
            ;;
    esac
}

run() {
    echo "== $1"
    if check "$1"; then
        echo "- $1: pass" >>"${report}"
    else
        echo "- $1: FAIL" >>"${report}"
        [ -n "${GITHUB_ACTIONS:-}" ] && echo "::error title=$1::the check $1 failed; its log holds why"
        failed="${failed} $1"
    fi
}

if [ -n "${only}" ]; then
    echo "# connect-zig: ${only}" >>"${report}"
    run "${only}"
else
    echo "# connect-zig checks" >"${report}"
    for each in ${checks}; do run "${each}"; done
fi
[ -z "${failed}" ] || { echo "failed:${failed}" >&2; exit 1; }
