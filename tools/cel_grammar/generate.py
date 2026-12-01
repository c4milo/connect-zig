#!/usr/bin/env python3
"""Writes random CEL texts for the grammar's differential check (tools/cel_grammar_check.sh).

Usage: generate.py <seed> <count> <out file>

Most texts are expressions of the CEL grammar, of random shape and spacing, with literals of
every lexical form: numbers at their bounds, strings and bytes in each quoting, and escapes of
each kind, some of them wrong. A share of them then loses, gains, or swaps a token, so the
grammar meets texts that are no expression too. A seed gives the same file each time.

A line of the file is a text. An octet that is not printable ASCII, and "%", is "%" and two
hexadecimal digits, as in src/protovalidate/cel/cel_vectors.txt.
"""

import random
import sys

NAMES = ["a", "b", "_x", "aB1", "this", "rules", "now", "in", "as", "if", "null", "true", "x.y"]
INTS = ["0", "7", "007", "0x0", "0xFF", "0X1f", "9223372036854775807", "9223372036854775808", "0x7fffffffffffffff"]
UINTS = ["0u", "1U", "0x1fu", "18446744073709551615u", "18446744073709551616u", "0xffffffffffffffffu"]
DOUBLES = ["1.0", "0.5", ".5", "1e3", "1E-3", "2.5e+10", "1e308", "1e309", "4.9e-324", "1.", "0e0", "1.5e"]
ESCAPES = ["\\n", "\\t", "\\\\", "\\'", '\\"', "\\`", "\\?", "\\a", "\\v", "\\x41", "\\X7f", "\\101", "\\377", "\\400"]
ESCAPES += ["\\u00e9", "\\uD7FF", "\\ud800", "\\uDFFF", "\\U0001F600", "\\U0010FFFF", "\\U00110000", "\\s", "\\x4"]
CHARACTERS = ["a", " ", "é", "😀", "\t", "'", '"', "\\", "%"]
QUOTES = ["'", '"', "'''", '"""']
PREFIXES = ["", "", "r", "R", "b", "B", "rb", "bR", "Br"]
BINARY = ["+", "-", "*", "/", "%", "==", "!=", "<", "<=", ">", ">=", "&&", "||", "in"]
PUNCTUATION = ["(", ")", "[", "]", "{", "}", ".", ",", ":", "?", "!", "-", "&&", "||", "+", "//c\n"]
SPACES = ["", "", "", " ", "  ", "\t", "\n", "\r\n", " // a comment\n"]

# The share of texts that a mutation changes, and the depth an expression reaches at most.
MUTATED = 0.3
DEPTH_MAX = 4
# The parts a call, a list, or a map holds at most.
PARTS_MAX = 3
# The printable ASCII octets, which a line of the file holds as they are.
PRINTABLE_FIRST = 0x20
PRINTABLE_LAST = 0x7E


class Generator:
    """Writes random texts from one random source."""

    def __init__(self, rng):
        self.rng = rng

    def pick(self, choices):
        return self.rng.choice(choices)

    def space(self):
        return self.pick(SPACES)

    def string(self):
        prefix = self.pick(PREFIXES)
        quote = self.pick(QUOTES)
        body = "".join(self.pick(ESCAPES + CHARACTERS) for _ in range(self.rng.randrange(4)))
        # A quote of the literal's own closes it early: the grammar refuses what follows, or reads on.
        return prefix + quote + body + quote

    def literal(self):
        kind = self.rng.randrange(5)
        if kind == 0:
            return self.pick(INTS)
        if kind == 1:
            return self.pick(UINTS)
        if kind == 2:
            return self.pick(DOUBLES)
        return self.string()

    def parts(self, depth, open_mark, close_mark, entry):
        count = self.rng.randrange(PARTS_MAX + 1)
        items = [entry(depth) for _ in range(count)]
        trailing = "," if self.rng.random() < 0.2 else ""
        return open_mark + self.space() + ("," + self.space()).join(items) + trailing + close_mark

    def entry(self, depth):
        return self.expression(depth) + self.space() + ":" + self.space() + self.expression(depth)

    def member(self, depth):
        target = self.expression(depth)
        kind = self.rng.randrange(3)
        if kind == 0:
            return target + "." + self.pick(NAMES)
        if kind == 1:
            return target + "[" + self.expression(depth) + "]"
        return target + "." + self.pick(NAMES) + self.parts(depth, "(", ")", self.expression)

    def compound(self, depth):
        kind = self.rng.randrange(8)
        space = self.space()
        if kind == 0:
            return self.pick(["!", "-", "!!", "--", "- -"]) + space + self.expression(depth)
        if kind == 1:
            return self.expression(depth) + space + self.pick(BINARY) + self.space() + self.expression(depth)
        if kind == 2:
            return self.expression(depth) + space + "?" + self.expression(depth) + ":" + self.expression(depth)
        if kind == 3:
            return "(" + space + self.expression(depth) + self.space() + ")"
        if kind == 4:
            return self.parts(depth, "[", "]", self.expression)
        if kind == 5:
            return self.parts(depth, "{", "}", self.entry)
        if kind == 6:
            return self.pick(["", "."]) + self.pick(NAMES) + self.parts(depth, "(", ")", self.expression)
        return self.member(depth)

    def expression(self, depth):
        if depth <= 0 or self.rng.random() < 0.35:
            leaf = self.rng.randrange(3)
            if leaf == 0:
                return self.pick(NAMES)
            if leaf == 1:
                return self.pick(["true", "false", "null", "." + self.pick(NAMES)])
            return self.literal()
        return self.compound(depth - 1)

    def mutated(self, text):
        """`text` with one piece taken out, put in, or swapped for another."""
        at = self.rng.randrange(len(text) + 1)
        kind = self.rng.randrange(3)
        # "\udcff" writes the octet 0xFF, which no UTF-8 holds (`escaped`).
        piece = self.pick(PUNCTUATION + ["'", '"', "\\", "\x00", "\udcff"])
        if kind == 0:
            return text[:at] + text[at + 1 :]
        if kind == 1:
            return text[:at] + piece + text[at:]
        return text[:at] + piece + text[at + 1 :]

    def text(self):
        text = self.space() + self.expression(DEPTH_MAX) + self.space()
        if self.rng.random() < MUTATED:
            text = self.mutated(text)
        return text


def escaped(text):
    """The line that holds `text`: its UTF-8 octets, each that is not printable ASCII or is "%"
    written as "%" and two hexadecimal digits. A lone surrogate from U+DC80 to U+DCFF stands for
    the octet of its low byte, which no UTF-8 holds (Python's "surrogateescape")."""
    octets = text.encode("utf-8", errors="surrogateescape")
    return "".join(
        chr(octet) if PRINTABLE_FIRST <= octet <= PRINTABLE_LAST and octet != ord("%") else f"%{octet:02X}"
        for octet in octets
    )


def main():
    if len(sys.argv) != 4:
        sys.exit("usage: generate.py <seed> <count> <out file>")
    generator = Generator(random.Random(int(sys.argv[1])))
    count = int(sys.argv[2])
    with open(sys.argv[3], "w", encoding="ascii") as out:
        out.writelines(escaped(generator.text()) + "\n" for _ in range(count))


if __name__ == "__main__":
    main()
