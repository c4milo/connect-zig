#!/bin/sh
# A probe of the branch claude/u64-count-probe alone, not for main. On x86-64-v3, 2561be9 (the
# message counts in u64) added 72 instructions to the medium WebSocket echo and 42 to the medium
# echo with deflate. arm64 and x86-64-v2 showed no change. This probe counts bench-websocket under
# callgrind, as tools/perf_check.sh does, in three trees:
#
# - u32: cd1a832, the counts in u32;
# - u64: 2561be9, the counts in u64;
# - pad: cd1a832 with a u64 field more in `Call`, so the counts stay u32 and the layout is u64's.
#
# It prints each tree's count of each echo, then the functions of the medium echo whose own count
# differs between the trees.
set -eu
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
iterations=16

for tree in u32 u64 pad; do
    case "${tree}" in
        u64) commit=2561be9 ;;
        *) commit=cd1a832 ;;
    esac
    mkdir -p "${work}/${tree}/src" "${work}/${tree}/cg"
    git archive "${commit}" | tar -x -C "${work}/${tree}/src"
    if [ "${tree}" = pad ]; then
        python3 - "${work}/pad/src/src/connect_colibri/call.zig" <<'EOF'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
text = path.read_text()
old = "    received: u32 = 0,\n    sent: u32 = 0,\n"
assert text.count(old) == 1
path.write_text(text.replace(old, old + "    probe_pad: u64 = 0,\n"))
EOF
    fi
    (cd "${work}/${tree}/src" && zig build install-bench -Dcpu=x86_64_v3 -p "${work}/${tree}/out" >&2)
    (cd "${work}/${tree}/cg" && valgrind --tool=callgrind --collect-atstart=no \
        --callgrind-out-file="${work}/${tree}/cg/out.%p" \
        "${work}/${tree}/out/bin/bench-websocket" --instructions >/dev/null 2>"${work}/${tree}/valgrind.log")
done

echo "Machine: $(lscpu | sed -n 's/^Model name:[[:space:]]*//p' | head -n 1), $(uname -m)"
echo
echo "| echo | u32 (cd1a832) | u64 (2561be9) | pad (cd1a832, u64 layout) |"
echo "| --- | ---: | ---: | ---: |"
for label in "small Connect WebSocket echo" "small Connect WebSocket echo, deflate" \
    "medium Connect WebSocket echo" "medium Connect WebSocket echo, deflate"; do
    row="| ${label} |"
    for tree in u32 u64 pad; do
        dump="$(grep -l "^desc: Trigger: Client Request: ${label}\$" "${work}/${tree}/cg"/out.*)"
        total="$(sed -n 's/^totals: //p' "${dump}")"
        row="${row} $((total / iterations)) |"
    done
    echo "${row}"
done

for label in "medium Connect WebSocket echo" "medium Connect WebSocket echo, deflate"; do
    for tree in u32 u64 pad; do
        dump="$(grep -l "^desc: Trigger: Client Request: ${label}\$" "${work}/${tree}/cg"/out.*)"
        callgrind_annotate --auto=no --threshold=100 --inclusive=no "${dump}" >"${work}/${tree}/annotate.txt"
    done
    echo
    echo "${label}: the functions whose own instructions a run differ, over ${iterations} runs"
    python3 - "${work}" "${iterations}" <<'EOF'
import re, sys
work, iterations = sys.argv[1], int(sys.argv[2])
def own(tree):
    found = {}
    for line in open(f"{work}/{tree}/annotate.txt"):
        match = re.match(r"\s*([0-9,]+) \([ 0-9.]+%\)\s+(.*?)( \[.*\])?$", line)
        if match and ":" in match.group(2):
            name = re.sub(r"^.*?/(u32|u64|pad|src-[0-9a-f]+)/(src/)?", "", match.group(2))
            name = re.sub(r"^.*/lib/zig/", "zig:", name)
            name = re.sub(r"zig-pkg/([a-z_]+)-[^/]+/", r"\1:", name)
            found[name] = found.get(name, 0) + int(match.group(1).replace(",", ""))
    return found
trees = {tree: own(tree) for tree in ("u32", "u64", "pad")}
names = set().union(*trees.values())
print("| function | u32 | u64 | pad |")
print("| --- | ---: | ---: | ---: |")
for name in sorted(names, key=lambda n: -abs(trees["u64"].get(n, 0) - trees["u32"].get(n, 0))):
    values = [trees[tree].get(name, 0) for tree in ("u32", "u64", "pad")]
    if len(set(values)) > 1:
        print(f"| {name[:90]} | " + " | ".join(f"{value / iterations:.1f}" for value in values) + " |")
EOF
done
