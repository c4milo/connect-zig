#!/usr/bin/env python3
"""Compares the CEL grammar's trees with those of cel-go's parser (tools/cel_grammar_check.sh).

Usage: compare.py <texts> <zig.txt> <go.txt> <known.txt>

Each of zig.txt and go.txt holds one line for each line of <texts>: the form of the tree its side
read (tools/cel_grammar/runner.zig), or "!" and why the side refused the text. Two lines agree
when both sides refused the text, whatever their reasons, or when the forms are the same.

cel-go drops each two of a run of "!" or "-" (its parser's `VisitLogicalNot` and `VisitNegate`),
so `!!a` reads as `a`. The definition's "Unary" keeps each operator, and so does the grammar. The
grammar's tree keeps no brackets, which tell the run `--a` from the two operators of `-(-a)`, so
the script matches the two trees part by part, and lets cel-go's leave out any two of the same
operator, one around the other. Such a match counts as a known difference.

known.txt holds the other differences that pass. A line is a side, a tab, a regular expression,
a tab, and why the difference stands. The side `zig` or `go` matches the expression against that
side's line, and `text` against the text as <texts> writes it. The side `not-utf8`, with no
expression, matches a text whose octets are no UTF-8. The script prints the count of texts, of
agreements, and of each known difference. It prints each other difference too, and exits 1 when
there is one.
"""

import collections
import re
import sys

# The differences the script prints at most.
SHOWN_MAX = 30
# The hexadecimal digits after a "%" of a text's line.
PCT_DIGITS = 2


def octets_of(line):
    """The octets a line of <texts> states: "%" and two hexadecimal digits is one octet."""
    out = bytearray()
    at = 0
    while at < len(line):
        if line[at] == "%":
            out.append(int(line[at + 1 : at + 1 + PCT_DIGITS], 16))
            at += 1 + PCT_DIGITS
        else:
            out.append(ord(line[at]))
            at += 1
    return bytes(out)


def is_utf8(octets):
    try:
        octets.decode("utf-8")
    except UnicodeDecodeError:
        return False
    return True


def parsed(form):
    """A form as nested lists: each part in brackets a list of its parts, each other word a string."""
    stack = [[]]
    for word in re.findall(r"\(|\)|[^\s()]+", form):
        if word == "(":
            stack.append([])
        elif word == ")":
            part = stack.pop()
            stack[-1].append(part)
        else:
            stack[-1].append(word)
    return stack[0][0]


def written(part):
    if isinstance(part, str):
        return part
    return "(" + " ".join(written(each) for each in part) + ")"


def unary_pair(part):
    """The part inside two of the same unary operator, one around the other, or None."""
    if isinstance(part, str) or len(part) != 2 or part[0] not in ("!", "-"):
        return None
    inner = part[1]
    if isinstance(inner, str) or len(inner) != 2 or inner[0] != part[0]:
        return None
    return inner[1]


def matches(zig, go):
    """Whether the grammar's tree is cel-go's with each two of a run of "!" or "-" kept."""
    if zig == go:
        return True
    inside = unary_pair(zig)
    if inside is not None and matches(inside, go):
        return True
    if isinstance(zig, str) or isinstance(go, str) or len(zig) != len(go):
        return False
    return all(matches(a, b) for a, b in zip(zig, go, strict=True))


# The reason of a difference that `matches` finds.
DROPPED = 'cel-go drops each two of a run of "!" or "-": `!!a` reads as `a`.'


def read_known(path):
    known = []
    with open(path, encoding="utf-8") as lines:
        for line in lines:
            if line.strip() and not line.startswith("#"):
                side, pattern, reason = line.rstrip("\n").split("\t", 2)
                if side not in ("zig", "go", "text", "not-utf8"):
                    sys.exit(f"compare.py: {path}: no side {side!r}")
                known.append((side, re.compile(pattern), reason))
    return known


def known_reason(known, text, zig, go):
    """The reason of the first line of known.txt that matches the difference, or None."""
    lines = {"zig": zig, "go": go, "text": text}
    for side, pattern, reason in known:
        if side == "not-utf8":
            if not is_utf8(octets_of(text)):
                return reason
        elif pattern.search(lines[side]):
            return reason
    return None


def compare(texts, zig, go, known):
    """The count of agreements, the known differences by reason, and the other differences."""
    if not len(texts) == len(zig) == len(go):
        sys.exit(f"compare.py: {len(texts)} texts, and {len(zig)} lines of the grammar's and {len(go)} of cel-go's")
    agreed = 0
    passed = collections.Counter()
    unknown = []
    for text, zig_line, go_line in zip(texts, zig, go, strict=True):
        refused = zig_line.startswith("!"), go_line.startswith("!")
        if zig_line == go_line or all(refused):
            agreed += 1
            continue
        if not any(refused) and matches(parsed(zig_line), parsed(go_line)):
            passed[DROPPED] += 1
            continue
        reason = known_reason(known, text, zig_line, go_line)
        if reason is None:
            unknown.append((text, zig_line, go_line))
        else:
            passed[reason] += 1
    return agreed, passed, unknown


def lines_of(path):
    """The lines of a file, split at each newline alone: `splitlines` splits at a form feed and
    a carriage return too."""
    with open(path, encoding="utf-8", errors="backslashreplace", newline="") as file:
        text = file.read()
    return text.split("\n")[:-1] if text.endswith("\n") else text.split("\n")


def main():
    if len(sys.argv) != 5:
        sys.exit("usage: compare.py <texts> <zig.txt> <go.txt> <known.txt>")
    texts, zig, go = (lines_of(path) for path in sys.argv[1:4])
    agreed, passed, unknown = compare(texts, zig, go, read_known(sys.argv[4]))
    print(f"  {len(texts)} texts: {agreed} read alike, {sum(passed.values())} known differences, {len(unknown)} others")
    for reason, count in passed.most_common():
        print(f"  {count} known: {reason[:100]}")
    for text, zig_line, go_line in unknown[:SHOWN_MAX]:
        print(f"DIFFERENT {text}\n  the grammar: {zig_line}\n  cel-go:      {go_line}")
    if unknown:
        sys.exit(1)


if __name__ == "__main__":
    main()
