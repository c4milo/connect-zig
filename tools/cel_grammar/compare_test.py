"""Tests of tools/cel_grammar/compare.py (tools/scripts_test.sh): which lines agree, which
differences pass, and how the files split into lines (decision 56)."""

import contextlib
import io
import pathlib
import re
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))

import compare

KNOWN = [
    ("go", re.compile(r"\(struct "), "message literal"),
    ("text", re.compile(r"^\.a$"), "the text .a"),
    ("not-utf8", re.compile(""), "no UTF-8"),
]


def outcome(zig, go, text="a"):
    """What `compare.compare` makes of one text: "agreed", a known reason, or "unknown"."""
    agreed, passed, unknown = compare.compare([text], [zig], [go], KNOWN)
    if agreed:
        return "agreed"
    if unknown:
        return "unknown"
    return next(iter(passed))


class LinesTest(unittest.TestCase):
    def test_two_refusals_agree_whatever_their_reasons(self):
        self.assertEqual(outcome("! unexpected", "! Syntax error: mismatched input"), "agreed")

    def test_one_refusal_and_one_tree_differ(self):
        self.assertEqual(outcome("! unexpected", "n:a"), "unknown")
        self.assertEqual(outcome("n:a", "! invalid unicode code point"), "unknown")

    def test_two_trees_agree_when_they_are_the_same(self):
        self.assertEqual(outcome("(+ n:a i1)", "(+ n:a i1)"), "agreed")
        self.assertEqual(outcome("(+ n:a i1)", "(+ n:a i2)"), "unknown")


class DroppedTest(unittest.TestCase):
    def test_a_run_that_cel_go_drops_is_a_known_difference(self):
        self.assertEqual(outcome("(- (- n:a))", "n:a"), compare.DROPPED)
        self.assertEqual(outcome("(! (! (! n:a)))", "(! n:a)"), compare.DROPPED)

    def test_two_operators_in_brackets_agree_as_they_are(self):
        # `-(-a)`: cel-go keeps both, and so does the grammar.
        self.assertEqual(outcome("(- (- n:a))", "(- (- n:a))"), "agreed")

    def test_a_run_dropped_beside_brackets_kept(self):
        # `--a + -(-b)`.
        self.assertEqual(outcome("(+ (- (- n:a)) (- (- n:b)))", "(+ n:a (- (- n:b)))"), compare.DROPPED)

    def test_a_dropped_run_hides_no_other_difference(self):
        self.assertEqual(outcome("(+ (- (- n:a)) n:c)", "(+ n:a n:d)"), "unknown")

    def test_two_operators_of_two_kinds_are_no_run(self):
        self.assertEqual(outcome("(- (! n:a))", "n:a"), "unknown")


class KnownTest(unittest.TestCase):
    def test_a_side_matches_its_own_line(self):
        self.assertEqual(outcome("! unexpected", "(struct a b n:c)"), "message literal")
        self.assertEqual(outcome("(struct a b n:c)", "! unexpected"), "unknown")
        self.assertEqual(outcome("! unexpected", "n:.a", text=".a"), "the text .a")

    def test_not_utf8_matches_a_text_whose_octets_are_no_utf8(self):
        self.assertEqual(outcome("b:ff", "b:efbfbd", text="b'%FF'"), "no UTF-8")
        self.assertEqual(outcome("s:c3a9", "s:e9", text="'%C3%A9'"), "unknown")

    def test_the_file_names_each_side_and_refuses_another(self):
        with tempfile.TemporaryDirectory() as work:
            path = pathlib.Path(work) / "known.txt"
            path.write_text("# a comment\n\ngo\t\\(struct \tmessage literal\n", encoding="utf-8")
            self.assertEqual([entry[2] for entry in compare.read_known(path)], ["message literal"])
            path.write_text("zag\tx\ty\n", encoding="utf-8")
            with self.assertRaises(SystemExit):
                compare.read_known(path)


class FilesTest(unittest.TestCase):
    def test_a_file_splits_at_each_newline_alone(self):
        with tempfile.TemporaryDirectory() as work:
            path = pathlib.Path(work) / "go.txt"
            path.write_bytes(b"! at '\r\x0c'\nn:a\n")
            self.assertEqual(compare.lines_of(path), ["! at '\r\x0c'", "n:a"])

    def test_texts_and_lines_of_other_counts_stop_the_script(self):
        with self.assertRaises(SystemExit):
            compare.compare(["a", "b"], ["n:a"], ["n:a", "n:b"], KNOWN)

    def test_the_program_exits_1_on_a_difference_and_prints_it(self):
        with tempfile.TemporaryDirectory() as work:
            folder = pathlib.Path(work)
            for name, text in (("texts", "a\nb\n"), ("zig", "n:a\nn:b\n"), ("go", "n:a\nn:c\n"), ("known", "")):
                (folder / f"{name}.txt").write_text(text, encoding="utf-8")
            sys.argv = ["compare.py", *(str(folder / f"{name}.txt") for name in ("texts", "zig", "go", "known"))]
            printed = io.StringIO()
            with contextlib.redirect_stdout(printed), self.assertRaises(SystemExit) as stopped:
                compare.main()
            self.assertEqual(stopped.exception.code, 1)
            self.assertIn("DIFFERENT b\n  the grammar: n:b\n  cel-go:      n:c", printed.getvalue())


if __name__ == "__main__":
    unittest.main()
