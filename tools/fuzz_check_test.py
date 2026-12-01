"""Tests of tools/fuzz_check.sh (tools/scripts_test.sh). A stand-in `zig`, first on the path,
prints what Zig 0.16.0 printed and exits as it did. A property that fails while it is fuzzed prints
an `error: ` line, and `zig build --fuzz` still exits 0. The script must fail that run and a run
that exits 1, pass a clean run, and print the input the fuzzer saved (decision 54)."""

import os
import pathlib
import stat
import subprocess
import tempfile
import unittest

script = pathlib.Path(__file__).resolve().parent / "fuzz_check.sh"

# The stand-in prints the lines of the case that STUB_CASE names, as Zig 0.16.0 printed them for
# the protobuf module on x86-64 Linux, and writes its arguments to STUB_CALLS.
stand_in = """#!/bin/sh
echo "$@" >>"${STUB_CALLS}"
name="protobuf_round_trip_test.test.fuzz: a message of every kind round-trips, on any input"
report() {
    echo "======= FUZZING REPORT ======="
    echo "Step: run test protobuf"
    echo "Fuzz test: \\"${name}\\" (289c94c0dd23666c)"
    echo "Runs: 0 -> 665383"
    echo "Coverage: 0/61448 -> 2566/61448 (4.18%)"
    echo "=============================="
}
case "${STUB_CASE}" in
    pass)
        # A line of a clean run may hold `error: ` past its start, as a property's name can.
        echo "Fuzz test: \\"envelope.test.fuzz: an error: value\\""
        report ;;
    error | signal)
        how="exited with code 1"
        [ "${STUB_CASE}" = signal ] && how="terminated with signal ABRT"
        echo "test-protobuf"
        echo "+- run test protobuf failure"
        echo "failed with error.Truncated"
        echo "error: test '${name}' ${how}; input saved to '${STUB_INPUT}'"
        echo "failed command: ./.zig-cache/o/2a645ba4/protobuf --cache-dir=./.zig-cache --seed=0x8755491d"
        echo
        report ;;
    build)
        echo "src/protobuf/decode.zig:1:1: error: a compile error"
        exit 1 ;;
esac
"""


def run(work, case, *arguments):
    """Runs the script with the stand-in for the case `case`, and returns its status and output."""
    environment = dict(os.environ)
    environment.update(
        PATH=f"{work}/bin{os.pathsep}{environment['PATH']}",
        STUB_CASE=case,
        STUB_INPUT=f"{work}/crash",
        STUB_CALLS=f"{work}/calls",
        FUZZ_REPORT=f"{work}/report.md",
    )
    done = subprocess.run(["sh", str(script), *arguments], env=environment, capture_output=True, text=True, check=False)
    return done.returncode, done.stdout + done.stderr


def sourced(work, body):
    """Runs `body` in sh after it sources the script, in the folder `work`, and returns its status
    and output."""
    done = subprocess.run(["sh", "-c", f'. "{script}"\n{body}'], cwd=work, capture_output=True, text=True, check=False)
    return done.returncode, done.stdout + done.stderr


