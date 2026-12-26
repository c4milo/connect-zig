"""The right panel of tools/fullstack_chart.py: each server's calls by their time at one rate.

A production report of tools/fullstack/production_report.py gives the calls of each step of a
server's first climb by their time, in bins of a share of a decade from 1 µs: bin b holds the
calls that took from 10^(b/20) µs up to 10^((b+1)/20) µs. The panel draws the rows of one rate:
the highest rate at which every server of the chart held its step, or, where there is none, the
lowest rate that each was offered, and it says which. Only the first round's steps fall on the
same rates for every server, so each row is one step of that round.

Each server takes one row on one logarithmic axis of time. A bin is as high as its share of the
row's calls, and the highest bin of the panel fills a row. A solid line stands at the row's p50,
a dotted line at its p99, and a dashed line at the limit on p99. The words over a row give its
p50, its p99, and the share of its core that the server ran.
"""

import collections
import math
import re
import types

# One server's step at one rate: its p50 and its p99 in milliseconds, the share of its core that
# the server ran, whether the step passed, the first bin that holds a call, and each bin's calls.
Row = collections.namedtuple("Row", "p50 p99 busy held first calls")
# How the report states the bins of a decade of time.
bins_pattern = re.compile(r"a decade of time holds (\d+) bins")
# The column that names the report's table of the calls by their time.
calls_column = "calls in each bin"
# The height of a server's row, of its histogram, and of the space under a row's foot.
row_height = 62
histogram_height = 34
row_foot = 10
# A bin that holds a call is this high at least, so that a row shows how far its calls reach: 1%
# of a row's calls lie past its p99, over bins that would each draw under a pixel.
bin_height_least = 1.5
# The least width of a decade whose every decade takes a label.
decade_label_width = 36
# The width of a character of the legend's words, about, which places the next mark.
legend_character_width = 6.5
microseconds_per_millisecond = 1000
milliseconds_per_second = 1000
# The decades of microseconds in a millisecond and in a second.
millisecond_decade = 3
second_decade = 6
percent = 100


def bins_of(line):
    """The bins of a decade of time that a line of the report states, or None."""
    found = bins_pattern.search(line)
    return int(found.group(1)) if found else None


def row_of(cells):
    """A row of the report's table of the calls by their time, from its cells by their columns'
    names: the spans a second sent, and the step's row."""
    calls = [] if cells[calls_column] == "—" else [int(count) for count in cells[calls_column].split()]
    row = Row(
        float(cells["p50 ms"]),
        float(cells["p99 ms"]),
        float(cells["core busy"].rstrip("%")) / percent,
        cells["the step"] == "held",
        int(cells["first bin"]),
        calls,
    )
    return float(cells["spans/s sent"].replace(",", "")), row


def common_rate(rows, servers):
    """The rate the panel draws, in spans a second sent, and whether every server held it: the
    highest rate at which each server's step passed, or the lowest rate that each was offered
    where there is none. None with no rate that each was offered."""
    steps = [rows.get(server, {}) for server in servers]
    held = set.intersection(*({rate for rate, row in each.items() if row.held} for each in steps))
    if held:
        return max(held), True
    offered = set.intersection(*(set(each) for each in steps))
    return (min(offered) if offered else None), False


def panel_of(rows, servers, bins, limit_ms):
    """What the panel draws: its rate, whether every server held it, each server's row there, the
    bins of a decade, and the limit on p99. `rows` holds each server's rows by their rate."""
    rate, held = common_rate(rows, servers)
    drawn = {server: rows.get(server, {}).get(rate) for server in servers}
    return types.SimpleNamespace(rate=rate, held=held, rows=drawn, bins=bins, limit_ms=limit_ms)


def call_time(milliseconds):
    """A call's time in the unit that reads it best."""
    if milliseconds < 1:
        return f"{milliseconds * microseconds_per_millisecond:.0f} µs"
    if milliseconds < milliseconds_per_second:
        return f"{milliseconds:.3g} ms"
    return f"{milliseconds / milliseconds_per_second:.3g} s"


