"""Tests of tools/doc_snippets.py (tools/scripts_test.sh): a Zig block of a document a reader
follows passes when a tracked file of `src/` or `examples/` holds it, whatever its indentation, and
fails otherwise (decision 55)."""

import contextlib
import io
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))

import doc_snippets

script = pathlib.Path(__file__).resolve().parent / "doc_snippets.py"

# A function of a source file, whose body a document quotes from inside it.
source = """const std = @import("std");

pub fn greet(name: []const u8) void {
    if (name.len == 0) return;

    std.debug.print("Hello, {s}\\n", .{name});
}
"""


def tree(work, files):
    """A git repository in `work` that tracks `files`, a map of path to text."""
    environment = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
    subprocess.run(["git", "init", "-q"], cwd=work, env=environment, check=True)
    for path, text in files.items():
        target = pathlib.Path(work) / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)
    subprocess.run(["git", "add", "."], cwd=work, env=environment, check=True)


def document(*blocks):
    """A Markdown document of a line of prose and each Zig block of `blocks`."""
    return "".join(f"Text.\n\n```zig\n{block}```\n\n" for block in blocks)


class BlocksTest(unittest.TestCase):
    def test_a_block_at_the_start_of_a_line_and_one_in_a_list_item(self):
        text = "# Title\n\n```zig\nconst a = 1;\n```\n\n1. Step:\n\n   ```zig\n   if (a) {\n       b();\n   }\n   ```\n"
        self.assertEqual(doc_snippets.blocks(text), [(3, ["const a = 1;"]), (9, ["if (a) {", "    b();", "}"])])

    def test_other_languages_are_no_zig_block(self):
        text = "```sh\nzig build\n```\n\n```zon\n.{ .name = .a }\n```\n"
        self.assertEqual(doc_snippets.blocks(text), [])

    def test_a_blank_line_and_trailing_spaces_read_as_empty(self):
        self.assertEqual(doc_snippets.dedent(["    a();  ", "   ", "        b();"]), ["a();", "", "    b();"])


class HoldsTest(unittest.TestCase):
    lines = source.splitlines()

    def test_an_excerpt_from_inside_a_function_matches_with_its_blank_line(self):
        block = ["if (name.len == 0) return;", "", 'std.debug.print("Hello, {s}\\n", .{name});']
        self.assertTrue(doc_snippets.holds(self.lines, block))

    def test_lines_out_of_order_do_not_match(self):
        block = ['std.debug.print("Hello, {s}\\n", .{name});', "if (name.len == 0) return;"]
        self.assertFalse(doc_snippets.holds(self.lines, block))

    def test_a_changed_line_does_not_match(self):
        self.assertFalse(doc_snippets.holds(self.lines, ["if (name.len == 1) return;"]))

    def test_an_indentation_inside_the_block_counts(self):
        block = ["pub fn greet(name: []const u8) void {", "if (name.len == 0) return;"]
        self.assertFalse(doc_snippets.holds(self.lines, block))


class CheckTest(unittest.TestCase):
    def test_the_documents_leave_out_the_records_and_the_copies(self):
        with tempfile.TemporaryDirectory() as work:
            names = ["README.md", "docs/guide.md", "docs/specs/cel.md", "docs/decisions.md", "docs/design.md"]
            names += ["CHANGELOG.md", "conformance/README.md", "examples/otlp/proto/README.md", "examples/a/README.md"]
            tree(work, dict.fromkeys(names, "Text.\n"))
            self.assertEqual(
                doc_snippets.documents(pathlib.Path(work)), ["README.md", "docs/guide.md", "examples/a/README.md"]
            )

    def test_a_block_of_src_or_examples_passes_and_one_of_tools_does_not(self):
        with tempfile.TemporaryDirectory() as work:
            files = {"src/greet.zig": source, "examples/a/main.zig": "const b = 2;\n", "tools/c.zig": "const c = 3;\n"}
            files["README.md"] = document(
                'std.debug.print("Hello, {s}\\n", .{name});\n', "const b = 2;\n", "const c = 3;\n"
            )
            tree(work, files)
            printed = io.StringIO()
            with contextlib.redirect_stdout(printed):
                self.assertEqual(doc_snippets.check(pathlib.Path(work)), 1)
            self.assertIn("README.md:15: this Zig block is in no file that runs", printed.getvalue())

    def test_the_program_exits_1_on_a_block_found_nowhere_and_0_once_none_is(self):
        with tempfile.TemporaryDirectory() as work:
            (pathlib.Path(work) / "tools").mkdir()
            shutil.copy(script, pathlib.Path(work) / "tools" / "doc_snippets.py")
            tree(work, {"src/greet.zig": source, "README.md": document("const missing = 0;\n")})
            done = subprocess.run(
                [sys.executable, "-B", "tools/doc_snippets.py"], cwd=work, capture_output=True, text=True, check=False
            )
            self.assertEqual(done.returncode, 1)
            self.assertIn("README.md:3: this Zig block is in no file that runs", done.stdout)
            (pathlib.Path(work) / "README.md").write_text(document('const std = @import("std");\n'))
            done = subprocess.run(
                [sys.executable, "-B", "tools/doc_snippets.py"], cwd=work, capture_output=True, text=True, check=False
            )
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            self.assertIn("README.md:3: from src/greet.zig", done.stdout)


if __name__ == "__main__":
    unittest.main()
