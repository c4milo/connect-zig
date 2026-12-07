"""Tests of tools/transcoding_bench/transcoding_bench_placement.py: the CPUs of Envoy's upstream
(tools/scripts_test.sh)."""

import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))

import transcoding_bench_placement


def sysfs(folder, online, cores):
    """A sysfs tree: the CPUs online, and the threads of each core."""
    with open(os.path.join(folder, "online"), "w") as file:
        file.write(online)
    for core in cores:
        for cpu in core:
            topology = os.path.join(folder, f"cpu{cpu}", "topology")
            os.makedirs(topology)
            with open(os.path.join(topology, "thread_siblings_list"), "w") as file:
                file.write(",".join(map(str, core)))


def line(cores, online):
    with tempfile.TemporaryDirectory() as folder:
        sysfs(folder, online, cores)
        script = pathlib.Path(__file__).parent / "transcoding_bench_placement.py"
        return subprocess.run(
            [sys.executable, "-B", str(script), folder], capture_output=True, text=True, check=True
        ).stdout


class PlacementTest(unittest.TestCase):
    def test_the_upstream_takes_the_cpus_left(self):
        self.assertEqual(line([[cpu] for cpu in range(10)], "0-9"), "1 2,3 1 4,5,6,7,8,9\n")

    def test_with_4_cpus_the_upstream_takes_cpu_0(self):
        self.assertEqual(line([[cpu] for cpu in range(4)], "0-3"), "1 2,3 1 0\n")

    def test_the_upstream_never_takes_the_server_core(self):
        # Two threads a core: the server takes CPU 0's sibling, 1, and the load the threads of
        # the next core.
        self.assertEqual(line([[0, 1], [2, 3], [4, 5], [6, 7]], "0-7"), "1 2,3 2 4,5,6,7\n")
        self.assertEqual(line([[0, 1], [2, 3]], "0-3"), "1 2,3 2 0\n")

    def test_with_fewer_than_4_cpus_nothing_is_pinned(self):
        self.assertEqual(transcoding_bench_placement.upstream([0, 1], "- - 1", lambda cpu: [cpu]), "-")


if __name__ == "__main__":
    unittest.main()
