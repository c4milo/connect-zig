// Command websocket-load loads the Chat method of the streaming example over Connect's
// WebSocket protocol (Connect protocol, "WebSocket Streaming RPCs"). Each connection carries one
// bidirectional call, streaming.v1.StreamingService/Chat, with the proto codec, under TLS. The
// server answers each ChatMessage with "echo: " and the text. The tool is written from RFC 6455
// and the Connect protocol over Go's standard library alone, so it shares no code with the server.
//
//	websocket-load -mode throughput -addr 127.0.0.1:8443 -ca examples/harness/tls/ca.pem
//	websocket-load -mode latency -rate 20000 -addr 127.0.0.1:8443 -ca examples/harness/tls/ca.pem
//
// The throughput mode is a closed loop (throughput.go). Each connection keeps -in-flight messages
// on their way. The tool counts no echo in the first -warmup, and then counts the echoes that it
// reads in the next -duration.
//
// The latency mode is an open loop at -rate messages a second over all connections (latency.go).
// Message j leaves j/rate seconds after the start, on connection j modulo -connections. A
// connection keeps -window messages on their way at most. A message that finds the window full
// waits for an echo, and its time still counts from its planned instant. So a server that falls
// behind shows the wait, and the tool omits no time (coordinated omission). The messages of the
// first -warmup seconds of the plan count in no result.
//
// The tool checks each echo: its text is "echo: " and the text that the tool sent. A wrong echo,
// an S message with an error, and a Close frame before the S message each fail the run. At the
// end, each connection sends C, reads the server's goodbye and its S message, and closes with
// the status code 1000.
//
// # Output
//
// A run that passes writes two lines to standard output and exits with status 0. Each line is a
// word, then key=value pairs. One space separates two fields, and no value holds a space. The
// order of the keys is fixed. The first line names the run:
//
//	websocket-load mode=throughput addr=127.0.0.1:8443 connections=8 in_flight=16 size=64 warmup_s=2.000 duration_s=10.000
//	websocket-load mode=latency addr=127.0.0.1:8443 connections=8 window=64 rate=20000 workers=1 size=64 warmup_s=2.000 duration_s=10.000
//
// The second line is the result of the mode:
//
//	throughput seconds=10.000 sent=1840016 echoed=1840016 counted=1523301 messages_per_second=152330.1
//	latency rate=20000 seconds=10.000 planned=200000 sent=200000 echoed=200000 reached=19998.7 p50_us=41.0 p90_us=55.3 p99_us=98.1 p999_us=301.9 max_us=1203.4 own_late_p999_us=12.1 late_share=0.0012 waited_share=0.0000 limit=none bins_per_decade=20 bins_first=31 bins=2,15,40
//
// The keys of the throughput line:
//
//   - seconds: -duration, in seconds.
//   - sent, echoed: the messages that all connections sent, and the echoes that they read, over
//     the whole run. A run passes only when the two are equal.
//   - counted: the echoes whose read ended inside -duration, after -warmup.
//   - messages_per_second: counted over seconds.
//
// The keys of the latency line count the messages whose planned instant is inside -duration,
// after -warmup:
//
//   - rate, seconds: -rate, and -duration in seconds.
//   - planned, sent, echoed: the messages of the plan, the ones that left, and their echoes.
//   - reached: the echoes read before the end of -duration, over seconds.
//   - p50_us, p90_us, p99_us, p999_us, max_us: the time from a message's planned instant to the
//     read of its echo, in microseconds. A percentile is the top of its histogram bucket, which is
//     1/32 of its value wide at most (histogram.go).
//   - own_late_p999_us: the p99.9 of the tool's own lateness, in microseconds: the time from a
//     message's planned instant to the turn of the tool that first found it due.
//   - late_share: the share of the messages that the first turn found 100 µs late or more.
//   - waited_share: the share of the planned messages that did not leave at that turn: the
//     window was full, or the run ended first.
//   - limit: tool when late_share is 0.1 or more, else server when waited_share is 0.1 or more,
//     else none. A result whose limit is tool measures the tool, not the server.
//   - bins_per_decade, bins_first, bins: the echoes by their time. Bin b holds the times from
//     10^(b/20) µs to 10^((b+1)/20) µs. bins lists the count of each bin from bins_first to the
//     last bin that holds an echo, joined by commas. It is empty when no echo counts.
//
// A run that fails writes each reason to standard error after "websocket-load: ", writes nothing
// to standard output, and exits with status 1. Wrong flags exit with status 2.
package main

