#!/usr/bin/env python3
"""Draws websocket-throughput.svg or websocket-latency.svg from the log of CI's websocket-bench
job (tools/websocket_bench_check.sh, decision 62).

    tools/websocket_chart.py <log> <run> <commit> <version> throughput|latency [out.svg] [--previous <file>]

The job runs the streaming example's server of the previous tag and of this commit in turns on
one runner, and tools/websocket_rounds.py reads its rounds. Each bar is this commit's median, and
its whisker spans its rounds. A dashed line marks the previous tag's median from the same job,
and a mark needs each round past each round of that tag (tools/chart_change.py). So the chart
compares with no earlier run, and a `--previous` file changes nothing. <run> names the run in the
subtitle, as docs/performance.md asks of a published number, and the first line under the title
names <version> and <commit> (tools/chart_version.py).
"""

import math
import pathlib
import re
import statistics
import sys

sys.path.insert(0, str(pathlib.Path(__file__).parent))

import chart_change
import chart_machine
import chart_version
import websocket_rounds

kinds = ["throughput", "latency"]


def drawn_of(kind):
    """The values a kind draws, as tools/websocket_rounds.py's keys, in the order of the rows."""
    metrics = ["throughput"] if kind == "throughput" else ["p50", "p99"]
    return [f"{message} {metric}" for message in websocket_rounds.messages for metric in metrics]


# The chart's style sheet: its colors in light and dark, and its fonts.
style = (
    """<style>
svg { --surface:#fcfcfb; --ink:#0b0b0b; --ink2:#52514e; --muted:#8a8984; --grid:#e4e3df; --zig:#2a78d6; }
@media (prefers-color-scheme: dark) {
  svg { --surface:#1a1a19; --ink:#f0efec; --ink2:#c3c2b7; --muted:#8f8e86; --grid:#33332f; --zig:#3987e5; }
}
text { font-family: -apple-system, "Segoe UI", Helvetica, Arial, sans-serif; fill: var(--ink); }
.title { font-size: 17px; font-weight: 600; }
.sub { font-size: 12.5px; fill: var(--ink2); }
.row { font-size: 12.5px; fill: var(--ink2); }
.val { font-size: 11px; font-weight: 600; paint-order: stroke; stroke: var(--surface); stroke-width: 3px; stroke-linejoin: round; }
.tick { font-size: 11px; fill: var(--muted); }
.whisker { stroke: var(--ink2); stroke-width: 1.5; }
"""
    + chart_change.style
    + "\n</style>"
)


def line_of(path, name):
    """The text after `name: ` on the first line of the log that starts with it, or None."""
    with open(path) as log:
        for raw in log:
            line = websocket_rounds.stamp.sub("", raw)
            if line.startswith(f"{name}: "):
                return line[len(name) + 2 :].strip()
    return None


def rates_of(rows):
    """The rate of each message's latency runs, which each round of both builds shares."""
    return {message: rows[("change", message)][0]["rate /s"] for message in websocket_rounds.messages}


def base_of(entry, tag):
    """The base that a bar records, as tools/websocket_rounds.py gives it."""
    return websocket_rounds.base_of(entry, tag)


def value_text(kind, value):
    """A value as a bar's label prints it."""
    return f"{value:,.0f}/s" if kind == "throughput" else f"{value:,.0f} µs"


def title_of(kind, found):
    """The chart's title, from the small message's medians."""
    if kind == "throughput":
        rate = statistics.median(found["small throughput"]["change"])
        return f"connect-zig echoes {rate:,.0f} small messages a second over WebSocket"
    p50 = statistics.median(found["small p50"]["change"])
    return f"connect-zig echoes a small message over WebSocket in {p50:,.0f} µs at the p50"


def lines_of(kind, context):
    """The lines under the title's version line."""
    tag, rounds, messages, rates = context["tag"], context["rounds"], context["messages"], context["rates"]
    share = context["share"]
    first = f"A bidirectional call, Chat of the streaming example, over TLS: {messages}."
    if kind == "throughput":
        second = "Each bar counts the echoes of a closed loop: 8 calls, each with a fixed count of messages in flight."
    else:
        rate_text = ", ".join(f"{message} {rate:,.0f}/s" for message, rate in rates.items())
        pace = f"{share} of the lower peak of round 0" if share else "a fixed rate"
        second = f"An open loop at {pace} ({rate_text}), timed from each planned instant."
    third = (
        f"Each bar is this commit's median of {rounds} rounds, and its whisker spans them. A dashed line is {tag}'s."
    )
    return [first, second, third]


