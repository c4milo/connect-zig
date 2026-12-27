#!/bin/sh
# Runs the example socket server and calls it with buf curl, whose client is connect-go's, in each
# protocol, over h2 and h3, and with curl over h11 and h2, all over TLS under the test identity. It
# requires each answer octet for octet, so connect-go checks the server as connect-zig's own client
# checks it in the examples. curl calls the transcoded routes of the library service (decision 57).
# OpenTelemetry's Go SDK exports spans to the OTLP receiver, and reads them back (decision 40). It
# needs buf on the path, or BUF naming it, curl, python3 and go.
set -eu
cd "$(dirname "$0")/.."
buf="${BUF:-buf}"
# buf curl's h3 runs on quic-go, which warns on stderr when the kernel caps its UDP buffers, as
# CI's runners do. The checks compare stderr too, so the warning is turned off.
export QUIC_GO_DISABLE_RECEIVE_BUFFER_WARNING=true
# Each call gets this many seconds, so a server that sends a broken reply fails the check and
# never hangs it.
call_seconds=10
# The server advertises its h3 in an ALTSVC frame on each h2 connection (RFC 7838 section 4).
# Go's h2 client reads no ALTSVC and logs the frame, so the checks drop that line.
unlogged() {
    grep -v 'Transport: unhandled response frame type'
}
# The server's TCP is TLS, as its h3 is, under the test identity: every client trusts its CA, and
# picks h11 or h2 by ALPN.
ca=examples/harness/tls/ca.pem
# Each example project owns its schema (decision 41), and buf curl reads each.
schemas="--schema examples/eliza/proto --schema examples/streaming/proto --schema examples/interceptors/proto --schema examples/errors/proto --schema examples/github/proto --schema examples/oidc/proto"
zig build
log="$(mktemp)"
board=""
trap 'kill "${server}" ${board} 2>/dev/null || true; rm -f "${log}" "${log}.body" "${log}.fifo" "${log}.chat" "${log}.board"' EXIT
# Port 0: the kernel picks a free port, which the server prints, so two runs never collide.
zig-out/bin/eliza-server 0 >"${log}" 2>&1 &
server=$!
# Prints the port that the server of the log $1 listens on, once the log holds it.
wait_port() {
    for _ in $(seq 1 50); do
        found="$(sed -n 's/^listening on port \([0-9]*\)$/\1/p' "$1")"
        [ -n "${found}" ] && { echo "${found}"; return; }
        sleep 0.1
    done
    echo "the server printed no port" >&2
    cat "$1" >&2
    return 1
}
port="$(wait_port "${log}")"
base="https://127.0.0.1:${port}/connectrpc.eliza.v1.ElizaService"
failures=0
expect() {
    name="$1"
    want="$2"
    got="$3"
    if [ "${got}" = "${want}" ]; then
        echo "ok: ${name}"
    else
        echo "FAIL: ${name}: got ${got}, wanted ${want}" >&2
        failures=$((failures + 1))
    fi
}
call() {
    # shellcheck disable=SC2086 # schemas holds --schema options, which split into words
    timeout "${call_seconds}" "${buf}" curl --cacert "${ca}" ${schemas} --protocol "$1" -d "$2" "${base}/$3" 2>&1 | unlogged | tr -d ' \n'
}
introduced='{"sentence":"HiAda,IamEliza."}{"sentence":"Beforewebegin,Ada,tellmehowyoucamehere."}{"sentence":"Howareyoufeelingtoday,Ada?"}'
conversed='{"sentence":"Whydoyousay\"a\"?"}{"sentence":"Whydoyousay\"b\"?"}'
for protocol in connect grpc grpcweb; do
    expect "${protocol} Say" '{"sentence":"Yousaid\"hi\".Howdoesthatmakeyoufeel?"}' "$(call "${protocol}" '{"sentence":"hi"}' Say)"
    expect "${protocol} Introduce" "${introduced}" "$(call "${protocol}" '{"name":"Ada"}' Introduce)"
    expect "${protocol} Converse" "${conversed}" "$(call "${protocol}" '{"sentence":"a"} {"sentence":"b"}' Converse)"
    expect "${protocol} Say error" '{"code":"invalid_argument","message":"saysomething"}' "$(call "${protocol}" '{}' Say)"
done
expect "curl h11 POST" '{"sentence":"You said \"hi\". How does that make you feel?"}' \
    "$(curl -sS -m 5 --cacert "${ca}" --http1.1 --json '{"sentence":"hi"}' "${base}/Say")"
