"""Tests of tools/transcoding_differential/transcoding_compare.py (tools/scripts_test.sh): how a list of requests
reads, which two answers are the same, which request passes, which list passes, and what a server
receives of a request (decision 57)."""

import http.server
import io
import pathlib
import sys
import threading
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))

import transcoding_compare

Answer = transcoding_compare.Answer
Request = transcoding_compare.Request


class ReadRequestsTest(unittest.TestCase):
    def test_a_line_is_a_method_a_path_and_a_body(self):
        text = '# a comment\n\nGET /v1/a?b=1\nPOST /v1/a {"title": "a b"}\n'
        self.assertEqual(
            transcoding_compare.read_requests(text),
            [Request("GET", "/v1/a?b=1", "", None), Request("POST", "/v1/a", '{"title": "a b"}', None)],
        )

    def test_a_reason_marks_the_next_request_alone(self):
        text = "differs: the router answers\nGET /v1/a\nGET /v1/b\n"
        self.assertEqual(
            transcoding_compare.read_requests(text),
            [Request("GET", "/v1/a", "", "the router answers"), Request("GET", "/v1/b", "", None)],
        )

    def test_a_body_reason_marks_the_next_request_alone_with_one_status(self):
        text = "body differs: no body\nGET /v1/a\nGET /v1/b\ndiffers: a status\nGET /v1/c\n"
        self.assertEqual(
            transcoding_compare.read_requests(text),
            [
                Request("GET", "/v1/a", "", "no body", True),
                Request("GET", "/v1/b", "", None, False),
                Request("GET", "/v1/c", "", "a status", False),
            ],
        )

    def test_a_raw_body_is_a_content_type_and_octets_in_hex(self):
        text = "PUT /v1/a raw image/png 89ff00\nPOST /v1/b raw -\nPOST /v1/c raw text/plain;charset=utf-8 \n"
        self.assertEqual(
            transcoding_compare.read_requests(text),
            [
                Request("PUT", "/v1/a", b"\x89\xff\x00", None, False, True, "image/png"),
                Request("POST", "/v1/b", b"", None, False, True, None),
                Request("POST", "/v1/c", b"", None, False, True, "text/plain;charset=utf-8"),
            ],
        )
        # A body whose first word is not "raw" is no raw body, though it starts with those letters.
        self.assertEqual(
            transcoding_compare.read_requests("POST /v1/a rawhide\n"), [Request("POST", "/v1/a", "rawhide", None)]
        )
        with self.assertRaisesRegex(ValueError, "line 2: the octets are no hex"):
            transcoding_compare.read_requests("GET /v1/a\nPUT /v1/a raw a/b zz\n")

    def test_a_malformed_list_is_refused(self):
        for text in [
            "GET\n",
            "GET v1/a\n",
            "differs:\nGET /v1/a\n",
            "differs: a\ndiffers: b\nGET /v1/a\n",
            "differs: a\n",
            "body differs:\nGET /v1/a\n",
            "body differs: a\ndiffers: b\nGET /v1/a\n",
            "body differs: a\n",
            "PUT /v1/a raw\n",
            "PUT /v1/a raw a/b 00 11\n",
            "PUT /v1/a raw a/b zz\n",
        ]:
            with self.assertRaises(ValueError, msg=text):
                transcoding_compare.read_requests(text)


