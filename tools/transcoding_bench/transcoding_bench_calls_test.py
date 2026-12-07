"""Tests of tools/transcoding_bench/transcoding_bench_calls.py: the probe passes a server that gives each call's
answer, and fails one that changes an answer (tools/scripts_test.sh)."""

import contextlib
import http.server
import io
import json
import os
import pathlib
import sys
import tempfile
import threading
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))

import transcoding_bench_calls

# The check that reaches the limit of `page_size`.
limit_path = "/v1/shelves/1/books?pageSize=1"


def serve(change=None):
    """A server on a free port that answers each call and each check of transcoding_bench_calls, and its
    port. `change` maps a call's name, or a check's path, to the status and the body it answers in place
    of the right ones."""
    answers = {(method, path): (name, expected) for name, method, path, _, expected in transcoding_bench_calls.calls}
    answers.update(
        {(method, path): (path, expected) for _, method, path, _, expected in transcoding_bench_calls.checks}
    )

    class Handler(http.server.BaseHTTPRequestHandler):
        def answer(self, method):
            length = int(self.headers.get("content-length", 0))
            self.rfile.read(length)
            name, expected = answers[(method, self.path)]
            status, body = (change or {}).get(name, (200, json.dumps(expected)))
            self.send_response(status)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(body)))
            self.end_headers()
            self.wfile.write(body.encode())

        def do_GET(self):
            self.answer("GET")

        def do_POST(self):
            self.answer("POST")

        def log_message(self, *_):
            pass

    server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


class ProbeTest(unittest.TestCase):
    def probe(self, change=None):
        server = serve(change)
        try:
            errors = io.StringIO()
            with contextlib.redirect_stderr(errors):
                failed = transcoding_bench_calls.probe("test-server", server.server_address[1])
            return failed, errors.getvalue()
        finally:
            server.shutdown()
            server.server_close()

    def test_a_server_that_gives_each_answer_passes(self):
        self.assertEqual(self.probe(), (0, ""))

    def test_the_order_of_members_and_the_spaces_do_not_count(self):
        reordered = json.dumps(dict(reversed(list(transcoding_bench_calls.dune.items()))), indent=2)
        self.assertEqual(self.probe({"get": (200, reordered)}), (0, ""))

    def test_a_changed_answer_fails(self):
        changed = json.dumps({**transcoding_bench_calls.dune, "pages": 413})
        failed, errors = self.probe({"get": (200, changed)})
        self.assertEqual(failed, 1)
        self.assertIn("test-server answered get, GET /v1/shelves/1/books/dune", errors)

    def test_a_default_value_written_out_fails(self):
        written = json.dumps({**transcoding_bench_calls.dune, "reader": ""})
        self.assertEqual(self.probe({"get": (200, written)})[0], 1)

    def test_a_list_not_unwrapped_by_response_body_fails(self):
        wrapped = json.dumps({"books": [transcoding_bench_calls.cosmos]})
        self.assertEqual(self.probe({"list": (200, wrapped)})[0], 1)

    def test_a_list_that_passes_page_size_fails(self):
        dune, cosmos = transcoding_bench_calls.dune, transcoding_bench_calls.cosmos
        failed, errors = self.probe({limit_path: (200, json.dumps([dune, cosmos]))})
        self.assertEqual(failed, 1)
        self.assertIn(f"answered list, GET {limit_path}, with", errors)

    def test_a_status_other_than_200_fails(self):
        failed, errors = self.probe({"create": (201, json.dumps(transcoding_bench_calls.calls[2][4]))})
        self.assertEqual(failed, 1)
        self.assertIn("status 201", errors)

    def test_a_body_that_is_not_json_fails(self):
        failed, errors = self.probe({"list": (200, "[{")})
        self.assertEqual(failed, 1)
        self.assertIn("not JSON", errors)

    def test_a_call_that_the_server_does_not_serve_is_not_sent(self):
        # Neither the list call nor the check of its rule is sent.
        server = serve({"list": (404, "{}"), limit_path: (404, "{}")})
        try:
            with contextlib.redirect_stderr(io.StringIO()):
                failed = transcoding_bench_calls.probe("test-server", server.server_address[1], ["list"])
        finally:
            server.shutdown()
            server.server_close()
        self.assertEqual(failed, 0)

    def test_a_server_that_does_not_answer_fails_each_call(self):
        server = serve()
        port = server.server_address[1]
        server.server_close()
        with contextlib.redirect_stderr(io.StringIO()):
            asked = len(transcoding_bench_calls.calls) + len(transcoding_bench_calls.checks)
            self.assertEqual(transcoding_bench_calls.probe("gone", port), asked)


class WriteTest(unittest.TestCase):
    def test_each_call_has_its_path_and_a_post_its_body(self):
        with tempfile.TemporaryDirectory() as folder:
            transcoding_bench_calls.write(folder)
            self.assertEqual(sorted(os.listdir(folder)), ["create.json", "create.path", "get.path", "list.path"])
            with open(os.path.join(folder, "create.path")) as file:
                self.assertEqual(file.read(), "/v1/shelves/2/books?bookId=emma")
            with open(os.path.join(folder, "create.json")) as file:
                self.assertEqual(json.load(file), transcoding_bench_calls.emma)


if __name__ == "__main__":
    unittest.main()