expect "curl h2 GET" '{"sentence":"You said \"hi\". How does that make you feel?"}' \
    "$(curl -sS -m 5 --cacert "${ca}" --http2 "${base}/Say?connect=v1&encoding=json&message=%7B%22sentence%22%3A%22hi%22%7D")"
expect "curl error status" '400' \
    "$(curl -sS -m 5 --cacert "${ca}" -o /dev/null -w '%{http_code}' --json '{}' "${base}/Say")"
# A method Connect does not serve gets 405, with the methods the path serves in Allow: on the
# path of the table's refusal entries, and on any other.
expect "DELETE refused" '405|allow: GET, HEAD, POST|' \
    "$(curl -sS -m 5 --cacert "${ca}" -X DELETE -o /dev/null -D - "${base}/Say" | tr -d '\r' |
        sed -n -e 's/^HTTP[^ ]* \([0-9]*\).*$/\1/p' -e '/^allow:/Ip' | tr '\n' '|')"
expect "PUT refused" '405|allow: POST|' \
    "$(curl -sS -m 5 --cacert "${ca}" -X PUT -o /dev/null -D - "${base}/Converse" | tr -d '\r' |
        sed -n -e 's/^HTTP[^ ]* \([0-9]*\).*$/\1/p' -e '/^allow:/Ip' | tr '\n' '|')"
# A long answer to a client that accepts gzip goes out compressed.
long="$(printf 'a%.0s' $(seq 1 2000))"
expect "gzip answer" 'gzip' \
    "$(curl -sS -m 5 --cacert "${ca}" -H 'accept-encoding: gzip' --json "{\"sentence\":\"${long}\"}" -D - -o /dev/null "${base}/Say" |
        sed -n 's/^content-encoding: *\([a-z]*\).*$/\1/Ip' | tr -d '\r')"
# A client that lists zstd first gets zstd, which curl decodes back to the same answer.
expect "zstd answer" 'zstd' \
    "$(curl -sS -m 5 --cacert "${ca}" -H 'accept-encoding: zstd, gzip' --json "{\"sentence\":\"${long}\"}" -D - -o /dev/null "${base}/Say" |
        sed -n 's/^content-encoding: *\([a-z]*\).*$/\1/Ip' | tr -d '\r')"
expect "zstd answer decodes" "{\"sentence\":\"You said \\\"${long}\\\". How does that make you feel?\"}" \
    "$(curl -sS -m 5 --cacert "${ca}" -H 'accept-encoding: zstd' --compressed --json "{\"sentence\":\"${long}\"}" "${base}/Say")"
# A client that lists br first gets br, which curl decodes back to the same answer.
expect "br answer" 'br' \
    "$(curl -sS -m 5 --cacert "${ca}" -H 'accept-encoding: br, gzip' --json "{\"sentence\":\"${long}\"}" -D - -o /dev/null "${base}/Say" |
        sed -n 's/^content-encoding: *\([a-z]*\).*$/\1/Ip' | tr -d '\r')"
expect "br answer decodes" "{\"sentence\":\"You said \\\"${long}\\\". How does that make you feel?\"}" \
    "$(curl -sS -m 5 --cacert "${ca}" -H 'accept-encoding: br' --compressed --json "{\"sentence\":\"${long}\"}" "${base}/Say")"
# A unary request with two messages is refused with UNIMPLEMENTED, in gRPC-Web's trailers frame.
printf '\000\000\000\000\003\012\001a\000\000\000\000\003\012\001a' >"${log}.body"
expect "two messages for a unary call" '1' \
    "$(curl -sS -m 5 --cacert "${ca}" --http2 -H 'content-type: application/grpc-web+proto' --data-binary "@${log}.body" "${base}/Say" |
        grep -ac 'grpc-status: 12')"
rm -f "${log}.body"
# h3 on the UDP socket of the same port: buf curl over quic-go.
h3_base="${base}"
for protocol in connect grpc grpcweb; do
    # shellcheck disable=SC2086 # schemas holds --schema options, which split into words
    expect "${protocol} Introduce over h3" "${introduced}" \
        "$(timeout "${call_seconds}" "${buf}" curl --http3 --cacert "${ca}" ${schemas} \
            --protocol "${protocol}" -d '{"name":"Ada"}' "${h3_base}/Introduce" 2>&1 | tr -d ' \n')"
