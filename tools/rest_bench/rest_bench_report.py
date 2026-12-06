#!/usr/bin/env python3
"""The report of tools/rest_bench_check.sh (decision 58), in Markdown.

    tools/rest_bench/rest_bench_report.py peak <results> <server> <call>
    tools/rest_bench/rest_bench_report.py report <results> <ticks a second> <h2load> <oha>
        <versions> <placement> <rounds> <connections> <peak seconds> <step seconds>

The results hold a line for each peak: "peak", the round, the server, the call, the calls a
second, the calls answered 2xx, p50 and p99 in microseconds, the server's CPU ticks, the
upstream's CPU ticks or -1, and the server's peak memory in KiB. They hold a line for each step of
a climb: "step", the round, the server, the call, the rate, then the fields of
tools/rest_bench/rest_bench_step.py's `measure`, and the server's CPU ticks. A line "skip", the
server, the call, and a reason names a call that the server does not serve.

`peak` prints the median of a server's peaks of a call, in calls a second, or nothing with none.
`report` prints a table for each call, and the ratio of connect-zig's peak to each other server's.
"""

import pathlib
import statistics
import sys

sys.path.insert(0, str(pathlib.Path(__file__).parent.parent / "fullstack"))

import machine

microseconds = 1_000_000
milliseconds = 1000
kib = 1024
reference = "connect-zig"


def read(path):
    """The peaks and the steps of the results, each a list of dicts."""
    peaks, steps = [], []
    with open(path) as lines:
        for line in lines:
            fields = line.split()
            if fields[0] == "peak":
                peaks.append(
                    {
                        "round": int(fields[1]),
                        "server": fields[2],
                        "call": fields[3],
                        "rate": float(fields[4]),
                        "answered": int(fields[5]),
                        "p50": int(fields[6]) / milliseconds,
                        "p99": int(fields[7]) / milliseconds,
                        "ticks": int(fields[8]),
                        "upstream": int(fields[9]),
                        "memory": int(fields[10]) / kib,
                    }
                )
            elif fields[0] == "step":
                steps.append(
                    {
                        "round": int(fields[1]),
                        "server": fields[2],
                        "call": fields[3],
                        "rate": float(fields[4]),
                        "per_second": float(fields[6]),
                        "p99": float(fields[8]),
                        "verdict": fields[10],
                    }
                )
    return peaks, steps


def skips(path):
    """The reason of each call that a server does not serve, by (server, call)."""
    found = {}
    with open(path) as lines:
        for line in lines:
            fields = line.split()
            if fields[0] == "skip":
                found[(fields[1], fields[2])] = " ".join(fields[3:])
    return found


def of(rows, server, call):
    return [row for row in rows if row["server"] == server and row["call"] == call]


def median_peak(peaks):
    """The peak of the median round, the lower of the two middle ones for an even count, or None."""
    if not peaks:
        return None
    middle = statistics.median_low(peak["rate"] for peak in peaks)
    return next(peak for peak in peaks if peak["rate"] == middle)


def held(steps):
    """The highest step of one climb that passed, and how to read it: "" when a step above it
    failed on the server, "≥ " when none above failed or the one above failed on its load, so the
    rate held is a floor. (None, "") when no step passed."""
    passed = [step for step in steps if step["verdict"] == "pass"]
    if not passed:
        return None, ""
    best = max(passed, key=lambda step: step["rate"])
    above = [step for step in steps if step["verdict"] != "pass" and step["rate"] > best["rate"]]
    if not above or min(above, key=lambda step: step["rate"])["verdict"] == "load":
        return best, "≥ "
    return best, ""


def held_summary(steps):
    """The climbs of a server and a call: the median round's step held and its mark, and the least
    and the greatest calls a second of each round's step held. None when no round held a step."""
    rounds = sorted({step["round"] for step in steps})
    results = [held([step for step in steps if step["round"] == number]) for number in rounds]
    results = [(best, mark) for best, mark in results if best is not None]
    if not results:
        return None
    middle = statistics.median_low(best["per_second"] for best, _ in results)
    best, mark = next((best, mark) for best, mark in results if best["per_second"] == middle)
    rates = [best["per_second"] for best, _ in results]
    return {"best": best, "mark": mark, "low": min(rates), "high": max(rates)}


