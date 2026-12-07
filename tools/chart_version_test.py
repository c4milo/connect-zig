"""Tests of tools/chart_version.py and tools/version.sh (tools/scripts_test.sh): each chart's first
line under its title names connect-zig's version and the commit the run measured, the commit shows
once, and a chart with no version exits (decision 44 as amended on 2026-12-04)."""

import contextlib
import io
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))

import call_chart
import call_chart_test
import chart_text
import chart_version
import compression_chart
import compression_chart_test
import fullstack_chart
import fullstack_chart_test
import routes_chart
import routes_chart_test
import speed_chart
import speed_chart_test
import transcoding_chart
import transcoding_chart_test
import validate_chart
import validate_chart_test

machine = "aarch64, Neoverse-N2"
commit = "abc1234"
tools = pathlib.Path(__file__).parent


def drawers():
    """Each chart, as a function of its version that draws it from its test's table."""
    speed_text = speed_chart_test.table_text(speed_chart_test.speed_rows())
    with tempfile.NamedTemporaryFile("w", suffix=".md") as file:
        file.write(speed_text)
        file.flush()
        zig, buffa, buffa_over_zig, _ = speed_chart.read(file.name)
    call = call_chart_test.read(call_chart.read, call_chart_test.table_text(call_chart_test.rows))
    routes, _ = routes_chart_test.read(routes_chart.read, routes_chart_test.table_text(routes_chart_test.every_row()))
    times, _ = validate_chart_test.read(validate_chart_test.table)
    held, steps, _ = fullstack_chart_test.read(fullstack_chart_test.validate_log, validate=True)
    pressed, peak, _ = compression_chart_test.read(compression_chart_test.wide_log())
    transcoding = transcoding_chart_test.read(transcoding_chart_test.report_text())

    def validate(version):
        with contextlib.redirect_stdout(io.StringIO()):
            return validate_chart.draw(times, machine, "2", commit, version, ("v1.4.1", "1.1.0", "0.8.0", "0.6.1"))

    return {
        "speed": lambda v: speed_chart.draw(
            zig, buffa, buffa_over_zig, machine, "2", commit, v, speed_chart_test.versions
        ),
        "call": lambda v: call_chart.draw(*call[:3], machine, "2", commit, v, call_chart_test.versions),
        "routes": lambda v: routes_chart.draw(routes, machine, "2", commit, v),
        "validate": validate,
        "fullstack": lambda v: fullstack_chart.draw("validate", held, steps, machine, "2", commit, v),
        "compression": lambda v: compression_chart.draw("tls", pressed, peak, machine, "2", commit, v),
        "transcoding": lambda v: transcoding_chart.draw(transcoding, "2", commit, v),
    }


def headings(svg):
    """The texts of a chart's title and of the lines under it, in order."""
    return re.findall(r'<text class="(?:title|sub)" [^>]*>([^<]*)</text>', svg)


def checkout_version(folder):
    """What tools/version.sh prints in the checkout at `folder`."""
    return subprocess.run(
        [str(tools / "version.sh")], cwd=folder, capture_output=True, text=True, check=True
    ).stdout.strip()


class ChartVersionTest(unittest.TestCase):
    def test_each_chart_names_its_version_first_under_its_title(self):
        for name, draw in drawers().items():
            with self.subTest(chart=name):
                svg = draw("v0.9.2")
                self.assertEqual(headings(svg)[1], f"connect-zig v0.9.2, commit {commit}")
                self.assertEqual(svg.count(commit), 1)
                self.assertEqual(chart_text.faults(svg), [])
                later = draw("v0.9.2+4")
                self.assertEqual(headings(later)[1], f"connect-zig v0.9.2+4, commit {commit}")
                self.assertEqual(chart_text.faults(later), [])

    def test_a_chart_with_no_version_exits(self):
        for name, draw in drawers().items():
            for version in ("unknown", "", "0.9.2", "abc1234", "v0.9.2-4-gabc1234"):
                with self.subTest(chart=name, version=version), self.assertRaises(SystemExit):
                    draw(version)

    def test_the_line_needs_a_commit(self):
        self.assertEqual(chart_version.line("v1.2.3", "1a2b3c4"), "connect-zig v1.2.3, commit 1a2b3c4")
        with self.assertRaises(SystemExit):
            chart_version.line("v1.2.3", "")


class VersionScriptTest(unittest.TestCase):
    def test_a_tag_and_the_commits_after_it(self):
        with tempfile.TemporaryDirectory() as folder:
            self.assertEqual(checkout_version(folder), "unknown")
            git = ["git", "-C", folder, "-c", "user.name=t", "-c", "user.email=t@example.com"]
            git += ["-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false"]
            subprocess.run(["git", "init", "-q", folder], check=True)
            subprocess.run([*git, "commit", "-q", "--allow-empty", "-m", "a"], check=True)
            self.assertEqual(checkout_version(folder), "unknown")
            subprocess.run([*git, "tag", "v0.9.2"], check=True)
            self.assertEqual(checkout_version(folder), "v0.9.2")
            for _ in range(3):
                subprocess.run([*git, "commit", "-q", "--allow-empty", "-m", "b"], check=True)
            self.assertEqual(checkout_version(folder), "v0.9.2+3")
            # A tag that is no release does not name the version.
            subprocess.run([*git, "tag", "nightly"], check=True)
            self.assertEqual(checkout_version(folder), "v0.9.2+3")

    def test_ci_gives_each_chart_the_version(self):
        text = (tools / "ci.sh").read_text()
        self.assertIn('version="$(tools/version.sh)"', text)
        self.assertIn('"${commit}" "${version}"', text)


if __name__ == "__main__":
    unittest.main()
