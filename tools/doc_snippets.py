"""Requires every Zig block of the documents a reader follows to be a verbatim excerpt of code that
`zig build test` compiles and runs: a tracked file of `src/`, or of a project of `examples/`
(decision 55). A block found in no such file is code that no build checks, and the check refuses
it. Indentation is ignored, so an excerpt may come from inside a function, and a block may sit in
a list item.

    python3 tools/doc_snippets.py

It needs python3 and git, and is the check `doc-snippets` of tools/ci.sh.
"""

import pathlib
import re
import subprocess
import sys

# What a reader does not follow as code: the specifications as their publishers wrote them, the
# copies of other projects' files, and the records of what was decided and built, whose code may
# show what a later change replaced.
SKIPPED = (
    "docs/specs/",
    "conformance/",
    "examples/otlp/proto/",
    "docs/decisions.md",
    "docs/design.md",
    "CHANGELOG.md",
)
# A fence of a Zig block, at the start of a line or indented under a list item.
FENCE = re.compile(r"^(?P<indent> *)```zig\n(?P<body>.*?)^(?P=indent)```[ ]*$", re.DOTALL | re.MULTILINE)


def tracked(root, patterns):
    """The tracked files of `root` that match the git pathspecs `patterns`."""
    done = subprocess.run(["git", "ls-files", *patterns], cwd=root, capture_output=True, text=True, check=True)
    return done.stdout.split()


def documents(root):
    """The tracked Markdown files the check reads."""
    return [path for path in tracked(root, ["*.md"]) if not path.startswith(SKIPPED)]


def dedent(lines):
    """The lines with their common indentation removed, and a blank line made empty."""
    lines = [line.rstrip() for line in lines]
    indents = [len(line) - len(line.lstrip(" ")) for line in lines if line]
    cut = min(indents, default=0)
    return [line[cut:] for line in lines]


def blocks(text):
    """Each Zig block of the Markdown `text`: its line number and its dedented lines."""
    found = []
    for match in FENCE.finditer(text):
        line = text[: match.start()].count("\n") + 1
        found.append((line, dedent(match.group("body").rstrip("\n").split("\n"))))
    return found


def holds(lines, block):
    """Whether the lines `lines` hold the dedented `block` as consecutive lines."""
    first = block[0].strip()
    for start in range(len(lines) - len(block) + 1):
        if lines[start].strip() == first and dedent(lines[start : start + len(block)]) == block:
            return True
    return False


def source_of(sources, block):
    """The first path of `sources` whose lines hold `block`, or None."""
    for path, lines in sources.items():
        if holds(lines, block):
            return path
    return None


def check(root):
    """Prints where each Zig block comes from, and returns the count of blocks found nowhere."""
    sources = {path: (root / path).read_text().splitlines() for path in tracked(root, ["src/*.zig", "examples/*.zig"])}
    failures = 0
    for document in documents(root):
        for line, block in blocks((root / document).read_text()):
            source = source_of(sources, block)
            if source is None:
                print(f"doc_snippets.py: {document}:{line}: this Zig block is in no file that runs")
                failures += 1
            else:
                print(f"doc_snippets.py: {document}:{line}: from {source}")
    return failures


def main():
    root = pathlib.Path(__file__).resolve().parent.parent
    failures = check(root)
    if failures:
        print(f"doc_snippets.py: {failures} Zig blocks are in no file that runs", file=sys.stderr)
        sys.exit(1)
    print("doc_snippets.py: every Zig block is an excerpt of code that runs")


if __name__ == "__main__":
    main()
