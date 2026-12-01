"""Tests of tools/cel_grammar/generate.py (tools/scripts_test.sh): a seed gives the same texts,
and each line holds printable ASCII alone (decision 56)."""

import pathlib
import random
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))

import generate


class EscapedTest(unittest.TestCase):
    def test_printable_ascii_stays_and_each_other_octet_is_escaped(self):
        self.assertEqual(generate.escaped("a + 'b'"), "a + 'b'")
        self.assertEqual(generate.escaped("%\t\n"), "%25%09%0A")
        self.assertEqual(generate.escaped("é"), "%C3%A9")

    def test_a_lone_surrogate_writes_the_octet_no_utf8_holds(self):
        self.assertEqual(generate.escaped("b'\udcff'"), "b'%FF'")


class TextsTest(unittest.TestCase):
    def test_a_seed_gives_the_same_texts(self):
        first = [generate.Generator(random.Random(7)).text() for _ in range(3)]
        again = [generate.Generator(random.Random(7)).text() for _ in range(3)]
        self.assertEqual(first, again)

    def test_the_file_holds_count_lines_of_printable_ascii(self):
        with tempfile.TemporaryDirectory() as work:
            path = pathlib.Path(work) / "texts.txt"
            sys.argv = ["generate.py", "3", "200", str(path)]
            generate.main()
            lines = path.read_bytes().split(b"\n")
            self.assertEqual(lines[-1], b"")
            self.assertEqual(len(lines) - 1, 200)
            self.assertTrue(all(0x20 <= octet <= 0x7E for line in lines for octet in line))


if __name__ == "__main__":
    unittest.main()