done

# The GitHub-style service: a token, typed details, a private repository and a server stream.
# connect-go reads gRPC's trailers, so gRPC answers here where colibri's client cannot read them.
github="https://127.0.0.1:${port}/github.v1"
octocat='authorization: Bearer ghp_octocat_example'
gh() {
    gh_protocol="$1"
    shift
    # shellcheck disable=SC2086 # schemas holds --schema options, which split into words
    timeout "${call_seconds}" "${buf}" curl --cacert "${ca}" ${schemas} --protocol "${gh_protocol}" "$@" 2>&1 |
        unlogged | tr -d ' \n'
}
expect "grpc CreateRepository" '"fullName":"octocat/secrets"' \
    "$(gh grpc -H "${octocat}" -d '{"name":"secrets","visibility":"VISIBILITY_PRIVATE"}' "${github}.RepositoryService/CreateRepository" |
        grep -o '"fullName":"[^"]*"')"
expect "grpc private repository reads as missing" '{"code":"not_found","message":"NotFound","details":[{"type":"github.v1.NotFound","value":"CgpSZXBvc2l0b3J5Eg9vY3RvY2F0L3NlY3JldHM"}]}' \
    "$(gh grpc -d '{"owner":"octocat","name":"secrets"}' "${github}.RepositoryService/GetRepository")"
gh connect -H "${octocat}" -d '{"owner":"octocat","repository":"secrets","title":"Rotate keys","labels":["security"]}' \
    "${github}.IssueService/CreateIssue" >/dev/null
expect "grpcweb WatchEvents" '"opened":{"title":"Rotatekeys"}|"labeled":{"label":"security"}|' \
    "$(gh grpcweb -H "${octocat}" -d '{"owner":"octocat","repository":"secrets"}' "${github}.IssueService/WatchEvents" |
        grep -o -e '"opened":{[^}]*}' -e '"labeled":{[^}]*}' | tr '\n' '|')"
expect "x-ratelimit headers" 'x-ratelimit-limit: 100|x-ratelimit-remaining: 96|' \
    "$(curl -sS -m 5 --cacert "${ca}" -H "${octocat}" --json '{"owner":"octocat","name":"secrets"}' -D - -o /dev/null \
        "${github}.RepositoryService/GetRepository" | tr -d '\r' | grep -i '^x-ratelimit' | tr '\n' '|')"

# A connection beyond the server's sockets waits in the kernel's backlog until one frees, then
# the server takes it: 64 idle connections fill the example server, one closes, and a 65th must
# finish its TLS handshake within 2 s.
expect "a connection beyond the limit waits for a socket" 'served' "$(python3 -I - "${port}" "${ca}" <<'PYTHON'
import socket, ssl, sys
port, ca = int(sys.argv[1]), sys.argv[2]
held = [socket.create_connection(("127.0.0.1", port)) for _ in range(64)]
extra = socket.create_connection(("127.0.0.1", port))
held.pop().close()
extra.settimeout(2)
try:
    ssl.create_default_context(cafile=ca).wrap_socket(extra, server_hostname="127.0.0.1")
    print("served")
except (socket.timeout, ssl.SSLError, ConnectionResetError) as failure:
    print(type(failure).__name__)
PYTHON
)"

# The services of the streaming, interceptors and errors examples: every kind of stream,
# interceptors, and error details.
streaming_base="https://127.0.0.1:${port}/streaming.v1.StreamingService"
whoami_base="https://127.0.0.1:${port}/interceptors.v1.WhoamiService"
calculator_base="https://127.0.0.1:${port}/errors.v1.CalculatorService"
demo() {
    demo_protocol="$1"
    shift
    # shellcheck disable=SC2086 # schemas holds --schema options, which split into words
    timeout "${call_seconds}" "${buf}" curl --cacert "${ca}" ${schemas} --protocol "${demo_protocol}" "$@" 2>&1 | unlogged | tr -d ' \n'
}
for protocol in connect grpc grpcweb; do
    expect "${protocol} Whoami with a token" '{"name":"Ada"}' \
        "$(demo "${protocol}" -H 'authorization: Bearer Ada' "${whoami_base}/Whoami" | sed 's/,"callsBefore":"[0-9]*"//')"
    expect "${protocol} Whoami without a token" '{"code":"unauthenticated","message":"abearertokenisrequired"}' \
        "$(demo "${protocol}" "${whoami_base}/Whoami")"
    expect "${protocol} Sum" '{"sum":"7","count":"2"}' "$(demo "${protocol}" -d '{"number":3} {"number":4}' "${streaming_base}/Sum")"
    expect "${protocol} Countdown" '{"number":2}{"number":1}' "$(demo "${protocol}" -d '{"from":2}' "${streaming_base}/Countdown")"
    expect "${protocol} Divide error" \
        '{"code":"invalid_argument","message":"divisionbyzero","details":[{"type":"errors.v1.DivisionByZero","value":"CAc"}]}' \
        "$(demo "${protocol}" -d '{"dividend":7}' "${calculator_base}/Divide")"
