#!/usr/bin/env python3
"""The steps of the climb of tools/transcoding_bench_check.sh (decision 58).

    tools/transcoding_bench/transcoding_bench_step.py measure <oha.json> <rate> <seconds> <load share>
    tools/transcoding_bench/transcoding_bench_step.py next <results> <round> <server> <call> <peak>

`measure` reads oha's JSON report of one step at <rate> calls a second for <seconds>, with the
share of the load's CPUs that was busy, or -1 with no CPU pinned. It prints the step's calls, its
calls a second, p50 and p99 in milliseconds, the calls not answered 200, its verdict, and the
load's share. A step passes when p99 is 100 ms or less, each call is answered 200, and the server
answers at least 95% of the calls the step sends. A step that fails while the load's CPUs were 90%
busy or more ends as "load": the load, not the server, may have set the limit.

`next` prints the next rate of one server's climb of one call in one round, from the results so
far, or nothing when the climb ends. The climb runs at shares of the server's peak for the call:
first up the ladder, until a step fails, then three more steps that halve the gap between the
highest step that passed and the lowest step that failed. A climb whose first step fails ends.
"""

import json
import sys

milliseconds = 1000
limit_ms = 100.0
# The share of a step's calls the server must answer.
answered_share = 0.95
# The share of the load's CPUs at or above which a step that failed ends as "load".
load_busy = 0.90
status_ok = "200"
# The rungs of the ladder, as shares of the peak.
ladder = (0.5, 0.6, 0.7, 0.8, 0.9, 1.0, 1.1, 1.2, 1.35, 1.5, 1.75, 2.0)
halvings = 3


def percentile_ms(report, name):
    """A percentile of oha's report in milliseconds: oha writes seconds, or null with no call."""
    value = report.get("latencyPercentiles", {}).get(name)
    return float(value) * milliseconds if value is not None else float("inf")


def measure(report, rate, seconds, load_share):
    """The fields of one step's line, from oha's report as a dict."""
    statuses = report.get("statusCodeDistribution", {})
    answered = sum(statuses.values())
    errors = sum(report.get("errorDistribution", {}).values())
    not_ok = answered - statuses.get(status_ok, 0) + errors
    p50, p99 = percentile_ms(report, "p50"), percentile_ms(report, "p99")
    if not_ok:
        verdict = "refused"
    elif p99 > limit_ms:
        verdict = "latency"
    elif answered < answered_share * rate * seconds:
        verdict = "short"
    else:
        verdict = "pass"
    if verdict != "pass" and load_share >= load_busy:
        verdict = "load"
    return [answered, answered / seconds, p50, p99, not_ok, verdict, load_share]


def read_steps(path, round_number, server, call):
    """The rates and verdicts of one climb's steps so far: each line `step <round> <server> <call>
    <rate> ... <verdict> ...` of the results, in the order of `measure`'s fields after the rate."""
    steps = []
    with open(path) as lines:
        for line in lines:
            fields = line.split()
            if fields[:4] == ["step", str(round_number), server, call]:
                steps.append((float(fields[4]), fields[10]))
    return steps


def next_rate(steps, peak):
    """The next rate of a climb, or None when it ends."""
    if not steps:
        return ladder[0] * peak
    passed = [rate for rate, verdict in steps if verdict == "pass"]
    failed = [rate for rate, verdict in steps if verdict != "pass"]
    if not failed:
        rung = len(steps)
        return ladder[rung] * peak if rung < len(ladder) else None
    if not passed:
        return None
    best = max(passed)
    above = [rate for rate in failed if rate > best]
    after_failure = len(steps) - min(index for index, (_, verdict) in enumerate(steps) if verdict != "pass") - 1
    if not above or after_failure >= halvings:
        return None
    return (best + min(above)) / 2


def main():
    command = sys.argv[1]
    if command == "measure":
        path, rate, seconds, load_share = sys.argv[2:6]
        with open(path) as file:
            report = json.load(file)
        fields = measure(report, float(rate), float(seconds), float(load_share))
        print(" ".join(f"{field:.3f}" if isinstance(field, float) else str(field) for field in fields))
    elif command == "next":
        path, round_number, server, call, peak = sys.argv[2:7]
        rate = next_rate(read_steps(path, round_number, server, call), float(peak))
        if rate is not None:
            print(f"{rate:.0f}")
    else:
        sys.exit(f"transcoding_bench_step.py: no command named {command}")


if __name__ == "__main__":
    main()
