"""Tests of tools/chart_machine.py: the architecture at the end of each chart's title
(tools/scripts_test.sh)."""

import pathlib
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))

import chart_machine


def read(text):
    with tempfile.NamedTemporaryFile("w", suffix=".md") as file:
        file.write(text)
        file.flush()
        return chart_machine.read(file.name)


class ChartMachineTest(unittest.TestCase):
    def test_each_name_of_uname_gives_the_name_of_the_title(self):
        self.assertEqual(chart_machine.architecture("Machine: aarch64, Neoverse-N2, 4 CPUs"), "arm64")
        self.assertEqual(chart_machine.architecture("Machine: Apple M3 Max, arm64"), "arm64")
        line = "- Machine: AMD EPYC 9V45, 4 CPUs, 1 thread a core, Linux 6.8.0 on x86_64; servers on CPU 0."
        self.assertEqual(chart_machine.architecture(line), "x86-64")

    def test_a_line_that_names_no_architecture_gives_none(self):
        self.assertIsNone(chart_machine.architecture("Machine: AMD EPYC 9V45, 4 CPUs, Linux 6.8.0."))

    def test_reads_the_first_machine_line_that_names_one(self):
        text = "Built for aarch64.\nMachine: Neoverse-N2.\nMachine: AMD EPYC 9V45, x86_64.\nMachine: arm64\n"
        self.assertEqual(read(text), "x86-64")
        self.assertIsNone(read("Built for aarch64.\nMachine: Neoverse-N2.\n"))

    def test_the_ending_names_the_architecture_or_nothing(self):
        self.assertEqual(chart_machine.ending("arm64"), ", on arm64")
        self.assertEqual(chart_machine.ending(None), "")


if __name__ == "__main__":
    unittest.main()
