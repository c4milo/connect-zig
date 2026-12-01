#!/bin/sh
# Runs Zig's fuzzer over each module that holds a fuzz property, for <runs> runs of each property,
# and prints each module's verdict (decision 54). tools/ci.sh runs it as the check `fuzz` on each
# push and pull request, and as the check `fuzz-long` on each tag.
#
#   tools/fuzz_check.sh <runs> [module...]   every module, or the ones named
#
# <runs> takes Zig's suffixes, such as 100K and 1M. Zig 0.16.0's test runner compiles in fuzz mode
# in ReleaseSafe alone, so each run passes -Drelease. The fuzzer runs every property of a module in
# turn, <runs> times each, and its report names the first property alone, with the runs of all of
# them. It keeps the inputs that found new code in .zig-cache/f, and the next run starts from them.
#
# A property that fails while it is fuzzed prints `error: test '<name>' <how it ended>; input saved
# to '<path>'`, and `zig build` still exits 0. So a module fails when its run exits with another
# status, or when its output holds a line that begins `error: `. The script then prints the saved
# input in hex: a CI runner's files are gone once its job ends. It prints every module's verdict
# last, each line beginning `[fuzz]`. With FUZZ_REPORT naming a file, as tools/ci.sh sets it, it
# appends the verdicts there too. It needs zig, grep, sed, and od.
set -eu

# Every module whose sources call std.testing.fuzz, by the name of its step `test-<module>`: the
# modules of `src/`, and `generated-fuzz`, the test of the code the plugin writes, in
# `tools/generated_fuzz`. A module joins the list in the commit that adds its first fuzz property,
# and the script refuses a list that differs from the sources.
fuzzed_modules="protobuf connect connect-colibri protovalidate oidc generated-fuzz"
# The most octets of a saved input that a verdict prints in hex.
saved_input_len_max=4096

# The modules whose sources under the folders named call std.testing.fuzz, sorted, on one line. A
# folder `src/<folder>` is the module of the step `test-<folder>`, with each `_` a `-`, and
# `src/protoc_gen` is the plugin's. A folder `tools/<folder>` is the test of the step
# `test-<folder>` the same way, with each `_` a `-`.
modules_with_properties() {
    grep -rl 'testing\.fuzz(' "$@" | awk -F/ '
        $2 == "protoc_gen" { print "plugin"; next }
        { gsub("_", "-", $2); print $2 }' | sort -u | tr '\n' ' '
}

# Whether the list names exactly the modules of $1, a line of modules_with_properties.
list_matches() {
    # shellcheck disable=SC2086 # the list holds one module a word
    listed="$(printf '%s\n' ${fuzzed_modules} | sort -u | tr '\n' ' ')"
    [ "$1" = "${listed}" ] && return 0
    echo "fuzz_check.sh: the modules with fuzz properties are [$1], but the list names [${listed}]" >&2
    return 1
}

# Prints in hex the input that the fuzzer saved for the property that failed, which a person makes
# a test of its own. $1 is the run's output.
print_saved_input() {
    line="$(grep -m 1 "; input saved to '" "$1")" || return 0
    path="$(printf '%s\n' "${line}" | sed "s/.*; input saved to '\(.*\)'.*/\1/")"
    if [ ! -f "${path}" ]; then
        echo "[fuzz] The saved input ${path} is gone."
        return 0
    fi
    input_len="$(wc -c <"${path}" | tr -d ' ')"
    echo "[fuzz] The saved input ${path} holds ${input_len} octets, in hex:"
    # macOS's od pads each octet to a wider field than GNU's. One space between octets makes the
    # lines read the same on every host.
    head -c "${saved_input_len_max}" "${path}" | od -An -tx1 -v | tr -s ' ' | sed 's/^/[fuzz]/'
    if [ "${input_len}" -gt "${saved_input_len_max}" ]; then
        echo "[fuzz] The lines above cut the input at ${saved_input_len_max} octets."
    fi
}

# Prints the verdict of the module $1 from its output, the file $2, and its exit status $3. It
# returns 1 when the module failed.
verdict() {
    summary="$(grep -E '^(Runs|Coverage):' "$2" | tr '\n' ' ' | sed 's/ *$//')"
    if [ "$3" -eq 0 ] && ! grep -q '^error: ' "$2"; then
        echo "[fuzz] $1: no failure. ${summary}"
        return 0
    fi
    echo "[fuzz] $1: FAILED, exit status $3. ${summary}"
    grep '^error: ' "$2" | sed 's/^/[fuzz] /' || true
    print_saved_input "$2"
    return 1
}

# Fuzzes the module $1 for $2 runs of each property, with its output in the file $3, and appends
# its verdict to the file $4. It returns 1 when the module failed.
fuzz_module() {
    echo "== fuzz $1: $2 runs of each property"
    exit_status=0
    zig build "test-$1" -Drelease "--fuzz=$2" >"$3" 2>&1 || exit_status=$?
    cat "$3"
    verdict "$1" "$3" "${exit_status}" >>"$4"
}

main() {
    if [ "$#" -lt 1 ]; then
        echo "usage: tools/fuzz_check.sh <runs> [module...]" >&2
        exit 2
    fi
    runs="$1"
    shift
    cd "$(dirname "$0")/.."
    list_matches "$(modules_with_properties src tools/generated_fuzz)" || exit 1
    for module in "$@"; do
        case " ${fuzzed_modules} " in
            *" ${module} "*) ;;
            *)
                echo "fuzz_check.sh: ${module} holds no fuzz property; the list names [${fuzzed_modules}]" >&2
                exit 2
                ;;
        esac
    done
    # shellcheck disable=SC2086 # the list holds one module a word
    [ "$#" -gt 0 ] || set -- ${fuzzed_modules}
    log="$(mktemp)"
    verdicts="$(mktemp)"
    trap 'rm -f "${log}" "${verdicts}"' EXIT
    status=0
    for module in "$@"; do
        fuzz_module "${module}" "${runs}" "${log}" "${verdicts}" || status=1
    done
    cat "${verdicts}"
    if [ -n "${FUZZ_REPORT:-}" ]; then
        { echo '```text'; cat "${verdicts}"; echo '```'; echo; } >>"${FUZZ_REPORT}"
    fi
    exit "${status}"
}

# A test sources this file for its functions, and then runs nothing.
case "${0##*/}" in
    fuzz_check.sh) main "$@" ;;
esac
