"""The architecture at the end of each chart's title, as "…, on arm64" (decision 44 as amended on
2026-12-07).

A chart of x86-64 and a chart of arm64 can show the same claim. The title names the architecture,
so a reader tells them apart without the line of the run. Each chart takes it from the first
machine line of the log it draws, which names it as `uname -m` does: tools/bench_check.sh,
tools/validate_compare_check.sh, and tools/fullstack/machine.py write it.
"""

import re

# Each architecture that `uname -m` names, on Linux and on macOS, and the name a title gives it.
names = {"aarch64": "arm64", "arm64": "arm64", "x86_64": "x86-64"}
name_pattern = re.compile(r"\b(" + "|".join(names) + r")\b")


def architecture(line):
    """The name of the architecture that a machine line holds, or None."""
    found = name_pattern.search(line)
    return names[found.group(1)] if found else None


def read(path):
    """The architecture of the first machine line of a log that names one, or None."""
    with open(path) as log:
        for line in log:
            if "Machine: " in line and (found := architecture(line)) is not None:
                return found
    return None


def ending(name):
    """The end of a title for an architecture, or nothing when the log named none."""
    return f", on {name}" if name else ""
