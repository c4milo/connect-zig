"""Tests of tools/transcoding_bench/transcoding_bench_step.py: a step's verdict, and the rates of a climb
(tools/scripts_test.sh)."""

import os
import pathlib
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))

import transcoding_bench_step

rate, seconds = 1000.0, 5.0


def oha(answered=5000, p50=0.001, p99=0.004, statuses=None, errors=None):
    """oha's JSON report of a step, as a dict: latencies in seconds."""
    return {
        "latencyPercentiles": {"p50": p50, "p99": p99},
        "statusCodeDistribution": statuses if statuses is not None else {"200": answered},
        "errorDistribution": errors or {},
    }


class MeasureTest(unittest.TestCase):
    def verdict(self, report, load_share=0.3):
        return transcoding_bench_step.measure(report, rate, seconds, load_share)[5]

    def test_a_step_that_answers_each_call_in_time_passes(self):
        fields = transcoding_bench_step.measure(oha(), rate, seconds, 0.3)
        self.assertEqual(fields, [5000, 1000.0, 1.0, 4.0, 0, "pass", 0.3])

    def test_a_p99_past_100_ms_fails_on_latency(self):
        self.assertEqual(self.verdict(oha(p99=0.1001)), "latency")
        self.assertEqual(self.verdict(oha(p99=0.1)), "pass")

    def test_a_call_not_answered_200_fails_the_step(self):
        self.assertEqual(self.verdict(oha(statuses={"200": 4999, "503": 1})), "refused")

    def test_an_error_fails_the_step(self):
        self.assertEqual(self.verdict(oha(errors={"connection closed": 1})), "refused")

    def test_a_server_that_answers_less_than_95_percent_fails_short(self):
        self.assertEqual(self.verdict(oha(answered=4749)), "short")
        self.assertEqual(self.verdict(oha(answered=4750)), "pass")

    def test_a_report_with_no_call_has_no_percentile_and_fails(self):
        report = {"latencyPercentiles": {"p50": None, "p99": None}, "statusCodeDistribution": {}}
        self.assertEqual(self.verdict(report), "latency")

    def test_a_failure_on_a_busy_load_ends_as_load(self):
        self.assertEqual(self.verdict(oha(p99=0.2), load_share=0.9), "load")
        self.assertEqual(self.verdict(oha(p99=0.2), load_share=0.89), "latency")
        self.assertEqual(self.verdict(oha(), load_share=0.95), "pass")


class NextRateTest(unittest.TestCase):
    peak = 10_000.0

    def test_a_climb_starts_at_half_the_peak(self):
        self.assertEqual(transcoding_bench_step.next_rate([], self.peak), 5000.0)

    def test_a_climb_goes_up_the_ladder_while_each_step_passes(self):
        steps = [(5000.0, "pass"), (6000.0, "pass")]
        self.assertEqual(transcoding_bench_step.next_rate(steps, self.peak), 7000.0)

    def test_a_climb_goes_past_the_peak(self):
        steps = [(share * self.peak, "pass") for share in transcoding_bench_step.ladder if share <= 1.3]
        self.assertEqual(transcoding_bench_step.next_rate(steps, self.peak), 13_500.0)

    def test_a_climb_that_passes_each_rung_ends(self):
        steps = [(share * self.peak, "pass") for share in transcoding_bench_step.ladder]
        self.assertIsNone(transcoding_bench_step.next_rate(steps, self.peak))

    def test_a_climb_whose_first_step_fails_ends(self):
        self.assertIsNone(transcoding_bench_step.next_rate([(5000.0, "latency")], self.peak))

    def test_a_failure_halves_the_gap_three_times(self):
        steps = [(8000.0, "pass"), (9000.0, "latency")]
        self.assertEqual(transcoding_bench_step.next_rate(steps, self.peak), 8500.0)
        steps.append((8500.0, "pass"))
        self.assertEqual(transcoding_bench_step.next_rate(steps, self.peak), 8750.0)
        steps.append((8750.0, "short"))
        self.assertEqual(transcoding_bench_step.next_rate(steps, self.peak), 8625.0)
        steps.append((8625.0, "pass"))
        self.assertIsNone(transcoding_bench_step.next_rate(steps, self.peak))

    def test_the_results_give_one_climb_alone(self):
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "results")
            with open(path, "w") as file:
                file.write("peak 1 envoy get 9000 45000 1000 2000 50 60 4096\n")
                file.write("step 1 envoy get 4500 22500 4500.0 1.0 2.0 0 pass 0.2 40\n")
                file.write("step 1 envoy list 4500 22500 4500.0 1.0 2.0 0 latency 0.2 40\n")
                file.write("step 2 envoy get 4500 22500 4500.0 1.0 2.0 0 short 0.2 40\n")
                file.write("step 1 aspnet get 4500 22500 4500.0 1.0 2.0 0 refused 0.2 40\n")
            self.assertEqual(transcoding_bench_step.read_steps(path, 1, "envoy", "get"), [(4500.0, "pass")])


if __name__ == "__main__":
    unittest.main()