def decade_label(decade):
    """The time of a decade of microseconds, as the axis names it."""
    if decade < millisecond_decade:
        return f"{10**decade:g} µs"
    if decade < second_decade:
        return f"{10 ** (decade - millisecond_decade):g} ms"
    return f"{10 ** (decade - second_decade):g} s"


def decade_of(milliseconds):
    """A time's place on the axis, in decades of microseconds. A time of zero lies under every
    axis's start."""
    return math.log10(milliseconds * microseconds_per_millisecond) if milliseconds > 0 else -math.inf


def time_scale(panel):
    """The two ends of the axis of a call's time, in decades of microseconds, and the limit's
    place on it. The axis runs from the first bin drawn to the last, and holds the limit and the
    decade under it."""
    limit = decade_of(panel.limit_ms)
    held = [row for row in panel.rows.values() if row and row.calls]
    low = min([row.first / panel.bins for row in held] + [limit - 1])
    high = max([(row.first + len(row.calls)) / panel.bins for row in held] + [limit])
    return low, high, limit


def base_of(rows_top, index):
    """The foot of the histogram of the row at `index`, which the left panel's bar shares."""
    return rows_top + (index + 1) * row_height - row_foot


def description(panel):
    """The panel in words: its rate, and each server's p50 and p99 there."""
    if panel.rate is None:
        return "No rate that each server was offered"
    which = "the highest rate that every server held" if panel.held else "a rate that not every server held"
    times = ", ".join(
        f"{server} p50 {call_time(row.p50)} and p99 {call_time(row.p99)}"
        for server, row in panel.rows.items()
        if row and row.calls
    )
    return f"Latency at {panel.rate:,.0f} spans a second, {which}: {times}"


def draw_legend(a, x, y, limit_ms):
    """The line that names the marks of a row: its p50, its p99, and the limit on p99."""
    ink = 'stroke="var(--ink)" stroke-width="1.5"'
    samples = [
        ("p50", ink),
        ("p99", f'{ink} stroke-dasharray="2 2"'),
        (f"{limit_ms:g} ms limit on p99", 'stroke="var(--ink2)" stroke-width="1.5" stroke-dasharray="4 3"'),
    ]
    for words, stroke in samples:
        a(f'<line x1="{x + 1}" y1="{y - 11}" x2="{x + 1}" y2="{y + 3}" {stroke}/>')
        a(f'<text class="legend" x="{x + 10}" y="{y}">{words}</text>')
        x += 10 + round(legend_character_width * len(words)) + 24


def row_segments(x, bases):
    """The path of a line at `x` down each row's histogram. It leaves the words over a row clear."""
    return "".join(f"M{x:.1f},{base - histogram_height}V{base}" for base in bases)


def draw_axis(a, scale, sx, bases, right):
    """A line down each row at each decade and at the limit, and the names of the decades under
    the last row."""
    low, high, limit = scale
    foot = bases[-1] + row_foot
    label_each = 1 if (sx(high) - sx(low)) / (high - low) >= decade_label_width else 2
    for decade in range(math.ceil(low), math.floor(high) + 1):
        a(f'<path d="{row_segments(sx(decade), bases)}" fill="none" stroke="var(--grid)" stroke-width="1"/>')
        if (decade - math.ceil(low)) % label_each == 0:
            a(
                f'<text class="tick" x="{sx(decade):.1f}" y="{foot + 16}" text-anchor="middle">{decade_label(decade)}</text>'
            )
    a(
        f'<path d="{row_segments(sx(limit), bases)}" fill="none" stroke="var(--ink2)" stroke-width="1" '
        'stroke-dasharray="4 3"/>'
    )
    a(f'<text class="tick" x="{right:.1f}" y="{foot + 32}" text-anchor="end">time of a call</text>')


