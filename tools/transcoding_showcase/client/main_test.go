package main

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	pb "github.com/googleapis/gapic-showcase/server/genproto"
	gax "github.com/googleapis/gax-go/v2"
	"github.com/quic-go/quic-go/http3"
	"google.golang.org/api/googleapi"
)

const (
	// The calls of gapic-showcase v0.45.0's suite.
	suiteCalls = 53
	// A request of the suite, and a call of it.
	extreme     = "Extreme values"
	extremePath = extreme + nameSeparator + "Compliance.RepeatDataSimplePath"
)

var notFound = outcome{status: http.StatusNotFound, text: "the server answered 404"}

func TestResultOfACallThatTheListDoesNotName(t *testing.T) {
	if text, expected := result(outcome{}, 0, false); text != "ok" || !expected {
		t.Errorf("a call that passes: %q, %v", text, expected)
	}
	if text, expected := result(notFound, 0, false); text != "FAIL: the server answered 404" || expected {
		t.Errorf("a call that fails: %q, %v", text, expected)
	}
}

func TestResultOfACallThatTheListNames(t *testing.T) {
	if text, expected := result(notFound, http.StatusNotFound, true); text != "fails as listed: the server answered 404" || !expected {
		t.Errorf("a call that fails with the listed status: %q, %v", text, expected)
	}
	if text, expected := result(outcome{}, http.StatusNotFound, true); !strings.HasPrefix(text, "FAIL: the call passes") || expected {
		t.Errorf("a call that passes: %q, %v", text, expected)
	}
	if text, expected := result(notFound, http.StatusBadRequest, true); !strings.HasPrefix(text, "FAIL: the list gives the status 400") || expected {
		t.Errorf("a call that fails with another status: %q, %v", text, expected)
	}
}

func TestOutcomeOfAnAnswer(t *testing.T) {
	request := &pb.RepeatRequest{Name: "a", Info: &pb.ComplianceData{FString: "text"}}
	same := &pb.RepeatResponse{Request: &pb.RepeatRequest{Name: "a", Info: &pb.ComplianceData{FString: "text"}}}
	if got := outcomeOf(request, same, nil); got != (outcome{}) {
		t.Errorf("the same request: %+v", got)
	}
	other := &pb.RepeatResponse{Request: &pb.RepeatRequest{Name: "a", Info: &pb.ComplianceData{FString: "other"}}}
	if got := outcomeOf(request, other, nil); got.status != http.StatusOK || !strings.HasPrefix(got.text, "the answer holds another request") {
		t.Errorf("another request: %+v", got)
	}
	if got := outcomeOf(request, &pb.RepeatResponse{}, nil); got.text == "" {
		t.Errorf("no request: %+v", got)
	}
}

func TestOutcomeOfAnError(t *testing.T) {
	request := &pb.RepeatRequest{Name: "a"}
	refused := fmt.Errorf("wrapped: %w", &googleapi.Error{Code: http.StatusNotFound})
	if got := outcomeOf(request, nil, refused); got != notFound {
		t.Errorf("a refusal: %+v", got)
	}
	if got := outcomeOf(request, nil, errors.New("no route")); got.status != -1 || got.text != "the call failed: no route" {
		t.Errorf("another error: %+v", got)
	}
}

func listOf(t *testing.T, text string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "known_failing.txt")
	if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestReadListed(t *testing.T) {
	listed, err := readListed(listOf(t, "# A reason.\n\n404 A request / Compliance.RepeatDataBody\n  400 Another / Compliance.RepeatDataQuery  \n"))
	if err != nil {
		t.Fatal(err)
	}
	if len(listed) != 2 || listed["A request / Compliance.RepeatDataBody"] != http.StatusNotFound || listed["Another / Compliance.RepeatDataQuery"] != http.StatusBadRequest {
		t.Errorf("the list: %v", listed)
	}
	for _, line := range []string{"A request / Compliance.RepeatDataBody\n", "404\n", "x404 A request\n"} {
		if _, err := readListed(listOf(t, line)); err == nil {
			t.Errorf("the line %q is accepted", line)
		}
	}
	if _, err := readListed(filepath.Join(t.TempDir(), "none")); err == nil {
		t.Error("a file that does not exist is accepted")
	}
}

