// The client of tools/transcoding_showcase_check.sh: the calls of gapic-showcase's compliance
// suite, through the Go REST client that Google's generator wrote for the Compliance service
// (decision 57; design §8 step 48).
//
//	client <base URL> <CA file> <known-failing file>
//
// It runs the suite over HTTP/1.1, over HTTP/2, and over HTTP/3. A call passes when the answer
// holds the request that the client sent, as Google's own check of a generator requires. A call that the
// known-failing file names must fail with the HTTP status the file gives. The program prints one
// line for each call, and exits with 1 when a call's result is not the expected one.
package main

import (
	"bufio"
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"

	showcase "github.com/googleapis/gapic-showcase/client"
	pb "github.com/googleapis/gapic-showcase/server/genproto"
	"github.com/googleapis/gapic-showcase/server/services"
	gax "github.com/googleapis/gax-go/v2"
	"github.com/quic-go/quic-go/http3"
	"google.golang.org/api/googleapi"
	"google.golang.org/api/option"
	"google.golang.org/protobuf/encoding/protojson"
	"google.golang.org/protobuf/proto"
)

const (
	// The longest time one call may take.
	callTimeout = 10 * time.Second
	// What separates a request's name from its method in a call's name.
	nameSeparator = " / "
	// The fields of a line of the known-failing file: the status, then the call's name.
	listedFields = 2
	// The major number of HTTP/3.
	h3Major = 3
)

// version is an HTTP version that the suite runs over.
type version struct {
	name  string
	major int
}

var versions = []version{{name: "h11", major: 1}, {name: "h2", major: 2}, {name: "h3", major: h3Major}}

// method is one method of Google's client.
type method func(context.Context, *pb.RepeatRequest, ...gax.CallOption) (*pb.RepeatResponse, error)

// methodsOf returns each method of the suite, by the name the suite gives it.
func methodsOf(client *showcase.ComplianceClient) map[string]method {
	return map[string]method{
		"Compliance.RepeatDataBody":                 client.RepeatDataBody,
		"Compliance.RepeatDataBodyInfo":             client.RepeatDataBodyInfo,
		"Compliance.RepeatDataBodyPatch":            client.RepeatDataBodyPatch,
		"Compliance.RepeatDataBodyPut":              client.RepeatDataBodyPut,
		"Compliance.RepeatDataPathResource":         client.RepeatDataPathResource,
		"Compliance.RepeatDataPathTrailingResource": client.RepeatDataPathTrailingResource,
		"Compliance.RepeatDataQuery":                client.RepeatDataQuery,
		"Compliance.RepeatDataSimplePath":           client.RepeatDataSimplePath,
	}
}

// oneVersion sends each request to the next transport, and refuses an answer that came over
// another HTTP version than the one the run states.
type oneVersion struct {
	next  http.RoundTripper
	major int
}

func (transport oneVersion) RoundTrip(request *http.Request) (*http.Response, error) {
	response, err := transport.next.RoundTrip(request)
	if err != nil {
		return nil, err
	}
	if response.ProtoMajor != transport.major {
		response.Body.Close()
		return nil, fmt.Errorf("the answer came over %s", response.Proto)
	}
	return response, nil
}

// transportOf returns a transport that speaks one HTTP version alone, with the certificate
// authorities of roots. The caller closes it.
func transportOf(roots *x509.CertPool, over version) interface {
	http.RoundTripper
	io.Closer
} {
	config := &tls.Config{RootCAs: roots, MinVersion: tls.VersionTLS13}
	if over.major == h3Major {
		// Go's standard client holds no HTTP/3. quic-go's transport speaks it, over UDP.
		return &http3.Transport{TLSClientConfig: config}
	}
	var protocols http.Protocols
	protocols.SetHTTP1(over.major == 1)
	protocols.SetHTTP2(over.major != 1)
	return idleCloser{&http.Transport{TLSClientConfig: config, Protocols: &protocols}}
}

// idleCloser closes the connections of a standard transport.
type idleCloser struct{ *http.Transport }

func (transport idleCloser) Close() error {
	transport.CloseIdleConnections()
	return nil
}

// clientOf returns Google's client of the service at base, which sends each request through
// transport and requires each answer over the stated HTTP version.
func clientOf(ctx context.Context, base string, transport http.RoundTripper, over version) (*showcase.ComplianceClient, error) {
	return showcase.NewComplianceRESTClient(ctx,
		option.WithEndpoint(base),
		option.WithoutAuthentication(),
		option.WithHTTPClient(&http.Client{Transport: oneVersion{next: transport, major: over.major}}))
}

// outcome is how one call ended: status 0 and no text when the answer holds the request.
type outcome struct {
	status int
	text   string
}

// outcomeOf compares a call's answer with the request that the client sent.
func outcomeOf(request *pb.RepeatRequest, response *pb.RepeatResponse, err error) outcome {
	var refused *googleapi.Error
	if errors.As(err, &refused) {
		return outcome{status: refused.Code, text: fmt.Sprintf("the server answered %d", refused.Code)}
	}
	if err != nil {
		return outcome{status: -1, text: "the call failed: " + err.Error()}
	}
	if !proto.Equal(response.GetRequest(), request) {
		return outcome{status: http.StatusOK, text: "the answer holds another request: " + protojson.Format(response.GetRequest())}
	}
	return outcome{}
}

