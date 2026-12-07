#!/bin/sh
# Checks the specifications of docs/specs and the code's citations of them (docs/specs/README.md).
#
# - Each file of docs/specs has the checksum that docs/specs/SHA256SUMS holds, so a copy stays as
#   its publisher wrote it.
# - Each citation `CEL language definition, "<section>"` in src/protovalidate, in spec/ and in
#   tools/cel_differential names a heading of docs/specs/cel/langdef.md. A citation that names
#   several sections names each in quotes: "Macros", "List Operators" and "Map Operators".
# - Each citation `CEL strings extension, "<section>"` names a heading of
#   docs/specs/cel/strings.md, the same way.
# - Each citation `http.proto, "<title>"` in src/, build/ and tools/fixtures names a title of the
#   comments of docs/specs/google/api/http.proto: a comment line that holds the title alone. The
#   citation is in a comment, or in a string, where a backslash comes before each quote. Each
#   citation `http.proto, HttpRule.<field>` names a field of the message `HttpRule`, or its oneof.
#   docs/transcoding.md holds such citations too.
# - Each test that docs/transcoding.md names, as `<file>`: "<name>", exists: a `test "<name>"` of a
#   Zig file, a case `.name = "<name>"` of build/transcoding_check.zig, or a line of a text file.
#
# It needs python3.
set -eu
cd "$(dirname "$0")/.."
if command -v sha256sum >/dev/null 2>&1; then
    (cd docs/specs && sha256sum -c SHA256SUMS)
else
    (cd docs/specs && shasum -a 256 -c SHA256SUMS)
fi
python3 - <<'PYTHON'
import glob
import pathlib
import re
import sys

def headings_of(path):
    return set(re.findall(r"^#+ (.+)$", pathlib.Path(path).read_text(encoding="utf-8"), re.M))


documents = {
    "CEL language definition": headings_of("docs/specs/cel/langdef.md"),
    "CEL strings extension": headings_of("docs/specs/cel/strings.md"),
}
paths = glob.glob("src/protovalidate/**/*.zig", recursive=True) + glob.glob("spec/**/*.lean", recursive=True)
paths += glob.glob("tools/cel_differential/*.zig") + ["spec/README.md"]
count = 0
wrong = []
for path in sorted(paths):
    text = pathlib.Path(path).read_text(encoding="utf-8")
    # A citation may go on to the comment's next line.
    joined = re.sub(r"\n\s*(//[/!]?|--)\s*", " ", text)
    for document, headings in documents.items():
        for cited in re.finditer(document + r',\s*((?:"[^"]+"(?:\s*(?:and|,)\s*)*)+)', joined):
            for name in re.findall(r'"([^"]+)"', cited.group(1)):
                count += 1
                if name not in headings:
                    wrong.append(f"{path}: the {document} has no section \"{name}\"")
# gRPC transcoding's rules are the comments of http.proto (decision 57).
http_text = pathlib.Path("docs/specs/google/api/http.proto").read_text(encoding="utf-8")
http_titles = set(re.findall(r"^// (\S.*)$", http_text, re.M))
rule_text = http_text[http_text.index("message HttpRule {") : http_text.index("message CustomHttpPattern {")]
rule_fields = set(re.findall(r"^ +(?:repeated +)?[\w.]+ +(\w+) += +\d+;", rule_text, re.M))
rule_fields |= set(re.findall(r"^ +oneof +(\w+) +\{", rule_text, re.M))
http_count = 0
http_paths = glob.glob("src/**/*.zig", recursive=True) + glob.glob("build/*.zig") + glob.glob("tools/fixtures/*.zig")
http_paths += ["docs/transcoding.md"]
for path in sorted(http_paths):
    joined = re.sub(r"\n\s*//[/!]?\s*", " ", pathlib.Path(path).read_text(encoding="utf-8"))
    for title in re.findall(r'http\.proto,\s*\\?"([^"\\]+)\\?"', joined):
        http_count += 1
        if title not in http_titles:
            wrong.append(f"{path}: http.proto's comments have no title \"{title}\"")
    for field in re.findall(r"http\.proto,\s*HttpRule\.(\w+)", joined):
        http_count += 1
        if field not in rule_fields:
            wrong.append(f"{path}: http.proto's HttpRule has no field \"{field}\"")


def holds_test(path, name):
    text = pathlib.Path(path).read_text(encoding="utf-8")
    if path.endswith(".zig"):
        return f'test "{name}"' in text or f'.name = "{name}"' in text
    return name in text.splitlines()


# docs/transcoding.md names the tests of each form of a rule (decision 57).
test_count = 0
for path, name in re.findall(r'`([\w./-]+\.(?:zig|txt))`: "([^"]+)"', pathlib.Path("docs/transcoding.md").read_text(encoding="utf-8")):
    test_count += 1
    if not pathlib.Path(path).is_file() or not holds_test(path, name):
        wrong.append(f"docs/transcoding.md: {path} holds no test \"{name}\"")
if wrong:
    print("\n".join(wrong))
    sys.exit(1)
print(f"{count} citations of the CEL specifications name a section of them")
print(f"{http_count} citations of http.proto name a title of its comments or a field of HttpRule")
print(f"{test_count} tests that docs/transcoding.md names exist")
PYTHON
