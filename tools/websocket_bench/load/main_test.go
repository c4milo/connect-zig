package main

import (
	"bytes"
	"slices"
	"strings"
	"testing"
	"time"
)

func TestTheDefaultsAreARun(t *testing.T) {
	run, err := read(nil)
	if err != nil {
		t.Fatal(err)
	}
	if run.mode != modeThroughput || run.connections != serverCalls || run.host != "127.0.0.1" || run.size != defaultSize {
		t.Fatalf("the defaults read as %+v", run)
	}
	latency, err := read([]string{"-mode", "latency", "-rate", "20000", "-addr", "localhost:18443", "-workers", "2"})
	if err != nil || latency.host != "localhost" || latency.rate != 20000 || latency.workers != 2 {
		t.Fatalf("a latency run reads as %+v, %v", latency, err)
	}
}

func TestWrongFlagsAreNoRun(t *testing.T) {
	cases := map[string][]string{
		"no port":                      {"-addr", "127.0.0.1"},
		"9 connections":                {"-connections", "9"},
		"no connection":                {"-connections", "0"},
		"an empty text":                {"-size", "0"},
		"a text whose echo is too big": {"-size", "4088"},
		"a window past the space":       {"-size", "4087", "-in-flight", "4"},
		"another mode":                 {"-mode", "ladder"},
		"no duration":                  {"-duration", "0s"},
		"a negative warm-up":           {"-warmup", "-1s"},
		"a run past the server's hour": {"-warmup", "30m", "-duration", "30m"},
		"a rate of 0":                  {"-mode", "latency", "-rate", "0"},
		"a rate past the most":         {"-mode", "latency", "-rate", "10000001"},
		"more workers than calls":      {"-mode", "latency", "-connections", "2", "-workers", "3"},
		"a plan past the most":         {"-mode", "latency", "-rate", "10000000", "-duration", "4m"},
		"a latency window past space":   {"-mode", "latency", "-window", "205"},
		"an argument":                  {"extra"},
		"an unknown flag":              {"-url", "ws://x"},
	}
	for name, arguments := range cases {
		if _, err := read(arguments); err == nil {
			t.Fatalf("a run with %s passed", name)
		}
	}
	// The window of one mode is no limit of the other.
	if _, err := read([]string{"-mode", "latency", "-in-flight", "100000"}); err != nil {
		t.Fatalf("a latency run with a large -in-flight fails: %v", err)
	}
}

func TestTheSettingsLineNamesTheRun(t *testing.T) {
	run, err := read([]string{"-warmup", "1500ms", "-duration", "3s", "-in-flight", "32"})
	if err != nil {
		t.Fatal(err)
	}
	if got := settings(run); got != "websocket-load mode=throughput addr=127.0.0.1:8443 connections=8 in_flight=32 size=64 warmup_s=1.500 duration_s=3.000" {
		t.Fatalf("the settings line is %q", got)
	}
	run.mode, run.window, run.rate, run.workers = modeLatency, 64, 20000, 2
	keys, _ := fields(t, settings(run))
	want := []string{"websocket-load", "mode", "addr", "connections", "window", "rate", "workers", "size", "warmup_s", "duration_s"}
	if !slices.Equal(keys, want) {
		t.Fatalf("the latency settings' keys are %v", keys)
	}
}

func TestTheThroughputLineHoldsEachKeyInItsOrder(t *testing.T) {
	line := throughputLine(4*time.Second, closedCount{sent: 1000, echoed: 1000, counted: 600})
	if line != "throughput seconds=4.000 sent=1000 echoed=1000 counted=600 messages_per_second=150.0" {
		t.Fatalf("the throughput line is %q", line)
	}
}

func TestARunThatFailsWritesNoLine(t *testing.T) {
	// No server listens on port 1, so the run fails before it starts.
	run, err := read([]string{"-addr", "127.0.0.1:1", "-ca", "testdata-missing.pem"})
	if err != nil {
		t.Fatal(err)
	}
	var out, failures bytes.Buffer
	if status := execute(run, &out, &failures); status != 1 || out.Len() != 0 || !strings.HasPrefix(failures.String(), "websocket-load: ") {
		t.Fatalf("a run that failed exits %d, writes %q and reports %q", status, out.String(), failures.String())
	}
}
