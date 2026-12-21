#!/usr/bin/env python3
"""Writes what changed since the previous tag, as Markdown, from two folders of the charts' files
of values (tools/chart_change.py, decision 44 as amended on 2026-11-25).

    tools/charts_compare.py <previous> <current>

<previous> holds the previous tag's `<chart>.json` files, and may be empty or absent. <current>
holds this tag's. The text gives a line of counts, a table of each connect-zig value that moved
by `chart_change.threshold` or more, and every value in a section a reader opens. A chart whose
machine differs from the previous one's compares nothing, and the text says so. A value that
names a base compares with it: the previous tag's build, measured in the same job (decision 62).
The charts job adds the text to the release's notes and to the run's summary.
"""

import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).parent))

import chart_change

# The heading of the text, which tools/charts_release.sh finds again in a release's notes.
heading = "## Benchmarks since the previous tag"
# The change cell of a value whose reference the previous tag's record does not name.
uncompared = "not compared"


def charts_in(folder):
    """Each file of values in a folder, by its chart's name."""
    folder = pathlib.Path(folder)
    if not folder.is_dir():
        return {}
    loaded = {path.stem: chart_change.load(path) for path in sorted(folder.glob("*.json"))}
    return {name: values for name, values in loaded.items() if values is not None}


def number(value):
    """A value as the charts print it: a rate with thousands, a multiple with two decimals."""
    return f"{value:,.0f}" if value >= 1000 else f"{value:.2f}"


def verdict(share, apart=True):
    """A change's cell: ▲ better or ▼ worse past the threshold, and ≈ within it. A change against a
    base whose rounds overlap stays ≈, and says so."""
    if share is None:
        return "new"
    if not chart_change.moved(share):
        return f"≈ {share * 100:+.1f}%"
    if not apart:
        return f"≈ {share * 100:+.1f}%, rounds overlap"
    arrow, word = ("▲", "better") if share > 0 else ("▼", "worse")
    return f"{arrow} {abs(share) * 100:.0f}% {word}"


def based(values):
    """Whether a chart's file holds a value that names a base."""
    return any("base" in record for record in values["values"].values())


def label_of(record):
    """A value's label, with what its change counts against."""
    if "base" in record:
        return f"{record['label']}, against {record['base']['label']} in the same job"
    if "reference" in record:
        return f"{record['label']}, against {record['reference']['label']}"
    return record["label"]


def rows_of(name, current, previous):
    """A row for each value of a chart: the chart, the value's label, the previous value, the
    current one, the change, the change as a share, and whether it counts. None when the machines
    differ and no value names a base."""
    change = chart_change.Change(previous, current.get("machine"))
    if change.other_machine and not based(current):
        return None
    rows = []
    for key, record in current["values"].items():
        reference = record.get("reference")
        change.record(key, record["label"], record["value"], record["higher_is_better"], reference, record.get("base"))
        was, share = change.was(key), change.share(key)
        was_text = "–" if was is None else number(was)
        cell = uncompared if was is not None and share is None else verdict(share, change.apart(key))
        rows.append((name, label_of(record), was_text, number(record["value"]), cell, share, change.counts(key)))
    return rows


def table(rows):
    lines = ["| Chart | Value | Previous | This tag | Change |", "| --- | --- | ---: | ---: | --- |"]
    lines += [f"| {name} | {label} | {was} | {now} | {cell} |" for name, label, was, now, cell, *_ in rows]
    return lines


def referenced_text(rows, tag):
    """The sentences on values that name a reference, or nothing when no value names one."""
    named = [row for row in rows if ", against " in row[1] and not row[1].endswith(" in the same job")]
    if not named:
        return ""
    text = (
        " A value named against another server counts its change against that server's, in the same"
        " run, so a slower runner moves neither."
    )
    missing = sum(1 for row in named if row[4] == uncompared)
    if missing:
        text += (
            f" {tag or 'The previous tag'}'s files name no reference for {missing} of them, so those compare nothing."
        )
    return text


def base_tag(current):
    """The tag of the first base that a chart's value names, or None."""
    bases = (record["base"] for values in current.values() for record in values["values"].values() if "base" in record)
    return next((base["label"] for base in bases), None)


def based_text(rows):
    """The sentence on values that name a base, or nothing when no value names one."""
    if not any(row[1].endswith(" in the same job") for row in rows):
        return ""
    return (
        " A value named against a tag in the same job compares with that tag's build, run in turns with"
        " this one on one runner. Its change counts when each of its rounds lies past each round of the tag."
    )


def compare(previous_folder, current_folder):
    """The Markdown text of what changed since the previous tag."""
    previous, current = charts_in(previous_folder), charts_in(current_folder)
    tag = next((values.get("tag") for values in previous.values() if values.get("tag")), None) or base_tag(current)
    lines = [heading, ""]
    if not previous and not any(based(values) for values in current.values()):
        return "\n".join([*lines, "The previous tag has no file of values, so nothing compares.", ""])
    rows, other = [], []
    for name, values in current.items():
        found = rows_of(name, values, previous.get(name))
        if found is None:
            other.append(name)
        else:
            rows += found
    moved = [row for row in rows if row[6]]
    better = sum(1 for row in moved if row[5] > 0)
    lines.append(
        f"connect-zig's values against {tag or 'the previous tag'}: {better} better and {len(moved) - better} "
        f"worse by {chart_change.threshold * 100:.0f}% or more, of {len(rows)}. Each compares the value its chart draws."
        + referenced_text(rows, tag)
        + based_text(rows)
    )
    lines.append("")
    if moved:
        lines += [*table(moved), ""]
    if other:
        lines += [
            f"These charts ran on another CPU model than {tag or 'the previous tag'}'s, so they compare nothing: {', '.join(other)}.",
            "",
        ]
    lines += ["<details>", "<summary>Every value</summary>", "", *table(rows), "", "</details>", ""]
    return "\n".join(lines)


def main():
    if len(sys.argv) != 3:
        sys.exit("usage: tools/charts_compare.py <previous> <current>")
    sys.stdout.write(compare(sys.argv[1], sys.argv[2]))


if __name__ == "__main__":
    main()
