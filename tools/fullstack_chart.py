#!/usr/bin/env python3
"""Draws a chart from a production table of CI's fullstack job (decision 44).

    tools/fullstack_chart.py <log> <run> <commit> <version> <transport> [out.svg]
        [--previous <chart>.json]

<log> holds the job's whole output, or the reports of tools/fullstack/production.sh. <transport>
picks the table: `tls`, connect-zig against the Collector and Vector, or `cleartext`, against the
Collector and Rotel. `validate` draws the TLS table's receivers on connect-zig, connect-go and
connect-rust, each beside its twin that validates every export with protovalidate
(tools/fullstack/validate). The chart draws the production model: one gateway core for 33,000 servers,
516 connections and a mix of gzip exports. Its left panel gives the spans a second each server's
core held with p99 at most 100 ms and no call refused. Its right panel gives each server's calls
by their time at one rate, a row for each server beside its bar (tools/fullstack_chart_latency.py).
<run> names the run in the subtitle, as docs/performance.md asks of a published number, and the
first line under the title names <version> and <commit> (tools/chart_version.py).
"""

import pathlib
import re
import sys
import types

import chart_change
import chart_machine
import chart_version
import fullstack_chart_latency
from fullstack_chart_text import bar_ratio, limit_ms, subtitle_of, title_of

# A lighter shade is too faint against the surface to show a bar's edge, so a bar of one takes an
# outline in its library's color, and so does its row of the right panel.
outlines = {"--zigv": "--zig", "--gov": "--go", "--rustv": "--rust"}
# The time GitHub writes before each line of a job's log, which a log saved from a run holds.
stamp = re.compile(r"^\d{4}-\d\d-\d\dT[0-9:.]+Z ")
# The column that names each table of the report this reads: the rates held, and the calls of the
# first round's steps by their time.
tables = {"held": "spans/s held", "calls": fullstack_chart_latency.calls_column}


def setting(transport):
    """Whether the chart draws protovalidate's receivers, the transport's words, and the looks."""
    validate = transport == "validate"
    return validate, "over cleartext h2" if transport == "cleartext" else "over TLS", looks_of(validate)


def number(text):
    return float(text.replace(",", "").replace("+", "").rstrip("%"))


def looks_of(validate):
    """Each server's name in the report, its name in the legend, and its color: one color a
    server, in every chart of the README. A receiver that validates takes a lighter shade of its
    library's."""
    if validate:
        return {
            "connect-zig": ("connect-zig", "--zig"),
            "connect-zig + protovalidate": ("connect-zig + protovalidate", "--zigv"),
            "connect-go": ("connect-go", "--go"),
            "connect-go + protovalidate-go": ("connect-go + protovalidate-go", "--gov"),
            "connect-rust": ("connect-rust", "--rust"),
            "connect-rust + protovalidate-buffa": ("connect-rust + protovalidate-buffa", "--rustv"),
        }
    return {
        "connect-zig": ("connect-zig", "--zig"),
        "Collector": ("OpenTelemetry Collector", "--otel"),
        "Vector": ("Vector", "--vector"),
        "Rotel": ("Rotel", "--rotel"),
        "connect-go": ("connect-go", "--go"),
        "connect-rust": ("connect-rust", "--rust"),
    }


# The receiver whose change each connect-zig bar's change counts against since the previous tag:
# the same receiver on connect-rust, which the same job loads on the same runner (decision 44 as
# amended on 2026-12-02).
references = {"connect-zig": "connect-rust", "connect-zig + protovalidate": "connect-rust + protovalidate-buffa"}


def reference_of(held, name):
    """The reference of connect-zig's bar `name`: its receiver on connect-rust and that receiver's
    rate, or None when the table holds no such receiver."""
    other = references.get(name)
    return {"label": other, "value": held[other]["spans"]} if other in held else None


def record_values(chart):
    """Records each connect-zig bar's value and its reference before the layout, whose note at
    the foot takes a line more when a value names a reference."""
    for name in chart.servers:
        if name.startswith("connect-zig"):
            chart.change.record(
                name, bar_label(name, chart.over), chart.held[name]["spans"], reference=reference_of(chart.held, name)
            )


def bar_label(name, over):
    """The label of connect-zig's bar `name` in the chart's file of values."""
    return f"{name}, spans a second {over}"


