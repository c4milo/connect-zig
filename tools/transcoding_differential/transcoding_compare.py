#!/usr/bin/env python3
"""Sends each request of a list to connect-zig and to vanguard-go, and compares the two answers
(tools/transcoding_differential_check.sh, decision 57).

Usage: transcoding_compare.py <requests.txt> <zig-url> <ca.pem> <reference-url>

requests.txt holds one request a line: an HTTP method, a path with its query, and, after one more
space, a JSON body when the request has one. A body "raw <content type> <octets>" is no JSON: the
request's Content-Type, or "-" for none, then its octets in hex, which may be none. A content type
holds no space. The script sends the requests in order, each to both servers, since a request may
change the books that a later one reads. A line that starts with
"#" is a comment. A line "differs: <reason>" comes before a request whose two answers differ on
purpose. A line "body differs: <reason>" comes before a request whose two answers hold the same
status, and bodies that differ on purpose.

Two answers are the same when they hold the same status and the same body:

- two bodies of no octets are the same;
- two bodies under a status of success, either of them under a Content-Type that is not JSON's,
  are the same when they hold the same Content-Type and the same octets. Each is a raw body,
  the data of a google.api.HttpBody;
- two bodies of JSON under a status of success are the same when they state the same value, so
  the order of an object's members and the white space do not count;
- two bodies of JSON under any other status are the same when their "code" members are equal.
  Each is a google.rpc.Status, and each library words its own refusals.

The script prints each request with its verdict, then the counts. It exits 1 when two answers
differ and the list does not say so, and when the list says that two answers differ and they are
the same. It exits 1 too when the list says that the bodies alone differ, and the statuses differ.
"""

import collections
import http.client
import json
import ssl
import sys
import urllib.parse

# What starts the line that marks the next request's answers as different on purpose.
DIFFERS = "differs:"
# What starts the line that marks the next request's bodies as different on purpose, under one
# status.
BODY_DIFFERS = "body differs:"
# What starts a body that is no JSON, and the content type of a raw body that has none.
RAW = "raw"
NO_CONTENT_TYPE = "-"
# The parts of a raw body: RAW, the content type, and the octets, which may be none.
RAW_PARTS_MIN = 2
RAW_PARTS_MAX = 3
# The media type of JSON, which a Content-Type names before its parameters.
JSON_MEDIA_TYPE = "application/json"
# The seconds a server has to answer one request.
ANSWER_SECONDS = 10
# The first status that is no success, and the first after the successes (RFC 9110 section 15.3).
SUCCESS_FIRST = 200
SUCCESS_END = 300

# `differs` is the reason that the list gives, or None. `same_status` is whether the list says
# that the two answers hold one status. A raw request's `body` is its octets, and `content_type`
# its Content-Type, or None for none.
Request = collections.namedtuple(
    "Request", "method path body differs same_status raw content_type", defaults=(False, False, None)
)
# `body` is the body as text. `content_type` is the answer's Content-Type, or None for none, and
# `octets` the body as it came.
Answer = collections.namedtuple("Answer", "status body content_type octets", defaults=(None, None))


def mark_of(line):
    """The mark that starts a line with a reason, DIFFERS or BODY_DIFFERS, or None."""
    for mark in (DIFFERS, BODY_DIFFERS):
        if line.startswith(mark):
            return mark
    return None


def reason_of(line, mark, number, waiting):
    """The reason that a line gives after `mark`. `waiting` is the reason of an earlier line that
    no request followed yet, or None."""
    if waiting is not None:
        raise ValueError(f"line {number}: two reasons for one request")
    reason = line[len(mark) :].strip()
    if not reason:
        raise ValueError(f"line {number}: no reason")
    return reason


def request_of(line, number, reason, same_status):
    """The request that a line holds, with why its answers differ, or None, and whether they hold
    one status."""
    parts = line.split(" ", 2)
    if len(parts) == 1 or not parts[1].startswith("/"):
        raise ValueError(f"line {number}: no path")
    body = parts[2] if len(parts) > 2 else ""
    if body.split(" ", 1)[0] != RAW:
        return Request(parts[0], parts[1], body, reason, same_status)
    raw = body.split(" ")
    if not RAW_PARTS_MIN <= len(raw) <= RAW_PARTS_MAX:
        raise ValueError(f"line {number}: a raw body is a content type and octets in hex")
    try:
        octets = bytes.fromhex(raw[2] if len(raw) == RAW_PARTS_MAX else "")
    except ValueError:
        raise ValueError(f"line {number}: the octets are no hex") from None
    content_type = None if raw[1] == NO_CONTENT_TYPE else raw[1]
    return Request(parts[0], parts[1], octets, reason, same_status, True, content_type)


