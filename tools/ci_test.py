"""Tests of `tools/ci.sh --matrix` (tools/scripts_test.sh): a push runs every check but the
benchmarks and the long fuzz pass, a tag those alone, each on x86-64, and the arm64 checks on arm64
too (decision 44 as amended on 2026-11-25, and decision 54)."""

import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))

import speed_chart_test
import transcoding_chart_test

script = pathlib.Path(__file__).resolve().parent / "ci.sh"
benchmarks = {
    "bench-compare",
    "fullstack",
    "fullstack-peak",
    "fullstack-cleartext",
    "fullstack-compression",
    "fullstack-compression-cleartext",
    "validate-compare",
    "transcoding-bench",
    "websocket-bench",
}
tag_checks = benchmarks | {"fuzz-long"}


def matrix(event):
    done = subprocess.run([str(script), "--matrix", event], capture_output=True, text=True, check=True)
    return [(job["check"], job["runner"]) for job in json.loads(done.stdout)]


def every_check():
    done = subprocess.run([str(script), "--list"], capture_output=True, text=True, check=True)
    return json.loads(done.stdout)


class MatrixTest(unittest.TestCase):
    def test_push_and_tag_split_the_checks(self):
        push = {check for check, _ in matrix("push")}
        tag = {check for check, _ in matrix("tag")}
        self.assertEqual(tag, tag_checks)
        self.assertEqual(push | tag, set(every_check()))
        self.assertFalse(push & tag)

    def test_arm64_jobs_follow_their_x86_64_job(self):
        jobs = matrix("push") + matrix("tag")
        arm = {check for check, runner in jobs if runner == "ubuntu-26.04-arm"}
        self.assertEqual(
            arm,
            {
                "test",
                "bench-compare",
                "fullstack",
                "fullstack-compression",
                "validate-compare",
                "transcoding-bench",
                "websocket-bench",
            },
        )
        for check in arm:
            self.assertIn((check, "ubuntu-26.04"), jobs)

    def test_each_check_has_its_case(self):
        text = script.read_text()
        body = re.search(r"^check\(\) \{\n(.*?)^\}\n", text, re.DOTALL | re.MULTILINE).group(1)
        cases = set()
        for match in re.finditer(r"^        ([a-z0-9-]+(?: \| [a-z0-9-]+)*)\)", body, re.MULTILINE):
            cases |= set(match.group(1).split(" | "))
        self.assertEqual(cases, set(every_check()))

    def test_refuses_another_event(self):
        done = subprocess.run([str(script), "--matrix", "nightly"], check=False, capture_output=True, text=True)
        self.assertEqual(done.returncode, 2)


def draw_charts(table, charts, previous=None, check="bench-compare"):
    """Runs ci.sh's `draw_charts` for `check` over a table, into the folder `charts`, with
    CHARTS_PREVIOUS naming `previous`. The function is lifted out of the script, which runs its
    checks when sourced."""
    text = script.read_text()
    function = re.search(r'^charts="ci-charts"\n.*?^}\n', text, re.DOTALL | re.MULTILINE).group(0)
    body = f'{function}charts="{charts}"\ndraw_charts "$1" {check}\n'
    environment = dict(os.environ)
    environment.pop("GITHUB_ACTIONS", None)
    if previous:
        environment["CHARTS_PREVIOUS"] = str(previous)
    # The table holds no routed call, so two of the three charts draw nothing, and their warnings
    # are no failure of the test.
    command = ["sh", "-c", body, "sh", table]
    subprocess.run(command, check=False, cwd=script.parent.parent, env=environment, capture_output=True)


class DrawChartsTest(unittest.TestCase):
    def test_a_chart_reads_the_previous_tag_values_the_folder_holds(self):
        table = speed_chart_test.table_text(speed_chart_test.speed_rows())
        with tempfile.TemporaryDirectory() as work:
            first, second = pathlib.Path(work, "first"), pathlib.Path(work, "second")
            draw_charts(table, first)
            self.assertNotIn('class="was"', (first / "speed-vs-go.svg").read_text())
            # The chart names the checkout's version and commit (tools/chart_version.py).
            self.assertRegex(
                (first / "speed-vs-go.svg").read_text(), r">connect-zig v\d+\.\d+\.\d+(\+\d+)?, commit [0-9a-f]+<"
            )
            draw_charts(table, second, previous=first)
            self.assertIn('class="was"', (second / "speed-vs-go.svg").read_text())
            self.assertTrue((second / "speed-vs-go.json").exists())

    def test_the_transcoding_benchmark_draws_its_chart(self):
        # The chart stops on a report that measured another commit than the checkout's, which
        # ci.sh names.
        head = subprocess.run(
            ["git", "rev-parse", "--short", "HEAD"],
            cwd=script.parent.parent,
            capture_output=True,
            text=True,
            check=True,
        ).stdout.strip()
        report = transcoding_chart_test.report_text().replace("connect-zig abc1234;", f"connect-zig {head};")
        self.assertIn(f"connect-zig {head};", report)
        with tempfile.TemporaryDirectory() as work:
            draw_charts(report, pathlib.Path(work), check="transcoding-bench")
            # An arm64 runner's chart takes the name's "-arm64" form.
            drawn = sorted(path.name for path in pathlib.Path(work).glob("transcoding-vs-others*.svg"))
            self.assertEqual(len(drawn), 1)
            self.assertIn("connect-zig serves", pathlib.Path(work, drawn[0]).read_text())


if __name__ == "__main__":
    unittest.main()