import (
	"crypto/tls"
	"crypto/x509"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"time"
)

// The limits of the server under load, from examples/streaming/src/constants.zig and
// examples/streaming/src/service/constants.zig.
const (
	// requests: the calls that the router answers at once. Each connection holds one call.
	serverCalls = 8
	// response_bytes: the response memory of one call. It holds the echoes on their way.
	responseBytes = 16 * 1024
	// text_len_max, the route's message_bytes and so its reply_bytes: the longest message that
	// the route reads or writes, encoded.
	messageBytes = 4096
)

// The response memory that the 101's header lines, the server's M message and a Pong may take
// beside the echoes on their way.
const responseReserve = 1024

// The longest run, warm-up and duration together. The server ends a WebSocket call after one
// hour (src/connect_colibri/constants.zig, websocket_deadline_ns_default), and the end of the
// run must come before it.
const runMax = 50 * time.Minute

const (
	modeThroughput = "throughput"
	modeLatency    = "latency"
)

// The flags' defaults. A run on all 8 calls of the server keeps 1,200 octets of echoes on their
// way in each call at -in-flight 16, and 4,800 at -window 64, under the 15,360 of its space.
const (
	defaultAddress  = "127.0.0.1:8443"
	defaultCA       = "examples/harness/tls/ca.pem"
	defaultInFlight = 16
	defaultRate     = 10_000
	defaultWindow   = 64
	defaultSize     = 64
	defaultWarmUp   = 2 * time.Second
	defaultDuration = 10 * time.Second
)

// The exit status of wrong flags.
const exitUsage = 2

type options struct {
	address     string
	host        string
	caFile      string
	mode        string
	connections int
	inFlight    int
	rate        int
	window      int
	workers     int
	size        int
	warmUp      time.Duration
	duration    time.Duration
}

// The options that `arguments` name, or why they are no run.
func read(arguments []string) (*options, error) {
	run := &options{}
	flags := flag.NewFlagSet("websocket-load", flag.ContinueOnError)
	flags.StringVar(&run.address, "addr", defaultAddress, "the server's host and port")
	flags.StringVar(&run.caFile, "ca", defaultCA, "the PEM file of the CA that signed the server's certificate")
	flags.StringVar(&run.mode, "mode", modeThroughput, "throughput, a closed loop, or latency, an open loop")
	flags.IntVar(&run.connections, "connections", serverCalls, "the connections, each with one Chat call")
	flags.IntVar(&run.inFlight, "in-flight", defaultInFlight, "throughput: the messages on their way on each connection")
	flags.IntVar(&run.rate, "rate", defaultRate, "latency: the messages a second over all connections")
	flags.IntVar(&run.window, "window", defaultWindow, "latency: the messages on their way on each connection, at most")
	flags.IntVar(&run.workers, "workers", 1, "latency: the threads that send the messages at their planned instants")
	flags.IntVar(&run.size, "size", defaultSize, "the octets of the text of each message")
	flags.DurationVar(&run.warmUp, "warmup", defaultWarmUp, "the time before the tool counts")
	flags.DurationVar(&run.duration, "duration", defaultDuration, "the time in which the tool counts")
	if err := flags.Parse(arguments); err != nil {
		return nil, err
	}
	if flags.NArg() != 0 {
		return nil, fmt.Errorf("an argument that is no flag: %q", flags.Arg(0))
	}
	return run, run.check()
}

