#!/usr/bin/env python3
"""Sends each request of a list to connect-zig and to vanguard-go, and compares the two answers
(tools/transcoding_differential_check.sh, decision 57).

Usage: transcoding_compare.py <requests.txt> <zig-url> <ca.pem> <reference-url>

requests.txt holds one request a line: an HTTP method, a path with its query, and, after one more
space, a JSON body when the request has one. The script sends the requests in order, each to both
servers, since a request may change the books that a later one reads. A line that starts with
"#" is a comment. A line "differs: <reason>" comes before a request whose two answers differ on
purpose. A line "body differs: <reason>" comes before a request whose two answers hold the same
status, and bodies that differ on purpose.

Two answers are the same when they hold the same status and the same body:

- two bodies of no octets are the same;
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
# The seconds a server has to answer one request.
ANSWER_SECONDS = 10
# The first status that is no success, and the first after the successes (RFC 9110 section 15.3).
SUCCESS_FIRST = 200
SUCCESS_END = 300

# `differs` is the reason that the list gives, or None. `same_status` is whether the list says
# that the two answers hold one status.
Request = collections.namedtuple("Request", "method path body differs same_status", defaults=(False,))
Answer = collections.namedtuple("Answer", "status body")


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
    return Request(parts[0], parts[1], parts[2] if len(parts) > 2 else "", reason, same_status)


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


def same(zig, reference):
    """Whether two answers hold the same status and the same body."""
    if zig.status != reference.status:
        return False
    values = [value_of(zig.body), value_of(reference.body)]
    if values[0] is None or values[1] is None:
        return zig.body == reference.body
    if SUCCESS_FIRST <= zig.status < SUCCESS_END:
        return values[0] == values[1]
    codes = [value[0].get("code") if isinstance(value[0], dict) else None for value in values]
    return codes[0] is not None and codes[0] == codes[1]


def verdict(request, zig, reference):
    """A request's line of the report, and whether the request passes."""
    agree = same(zig, reference)
    answers = f"connect-zig answered {zig.status} {zig.body!r}, vanguard-go {reference.status} {reference.body!r}"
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
        headers = {"content-type": "application/json"} if request.body else {}
        connection.request(request.method, request.path, body=request.body.encode() or None, headers=headers)
        response = connection.getresponse()
        return Answer(response.status, response.read().decode("utf-8", "replace"))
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