def held_text(steps):
    """The rate held, with its p99. With no step held: the lowest step's rate and verdict, so the
    report says why the climb ended."""
    summary = held_summary(steps)
    if summary is not None:
        best = summary["best"]
        rate = spread(best["per_second"], summary["low"], summary["high"])
        return f"{summary['mark']}{rate}, p99 {best['p99']:.1f} ms"
    if not steps:
        return "no step"
    lowest = min(steps, key=lambda step: step["rate"])
    return f"none: {lowest['rate']:,.0f} a second ended as {lowest['verdict']}"


def spread(value, low, high):
    """A median with its range, when the rounds differ."""
    if low == high:
        return f"{value:,.0f}"
    return f"{value:,.0f} ({low:,.0f} to {high:,.0f})"


def row(server, peaks, steps, ticks):
    """One server's row of a call's table."""
    peak = median_peak(peaks)
    if peak is None:
        return f"| {server} | no peak | | | | |"
    rates = [each["rate"] for each in peaks]
    cpu = peak["ticks"] / ticks / max(peak["answered"], 1) * microseconds
    cpu_text = f"{cpu:.1f} µs"
    if peak["upstream"] >= 0:
        upstream = peak["upstream"] / ticks / max(peak["answered"], 1) * microseconds
        cpu_text += f", and {upstream:.1f} µs on the upstream"
    memory = max(each["memory"] for each in peaks)
    return (
        f"| {server} | {spread(peak['rate'], min(rates), max(rates))} | {peak['p50']:.2f} / {peak['p99']:.2f} ms "
        f"| {cpu_text} | {held_text(steps)} | {memory:.1f} MiB |"
    )


def servers_of(peaks):
    found = []
    for peak in peaks:
        if peak["server"] not in found:
            found.append(peak["server"])
    return found


def calls_of(peaks):
    found = []
    for peak in peaks:
        if peak["call"] not in found:
            found.append(peak["call"])
    return found


def ratios(peaks, servers, calls, skipped):
    """The ratio of connect-zig's median peak to each other server's, by call."""
    lines = ["| Call | " + " | ".join(server for server in servers if server != reference) + " |"]
    lines.append("|---" * len(servers) + "|")
    for call in calls:
        ours = median_peak(of(peaks, reference, call))
        cells = []
        for server in servers:
            if server == reference:
                continue
            theirs = median_peak(of(peaks, server, call))
            if (server, call) in skipped:
                cells.append("not served")
            else:
                cells.append(f"{ours['rate'] / theirs['rate']:.2f}x" if ours and theirs else "none")
        lines.append(f"| {call} | " + " | ".join(cells) + " |")
    return lines


def report(path, ticks, arguments):
    h2load, oha, versions, placement, rounds, connections, peak_seconds, step_seconds = arguments
    peaks, steps = read(path)
    skipped = skips(path)
    servers, calls = servers_of(peaks), calls_of(peaks)
    lines = [
        "## REST transcoders, one core each, HTTP/1.1 in cleartext",
        "",
        f"- Machine: {machine.machine()}; {placement}.",
        f"- Servers: {versions}.",
        (
            f"- Peak: {h2load}, {connections} connections, {peak_seconds} s a round. Climb: {oha}, "
            f"{connections} connections with its latency correction, {step_seconds} s a step; a step "
            "fails past p99 100 ms."
        ),
        (
            f"- Each cell gives the median of {rounds} round(s), with the range when the rounds differ. "
            "A rate held marked ≥ is a floor: no step above it failed on the server."
        ),
        "",
        "connect-zig's peak over each other server's:",
        "",
        *ratios(peaks, servers, calls, skipped),
    ]
    for call in calls:
        lines += [
            "",
            f"### {call}",
            "",
            (
                "| Server | Peak, calls a second | p50 / p99 at the peak | CPU a call | Held at p99 ≤ 100 ms "
                "| Peak memory |"
            ),
            "|---|---|---|---|---|---|",
        ]
        for server in servers:
            if (server, call) in skipped:
                lines.append(f"| {server} | not served: {skipped[(server, call)]} | | | | |")
            else:
                lines.append(row(server, of(peaks, server, call), of(steps, server, call), ticks))
    return "\n".join(lines)


def main():
    command = sys.argv[1]
    if command == "peak":
        path, server, call = sys.argv[2:5]
        peak = median_peak(of(read(path)[0], server, call))
        if peak is not None:
            print(f"{peak['rate']:.0f}")
    elif command == "report":
        print(report(sys.argv[2], int(sys.argv[3]), sys.argv[4:12]))
    else:
        sys.exit(f"rest_bench_report.py: no command named {command}")


if __name__ == "__main__":
    main()