func TestStale(t *testing.T) {
	listed := map[string]int{"a": http.StatusNotFound, "b": http.StatusNotFound}
	if count := stale(listed, map[string]bool{"a": true, "b": true, "c": true}); count != 0 {
		t.Errorf("each name is a call: %d", count)
	}
	if count := stale(listed, map[string]bool{"a": true}); count != 1 {
		t.Errorf("one name is no call: %d", count)
	}
}

// echo answers with the request, as the server does.
func echo(_ context.Context, request *pb.RepeatRequest, _ ...gax.CallOption) (*pb.RepeatResponse, error) {
	return &pb.RepeatResponse{Request: request}, nil
}

// refuseExtreme answers 404 for the request "Extreme values", and echoes each other request.
func refuseExtreme(ctx context.Context, request *pb.RepeatRequest, _ ...gax.CallOption) (*pb.RepeatResponse, error) {
	if request.GetName() == extreme {
		return nil, &googleapi.Error{Code: http.StatusNotFound}
	}
	return echo(ctx, request)
}

// methodsWith returns each method of the suite as echo, but the simple path method.
func methodsWith(simplePath method) map[string]method {
	methods := map[string]method{}
	for name := range methodsOf(nil) {
		methods[name] = echo
	}
	methods["Compliance.RepeatDataSimplePath"] = simplePath
	return methods
}

func TestRunCountsEachCallOfTheSuite(t *testing.T) {
	seen := map[string]bool{}
	total := run(context.Background(), versions[0], methodsWith(echo), map[string]int{}, seen)
	if total != (counts{passed: suiteCalls}) || len(seen) != suiteCalls || !seen[extremePath] {
		t.Errorf("each call passes: %+v, %d seen", total, len(seen))
	}
	listed := map[string]int{extremePath: http.StatusNotFound}
	total = run(context.Background(), versions[0], methodsWith(refuseExtreme), listed, seen)
	if total != (counts{passed: suiteCalls - 1, listed: 1}) {
		t.Errorf("one call fails as listed: %+v", total)
	}
}

func TestRunCountsEachResultThatIsNotExpected(t *testing.T) {
	seen := map[string]bool{}
	total := run(context.Background(), versions[0], methodsWith(refuseExtreme), map[string]int{}, seen)
	if total != (counts{passed: suiteCalls - 1, failed: 1}) {
		t.Errorf("one call fails, and the list does not name it: %+v", total)
	}
	listed := map[string]int{extremePath: http.StatusNotFound}
	total = run(context.Background(), versions[0], methodsWith(echo), listed, seen)
	if total != (counts{passed: suiteCalls - 1, failed: 1}) {
		t.Errorf("one call passes, and the list names it: %+v", total)
	}
	// The suite calls the simple path method with each of 7 requests.
	const simplePathCalls = 7
	total = run(context.Background(), versions[0], methodsWith(nil), map[string]int{}, seen)
	if total != (counts{passed: suiteCalls - simplePathCalls, failed: simplePathCalls}) {
		t.Errorf("the client holds no such method: %+v", total)
	}
}

// answerOver answers each request over one HTTP version.
type answerOver struct{ major int }

func (transport answerOver) RoundTrip(*http.Request) (*http.Response, error) {
	return &http.Response{ProtoMajor: transport.major, Proto: fmt.Sprintf("HTTP/%d", transport.major), Body: http.NoBody}, nil
}

func TestOneVersionRefusesAnAnswerOverAnotherVersion(t *testing.T) {
	const second = 2
	if _, err := (oneVersion{next: answerOver{major: second}, major: second}).RoundTrip(nil); err != nil {
		t.Errorf("the stated version: %v", err)
	}
	if _, err := (oneVersion{next: answerOver{major: 1}, major: second}).RoundTrip(nil); err == nil {
		t.Error("an answer over HTTP/1 passes as HTTP/2")
	}
}

