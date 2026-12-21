#!/usr/bin/env python3
"""Reads the log of tools/websocket_bench_check.sh, and writes its comparison of two builds as
Markdown (decision 62).

    tools/websocket_rounds.py <log>

The check runs the streaming example's server of the previous tag, the base, and of this commit,
the change, in turns on one machine. The log holds a line that names the base, and a table with a
row for each round, build and message:

    Base: v0.13.0
    | round | build | message | messages/s | rate /s | p50 µs | p99 µs | p99.9 µs |
    | 1 | base | small | 412000 | 103000 | 81 | 640 | 1900 |

Round 0 warms each build up and sets the rate of the latency runs, so no comparison reads it. A
cell of round 0's latency holds "–". tools/websocket_chart.py draws the same values.
"""

import pathlib
import re
import statistics
import sys

sys.path.insert(0, str(pathlib.Path(__file__).parent))

import chart_change

# The time GitHub writes before each line of a job's log, which a log saved from a run holds.
stamp = re.compile(r"^\d{4}-\d\d-\d\dT[0-9:.]+Z ")
# The messages of the check, in the order of the charts' rows.
messages = ["small", "medium"]
builds = ["base", "change"]
# The columns of a row after its round, build and message.
columns = ["messages/s", "rate /s", "p50 µs", "p99 µs", "p99.9 µs"]
# Each value a comparison reads: its key's end, its column, whether a higher value is better, and
# its name in the summary. p99.9 is in the log alone: 10 s at a quarter of the peak hold too few
# messages above it for a 5% change to stand out from the runner's spread.
metrics = [
    ("throughput", "messages/s", True, "messages a second, closed loop"),
    ("p50", "p50 µs", False, "p50 µs, open loop"),
    ("p99", "p99 µs", False, "p99 µs, open loop"),
]


def cells_of(line):
    return [cell.strip() for cell in line.strip().strip("|").split("|")]


def value_of(cell):
    """A number of the table, or None for a cell that holds none."""
    try:
        return float(cell.replace(",", ""))
    except ValueError:
        return None


def read(path):
    """The log's machine, its base, and each row of a round after round 0, as
    `{(build, message): [{column: value}, ...]}` in the order of the rounds."""
    machine, base, rows = None, None, {}
    with open(path) as log:
        for raw in log:
            line = stamp.sub("", raw)
            if line.startswith("Machine: "):
                machine = line[len("Machine: ") :].strip()
            elif line.startswith("Base: "):
                base = line[len("Base: ") :].split()[0].strip(",")
            elif line.startswith("|"):
                read_row(cells_of(line), rows)
    return machine, base, rows


def read_row(cells, rows):
    """Adds a row of a round after round 0 to `rows`, and leaves a header or round 0 out."""
    if len(cells) != 3 + len(columns) or not cells[0].isdigit() or cells[0] == "0":
        return
    if cells[1] not in builds or cells[2] not in messages:
        return
    rows.setdefault((cells[1], cells[2]), []).append(dict(zip(columns, map(value_of, cells[3:]), strict=True)))


def missing(rows):
    """The first build and message that the log holds no round of, or None."""
    for message in messages:
        for build in builds:
            if not rows.get((build, message)):
                return f"{build} {message}"
    return None


def comparison(rows):
    """Each value a comparison reads, by its key: its name, whether a higher value is better, and
    each build's rounds."""
    found = {}
    for message in messages:
        for key, column, higher_is_better, name in metrics:
            found[f"{message} {key}"] = {
                "name": f"{message}, {name}",
                "higher_is_better": higher_is_better,
                "base": [row[column] for row in rows[("base", message)]],
                "change": [row[column] for row in rows[("change", message)]],
            }
    return found


def base_of(entry, tag):
    """The base of a value, as tools/chart_change.py records it: the base's median, its rounds,
    and the change's rounds."""
    return {
        "label": tag,
        "value": statistics.median(entry["base"]),
        "rounds": entry["base"],
        "value_rounds": entry["change"],
    }


def change_of(found, tag, machine):
    """A `chart_change.Change` that holds each value's median against its base, so the summary and
    the charts mark by one rule."""
    change = chart_change.Change(None, machine)
    for key, entry in found.items():
        median = statistics.median(entry["change"])
        change.record(key, entry["name"], median, entry["higher_is_better"], base=base_of(entry, tag))
    return change


def verdict(change, key):
    """A value's verdict: better or worse when it counts (tools/chart_change.py), and the same
    otherwise, with a note when it moved by the threshold and its rounds overlap."""
    moved_by = change.share(key)
    if change.counts(key):
        arrow, word = ("▲", "better") if moved_by > 0 else ("▼", "worse")
        return f"{arrow} {abs(moved_by) * 100:.0f}% {word}"
    note = ", rounds overlap" if chart_change.moved(moved_by) else ""
    return f"≈ {moved_by * 100:+.1f}%{note}"


def number(value):
    return f"{value:,.0f}" if value >= 100 else f"{value:.1f}"


def summary(base, found, machine=None):
    """The Markdown table of each value: each build's median, then the verdict."""
    rounds = len(next(iter(found.values()))["change"])
    change = change_of(found, base, machine)
    lines = [
        f"This commit against {base}, each the median of {rounds} rounds in turns on this machine.",
        (
            f"A value is better or worse when it moved {chart_change.threshold * 100:.0f}% or more, "
            f"and each of its rounds lies past each round of {base}."
        ),
        "",
        f"| Value | {base} | This commit | Change |",
        "| --- | ---: | ---: | --- |",
    ]
    for key, entry in found.items():
        was, now = statistics.median(entry["base"]), statistics.median(entry["change"])
        lines.append(f"| {entry['name']} | {number(was)} | {number(now)} | {verdict(change, key)} |")
    return "\n".join(lines)


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: tools/websocket_rounds.py <log>")
    machine, base, rows = read(sys.argv[1])
    absent = missing(rows)
    if absent is not None:
        sys.exit(f"{sys.argv[1]}: no round of {absent}")
    print(summary(base or "the base", comparison(rows), machine))


if __name__ == "__main__":
    main()
