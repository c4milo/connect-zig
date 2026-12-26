#!/usr/bin/env python3
"""Draws transcoding-vs-others.svg from the report of CI's transcoding-bench job (tools/transcoding_bench_check.sh,
decision 58).

    tools/transcoding_chart.py <report.md> <run> <commit> <version> [out.svg] [--previous <transcoding-vs-others.json>]

<report.md> holds the job's output. The chart draws the table of each call: each server's median
peak in calls a second, on one core, over HTTP/1.1 in cleartext, a dot at each round's peak, and a
tick at the highest rate that the server held with p99 at 100 ms or less as oha climbed, with an
arrow when that rate is a floor. A server that does not serve a call gets no bar, and the chart
says why. connect-zig's label names the next fastest server, with the report's ratio: the median
of the ratios of the rounds, and their range (decision 58 as amended). A † marks a result that
breaks a rule of the method. The axis is linear, from zero. <run> names the run in the subtitle,
as docs/performance.md asks of a published number, and the first line under the title names
<version> and <commit> (tools/chart_version.py). The chart stops when the report measured another
commit. connect-zig's bars mark their change since the previous tag against vanguard-go's peak in
the same run (tools/chart_change.py).
"""

import math
import pathlib
import re
import sys

import chart_change
import chart_machine
import chart_version

# The time GitHub writes before each line of a job's log, which a log saved from a run holds.
stamp = re.compile(r"^\d{4}-\d\d-\d\dT[0-9:.]+Z ")

calls = ["get", "list", "create"]
reference = "connect-zig"
# The server that a change of connect-zig's peak counts against: it serves every call.
baseline = "vanguard-go"
# The servers, as the report names them, in the order of the bars, with each one's color and the
# pattern of its version in the report's line of servers.
servers = [
    ("connect-zig", "--zig", None),
    ("vanguard-go", "--vanguard", r"vanguard-go (v[0-9.]+)"),
    ("grpc-gateway", "--gateway", r"grpc-gateway (v[0-9.]+)"),
    ("aspnet", "--aspnet", r"transcoding ([0-9.]+)"),
    ("envoy", "--envoy", r"Envoy ([0-9.]+[0-9])"),
    ("rest_over_grpc", "--rust", r"rest_over_grpc ([0-9.]+[0-9])"),
]
names = {"aspnet": "ASP.NET Core", "envoy": "Envoy"}
# The heading of the report's list of results that break a rule of the method.
checks_heading = "Checks of the method"
# The mark of a result that breaks a rule of the method.
flag_mark = "†"
# The space between a bar's last mark, a dot, a tick, or an arrow, and its label.
label_gap = 5
# The radius of a round's dot.
dot_r = 2.5
# The calls a second between two ticks of the axis.
tick_step = 50_000
# A legend entry: the swatch and the space before its text, the width of a character of its text,
# and the space after it. A row of entries wraps before it passes the chart's right edge.
legend_swatch, legend_char, legend_space = 18, 7, 20
# The height of a row of the legend.
legend_row_h = 20
# The ratio under which the chart gives hundredths.
hundredths_below = 2


def number(text):
    return int(text.replace(",", ""))


def cells_of(line):
    return [cell.strip() for cell in line.strip().strip("|").split("|")]