class FuzzCheckTest(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.work = self.folder.name
        os.mkdir(f"{self.work}/bin")
        zig = pathlib.Path(f"{self.work}/bin/zig")
        zig.write_text(stand_in)
        zig.chmod(zig.stat().st_mode | stat.S_IXUSR)

    def tearDown(self):
        self.folder.cleanup()

    def crash(self, octets):
        pathlib.Path(f"{self.work}/crash").write_bytes(octets)

    def test_a_clean_run_passes(self):
        status, output = run(self.work, "pass", "1", "protobuf")
        self.assertEqual(status, 0, output)
        self.assertIn("[fuzz] protobuf: no failure. Runs: 0 -> 665383 Coverage: 0/61448 -> 2566/61448 (4.18%)", output)
        self.assertNotIn("saved input", output)

    def test_a_failure_that_exits_0_fails_and_prints_its_input(self):
        self.crash(b"abc")
        status, output = run(self.work, "error", "1", "protobuf")
        self.assertEqual(status, 1, output)
        self.assertIn("[fuzz] protobuf: FAILED, exit status 0. Runs: 0 -> 665383", output)
        self.assertIn("[fuzz] error: test 'protobuf_round_trip_test.", output)
        self.assertIn("exited with code 1; input saved to", output)
        self.assertIn("holds 3 octets, in hex:\n[fuzz] 61 62 63\n", output)
        self.assertNotIn("cut the input", output)

    def test_a_failure_whose_input_is_gone_says_so(self):
        status, output = run(self.work, "signal", "1", "protobuf")
        self.assertEqual(status, 1, output)
        self.assertIn("terminated with signal ABRT", output)
        self.assertIn(f"[fuzz] The saved input {self.work}/crash is gone.", output)

    def test_a_build_that_fails_fails(self):
        status, output = run(self.work, "build", "1", "protobuf")
        self.assertEqual(status, 1, output)
        self.assertIn("[fuzz] protobuf: FAILED, exit status 1.", output)

    def test_an_input_of_the_most_octets_prints_whole(self):
        self.crash(bytes(4096))
        status, output = run(self.work, "error", "1", "protobuf")
        self.assertEqual(status, 1, output)
        self.assertIn("holds 4096 octets, in hex:", output)
        self.assertNotIn("cut the input", output)

    def test_a_longer_input_prints_cut_and_says_so(self):
        # Octet 4096, 0xee, prints, and octet 4097, 0xff, does not.
        self.crash(bytes(4095) + b"\xee\xff")
        status, output = run(self.work, "error", "1", "protobuf")
        self.assertEqual(status, 1, output)
        self.assertIn("holds 4097 octets, in hex:", output)
        self.assertIn(" ee\n", output)
        self.assertNotIn(" ff", output)
        self.assertIn("[fuzz] The lines above cut the input at 4096 octets.", output)

    def test_each_module_runs_in_release_with_its_runs(self):
        status, output = run(self.work, "pass", "500K")
        self.assertEqual(status, 0, output)
        calls = pathlib.Path(f"{self.work}/calls").read_text().splitlines()
        modules = ("protobuf", "connect", "connect-colibri", "protovalidate", "oidc", "generated-fuzz")
        self.assertEqual(calls, [f"build test-{module} -Drelease --fuzz=500K" for module in modules])

    def test_a_failure_fails_the_run_but_each_module_still_runs(self):
        status, output = run(self.work, "error", "1", "protobuf", "oidc")
        self.assertEqual(status, 1, output)
        calls = pathlib.Path(f"{self.work}/calls").read_text().splitlines()
        self.assertEqual(len(calls), 2)
        self.assertIn("[fuzz] oidc: FAILED", output)

    def test_the_verdicts_come_last_and_go_to_the_report(self):
        pathlib.Path(f"{self.work}/report.md").write_text("# checks\n")
        status, output = run(self.work, "pass", "1", "protobuf", "oidc")
        self.assertEqual(status, 0, output)
        verdicts = "[fuzz] protobuf: no failure. Runs: 0 -> 665383 Coverage: 0/61448 -> 2566/61448 (4.18%)\n"
        verdicts += verdicts.replace("protobuf:", "oidc:")
        self.assertTrue(output.endswith(verdicts), output)
        report = pathlib.Path(f"{self.work}/report.md").read_text()
        self.assertEqual(report, f"# checks\n```text\n{verdicts}```\n\n")

    def test_a_module_with_no_property_is_refused(self):
        status, output = run(self.work, "pass", "1", "connect-zig")
        self.assertEqual(status, 2, output)
        self.assertFalse(os.path.exists(f"{self.work}/calls"))

    def test_no_runs_is_refused(self):
        status, _ = run(self.work, "pass")
        self.assertEqual(status, 2)


class ModuleListTest(unittest.TestCase):
    def test_a_folder_names_the_step_of_its_module(self):
        with tempfile.TemporaryDirectory() as work:
            for folder in ("src/connect_colibri", "src/protoc_gen", "src/protobuf", "src/oidc", "tools/generated_fuzz"):
                os.makedirs(f"{work}/{folder}")
            for folder in ("src/connect_colibri", "src/protoc_gen", "src/protobuf", "tools/generated_fuzz"):
                pathlib.Path(f"{work}/{folder}/a.zig").write_text("try testing.fuzz({}, one, .{});\n")
            pathlib.Path(f"{work}/src/oidc/a.zig").write_text("test {}\n")
            status, output = sourced(work, "modules_with_properties src tools/generated_fuzz")
            self.assertEqual(status, 0, output)
            self.assertEqual(output, "connect-colibri generated-fuzz plugin protobuf ")

    def test_the_list_matches_the_tree(self):
        status, output = sourced(
            script.parent.parent, 'list_matches "$(modules_with_properties src tools/generated_fuzz)"'
        )
        self.assertEqual(status, 0, output)

    def test_a_list_that_misses_a_module_is_refused(self):
        status, output = sourced(script.parent.parent, 'list_matches "connect oidc protobuf "')
        self.assertEqual(status, 1)
        self.assertIn(
            "but the list names [connect connect-colibri generated-fuzz oidc protobuf protovalidate ]", output
        )


if __name__ == "__main__":
    unittest.main()