// rename changes the request it takes, and answers with it.
func rename(_ context.Context, request *pb.RepeatRequest, _ ...gax.CallOption) (*pb.RepeatResponse, error) {
	request.Name = "another name"
	return &pb.RepeatResponse{Request: request}, nil
}

func TestSendComparesTheAnswerWithTheRequestAsItWas(t *testing.T) {
	request := &pb.RepeatRequest{Name: "a"}
	if got := send(context.Background(), rename, request); got.status != http.StatusOK || got.text == "" {
		t.Errorf("a method that changes its request passes: %+v", got)
	}
	if request.GetName() != "a" {
		t.Errorf("the method changed the suite's request: %q", request.GetName())
	}
}

// The HTTP method and the verb of the path that Google's client sends for each method.
var sent = map[string]string{
	"Compliance.RepeatDataBody":                 "POST body",
	"Compliance.RepeatDataBodyInfo":             "POST bodyinfo",
	"Compliance.RepeatDataBodyPatch":            "PATCH bodypatch",
	"Compliance.RepeatDataBodyPut":              "PUT bodyput",
	"Compliance.RepeatDataPathResource":         "GET pathresource",
	"Compliance.RepeatDataPathTrailingResource": "GET pathtrailingresource",
	"Compliance.RepeatDataQuery":                "GET query",
	"Compliance.RepeatDataSimplePath":           "GET simplepath",
}

// recorder answers each request with an empty message, and keeps what the last request held.
type recorder struct {
	last  string
	major int
}

func (kept *recorder) ServeHTTP(writer http.ResponseWriter, request *http.Request) {
	path := request.URL.Path
	kept.last = request.Method + " " + path[strings.LastIndex(path, ":")+1:]
	kept.major = request.ProtoMajor
	writer.Header().Set("Content-Type", "application/json")
	_, _ = writer.Write([]byte("{}"))
}

func TestEachMethodIsTheSuitesMethodOverTheStatedVersion(t *testing.T) {
	kept := &recorder{}
	server := httptest.NewUnstartedServer(kept)
	server.EnableHTTP2 = true
	server.StartTLS()
	defer server.Close()
	roots := server.Client().Transport.(*http.Transport).TLSClientConfig.RootCAs
	// HTTP/3 on the UDP socket of the same port, as connect-zig's server has it.
	socket, err := net.ListenPacket("udp", server.Listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	third := &http3.Server{Handler: kept, TLSConfig: http3.ConfigureTLSConfig(&tls.Config{Certificates: server.TLS.Certificates, MinVersion: tls.VersionTLS13})}
	go func() { _ = third.Serve(socket) }()
	defer third.Close()
	for _, over := range versions {
		transport := transportOf(roots, over)
		defer transport.Close()
		client, err := clientOf(context.Background(), server.URL, transport, over)
		if err != nil {
			t.Fatal(err)
		}
		methods := methodsOf(client)
		if len(methods) != len(sent) {
			t.Errorf("%d methods, and the suite names %d", len(methods), len(sent))
		}
		for name, call := range methods {
			if _, err := call(context.Background(), &pb.RepeatRequest{}); err != nil {
				t.Errorf("%s over %s: %v", name, over.name, err)
			}
			if kept.last != sent[name] || kept.major != over.major {
				t.Errorf("%s over %s sent %q over HTTP/%d", name, over.name, kept.last, kept.major)
			}
		}
		client.Close()
	}
}

func TestTheSuiteRunsOverEachHTTPVersion(t *testing.T) {
	names := ""
	for _, over := range versions {
		names += fmt.Sprintf("%s=%d ", over.name, over.major)
	}
	if names != "h11=1 h2=2 h3=3 " {
		t.Errorf("the versions: %q", names)
	}
}
