#!/bin/sh
# A probe of the branch claude/u64-count-probe alone, not for main. On x86-64-v3, a u32 build with
# the u64 layout counted the same as 2561be9: the layout moved the medium echo's 1 KiB text, and
# stdx's UTF-8 check took 72 instructions more, all in its own code. This probe counts that check
# (`utf8.is_valid`) at each of 32 offsets from a 64-octet line, in three builds of stdx:
#
# - base: stdx as connect-zig pins it, where the octets after the last block go through the
#   scalar machine;
# - tail16: the last 16 octets as one block of 16 lanes, in place of that machine;
# - tailw: the last octets of the copy's width as one block of that width, so the AVX2 copy
#   takes no blocks of 16.
#
# With UTF8_PROBE_CHECK=1 it builds for the host and runs the verdict checks alone, with no
# valgrind.
set -eu
cd "$(dirname "$0")/../.."
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
iterations=16
builds="base tail16 tailw"
check_only="${UTF8_PROBE_CHECK:-0}"
target_flags="${UTF8_PROBE_TARGET_FLAGS--Dcpu=x86_64_v3}"

for build in ${builds}; do
    mkdir -p "${work}/${build}/src" "${work}/${build}/cg"
    git archive HEAD | tar -x -C "${work}/${build}/src"
    (cd "${work}/${build}/src" && zig build --fetch >&2)
    if [ "${build}" != base ]; then
        for valid in "${work}/${build}/src"/zig-pkg/stdx-*/src/unicode/utf8/valid.zig; do
            python3 tools/utf8_probe/patch.py "${valid}" "${build}"
        done
    fi
    # shellcheck disable=SC2086
    (cd "${work}/${build}/src" && zig build install-bench ${target_flags} -p "${work}/${build}/out" >&2)
    if [ "${check_only}" = 1 ]; then
        # shellcheck disable=SC2086
        ${UTF8_PROBE_RUNNER:-} "${work}/${build}/out/bin/utf8-probe"
        echo "${build}: every verdict matches std's, binary $(shasum -a 256 "${work}/${build}/out/bin/utf8-probe" | cut -c 1-12)"
        continue
    fi
    (cd "${work}/${build}/cg" && valgrind --tool=callgrind --collect-atstart=no \
        --callgrind-out-file="${work}/${build}/cg/out.%p" \
        "${work}/${build}/out/bin/utf8-probe" >/dev/null 2>"${work}/${build}/valgrind.log")
done
[ "${check_only}" = 1 ] && exit 0

echo "Machine: $(lscpu | sed -n 's/^Model name:[[:space:]]*//p' | head -n 1), $(uname -m)"
python3 - "${work}" "${iterations}" ${builds} <<'EOF'
import pathlib
import re
import statistics
import sys

work = pathlib.Path(sys.argv[1])
iterations = int(sys.argv[2])
builds = sys.argv[3:]
counts = {}
for build in builds:
    for dump in (work / build / "cg").glob("out.*"):
        text = dump.read_text()
        desc = re.search(r"^desc: Trigger: Client Request: (\S+) (\d+) (\d+)$", text, re.M)
        total = re.search(r"^totals: (\d+)", text, re.M)
        if desc is None or total is None:
            continue
        key = (desc.group(1), int(desc.group(2)), int(desc.group(3)))
        counts.setdefault(key[:2], {}).setdefault(build, {})[key[2]] = int(total.group(1)) / iterations

print()
print("Instructions of one `is_valid` call over the 32 offsets: least, median and most.")
print()
print("| text | octets | " + " | ".join(builds) + " |")
print("| --- | ---: |" + " ---: |" * len(builds))
for (text, octets), by_build in sorted(counts.items()):
    cells = []
    for build in builds:
        values = list(by_build[build].values())
        cells.append(f"{min(values):.0f} / {statistics.median(values):.0f} / {max(values):.0f}")
    print(f"| {text} | {octets} | " + " | ".join(cells) + " |")

print()
print("The ASCII text of 1,024 octets, as the medium echo holds, at each offset.")
print()
print("| offset | " + " | ".join(builds) + " |")
print("| ---: |" + " ---: |" * len(builds))
by_build = counts[("ascii", 1024)]
for offset in sorted(by_build[builds[0]]):
    print(f"| {offset} | " + " | ".join(f"{by_build[build][offset]:.0f}" for build in builds) + " |")
EOF