done
# A server stream far longer than the router's response memory (decision 33): 200000 numbers are
# about 1.6 MiB of envelopes, through 64 KiB of response memory. The check reads the first
# number, the last one and the count, and requires each number to be one less than the one
# before it. A stream this long gets its own time limit.
countdown_long=200000
long_seconds=120
counted() {
    tr -d ' ' | awk -F'[:}]' '
        /"number"/ { count += 1; if (count == 1) first = $2; else if ($2 != last - 1) gaps += 1; last = $2 }
        END { print first + 0, last + 0, count + 0, gaps + 0 }'
}
for protocol in connect grpc grpcweb; do
    # shellcheck disable=SC2086 # schemas holds --schema options, which split into words
    expect "${protocol} Countdown from ${countdown_long}" "${countdown_long} 1 ${countdown_long} 0" \
        "$(timeout "${long_seconds}" "${buf}" curl --cacert "${ca}" ${schemas} --protocol "${protocol}" \
            -d "{\"from\":${countdown_long}}" "${streaming_base}/Countdown" 2>&1 | unlogged | counted)"
done
# The same stream over h3, where the response memory frees only as the client acknowledges it
# (RFC 9000 section 3.1).
# shellcheck disable=SC2086 # schemas holds --schema options, which split into words
expect "grpc Countdown from ${countdown_long} over h3" "${countdown_long} 1 ${countdown_long} 0" \
    "$(timeout "${long_seconds}" "${buf}" curl --http3 --cacert "${ca}" ${schemas} --protocol grpc \
        -d "{\"from\":${countdown_long}}" "${streaming_base}/Countdown" 2>&1 | counted)"
# A gRPC error before any message is Trailers-Only: one header section holds the status and the
# call's own trailers, here Counting's.
# shellcheck disable=SC2086 # schemas holds --schema options, which split into words
expect "grpc Trailers-Only carries trailers" 'call-received: 1|call-sent: 0|' \
    "$(timeout "${call_seconds}" "${buf}" curl --cacert "${ca}" ${schemas} --protocol grpc -v \
        -d '{"dividend":7}' "${calculator_base}/Divide" 2>&1 | sed -n 's/^buf: < (#1) //p' | tr -d '\r' |
        grep -i -e '^call-received:' -e '^call-sent:' | tr '[:upper:]' '[:lower:]' | tr '\n' '|')"
# Logging's response header, and Whoami's trailer, which a Connect unary reply sends as a header.
expect "Connect unary headers" 'demo-logged: yes|trailer-whoami-caller: Ada|' \
    "$(curl -sS -m 5 --cacert "${ca}" -H 'authorization: Bearer Ada' --json '{}' -D - -o /dev/null "${whoami_base}/Whoami" |
        tr -d '\r' | grep -i -e '^demo-logged:' -e '^trailer-whoami-caller:' | tr '\n' '|')"
# The account service sits behind `oidc.Interceptor` (decision 34). Status answers with no
# token, since the interceptor excludes its path. Whoami is refused, with RFC 6750 section 3's
# challenge: Connect answers 401, and gRPC and gRPC-Web state the code in their trailers.
account="https://127.0.0.1:${port}/account.v1.AccountService"
challenged() {
    curl -sS -m 5 --cacert "${ca}" "$@" --json '{}' -o /dev/null -D - "${account}/Whoami" | tr -d '\r' |
        sed -n -e 's/^HTTP[^ ]* \([0-9]*\).*$/\1/p' -e '/^www-authenticate:/Ip' | tr '\n' '|'
}
expect "oidc: an excluded method answers with no token" '{"status":"ok"}' \
    "$(curl -sS -m 5 --cacert "${ca}" --json '{}' "${account}/Status")"
