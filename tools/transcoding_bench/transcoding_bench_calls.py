#!/usr/bin/env python3
"""The calls of tools/transcoding_bench_check.sh (decision 58), and the answer each server must give.

    tools/transcoding_bench/transcoding_bench_calls.py names
    tools/transcoding_bench/transcoding_bench_calls.py write <folder>
    tools/transcoding_bench/transcoding_bench_calls.py probe <server> <port> [call...]

`names` prints the calls' names on one line. `write` writes the files that the load reads: for
each call, `<name>.path` holds its path and query, and `<name>.json` its body, for a call with a
body. `probe` sends each call once to the server on 127.0.0.1:<port> in cleartext, and each check
of `checks`, but the calls that the command line names, which the server does not serve. It fails
unless each answer has status 200 and a JSON body that equals the call's answer, as a value: the
order of an object's members and the spaces between tokens do not count.
"""

import http.client
import json
import os
import sys

# The seconds a probe waits for one answer.
timeout_seconds = 10
status_ok = 200

dune = {
    "name": "shelves/1/books/dune",
    "title": "Dune",
    "author": "Frank Herbert",
    "pages": 412,
    "genre": "GENRE_FICTION",
}
cosmos = {
    "name": "shelves/1/books/cosmos",
    "title": "Cosmos",
    "author": "Carl Sagan",
    "pages": 365,
    "genre": "GENRE_SCIENCE",
}
emma = {"title": "Emma", "author": "Jane Austen", "pages": 474, "genre": "GENRE_FICTION"}

# Each call: its name, its method, its path and query, its body or None, and its answer.
calls = [
    # The variable `name` takes four segments of the path: {name=shelves/*/books/*}.
    ("get", "GET", "/v1/shelves/1/books/dune", None, dune),
    # The query fills `page_size` and `genre`, and `response_body` makes the answer the list alone.
    ("list", "GET", "/v1/shelves/1/books?pageSize=5&genre=GENRE_SCIENCE", None, [cosmos]),
    # The path fills `parent`, the query `book_id`, and the body the field `book`.
    ("create", "POST", "/v1/shelves/2/books?bookId=emma", emma, {"name": "shelves/2/books/emma", **emma}),
]

# What the probe asks beside the calls, which the load does not send, in the same form. Each names
# the call whose rule it reaches, so that a server that does not serve the call is not asked. No
# call reaches the limit of `page_size`: the list call's filter matches one book (design §8
# step 62).
checks = [
    # Shelf 1 holds Dune and Cosmos, and `page_size` keeps the first.
    ("list", "GET", "/v1/shelves/1/books?pageSize=1", None, [dune]),
]


def write(folder):
    for name, _, path, body, _ in calls:
        with open(os.path.join(folder, f"{name}.path"), "w") as file:
            file.write(path)
        if body is not None:
            with open(os.path.join(folder, f"{name}.json"), "w") as file:
                json.dump(body, file, separators=(",", ":"))


def answer(port, method, path, body):
    """The status and the text of the answer to one call."""
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout_seconds)
    try:
        headers = {}
        payload = None
        if body is not None:
            payload = json.dumps(body, separators=(",", ":")).encode()
            headers["content-type"] = "application/json"
        connection.request(method, path, body=payload, headers=headers)
        response = connection.getresponse()
        return response.status, response.read().decode(errors="replace")
    finally:
        connection.close()


def wrong(status, text, expected):
    """What is wrong with an answer, or None when it is right."""
    if status != status_ok:
        return f"status {status}: {text}"
    try:
        value = json.loads(text)
    except ValueError:
        return f"a body that is not JSON: {text}"
    if value != expected:
        return f"{text}, where the answer is {json.dumps(expected, separators=(',', ':'))}"
    return None


def probe(server, port, skipped=()):
    """The number of calls that the server answered wrongly, each printed to standard error. It
    sends no call that `skipped` names."""
    failed = 0
    for name, method, path, body, expected in calls + checks:
        if name in skipped:
            continue
        try:
            status, text = answer(port, method, path, body)
        except OSError as error:
            status, text = 0, str(error)
        problem = wrong(status, text, expected)
        if problem is not None:
            print(f"transcoding_bench: {server} answered {name}, {method} {path}, with {problem}", file=sys.stderr)
            failed += 1
    return failed


def main():
    command = sys.argv[1]
    if command == "names":
        print(" ".join(name for name, *_ in calls))
    elif command == "write":
        write(sys.argv[2])
    elif command == "probe":
        sys.exit(1 if probe(sys.argv[2], int(sys.argv[3]), sys.argv[4:]) else 0)
    else:
        sys.exit(f"transcoding_bench_calls.py: no command named {command}")


if __name__ == "__main__":
    main()
