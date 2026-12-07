"""Tests of tools/transcoding_bench/transcoding_bench_order.sh, which tools/transcoding_bench_check.sh sources
(tools/scripts_test.sh). Each test sources the file in sh."""

import pathlib
import subprocess
import unittest

root = pathlib.Path(__file__).resolve().parents[2]
servers = "connect-zig vanguard-go grpc-gateway aspnet envoy rest_over_grpc"


def of_round(round_number, words):
    """The words in the order of the round, as of_round prints them."""
    done = subprocess.run(
        [
            "sh",
            "-c",
            '. tools/transcoding_bench/transcoding_bench_order.sh\nof_round "$1" "$2"',
            "sh",
            str(round_number),
            words,
        ],
        cwd=root,
        capture_output=True,
        text=True,
        check=True,
    )
    return done.stdout.split()


class OrderTest(unittest.TestCase):
    def test_round_1_keeps_the_order_and_each_round_turns_it_by_one(self):
        self.assertEqual(of_round(1, "get list create"), ["get", "list", "create"])
        self.assertEqual(of_round(2, "get list create"), ["list", "create", "get"])
        self.assertEqual(of_round(3, "get list create"), ["create", "get", "list"])
        # The turn wraps around the words.
        self.assertEqual(of_round(4, "get list create"), ["get", "list", "create"])

    def test_over_as_many_rounds_as_words_each_word_takes_each_place_once(self):
        orders = [of_round(number, servers) for number in range(1, len(servers.split()) + 1)]
        for place in range(len(servers.split())):
            self.assertEqual(sorted(order[place] for order in orders), sorted(servers.split()))


if __name__ == "__main__":
    unittest.main()