class SameTest(unittest.TestCase):
    def test_two_statuses_differ(self):
        self.assertFalse(transcoding_compare.same(Answer(200, "{}"), Answer(201, "{}")))

    def test_a_success_compares_the_json_values(self):
        self.assertTrue(transcoding_compare.same(Answer(200, '{"a":1,"b":[2]}'), Answer(200, '{"b": [2], "a": 1}')))
        self.assertFalse(transcoding_compare.same(Answer(200, '{"a":1}'), Answer(200, '{"a":2}')))
        self.assertFalse(transcoding_compare.same(Answer(200, '{"a":1}'), Answer(200, '{"a":1,"b":""}')))
        self.assertTrue(transcoding_compare.same(Answer(200, "[]"), Answer(200, "[ ]")))

    def test_an_error_compares_the_codes_alone(self):
        self.assertTrue(
            transcoding_compare.same(Answer(404, '{"code":5,"message":"a"}'), Answer(404, '{"code":5,"message":"b"}'))
        )
        self.assertFalse(transcoding_compare.same(Answer(400, '{"code":3}'), Answer(400, '{"code":9}')))
        self.assertFalse(transcoding_compare.same(Answer(400, '{"message":"a"}'), Answer(400, '{"message":"a"}')))
        self.assertFalse(transcoding_compare.same(Answer(400, "[3]"), Answer(400, "[3]")))

    def test_a_raw_success_compares_the_content_type_and_the_octets(self):
        png = Answer(200, "?", "image/png", b"\x89")
        self.assertTrue(transcoding_compare.same(png, Answer(200, "?", "image/png", b"\x89")))
        self.assertFalse(transcoding_compare.same(png, Answer(200, "?", "image/png", b"\x88")))
        self.assertFalse(transcoding_compare.same(png, Answer(200, "?", "image/gif", b"\x89")))
        # One raw body is enough: a JSON reply is not the same as a raw one.
        self.assertFalse(
            transcoding_compare.same(
                Answer(200, "{}", "application/json", b"{}"), Answer(200, "{}", "text/plain", b"{}")
            )
        )
        # JSON's content type, with its parameters, is no raw body.
        self.assertTrue(
            transcoding_compare.same(
                Answer(200, "{}", "application/json", b"{}"),
                Answer(200, "{ }", "Application/JSON; charset=utf-8", b"{ }"),
            )
        )
        # An error is a google.rpc.Status, whatever its Content-Type.
        self.assertTrue(
            transcoding_compare.same(Answer(400, '{"code":3}', "text/plain", b""), Answer(400, '{"code":3}', None, b""))
        )

    def test_a_body_that_is_no_json_compares_as_text(self):
        self.assertTrue(transcoding_compare.same(Answer(404, ""), Answer(404, "")))
        self.assertFalse(transcoding_compare.same(Answer(404, ""), Answer(404, '{"code":5}')))
        self.assertFalse(transcoding_compare.same(Answer(404, '{"code":5}'), Answer(404, "")))
        self.assertFalse(transcoding_compare.same(Answer(200, "a"), Answer(200, "b")))


class VerdictTest(unittest.TestCase):
    def passes(self, differs, zig, reference, same_status=False):
        return transcoding_compare.verdict(Request("GET", "/v1/a", "", differs, same_status), zig, reference)[1]

    def test_the_same_answers_pass_when_no_reason_is_listed(self):
        self.assertTrue(self.passes(None, Answer(200, "{}"), Answer(200, "{}")))
        self.assertFalse(self.passes("a reason", Answer(200, "{}"), Answer(200, "{}")))

    def test_two_answers_that_differ_pass_when_a_reason_is_listed(self):
        self.assertTrue(self.passes("a reason", Answer(404, ""), Answer(405, "")))
        self.assertFalse(self.passes(None, Answer(404, ""), Answer(405, "")))

    def test_two_bodies_that_differ_pass_under_one_status_alone(self):
        status = '{"code":12}'
        self.assertTrue(self.passes("no body", Answer(405, ""), Answer(405, status), same_status=True))
        self.assertFalse(self.passes("no body", Answer(404, ""), Answer(405, status), same_status=True))
        self.assertFalse(self.passes("no body", Answer(405, status), Answer(405, status), same_status=True))
        line, _ = transcoding_compare.verdict(
            Request("GET", "/v1/a", "", "x", True), Answer(404, ""), Answer(405, status)
        )
        self.assertIn("the bodies alone differ", line)
        self.assertIn("404", line)

    def test_a_failure_names_both_answers(self):
        line, _ = transcoding_compare.verdict(Request("GET", "/v1/a", "", None), Answer(404, ""), Answer(405, "x"))
        self.assertIn("404", line)
        self.assertIn("405 'x'", line)
        # A raw body shows its Content-Type and its octets.
        raw = Answer(200, "?", "image/png", b"\x89")
        line, _ = transcoding_compare.verdict(
            Request("GET", "/v1/a", "", None), raw, Answer(200, "?", "image/gif", b"\x89")
        )
        self.assertIn("200 image/png b'\\x89'", line)


