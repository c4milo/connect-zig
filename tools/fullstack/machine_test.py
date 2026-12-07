"""Tests of tools/fullstack/machine.py: the machine line of the full stack's reports and of the
transcoding report (tools/scripts_test.sh)."""

import os
import pathlib
import subprocess
import sys
import unittest
import unittest.mock

sys.path.insert(0, str(pathlib.Path(__file__).parent))
sys.path.insert(0, str(pathlib.Path(__file__).parents[1]))

import chart_machine
import machine

lscpu = "Architecture:  aarch64\nModel name:    Neoverse-N2\nThread(s) per core:  1\n"


class MachineTest(unittest.TestCase):
    def test_the_line_ends_with_the_architecture_that_a_chart_title_names(self):
        found = subprocess.CompletedProcess(["lscpu"], 0, stdout=lscpu, stderr="")
        with unittest.mock.patch.object(machine.subprocess, "run", return_value=found):
            line = machine.machine()
        self.assertTrue(line.startswith(f"Neoverse-N2, {os.cpu_count()} CPUs, 1 thread a core, Linux "), line)
        self.assertTrue(line.endswith(f" on {os.uname().machine}"), line)
        self.assertEqual(chart_machine.architecture(line), chart_machine.names[os.uname().machine])


if __name__ == "__main__":
    unittest.main()