def held_of(row):
    """A server's row of the table of the rates held."""
    # The resolution: how far above the rate held the rate the core holds may lie. An older report
    # gives none.
    gap = number(row["resolution"]) / 100 if row.get("resolution") else None
    # A report with resolutions gives none for a climb whose every step passed: its rate is a floor.
    floor = "resolution" in row and not row["resolution"]
    item = {"spans": number(row["spans/s held"]), "p99": number(row["p99 ms"]), "gap": gap, "floor": floor}
    # The least and the greatest rate the rounds held. An older report of one climb gives none.
    if row.get("range"):
        low, high = row["range"].split("–")
        item["low"], item["high"] = number(low), number(high)
    return item


class Reader:
    """The production table over a transport, read a line at a time from a log."""

    def __init__(self, over, looks):
        self.over, self.looks = over, looks
        self.held, self.machine = {}, None
        self.calls = types.SimpleNamespace(rows={}, bins=None)
        self.section, self.table, self.columns = False, None, None

    def line(self, line):
        if line.startswith("## "):
            self.section = line.startswith(f"## Full stack, production {self.over}")
            return
        if not self.section:
            return
        if line.startswith("Machine: ") and self.machine is None:
            self.machine = ", ".join(part.strip() for part in line[len("Machine: ") :].rstrip(".").split(",")[:2])
        self.calls.bins = fullstack_chart_latency.bins_of(line) or self.calls.bins
        if not line.startswith("|") or "---" in line:
            return
        self.row([cell.strip() for cell in line.strip("|").split("|")])

    def row(self, cells):
        if cells[0] == "server":
            # A table whose rows start with a server's name: the rates held, the calls by their
            # time, or another, such as the long step's, which this reads none of.
            self.columns = {name: index for index, name in enumerate(cells)}
            self.table = next((table for table, column in tables.items() if column in cells), None)
        elif cells[0] not in self.looks or self.table is None:
            return
        elif self.table == "calls":
            rate, row = fullstack_chart_latency.row_of({name: cells[index] for name, index in self.columns.items()})
            self.calls.rows.setdefault(cells[0], {})[rate] = row
        elif cells[self.columns["spans/s held"]] != "none":
            self.held[cells[0]] = held_of({name: cells[index] for name, index in self.columns.items()})


def read(log_path, over, looks):
    """The rates held by server, the first round's calls by their time, each server's rows by
    their rate with the bins of a decade, and the machine, from the log."""
    reader = Reader(over, looks)
    with open(log_path) as log:
        for line in log:
            reader.line(stamp.sub("", line.strip()))
    return reader.held, reader.calls, reader.machine


def whisker(item, spans_high, bar_left, bar_w, width):
    """A bar's whisker, its start, its end, and its capped ends: the range of the rounds, or in a
    report of one climb the gap to the step that failed. None when the bar has neither."""
    if "low" in item:
        start = bar_left + item["low"] / spans_high * bar_w
        end = bar_left + item["high"] / spans_high * bar_w
        return start, end, (start, end)
    if item["gap"]:
        end = bar_left + width * (1 + item["gap"])
        return bar_left + width, end, (end,)
    return None


def layout_of(servers, validate, subtitle):
    """Where each part of the chart goes. A server's bar and its row of the right panel share one
    row of the chart."""
    lay = types.SimpleNamespace(pad_l=24, sub_line_h=18, bar_h=20, W=840)
    lay.legend_y = 56 + (len(subtitle) + 1) * lay.sub_line_h + 2
    # Each panel's title, and under the right panel's the line that names its rate.
    lay.top = lay.legend_y + 56
    lay.rows_top = lay.top + 10
    # The space under the rows for the right panel's ticks and the name of its axis.
    axis_space = 44
    lay.H = lay.rows_top + len(servers) * fullstack_chart_latency.row_height + axis_space
    # The receivers that validate take longer names, so their bars start further right, and the
    # right panel starts further right too.
    lay.bar_left, lay.bar_w = (lay.pad_l + 208, 150) if validate else (lay.pad_l + 104, 210)
    # The right panel ends short of the chart's pad, which the last decade's name passes by half
    # its width.
    lay.panel_left, lay.panel_right = (520 if validate else 448), lay.W - lay.pad_l - 12
    return lay


def edge(fill):
    """The outline a shade too faint for the surface takes, or none."""
    return f' stroke="var({outlines[fill]})" stroke-width="1.5"' if fill in outlines else ""