// The checks of the options that both modes read.
func (run *options) check() error {
	host, _, err := net.SplitHostPort(run.address)
	if err != nil {
		return fmt.Errorf("-addr %q is no host:port", run.address)
	}
	run.host = host
	if run.connections < 1 || run.connections > serverCalls {
		return fmt.Errorf("-connections is from 1 to %d, the calls that the server answers at once", serverCalls)
	}
	if run.size < 1 || run.size > sizeMax() {
		return fmt.Errorf("-size is from 1 to %d: the server refuses an empty text, and its echo takes %d octets at most", sizeMax(), messageBytes)
	}
	if run.warmUp < 0 || run.duration <= 0 || run.warmUp+run.duration > runMax {
		return fmt.Errorf("-duration is above 0, -warmup is 0 or more, and the two take %s at most", runMax)
	}
	switch run.mode {
	case modeThroughput:
		return checkWindow("-in-flight", run.inFlight, run.size)
	case modeLatency:
		return run.checkLatency()
	}
	return fmt.Errorf("-mode is %s or %s, not %q", modeThroughput, modeLatency, run.mode)
}

// The checks of the options of the latency mode.
func (run *options) checkLatency() error {
	if run.rate < 1 || run.rate > rateMax {
		return fmt.Errorf("-rate is from 1 to %d", rateMax)
	}
	if run.workers < 1 || run.workers > run.connections {
		return errors.New("-workers is from 1 to -connections")
	}
	if float64(run.rate)*(run.warmUp+run.duration).Seconds() > planMax {
		return fmt.Errorf("-rate over -warmup and -duration plans %d messages at most", planMax)
	}
	return checkWindow("-window", run.window, run.size)
}

// Checks that `count` echoes of a text of `size` octets fit the server's response memory. The
// server fails a call with resource_exhausted when an echo finds no space there
// (src/connect_colibri/websocket_tunnel.zig, send_one).
func checkWindow(name string, count, size int) error {
	space := responseBytes - responseReserve
	most := space / serverWireLen(echoPayloadLen(size))
	if count < 1 || count > most {
		return fmt.Errorf("%s is from 1 to %d: that many echoes of %d-octet texts fill the %d octets of the server's response memory that they may take", name, most, size, space)
	}
	return nil
}

// The TLS configuration of each connection: the server's CA, its name, and HTTP/1.1 alone, since
// the handshake is an upgrade of HTTP/1.1 (RFC 6455 §4.1).
func tlsConfig(run *options) (*tls.Config, error) {
	pem, err := os.ReadFile(run.caFile)
	if err != nil {
		return nil, err
	}
	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM(pem) {
		return nil, fmt.Errorf("-ca %s holds no PEM certificate", run.caFile)
	}
	return &tls.Config{RootCAs: roots, ServerName: run.host, NextProtos: []string{alpnHTTP11}}, nil
}

func main() {
	run, err := read(os.Args[1:])
	if err != nil {
		fmt.Fprintln(os.Stderr, "websocket-load:", err)
		os.Exit(exitUsage)
	}
	os.Exit(execute(run, os.Stdout, os.Stderr))
}

// Runs the mode of `run`, and writes its two lines or its failures. It returns the exit status.
func execute(run *options, out, failures io.Writer) int {
	var result string
	var failed []error
	if run.mode == modeThroughput {
		result, failed = throughput(run)
	} else {
		result, failed = latency(run)
	}
	for _, failure := range failed {
		fmt.Fprintln(failures, "websocket-load:", failure)
	}
	if len(failed) > 0 {
		return 1
	}
	fmt.Fprintln(out, settings(run))
	fmt.Fprintln(out, result)
	return 0
}

// The first line of a run: its mode and the options that its result depends on.
func settings(run *options) string {
	common := fmt.Sprintf("websocket-load mode=%s addr=%s connections=%d", run.mode, run.address, run.connections)
	var own string
	if run.mode == modeThroughput {
		own = fmt.Sprintf("in_flight=%d", run.inFlight)
	} else {
		own = fmt.Sprintf("window=%d rate=%d workers=%d", run.window, run.rate, run.workers)
	}
	return fmt.Sprintf("%s %s size=%d warmup_s=%.3f duration_s=%.3f", common, own, run.size, run.warmUp.Seconds(), run.duration.Seconds())
}