class Report:
    """What the chart reads of the report: each server's median peak of each call and the peak of
    each round, the rate it held and whether that rate is a floor, connect-zig's ratio over the next
    fastest server, the reason of each call a server does not serve, each result that breaks a rule
    of the method, the machine, the rounds, the commit measured, and the servers' versions."""

    def __init__(self):
        self.peaks, self.rounds_of, self.held, self.floors = {}, {}, {}, set()
        self.next, self.skips, self.flags = {}, {}, {}
        self.machine = self.rounds = self.commit = self.call = None
        self.versions = {}

    def read_line(self, line):
        if line.startswith("- Machine: "):
            # The model and the count of CPUs, but a model that the machine did not name.
            parts = [part.strip() for part in line[len("- Machine: ") :].split(";")[0].split(",")[:2]]
            self.machine = ", ".join(part for part in parts if part not in ("", "-")) or None
        elif line.startswith("- Servers: "):
            self.read_servers(line)
        elif match := re.search(r"the median of (\d+) round", line):
            self.rounds = int(match.group(1))
        elif line.startswith("### "):
            self.call = line[len("### ") :].strip()
        elif line.startswith("|") and self.call in calls:
            self.read_row(line)
        elif line.startswith("|") and self.call is None:
            self.read_ratio(line)
        elif self.call == checks_heading and (match := re.match(r"- (\S+) (\S+): (.*)", line)):
            self.flags.setdefault((match.group(1), match.group(2)), []).append(match.group(3))

    def read_servers(self, line):
        if match := re.search(r"connect-zig (\S+?);", line):
            self.commit = match.group(1)
        for server, _, pattern in servers:
            match = pattern and re.search(pattern, line)
            if match:
                self.versions[server] = match.group(1)

    def read_ratio(self, line):
        """A row of the table of ratios: the next fastest server, and the median ratio over the
        fastest other server of each round, with their range when the rounds differ."""
        cells = cells_of(line)
        if cells[0] not in calls or len(cells) < 2:
            return
        if match := re.match(r"(\S+), ([0-9.]+)x(?: \(([0-9.]+)x to ([0-9.]+)x\))?", cells[1]):
            name, ratio, low, high = match.groups()
            self.next[cells[0]] = {
                "name": name,
                "ratio": float(ratio),
                "low": float(low or ratio),
                "high": float(high or ratio),
            }

    def read_row(self, line):
        cells = cells_of(line)
        server, peak = cells[0], cells[1] if len(cells) > 1 else ""
        key = (server, self.call)
        if peak.startswith("not served: "):
            self.skips[key] = peak[len("not served: ") :]
        elif match := re.match(r"([0-9,]+)(?: \(([^)]*)\))?", peak):
            self.peaks[key] = number(match.group(1))
            each = match.group(2)
            self.rounds_of[key] = [number(value) for value in each.split(" / ")] if each else [self.peaks[key]]
            # The rate held, "≥ " before it when it is a floor, or "none" when no step held.
            held = cells[4] if len(cells) > 4 else ""
            if match := re.match(r"(≥ )?([0-9,]+)", held):
                self.held[key] = number(match.group(2))
                if match.group(1):
                    self.floors.add(key)


def read(path):
    """The report's `Report`."""
    report = Report()
    with open(path) as lines:
        for raw in lines:
            report.read_line(stamp.sub("", raw.rstrip("\n")))
    return report


def missing(report):
    """The first server and call with neither a peak nor a reason, or the first call with no
    ratio, or None."""
    for call in calls:
        for server, _, _ in servers:
            if (server, call) not in report.peaks and (server, call) not in report.skips:
                return f"{server} {call}"
        if call not in report.next:
            return f"the ratio of {call}"
    return None


def times_next(report, call):
    """connect-zig's ratio over the next fastest server of a call: the median of the rounds'."""
    return report.next[call]["ratio"]


def places_of(ratio):
    """The decimal places of a ratio: hundredths under 2, where a tenth is a large share of what the
    ratio says over 1, and tenths from 2 (design §8 step 60)."""
    return 2 if ratio < hundredths_below else 1


def range_text(low, high):
    """A range of ratios in the places of its low end, or in hundredths when its two ends round to the
    same tenth, since "1.6 to 1.6" says nothing. One number when the two ends are the same in
    hundredths too."""
    first = places_of(low)
    for places in range(first, 3):
        ends = f"{low:.{places}f}", f"{high:.{places}f}"
        if ends[0] != ends[1]:
            return f"{ends[0]} to {ends[1]}"
    return f"{low:.{first}f}"


def ratio_label(report, call):
    """connect-zig's ratio of a call, the server it counts over, and the range of the rounds."""
    found = report.next[call]
    text = f"{found['ratio']:.{places_of(found['ratio'])}f}× {names.get(found['name'], found['name'])}"
    if found["low"] != found["high"]:
        text += f" ({range_text(found['low'], found['high'])})"
    return text


def legend_name(report, server):
    name = names.get(server, server)
    version = report.versions.get(server)
    return f"{name} {version}" if version else name


def legend_rows(report, left, right):
    """The legend's entries in rows that end before `right`: each entry's color, its name, and the
    x where its swatch starts."""
    rows, x = [[]], left
    for server, fill, _ in servers:
        name = legend_name(report, server)
        space = legend_swatch + legend_char * len(name)
        if rows[-1] and x + space > right:
            rows.append([])
            x = left
        rows[-1].append((fill, name, x))
        x += space + legend_space
    return rows