def read_requests(text):
    """The requests of a list's text, each with why its answers differ, or None."""
    requests = []
    reason = None
    same_status = False
    for number, line in enumerate(text.splitlines(), 1):
        if not line.strip() or line.startswith("#"):
            continue
        mark = mark_of(line)
        if mark is not None:
            reason = reason_of(line, mark, number, reason)
            same_status = mark == BODY_DIFFERS
            continue
        requests.append(request_of(line, number, reason, same_status))
        reason = None
        same_status = False
    if reason is not None:
        raise ValueError("a reason with no request after it")
    return requests


def value_of(body):
    """A body's JSON value in a list of one, or None when the body is no JSON."""
    try:
        return [json.loads(body)]
    except ValueError:
        return None


def raw_reply(answer):
    """Whether an answer is a success whose body is raw: its Content-Type is not JSON's."""
    if not SUCCESS_FIRST <= answer.status < SUCCESS_END or answer.content_type is None:
        return False
    return answer.content_type.split(";", 1)[0].strip().lower() != JSON_MEDIA_TYPE


def same(zig, reference):
    """Whether two answers hold the same status and the same body."""
    if zig.status != reference.status:
        return False
    if raw_reply(zig) or raw_reply(reference):
        return zig.content_type == reference.content_type and zig.octets == reference.octets
    values = [value_of(zig.body), value_of(reference.body)]
    if values[0] is None or values[1] is None:
        return zig.body == reference.body
    if SUCCESS_FIRST <= zig.status < SUCCESS_END:
        return values[0] == values[1]
    codes = [value[0].get("code") if isinstance(value[0], dict) else None for value in values]
    return codes[0] is not None and codes[0] == codes[1]


def shown(answer):
    """An answer as a report shows it: its status and its body, with its Content-Type when the
    body is raw."""
    if raw_reply(answer):
        return f"{answer.status} {answer.content_type} {answer.octets!r}"
    return f"{answer.status} {answer.body!r}"


def verdict(request, zig, reference):
    """A request's line of the report, and whether the request passes."""
    agree = same(zig, reference)
    answers = f"connect-zig answered {shown(zig)}, vanguard-go {shown(reference)}"
    if request.differs is None:
        return ("same", True) if agree else (f"FAIL: {answers}", False)
    if agree:
        return f"FAIL: the answers are the same, and the list says: {request.differs}", False
    if request.same_status and zig.status != reference.status:
        return f"FAIL: the list says that the bodies alone differ, and {answers}", False
    return f"differs, as listed: {request.differs}", True


def send(base, context, request):
    """Sends one request to the server at `base`, and returns its answer."""
    url = urllib.parse.urlsplit(base)
    if url.scheme == "https":
        connection = http.client.HTTPSConnection(url.hostname, url.port, timeout=ANSWER_SECONDS, context=context)
    else:
        connection = http.client.HTTPConnection(url.hostname, url.port, timeout=ANSWER_SECONDS)
    try:
        if request.raw:
            headers = {} if request.content_type is None else {"content-type": request.content_type}
            body = request.body
        else:
            headers = {"content-type": JSON_MEDIA_TYPE} if request.body else {}
            body = request.body.encode()
        connection.request(request.method, request.path, body=body or None, headers=headers)
        response = connection.getresponse()
        octets = response.read()
        return Answer(response.status, octets.decode("utf-8", "replace"), response.getheader("content-type"), octets)
    finally:
        connection.close()


def run(requests, answers_of, out):
    """Prints each request's verdict to `out`, then the counts. `answers_of` gives a request's two
    answers: connect-zig's, then vanguard-go's. Returns the script's exit status: 1 when a request
    fails."""
    failed = 0
    listed = 0
    for request in requests:
        line, passed = verdict(request, *answers_of(request))
        print(f"{request.method} {request.path}: {line}", file=out)
        failed += not passed
        listed += passed and request.differs is not None
    counts = f"{len(requests) - listed - failed} the same, {listed} listed, {failed} failed"
    print(f"{len(requests)} requests: {counts}", file=out)
    return 1 if failed else 0


def main(arguments):
    if len(arguments) != 4:
        sys.exit(__doc__)
    list_path, zig_url, ca_path, reference_url = arguments
    with open(list_path, encoding="utf-8") as file:
        requests = read_requests(file.read())
    context = ssl.create_default_context(cafile=ca_path)

    def answers_of(request):
        return send(zig_url, context, request), send(reference_url, None, request)

    sys.exit(run(requests, answers_of, sys.stdout))


if __name__ == "__main__":
    main(sys.argv[1:])