def histogram_steps(row, sx, base, most, bins):
    """The path of a row's histogram from its foot: a step for each bin, as high as its share of
    the row's calls over `most`, and `bin_height_least` at least where the bin holds a call."""
    total = sum(row.calls)
    steps = [f"M{sx(row.first / bins):.1f},{base}"]
    for index, count in enumerate(row.calls):
        height = max(count / total / most * histogram_height, bin_height_least if count else 0.0)
        steps.append(f"V{base - height:.1f}H{sx((row.first + index + 1) / bins):.1f}")
    return "".join(steps)


def draw_row(a, row, look, place, bins):
    """One server's row: its p50, its p99, and its core's share in words, its histogram, and a
    line at its p50 and at its p99. `look` is the histogram's fill and its outline, or None, and
    `place` the scale of the axis, the row's left, right, and foot, and the share of its calls
    that fills its height. A time under the axis's start draws at the start."""
    sx, left, right, base, most = place
    top = base - histogram_height
    a(f'<line x1="{left:.1f}" y1="{base}" x2="{right:.1f}" y2="{base}" stroke="var(--grid)" stroke-width="1"/>')
    if row is None or not row.calls:
        words = "no step at this rate" if row is None else "no call answered"
        a(f'<text class="tick" x="{left:.1f}" y="{top - 6}">{words}</text>')
        return
    a(
        f'<text class="val" x="{left:.1f}" y="{top - 6}"><tspan class="tick">p50 </tspan>{call_time(row.p50)}'
        f'<tspan class="tick"> · p99 </tspan>{call_time(row.p99)}</text>'
    )
    a(f'<text class="tick" x="{right:.1f}" y="{top - 6}" text-anchor="end">core {row.busy:.0%}</text>')
    fill, outline = look
    edge = f' stroke="var({outline})" stroke-width="1"' if outline else ""
    a(f'<path d="{histogram_steps(row, sx, base, most, bins)}V{base}Z" fill="var({fill})"{edge}/>')
    for milliseconds, dash in ((row.p50, ""), (row.p99, ' stroke-dasharray="2 2"')):
        x = sx(decade_of(milliseconds))
        a(
            f'<line x1="{x:.1f}" y1="{top - 2}" x2="{x:.1f}" y2="{base + 3}" stroke="var(--ink)" stroke-width="1.5"{dash}/>'
        )


def draw(a, panel, looks, box):
    """The panel: its rate, then one row for each server on one axis of time. `looks` gives each
    server's fill and outline, and `box` the panel's left, its right, and the top of its rows."""
    left, right, rows_top = box
    title_y, rate_y = rows_top - 24, rows_top - 8
    if panel.rate is None:
        a(f'<text class="panel" x="{left}" y="{title_y}">Latency</text>')
        a(f'<text class="tick" x="{left}" y="{rate_y}">no rate that each server was offered</text>')
        return
    low, high, limit = time_scale(panel)

    def sx(decade):
        return left + (min(max(decade, low), high) - low) / (high - low) * (right - left)

    which = "the highest rate that every server held" if panel.held else "the lowest rate, not sustained by all"
    a(f'<text class="panel" x="{left}" y="{title_y}">Latency at {panel.rate:,.0f} spans a second</text>')
    a(f'<text class="tick" x="{left}" y="{rate_y}">{which}</text>')
    bases = [base_of(rows_top, index) for index in range(len(panel.rows))]
    draw_axis(a, (low, high, limit), sx, bases, right)
    # The share of a row's calls in one bin that fills a row's height: the highest of the panel.
    shares = [max(row.calls) / sum(row.calls) for row in panel.rows.values() if row and row.calls]
    most = max(shares, default=1.0)
    for base, (server, row) in zip(bases, panel.rows.items(), strict=True):
        draw_row(a, row, looks[server], (sx, left, right, base, most), panel.bins)