# The chart's style sheet: its colors in light and dark, and its fonts.
style = (
    """<style>
svg { --surface:#fcfcfb; --ink:#0b0b0b; --ink2:#52514e; --muted:#8a8984; --grid:#e4e3df; --zig:#2a78d6; --vanguard:#eb6834; --gateway:#e2af27; --aspnet:#3a9b6c; --envoy:#8a63d2; --rust:#e24d8b; }
@media (prefers-color-scheme: dark) {
  svg { --surface:#1a1a19; --ink:#f0efec; --ink2:#c3c2b7; --muted:#8f8e86; --grid:#33332f; --zig:#3987e5; --vanguard:#d95926; --gateway:#c1980e; --aspnet:#4caf7d; --envoy:#9b7be0; --rust:#e24d8b; }
}
text { font-family: -apple-system, "Segoe UI", Helvetica, Arial, sans-serif; fill: var(--ink); }
.title { font-size: 17px; font-weight: 600; }
.sub { font-size: 12.5px; fill: var(--ink2); }
.row { font-size: 12.5px; fill: var(--ink2); }
.val { font-size: 11px; font-weight: 600; paint-order: stroke; stroke: var(--surface); stroke-width: 3px; stroke-linejoin: round; }
.none { font-size: 11px; fill: var(--muted); }
.tick { font-size: 11px; fill: var(--muted); }
.legend { font-size: 12.5px; fill: var(--ink2); }
.held { stroke: var(--ink); stroke-width: 2; }
.floor { stroke: var(--ink); stroke-width: 1.5; fill: none; }
.round { fill: var(--ink); stroke: var(--surface); stroke-width: 1; }
"""
    + chart_change.style
    + "\n</style>"
)


class Layout:
    """The chart's sizes, and where a value lands on its axis."""

    width = 840
    pad_l = 24
    label_w = 70
    bar_h, bar_gap, group_gap = 12, 2, 16

    def __init__(self, report, change, lines):
        """`lines` counts the lines under the title."""
        self.legend_y = 40 + 18 * lines + chart_version.line_h
        self.legend_rows = legend_rows(report, self.pad_l, self.width - self.pad_l)
        # Under the servers' rows, a row explains the tick of the rate held, and another the dots
        # of the rounds, when there is more than one.
        self.dots = (report.rounds or 1) > 1
        self.top = self.legend_y + 32 + legend_row_h * (len(self.legend_rows) + (1 if self.dots else 0))
        self.group_h = len(servers) * self.bar_h + (len(servers) - 1) * self.bar_gap
        self.row_h = self.group_h + self.group_gap
        self.bottom = self.top + self.row_h * len(calls) - self.group_gap
        # The longest label, connect-zig's, takes space for its ratio, the server it counts over and
        # their range, and for its change since the previous tag too.
        self.plot_w = self.width - self.pad_l - self.label_w - 240 - (40 if change.previous is not None else 0)
        # The axis holds each round's peak, each rate held, and the previous tag's line on each of
        # connect-zig's bars.
        rounds = [value for values in report.rounds_of.values() for value in values]
        drawn = [*rounds, *report.held.values(), *(change.was(call) or 0 for call in calls)]
        self.high = math.ceil(max(drawn) / tick_step) * tick_step
        self.x0 = self.pad_l + self.label_w

    def height(self, change):
        """The chart's height, once the bars have recorded what the note at its foot says."""
        return self.bottom + 48 + chart_change.note_height(change)

    def x(self, value):
        return self.x0 + value / self.high * self.plot_w


def bar(x, y, width, height, fill):
    """A bar with a 4px rounded data end, square at the baseline."""
    radius = min(4, width / 2)
    return (
        f'<path d="M{x:.1f},{y:.1f} h{width - radius:.1f} a{radius:.1f},{radius:.1f} 0 0 1 {radius:.1f},{radius:.1f} '
        f"v{height - 2 * radius:.1f} a{radius:.1f},{radius:.1f} 0 0 1 {-radius:.1f},{radius:.1f} "
        f'h{-(width - radius):.1f} z" fill="var({fill})"/>'
    )