class Plot:
    """The axis of a chart: a linear one from 0 for throughput, a logarithmic one for latency."""

    def __init__(self, kind, values, width):
        self.kind, self.width = kind, width
        if kind == "throughput":
            self.low, self.high = 0.0, max(values) * 1.1
        else:
            self.low = math.floor(math.log10(min(values)))
            self.high = math.ceil(math.log10(max(values)))
            self.high += 1 if self.high == self.low else 0

    def x(self, value):
        if self.kind == "throughput":
            return value / self.high * self.width
        return (math.log10(value) - self.low) / (self.high - self.low) * self.width

    def ticks(self):
        """Each tick's value and its text."""
        if self.kind == "throughput":
            step = 10 ** math.floor(math.log10(self.high / 2))
            count = int(self.high // step)
            if count > 6:
                step *= 2 if count <= 12 else 5
            return [(index * step, f"{index * step:,.0f}") for index in range(int(self.high // step) + 1)]
        return [(10**e, f"{10**e:,.0f} µs") for e in range(self.low, self.high + 1)]


def bar_path(x, y, width, height):
    """A bar with a 4px rounded data end, square at the baseline."""
    radius = min(4, width / 2)
    return (
        f'<path d="M{x:.1f},{y} h{width - radius:.1f} a{radius:.1f},{radius:.1f} 0 0 1 {radius:.1f},{radius:.1f} '
        f"v{height - 2 * radius:.1f} a{radius:.1f},{radius:.1f} 0 0 1 {-radius:.1f},{radius:.1f} "
        f'h{-(width - radius):.1f} z" fill="var(--zig)"/>'
    )


def draw_row(a, change, row, place):
    """One value's bar, its whisker, its dashed line at the base, and its label. `row` is the
    chart's kind, the value's key, its entry and the base's tag; `place` the plot, the bars' left
    edge, the row's top and the bar's height."""
    kind, key, entry, tag = row
    plot, ox, y, bar_h = place
    median = statistics.median(entry["change"])
    width = max(plot.x(median), 1)
    a(bar_path(ox, y, width, bar_h))
    low, high = ox + plot.x(min(entry["change"])), ox + plot.x(max(entry["change"]))
    middle = y + bar_h / 2
    a(f'<line class="whisker" x1="{low:.1f}" y1="{middle:.1f}" x2="{high:.1f}" y2="{middle:.1f}"/>')
    base = base_of(entry, tag)
    spot = (lambda value: ox + plot.x(value), y, bar_h, max(ox + width, high))
    mark, end = change.bar(a, key, entry["name"], median, spot, base=base, higher_is_better=entry["higher_is_better"])
    text = f"{value_text(kind, median)}, {tag} {value_text(kind, base['value'])}{mark}"
    a(f'<text class="val" x="{end + 5:.1f}" y="{y + bar_h - 4}">{text}</text>')


def head(a, kind, context, size):
    """The chart's frame, its title, and the lines under it."""
    W, H = size
    title = title_of(kind, context["found"]) + chart_machine.ending(context["architecture"])
    a(
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {H}" width="{W}" height="{H}" role="img" aria-labelledby="t d">'
    )
    a(f'<title id="t">Connect over WebSocket: {kind} of this commit against {context["tag"]}</title>')
    describe = "; ".join(
        f"{context['found'][key]['name']}: {statistics.median(context['found'][key]['change']):,.0f}, "
        f"{context['tag']} {statistics.median(context['found'][key]['base']):,.0f}"
        for key in drawn_of(kind)
    )
    a(f'<desc id="d">{title}. {describe}.</desc>')
    a(style)
    a(f'<rect width="{W}" height="{H}" rx="8" fill="var(--surface)"/>')
    a(f'<text class="title" x="24" y="34">{title}</text>')
    a(f'<text class="sub" x="24" y="56">{chart_version.line(context["version"], context["commit"])}</text>')
    for index, line in enumerate(lines_of(kind, context)):
        a(f'<text class="sub" x="24" y="{74 + 18 * index}">{line}</text>')
    where = f", {context['machine']}" if context["machine"] else ""
    a(f'<text class="sub" x="24" y="128">One CI job ran both builds in turns: run {context["run"]}{where}.</text>')


def draw(kind, context):
    """The chart's SVG text. `context` holds the values (`found`), the base's tag, the count of
    rounds, the messages' line, the latency rates, the run, the commit, the version, the machine,
    and the architecture."""
    found = context["found"]
    keys = drawn_of(kind)
    change = chart_change.Change(None, context["machine"])
    W, label_w, top = 840, 110, 138 + chart_version.line_h
    bar_h, row_gap = 18, 14
    plot_w = W - 24 - label_w - 250
    values = [value for key in keys for value in found[key]["change"] + found[key]["base"]]
    plot = Plot(kind, values, plot_w)
    bottom = top + len(keys) * (bar_h + row_gap) - row_gap
    # Each value names a base, so the foot holds two lines of marks (tools/chart_change.py).
    H = bottom + 44 + 2 * chart_change.note_line_height
    parts = []
    a = parts.append
    head(a, kind, context, (W, H))
    ox = 24 + label_w
    for value, text in plot.ticks():
        x = ox + plot.x(value)
        a(f'<line x1="{x:.1f}" y1="{top - 4}" x2="{x:.1f}" y2="{bottom + 4}" stroke="var(--grid)" stroke-width="1"/>')
        a(f'<text class="tick" x="{x:.1f}" y="{bottom + 18}" text-anchor="middle">{text}</text>')
    for index, key in enumerate(keys):
        y = top + index * (bar_h + row_gap)
        label = key if kind == "latency" else key.split()[0]
        a(f'<text class="row" x="{ox - 10}" y="{y + bar_h / 2 + 4:.1f}" text-anchor="end">{label}</text>')
        draw_row(a, change, (kind, key, found[key], context["tag"]), (plot, ox, y, bar_h))
    chart_change.draw_note(a, change, 24, H)
    a("</svg>")
    return "\n".join(parts) + "\n", change


def share_of(text):
    """The share of round 0's peak that sets the open loop's rate, from the log's line of rates:
    "small 62949/s, medium 9927/s in the open loop, 5% of the lower peak of round 0"."""
    found = re.search(r"(\d+)% of the lower peak", text or "")
    return f"{found.group(1)}%" if found else None


def messages_of(text):
    """The messages' line of the chart, from the log's: "small 64 octets, medium 1024 octets"."""
    sizes = re.findall(r"(\w+) (\d+) octets", text or "")
    return ", ".join(f"{name} messages of {int(octets):,} octets" for name, octets in sizes) or "two messages"


def context_of(log, arguments):
    """What `draw` reads, from the log and the command line's run, commit and version."""
    machine, tag, rows = websocket_rounds.read(log)
    absent = websocket_rounds.missing(rows)
    if absent is not None:
        sys.exit(f"{log}: no round of {absent}")
    found = websocket_rounds.comparison(rows)
    run, commit, version = arguments
    return {
        "found": found,
        "tag": tag or "the base",
        "rounds": len(found["small throughput"]["change"]),
        "messages": messages_of(line_of(log, "Messages")),
        "rates": rates_of(rows),
        "share": share_of(line_of(log, "Rates")),
        "run": run,
        "commit": commit,
        "version": version,
        "machine": machine,
        "architecture": chart_machine.read(log),
    }


def main():
    # The previous tag's file compares nothing: each value compares with its base in the same job.
    arguments, _ = chart_change.split_arguments(sys.argv)
    log, run, commit, version, kind = arguments[1:6]
    if kind not in kinds:
        sys.exit(f"websocket_chart.py: the kind is throughput or latency, not {kind!r}")
    out = arguments[6] if len(arguments) > 6 else f"websocket-{kind}.svg"
    svg, change = draw(kind, context_of(log, (run, commit, version)))
    pathlib.Path(out).write_text(svg)
    change.write(out, f"websocket-{kind}", run, commit)


if __name__ == "__main__":
    main()