// readListed reads the known-failing file: the status each listed call must fail with, by the
// call's name. A line that starts with "#" is a reason, for a reader.
func readListed(path string) (map[string]int, error) {
	file, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	listed := map[string]int{}
	lines := bufio.NewScanner(file)
	for lines.Scan() {
		line := strings.TrimSpace(lines.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		fields := strings.SplitN(line, " ", listedFields)
		status, err := strconv.Atoi(fields[0])
		if err != nil || len(fields) != listedFields {
			return nil, fmt.Errorf("%s: a line needs a status and a call's name: %q", path, line)
		}
		listed[fields[1]] = status
	}
	return listed, lines.Err()
}

// result is what the program prints for one call, and whether it is the expected one.
func result(got outcome, status int, isListed bool) (string, bool) {
	switch {
	case !isListed && got.text == "":
		return "ok", true
	case !isListed:
		return "FAIL: " + got.text, false
	case got.text == "":
		return "FAIL: the call passes, and the list names it", false
	case got.status != status:
		return fmt.Sprintf("FAIL: the list gives the status %d, and %s", status, got.text), false
	default:
		return fmt.Sprintf("fails as listed: %s", got.text), true
	}
}

// counts holds how the calls of one run ended.
type counts struct {
	passed, listed, failed int
}

func (total *counts) add(isListed, expected bool) {
	switch {
	case !expected:
		total.failed++
	case isListed:
		total.listed++
	default:
		total.passed++
	}
}

// run calls each method of each group of the suite with each of the group's requests, over one
// HTTP version. It marks in seen each listed call that the suite holds.
func run(ctx context.Context, over version, methods map[string]method, listed map[string]int, seen map[string]bool) counts {
	var total counts
	for _, group := range services.ComplianceSuite.GetGroup() {
		for _, request := range group.GetRequests() {
			for _, name := range group.GetRpcs() {
				call := request.GetName() + nameSeparator + name
				status, isListed := listed[call]
				seen[call] = true
				text, expected := result(send(ctx, methods[name], request), status, isListed)
				total.add(isListed, expected)
				fmt.Printf("%s: %s: %s\n", over.name, call, text)
			}
		}
	}
	return total
}

// send calls one method with a copy of the request, and returns how the call ended.
func send(ctx context.Context, call method, request *pb.RepeatRequest) outcome {
	if call == nil {
		return outcome{status: -1, text: "Google's client holds no such method"}
	}
	ctx, cancel := context.WithTimeout(ctx, callTimeout)
	defer cancel()
	response, err := call(ctx, proto.Clone(request).(*pb.RepeatRequest))
	return outcomeOf(request, response, err)
}

// stale returns how many names of the list are not calls of the suite, and prints each.
func stale(listed map[string]int, seen map[string]bool) int {
	count := 0
	for call := range listed {
		if !seen[call] {
			fmt.Printf("FAIL: the list names a call that the suite does not hold: %s\n", call)
			count++
		}
	}
	return count
}

func check(base, authority, listedPath string) (bool, error) {
	if services.ComplianceSuiteStatus != services.ComplianceSuiteLoaded {
		return false, fmt.Errorf("gapic-showcase did not read its suite: %s", services.ComplianceSuiteStatusMessage)
	}
	pem, err := os.ReadFile(authority)
	if err != nil {
		return false, err
	}
	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM(pem) {
		return false, fmt.Errorf("%s holds no certificate", authority)
	}
	listed, err := readListed(listedPath)
	if err != nil {
		return false, err
	}
	ctx := context.Background()
	seen := map[string]bool{}
	passes := true
	for _, over := range versions {
		transport := transportOf(roots, over)
		client, err := clientOf(ctx, base, transport, over)
		if err != nil {
			return false, err
		}
		total := run(ctx, over, methodsOf(client), listed, seen)
		client.Close()
		transport.Close()
		calls := total.passed + total.listed + total.failed
		fmt.Printf("%s: %d calls: %d passed, %d listed, %d failed\n", over.name, calls, total.passed, total.listed, total.failed)
		passes = passes && total.failed == 0 && calls != 0
	}
	return passes && stale(listed, seen) == 0, nil
}

func main() {
	const arguments = 4
	if len(os.Args) != arguments {
		fmt.Fprintln(os.Stderr, "usage: client <base URL> <CA file> <known-failing file>")
		os.Exit(2)
	}
	// colibri sends one ALTSVC frame on each HTTP/2 connection (RFC 7838 §4). Go's transport does
	// not know the frame, ignores it as RFC 9113 §4.1 requires, and writes a line to this logger.
	log.SetOutput(io.Discard)
	passes, err := check(os.Args[1], os.Args[2], os.Args[3])
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	if !passes {
		os.Exit(1)
	}
}