def headings(report, run, commit, version, architecture=None):
    """The title, which ends with the architecture, then the lines under it."""
    ratios = [times_next(report, call) for call in calls]
    title = f"connect-zig serves {range_text(min(ratios), max(ratios))} times the transcoded calls of the next fastest transcoder"
    title += chart_machine.ending(architecture)
    many = (report.rounds or 1) > 1
    rounds = f"the median of {report.rounds} rounds, with a dot for each" if many else "one round"
    lines = [
        chart_version.line(version, commit),
        f"The peak of each server on one core, over HTTP/1.1 in cleartext: h2load on 64 connections, {rounds}.",
    ]
    if many:
        lines.append(
            "A ratio is the median of the ratios of the rounds, each over the fastest other server of its round, "
            "then their range."
        )
    lines.append(
        "Each server answered each call with the same JSON. Envoy's core alone counts: its gRPC upstream ran on other cores."
    )
    lines += [
        f"{names.get(server, server)} serves no {call} call: {reason}."
        for (server, call), reason in report.skips.items()
    ]
    if report.flags:
        lines.append(f"{flag_mark} marks a result that breaks a rule of the method: the report says which, and why.")
    where = f", {report.machine}" if report.machine else ""
    lines.append(
        f"One local run ran all six{where}." if run == "local" else f"One CI job ran all six: run {run}{where}."
    )
    return title, lines


def draw_legend(a, layout):
    for row, entries in enumerate(layout.legend_rows):
        y = layout.legend_y + legend_row_h * row
        for fill, name, x in entries:
            a(f'<rect x="{x}" y="{y - 10}" width="12" height="12" rx="2" fill="var({fill})"/>')
            a(f'<text class="legend" x="{x + legend_swatch}" y="{y}">{name}</text>')
    y = layout.legend_y + legend_row_h * len(layout.legend_rows)
    a(f'<line class="held" x1="{layout.pad_l + 6}" y1="{y - 11}" x2="{layout.pad_l + 6}" y2="{y + 3}"/>')
    a(
        f'<text class="legend" x="{layout.pad_l + 18}" y="{y}">The highest rate held with p99 at 100 ms or less, '
        "as oha climbed at shares of the peak; an arrow marks a floor</text>"
    )
    if layout.dots:
        y += legend_row_h
        a(f'<circle class="round" cx="{layout.pad_l + 6}" cy="{y - 4}" r="{dot_r}"/>')
        a(f'<text class="legend" x="{layout.pad_l + 18}" y="{y}">The peak of one round</text>')


def draw_axis(a, layout):
    for value in range(0, layout.high + 1, tick_step):
        x = layout.x(value)
        a(
            f'<line x1="{x:.1f}" y1="{layout.top - 4}" x2="{x:.1f}" y2="{layout.bottom + 4}" stroke="var(--grid)" stroke-width="1"/>'
        )
        a(f'<text class="tick" x="{x:.1f}" y="{layout.bottom + 18}" text-anchor="middle">{value // 1000:,}k</text>')
    a(
        f'<text class="tick" x="{layout.x0 + layout.plot_w:.1f}" y="{layout.bottom + 34}" text-anchor="end">'
        "calls a second</text>"
    )


def draw_rounds(a, report, layout, place):
    """A dot at each round's peak, on the bar's middle, when the rounds differ. Gives the right
    edge of the dots, or the axis's start with none."""
    key, y = place
    values = report.rounds_of.get(key, [])
    if len(set(values)) < 2:
        return layout.x0
    middle = y + layout.bar_h / 2
    for value in values:
        a(f'<circle class="round" cx="{layout.x(value):.1f}" cy="{middle:.1f}" r="{dot_r}"/>')
    return layout.x(max(values)) + dot_r


def draw_held(a, report, layout, place):
    """The tick at the rate held, with an arrow after it when that rate is a floor. Gives the
    right edge of the two, or the axis's start with no tick."""
    key, y = place
    held = report.held.get(key)
    if held is None:
        return layout.x0
    x = layout.x(held)
    a(f'<line class="held" x1="{x:.1f}" y1="{y - 2}" x2="{x:.1f}" y2="{y + layout.bar_h + 2}"/>')
    if key not in report.floors:
        return x + 1
    middle = y + layout.bar_h / 2
    a(f'<path class="floor" d="M{x + 2:.1f},{middle - 3:.1f} l3,3 l-3,3"/>')
    return x + 6