expect "oidc: Connect refuses a call with no token" '401|www-authenticate: Bearer|' "$(challenged)"
expect "oidc: Connect refuses a token that is no JWT" '401|www-authenticate: Bearer error="invalid_token"|' \
    "$(challenged -H 'authorization: Bearer not-a-token')"
for protocol in grpc grpcweb; do
    # shellcheck disable=SC2086 # schemas holds --schema options, which split into words
    expect "oidc: ${protocol} refuses a call with no token" '{"code":"unauthenticated","message":"missingbearertoken"}' \
        "$(timeout "${call_seconds}" "${buf}" curl --cacert "${ca}" ${schemas} --protocol "${protocol}" \
            -d '{}' "${account}/Whoami" 2>&1 | unlogged | tr -d ' \n')"
done
# HTTP transcoding: the `google.api.http` rules of the library service of examples/transcoding,
# which its generated Routes serve beside Connect (decision 57). curl sends each request over h11
# and over h2: a variable of several segments, a query, a body that is one field, a verb, an error,
# and a method that a path does not take.
library="https://127.0.0.1:${port}/v1"
transcoded() {
    curl -sS -m 5 --cacert "${ca}" "$@"
}
for version in 1.1 2; do
    # Each round makes a book of its own, so the second round finds the shelf as the first did.
    book="shelves/2/books/h${version}"
    expect "transcoding h${version}: GET reads a variable of several segments" \
        '{"name":"shelves/1/books/dune","title":"Dune","author":"Frank Herbert","pages":412,"genre":"GENRE_FICTION"}' \
        "$(transcoded "--http${version}" "${library}/shelves/1/books/dune")"
    expect "transcoding h${version}: a query names a field, and response_body names the reply's field" \
        '[{"name":"shelves/1/books/cosmos","title":"Cosmos","author":"Carl Sagan","pages":365,"genre":"GENRE_SCIENCE"}]' \
        "$(transcoded "--http${version}" "${library}/shelves/1/books?genre=GENRE_SCIENCE")"
    expect "transcoding h${version}: POST reads a body that is one field" "{\"name\":\"${book}\",\"title\":\"Emma\",\"pages\":474}" \
        "$(transcoded "--http${version}" --json '{"title":"Emma","pages":474}' "${library}/shelves/2/books?bookId=h${version}")"
    expect "transcoding h${version}: PATCH reads a path field of the body's message" "{\"name\":\"${book}\",\"title\":\"Emma\",\"author\":\"Jane Austen\"}" \
        "$(transcoded "--http${version}" -X PATCH --json '{"title":"Emma","author":"Jane Austen"}' "${library}/${book}")"
    expect "transcoding h${version}: a verb names the method" "{\"name\":\"${book}\",\"title\":\"Emma\",\"author\":\"Jane Austen\",\"reader\":\"ana\"}" \
        "$(transcoded "--http${version}" --json '{"reader":"ana"}' "${library}/${book}:lend")"
    expect "transcoding h${version}: DELETE" '{}' "$(transcoded "--http${version}" -X DELETE "${library}/${book}")"
    # An error is a google.rpc.Status in JSON, under the HTTP status of its code.
    expect "transcoding h${version}: an error" '404|content-type: application/json|{"code":5,"message":"the library holds no book of this name"}' \
        "$(transcoded "--http${version}" -D - "${library}/${book}" | tr -d '\r' |
            sed -n -e 's/^HTTP[^ ]* \([0-9]*\).*$/\1/p' -e '/^content-type:/Ip' -e '/^{/p' | tr '\n' '|' | sed 's/|$//')"
    # The POST rule of a book's path needs a verb. Rules of GET, PATCH and DELETE take the path,
    # so the route answers 405 and names their methods (RFC 9110 section 15.5.6).
    expect "transcoding h${version}: a method that the path does not take" '405|allow: GET, HEAD, DELETE, PATCH' \
        "$(transcoded "--http${version}" -D - -o /dev/null -X POST "${library}/shelves/1/books/dune" | tr -d '\r' |
            sed -n -e 's/^HTTP[^ ]* \([0-9]*\).*$/\1/p' -e '/^allow:/Ip' | tr '\n' '|' | sed 's/|$//')"
done
# The same method answers a Connect call on the same server.
expect "transcoding: the library service answers Connect too" \
    '{"name":"shelves/1/books/dune","title":"Dune","author":"Frank Herbert","pages":412,"genre":"GENRE_FICTION"}' \
    "$(transcoded --json '{"name":"shelves/1/books/dune"}' "https://127.0.0.1:${port}/library.v1.LibraryService/GetBook")"