# The chart's style sheet: its colors in light and dark, and its fonts.
style = (
    """<style>
svg { --surface:#fcfcfb; --ink:#0b0b0b; --ink2:#52514e; --muted:#8a8984; --grid:#e4e3df; --zig:#2a78d6; --zigv:#8db8ea; --otel:#b07d00; --vector:#b8407f; --rotel:#722626; --go:#1a8a82; --gov:#8ccfc9; --rust:#b5562b; --rustv:#dfa283; }
@media (prefers-color-scheme: dark) {
  svg { --surface:#1a1a19; --ink:#f0efec; --ink2:#c3c2b7; --muted:#8f8e86; --grid:#33332f; --zig:#3987e5; --zigv:#1f5596; --otel:#c99512; --vector:#d0599a; --rotel:#b84545; --go:#2fa59c; --gov:#1d625d; --rust:#d06d3f; --rustv:#8a4524; }
}
text { font-family: -apple-system, "Segoe UI", Helvetica, Arial, sans-serif; fill: var(--ink); }
.title { font-size: 16px; font-weight: 600; }
.sub { font-size: 12.5px; fill: var(--ink2); }
.panel { font-size: 14px; font-weight: 600; }
.row { font-size: 12.5px; fill: var(--ink2); }
.val { font-size: 11px; font-weight: 600; paint-order: stroke; stroke: var(--surface); stroke-width: 3px; stroke-linejoin: round; }
.tick { font-size: 11px; fill: var(--muted); }
.legend { font-size: 12.5px; fill: var(--ink2); }
"""
    + chart_change.style
    + "\n</style>"
)


def description(title, held, servers, panel):
    """The chart's description: each server's rate held, and its p50 and p99 at the right panel's
    rate."""
    spans = ", ".join(
        f"{name} {held[name]['spans']:,.0f} spans a second at p99 {held[name]['p99']:g} ms" for name in servers
    )
    return f"{title}. {spans}. {fullstack_chart_latency.description(panel)}."


def draw_head(a, lay, chart):
    """The chart's frame: its size, its title and description, its style, and its subtitle."""
    W, H, pad_l = lay.W, lay.H, lay.pad_l
    a(
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {H}" width="{W}" height="{H}" role="img" aria-labelledby="t d">'
    )
    subject = (
        "connect-zig, connect-go and connect-rust, each with and without protovalidate"
        if chart.validate
        else f"connect-zig against {', '.join(name for name in chart.servers if name != 'connect-zig')}"
    )
    a(
        f'<title id="t">The spans a second one core holds {chart.over}, {subject}, as one gateway core for 33,000 servers</title>'
    )
    a(f'<desc id="d">{description(chart.title, chart.held, chart.servers, chart.panel)}</desc>')
    a(style)
    a(f'<rect width="{W}" height="{H}" rx="8" fill="var(--surface)"/>')
    a(f'<text class="title" x="{pad_l}" y="34">{chart.title}</text>')
    for index, text in enumerate(chart.subtitle):
        a(f'<text class="sub" x="{pad_l}" y="{56 + index * lay.sub_line_h}">{text}</text>')
    where = f", {chart.machine}" if chart.machine else ""
    a(
        f'<text class="sub" x="{pad_l}" y="{56 + len(chart.subtitle) * lay.sub_line_h}">One CI job ran all, and checked every span: '
        f"run {chart.run}{where}.</text>"
    )


def draw_whisker(a, line, middle):
    """A whisker's line, and a cap at each of its ends that takes one."""
    start, end, caps = line
    a(f'<line x1="{start:.1f}" y1="{middle}" x2="{end:.1f}" y2="{middle}" stroke="var(--ink)" stroke-width="1.5"/>')
    for x in caps:
        a(
            f'<line x1="{x:.1f}" y1="{middle - 4}" x2="{x:.1f}" y2="{middle + 4}" stroke="var(--ink)" stroke-width="1.5"/>'
        )