def draw_bar(a, report, change, layout, place):
    """One server's bar of one call, with its dots, its tick and its label, or the words "not
    served". The label starts past the bar, its dots, and its tick."""
    call, server, fill, y = place
    value = report.peaks.get((server, call))
    if value is None:
        a(f'<text class="none" x="{layout.x0 + 4}" y="{y + layout.bar_h - 2}">not served</text>')
        return
    width = max(layout.x(value) - layout.x0, 1)
    a(bar(layout.x0, y, width, layout.bar_h, fill))
    end = max(
        layout.x0 + width,
        draw_rounds(a, report, layout, ((server, call), y)),
        draw_held(a, report, layout, ((server, call), y)),
    )
    text = f"{value:,}"
    if server == reference:
        others = {"label": baseline, "value": report.peaks[(baseline, call)]}
        mark, end = change.bar(
            a, call, f"{call}, peak in calls a second", value, (layout.x, y, layout.bar_h, end), reference=others
        )
        text = f"{value:,}, {ratio_label(report, call)}{mark}"
    if (server, call) in report.flags:
        text += f" {flag_mark}"
    a(f'<text class="val" x="{end + label_gap:.1f}" y="{y + layout.bar_h - 2}">{text}</text>')


def draw(report, run, commit, version, change=None, architecture=None):
    """The chart's SVG text. `change` is the chart's `chart_change.Change`, which keeps the values
    connect-zig's bars draw, and `architecture` ends the title (tools/chart_machine.py)."""
    change = change or chart_change.Change(None, report.machine)
    title, lines = headings(report, run, commit, version, architecture)
    layout = Layout(report, change, len(lines))
    describe = "; ".join(
        f"{call}: connect-zig {ratio_label(report, call)}, "
        + ", ".join(
            f"{legend_name(report, server)} {report.peaks[(server, call)]:,}"
            + (f", held {report.held[(server, call)]:,}" if (server, call) in report.held else "")
            for server, _, _ in servers
            if (server, call) in report.peaks
        )
        for call in calls
    )
    body = []
    a = body.append
    draw_legend(a, layout)
    draw_axis(a, layout)
    for row, call in enumerate(calls):
        y = layout.top + row * layout.row_h
        a(
            f'<text class="row" x="{layout.x0 - 10}" y="{y + layout.group_h / 2 + 4:.1f}" text-anchor="end">{call}</text>'
        )
        for index, (server, fill, _) in enumerate(servers):
            draw_bar(a, report, change, layout, (call, server, fill, y + index * (layout.bar_h + layout.bar_gap)))
    height = layout.height(change)
    chart_change.draw_note(a, change, layout.pad_l, height)
    parts = [
        (
            f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {layout.width} {height}" '
            f'width="{layout.width}" height="{height}" role="img" aria-labelledby="t d">'
        ),
        '<title id="t">The peak of six HTTP transcoders, each on one core, in calls a second</title>',
        (
            f'<desc id="d">{title}. Each bar is a peak in calls a second, and its tick the highest rate held '
            f"with p99 at 100 ms or less. {describe}.</desc>"
        ),
        style,
        f'<rect width="{layout.width}" height="{height}" rx="8" fill="var(--surface)"/>',
        f'<text class="title" x="{layout.pad_l}" y="34">{title}</text>',
        *(
            f'<text class="sub" x="{layout.pad_l}" y="{56 + 18 * index}">{line}</text>'
            for index, line in enumerate(lines)
        ),
        *body,
        "</svg>",
    ]
    return "\n".join(parts) + "\n"


def main():
    arguments, previous = chart_change.split_arguments(sys.argv)
    report_path, run, commit, version = arguments[1:5]
    out = arguments[5] if len(arguments) > 5 else "transcoding-vs-others.svg"
    report = read(report_path)
    absent = missing(report)
    if absent:
        sys.exit(f"{report_path}: no peak and no reason for {absent}")
    measured = report.commit
    if measured not in (None, "unknown") and not (measured.startswith(commit) or commit.startswith(measured)):
        sys.exit(f"{report_path}: the report measured connect-zig {measured}, not {commit}")
    change = chart_change.Change(previous, report.machine)
    architecture = chart_machine.read(report_path)
    pathlib.Path(out).write_text(draw(report, run, commit, version, change, architecture))
    change.write(out, "transcoding-vs-others", run, commit)


if __name__ == "__main__":
    main()
