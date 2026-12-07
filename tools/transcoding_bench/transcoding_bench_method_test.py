"""Tests of tools/transcoding_bench/transcoding_bench_method.py: the rules of the transcoding benchmark's method
(tools/scripts_test.sh)."""

import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))

import transcoding_bench_method

# CPU ticks a second, and the seconds of a peak's round.
ticks, seconds = 100, 10


def peak(round_number=1, cpu=1000, halves=(500, 500)):
    return {"round": round_number, "ticks": cpu, "halves": halves}


def flags(peaks, held_rate=None, median_rate=1000):
    return transcoding_bench_method.flags(peaks, held_rate, median_rate, ticks, seconds)


class MethodTest(unittest.TestCase):
    def test_a_steady_peak_on_a_busy_core_breaks_no_rule(self):
        self.assertEqual(flags([peak(cpu=900, halves=(500, 450))], held_rate=1050), [])

    def test_a_core_less_than_90_percent_busy_is_flagged(self):
        self.assertEqual(
            flags([peak(round_number=2, cpu=600)]),
            ["round 2: its core ran 60% of the peak, so something else set the peak"],
        )

    def test_a_peak_whose_halves_differ_by_more_than_10_percent_is_flagged(self):
        self.assertEqual(
            flags([peak(halves=(300, 700))]),
            ["round 1: its calls changed by 57% between the halves of the peak, so it was not in its steady state"],
        )
        # 55 of 555 is 9.9%, and 60 of 560 is 10.7%.
        self.assertEqual(flags([peak(halves=(500, 555))]), [])
        self.assertEqual(len(flags([peak(halves=(500, 560))])), 1)

    def test_a_rate_held_above_its_peak_is_flagged(self):
        self.assertEqual(
            flags([peak()], held_rate=1100),
            ["it held 1,100 a second, above its peak of 1,000, so the peak missed its fastest state"],
        )

    def test_results_with_no_halves_check_the_core_alone(self):
        self.assertIsNone(transcoding_bench_method.change(peak(halves=None)))
        self.assertEqual(flags([peak(halves=None)]), [])

    def test_the_rounds_come_in_order(self):
        texts = flags([peak(round_number=3, cpu=500), peak(round_number=1, cpu=500)])
        self.assertEqual([text.split(":")[0] for text in texts], ["round 1", "round 3"])


if __name__ == "__main__":
    unittest.main()