def draw_bars(a, lay, chart, looks):
    """The left panel: a bar for each server's rate held, with its whisker and its label. A bar
    starts at the top of its server's histogram of the right panel, and its label ends at that
    histogram's foot."""
    held, bar_left, bar_h = chart.held, lay.bar_left, lay.bar_h
    a(f'<text class="panel" x="{lay.pad_l}" y="{lay.top - 14}">Spans a second one core holds</text>')
    spans_high = max(item.get("high", item["spans"]) for item in held.values())
    for index, name in enumerate(chart.servers):
        fill = looks[name][1]
        y = fullstack_chart_latency.base_of(lay.rows_top, index) - fullstack_chart_latency.histogram_height
        width = max(held[name]["spans"] / spans_high * lay.bar_w, 1)
        radius = min(4, width / 2)
        a(f'<text class="row" x="{bar_left - 10}" y="{y + bar_h / 2 + 4:.1f}" text-anchor="end">{name}</text>')
        a(
            f'<path d="M{bar_left},{y} h{width - radius:.1f} a{radius},{radius} 0 0 1 {radius},{radius} v{bar_h - 2 * radius} '
            f'a{radius},{radius} 0 0 1 {-radius},{radius} h{-(width - radius):.1f} z" fill="var({fill})"{edge(fill)}/>'
        )
        line = whisker(held[name], spans_high, bar_left, lay.bar_w, width)
        if line:
            draw_whisker(a, line, y + bar_h / 2)
        floor = "≥" if held[name]["floor"] else ""
        mark = ""
        if name.startswith("connect-zig"):
            place = (lambda value: bar_left + value / spans_high * lay.bar_w, y, bar_h, bar_left + width)
            label = bar_label(name, chart.over)
            mark, _ = chart.change.bar(a, name, label, held[name]["spans"], place, reference_of(held, name))
        a(
            f'<text class="val" x="{bar_left + 4:.1f}" y="{y + bar_h + 13}">{floor}{held[name]["spans"]:,.0f} spans/s, '
            f"p99 {held[name]['p99']:g} ms{bar_ratio(held, name, chart.validate)}{mark}</text>"
        )


def draw(transport, held, calls, machine, run, commit, version, change=None, architecture=None):
    """The chart's SVG text. `calls` holds the first round's calls by their time, as `read` gives
    them. `change` is the chart's `chart_change.Change`, which keeps the values connect-zig's bars
    draw, and `architecture` ends the title (tools/chart_machine.py)."""
    validate, over, looks = setting(transport)
    chart = types.SimpleNamespace(held=held, machine=machine, run=run, commit=commit, validate=validate)
    chart.change = change or chart_change.Change(None, machine)
    chart.over = over
    chart.servers = [name for name in looks if name in held]
    chart.title = title_of(held, chart.servers, validate) + chart_machine.ending(architecture)
    chart.panel = fullstack_chart_latency.panel_of(calls.rows, chart.servers, calls.bins, limit_ms)
    # The first line under the title names the version and the commit the run measured.
    sustained = None if chart.panel.rate is None else chart.panel.held
    chart.subtitle = [chart_version.line(version, commit), *subtitle_of(held, validate, chart.over, sustained)]
    lay = layout_of(chart.servers, validate, chart.subtitle)
    record_values(chart)
    lay.H += chart_change.note_height(chart.change)
    parts = []
    a = parts.append
    draw_head(a, lay, chart)
    fullstack_chart_latency.draw_legend(a, lay.pad_l, lay.legend_y, limit_ms)
    draw_bars(a, lay, chart, looks)
    fills = {name: (looks[name][1], outlines.get(looks[name][1])) for name in chart.servers}
    fullstack_chart_latency.draw(a, chart.panel, fills, (lay.panel_left, lay.panel_right, lay.rows_top))
    chart_change.draw_note(a, chart.change, lay.pad_l, lay.H)
    a("</svg>")
    return "\n".join(parts) + "\n"


def main():
    arguments, previous = chart_change.split_arguments(sys.argv)
    log_path, run, commit, version, transport = arguments[1:6]
    suffix = {"tls": "", "cleartext": "-cleartext", "validate": "-validate"}[transport]
    out = arguments[6] if len(arguments) > 6 else f"fullstack{suffix}.svg"
    validate, over, looks = setting(transport)
    held, calls, machine = read(log_path, over, looks)
    servers = [name for name in looks if name in held]
    if "connect-zig" not in held or len(servers) < 2:
        sys.exit(f"{log_path}: no production table {over} with connect-zig and another server")
    if validate and "connect-zig + protovalidate" not in held:
        sys.exit(f"{log_path}: no production table {over} with connect-zig + protovalidate")
    if not calls.rows or calls.bins is None:
        sys.exit(f"{log_path}: no table of the first round's calls by their time {over}")
    change = chart_change.Change(previous, machine)
    architecture = chart_machine.read(log_path)
    pathlib.Path(out).write_text(draw(transport, held, calls, machine, run, commit, version, change, architecture))
    change.write(out, pathlib.Path(out).stem, run, commit)


if __name__ == "__main__":
    main()