class RunTest(unittest.TestCase):
    def run_list(self, text):
        # Each path's two answers: connect-zig's, then vanguard-go's.
        answers = {
            "/same": (Answer(200, "{}"), Answer(200, "{ }")),
            "/differs": (Answer(404, ""), Answer(405, "")),
            "/body": (Answer(405, ""), Answer(405, '{"code":12}')),
        }
        out = io.StringIO()
        status = transcoding_compare.run(
            transcoding_compare.read_requests(text), lambda request: answers[request.path], out
        )
        return status, out.getvalue().splitlines()

    def test_a_list_passes_when_each_request_passes(self):
        text = "GET /same\ndiffers: the router answers\nPUT /differs\nbody differs: no body\nPOST /body\n"
        status, lines = self.run_list(text)
        self.assertEqual(status, 0)
        self.assertEqual(
            lines,
            [
                "GET /same: same",
                "PUT /differs: differs, as listed: the router answers",
                "POST /body: differs, as listed: no body",
                "3 requests: 1 the same, 2 listed, 0 failed",
            ],
        )

    def test_one_request_that_fails_fails_the_list(self):
        status, lines = self.run_list("GET /same\nGET /differs\nGET /same\n")
        self.assertEqual(status, 1)
        self.assertEqual(lines[-1], "3 requests: 2 the same, 0 listed, 1 failed")
        status, lines = self.run_list("differs: a reason\nGET /same\n")
        self.assertEqual(status, 1)
        self.assertEqual(lines[-1], "1 requests: 0 the same, 0 listed, 1 failed")
        # The list says that the bodies alone differ, and the statuses differ.
        status, lines = self.run_list("body differs: a reason\nGET /differs\nGET /same\n")
        self.assertEqual(status, 1)
        self.assertEqual(lines[-1], "2 requests: 1 the same, 0 listed, 1 failed")


class SendTest(unittest.TestCase):
    def test_a_server_receives_the_method_the_path_and_the_body(self):
        received = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def answer(self):
                body = self.rfile.read(int(self.headers.get("content-length", 0)))
                received.append((self.command, self.path, self.headers.get("content-type"), body))
                self.send_response(201)
                self.send_header("content-type", "application/json")
                self.end_headers()
                self.wfile.write(b'{"a":1}')

            do_GET = answer
            do_POST = answer
            do_PUT = answer

            def log_message(self, *arguments):
                pass

        server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever)
        thread.start()
        try:
            base = f"http://127.0.0.1:{server.server_port}"
            posted = transcoding_compare.send(base, None, Request("POST", "/v1/a?b=1", '{"title":"é"}', None))
            got = transcoding_compare.send(base, None, Request("GET", "/v1/a", "", None))
            put = transcoding_compare.send(
                base, None, Request("PUT", "/v1/b", b"\x89\x00", None, False, True, "image/png")
            )
            bare = transcoding_compare.send(base, None, Request("PUT", "/v1/c", b"", None, False, True, None))
        finally:
            server.shutdown()
            thread.join()
            server.server_close()
        answer = Answer(201, '{"a":1}', "application/json", b'{"a":1}')
        self.assertEqual([posted, got, put, bare], [answer] * 4)
        # Only a JSON request with a body names a content type, and a raw request names its own.
        post = ("POST", "/v1/a?b=1", "application/json", '{"title":"é"}'.encode())
        raw = [("PUT", "/v1/b", "image/png", b"\x89\x00"), ("PUT", "/v1/c", None, b"")]
        self.assertEqual(received, [post, ("GET", "/v1/a", None, b"")] + raw)


if __name__ == "__main__":
    unittest.main()