# Full duplex: Chat's answer to the first message must arrive while the client still holds its
# stream open, before it sends the second.
fifo="${log}.fifo"
mkfifo "${fifo}"
# shellcheck disable=SC2086 # schemas holds --schema options, which split into words
timeout "${call_seconds}" "${buf}" curl --cacert "${ca}" ${schemas} --protocol grpc -d @- "${streaming_base}/Chat" <"${fifo}" >"${log}.chat" 2>&1 &
chat=$!
exec 3>"${fifo}"
echo '{"text":"first"}' >&3
answered=no
for _ in $(seq 1 50); do
    grep -q 'echo: first' "${log}.chat" && { answered=yes; break; }
    sleep 0.1
done
echo '{"text":"second"}' >&3
exec 3>&-
wait "${chat}" || true
expect "grpc Chat answers before the client ends" 'yes' "${answered}"
expect "grpc Chat" '{"text":"echo:first"}{"text":"echo:second"}{"text":"byeafter2"}' "$(unlogged <"${log}.chat" | tr -d ' \n')"
rm -f "${fifo}" "${log}.chat"
# A server sends on an open stream while its client sends nothing (decision 33 as amended on
# 2026-12-27): each note that another call publishes must arrive before the client ends its stream.
(cd examples/waiting && zig build --system ../../zig-pkg --cache-dir ../../.zig-cache)
examples/waiting/zig-out/bin/waiting-server 0 >"${log}.board" 2>&1 &
board=$!
board_port="$(wait_port "${log}.board")"
board_base="https://127.0.0.1:${board_port}/waiting.v1.BoardService"
after_id=0
# Publishes two notes named after $1, each after the one before arrived, and sets `arrived` to the ones
# that did.
publish_notes() {
    arrived=""
    for text in first second; do
        after_id=$((after_id + 1))
        curl -sS --max-time "${call_seconds}" --cacert "${ca}" --json "{\"text\":\"$1 ${text}\"}" "${board_base}/Publish" >/dev/null
        for _ in $(seq 1 50); do
            grep -q "$1 ${text}" "${log}.chat" && { arrived="${arrived} ${text}"; break; }
            sleep 0.1
        done
    done
}
for protocol in connect grpc grpcweb; do
    mkfifo "${fifo}"
    timeout "${call_seconds}" "${buf}" curl --cacert "${ca}" --schema examples/waiting/proto --protocol "${protocol}" -d @- "${board_base}/FollowNotes" <"${fifo}" >"${log}.chat" 2>&1 &
    follower=$!
    exec 3>"${fifo}"
    echo "{\"afterId\":${after_id}}" >&3
    publish_notes "${protocol}"
    exec 3>&-
    ended=no
    wait "${follower}" && ended=yes
    expect "${protocol} FollowNotes sends while its client sends nothing" ' first second, ended: yes' "${arrived}, ended: ${ended}"
    rm -f "${fifo}" "${log}.chat"
done
# The same over WebSocket (decision 60): the client reads each note before the next one is published.
python3 -I tools/websocket_follow_notes.py "${board_port}" "${ca}" "${after_id}" 2 >"${log}.chat" 2>&1 &
websocket_client=$!
publish_notes websocket
wait "${websocket_client}" || true
expect "FollowNotes sends over WebSocket while its client sends nothing" ' first second, S{} close 1000' "${arrived}, $(tail -n 2 "${log}.chat" | tr '\n' ' ' | sed 's/ $//')"
rm -f "${log}.chat"
# OpenTelemetry's Go SDK exports spans to the OTLP receiver of examples/otlp, then reads them back
# and compares each one (decision 40). Each of its lines is a check.
otel_lines="$(sh interop/otel/run.sh "https://127.0.0.1:${port}" "$(pwd)/${ca}" 2>&1 || true)"
echo "${otel_lines}" | grep -e '^ok: ' -e '^FAIL: ' || true
expect "OpenTelemetry's Go SDK exports, and reads every span back" 'none' \
    "$(echo "${otel_lines}" | grep -c '^FAIL: ' | sed 's/^0$/none/')"
expect "OpenTelemetry's Go SDK compares each span" '7' "$(echo "${otel_lines}" | grep -c '^ok: ')"
[ "${failures}" -eq 0 ] || exit 1
echo "every interop call answered as expected"
