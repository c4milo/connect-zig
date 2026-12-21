package main

import (
	"bytes"
	"io"
	"net"
	"strings"
	"testing"
)

// A connection whose text is "hi", with `sent` messages on their way, whose writes go to a pipe.
// The function that it returns closes the pipe and gives the octets that the connection wrote.
func pipeConnection(sent int64) (*connection, func() []byte) {
	near, far := net.Pipe()
	written := make(chan []byte)
	go func() {
		octets, _ := io.ReadAll(far)
		written <- octets
	}()
	c := newConnection(near, []byte("hi"))
	c.key = testKey
	c.sent.Store(sent)
	return c, func() []byte {
		near.Close()
		return <-written
	}
}

// The server's frame of a B message that holds `text`.
func bodyFrame(text string) []byte {
	return serverFrame(opcodeBinary, bodyMessage([]byte(text)))
}

func textFrame(message string) []byte {
	return serverFrame(opcodeText, []byte(message))
}

func joined(frames ...[]byte) []byte {
	return bytes.Join(frames, nil)
}

func TestACallReadsItsEchoesAndEnds(t *testing.T) {
	c, finish := pipeConnection(2)
	defer finish()
	start := joined(textFrame("M[]"), bodyFrame("echo: hi"), bodyFrame("echo: hi"))
	// A cut frame waits for the rest of its octets.
	rest, err := c.frames(start[:len(start)-3])
	if err != nil || len(rest) != len(bodyFrame("echo: hi"))-3 || c.echoed != 1 {
		t.Fatalf("a cut frame leaves %d octets and %d echoes, %v", len(rest), c.echoed, err)
	}
	if rest, err = c.frames(append(rest, start[len(start)-3:]...)); err != nil || len(rest) != 0 || c.echoed != 2 || !c.metadataRead {
		t.Fatalf("the start of a call reads as %d echoes, %d octets left, %v", c.echoed, len(rest), err)
	}
	c.closing.Store(true)
	end := joined(bodyFrame("bye after 2"), textFrame(`S{"metadata":{"chat-turns":["some"]}}`), serverFrame(opcodeClose, []byte{0x03, 0xe8}))
	// The frames after the Close frame are not read.
	if rest, err = c.frames(append(end, bodyFrame("echo: hi")...)); err != nil || len(rest) != 0 {
		t.Fatalf("the end of a call reads as %v, %d octets left", err, len(rest))
	}
	if !c.goodbyeRead || !c.ended || !c.closed || c.echoed != 2 {
		t.Fatalf("the call ended with goodbye %v, S %v, Close %v, %d echoes", c.goodbyeRead, c.ended, c.closed, c.echoed)
	}
}

// Reads `frames` after the server's M message, and returns the failure's text.
func failureAfterMetadata(t *testing.T, closing bool, frames ...[]byte) string {
	t.Helper()
	c, finish := pipeConnection(1)
	defer finish()
	c.closing.Store(closing)
	_, err := c.frames(joined(append([][]byte{textFrame("M[]")}, frames...)...))
	if err == nil {
		t.Fatalf("the frames %q passed", joined(frames...))
	}
	return err.Error()
}

func TestAWrongEchoAnErrorAndACloseEachFail(t *testing.T) {
	cases := []struct {
		name    string
		closing bool
		frames  [][]byte
		want    string
	}{
		{"a wrong echo", false, [][]byte{bodyFrame("echo: ho")}, "neither the echo"},
		{"a goodbye before C", false, [][]byte{bodyFrame("bye after 1")}, "neither the echo"},
		{"a goodbye before an echo", true, [][]byte{bodyFrame("bye after 1")}, "the goodbye after 0 echoes of 1 messages"},
		{"a goodbye with the wrong count", true, [][]byte{bodyFrame("echo: hi"), bodyFrame("bye after 2")}, "neither the echo"},
		{"an echo of no message", false, [][]byte{bodyFrame("echo: hi"), bodyFrame("echo: hi")}, "no message on its way"},
		{"an error in S", false, [][]byte{textFrame(`S{"error":{"code":"resource_exhausted"}}`)}, "resource_exhausted"},
		{"S before the goodbye", true, [][]byte{textFrame(`S{}`)}, "before the goodbye"},
		{"a Close before S", false, [][]byte{serverFrame(opcodeClose, []byte{0x03, 0xf3, 'x'})}, "before its S message, with 1011"},
		{"a Close with no code", false, [][]byte{serverFrame(opcodeClose, nil)}, "with 1005"},
		{"a Close of 1002 after S", true, [][]byte{bodyFrame("echo: hi"), bodyFrame("bye after 1"), textFrame(`S{}`), serverFrame(opcodeClose, []byte{0x03, 0xea})}, "1002 \"\" after its S message"},
		{"an echo after the goodbye", true, [][]byte{bodyFrame("echo: hi"), bodyFrame("bye after 1"), bodyFrame("echo: hi")}, "after the goodbye"},
	}
	for _, test := range cases {
		if got := failureAfterMetadata(t, test.closing, test.frames...); !strings.Contains(got, test.want) {
			t.Fatalf("%s fails with %q, which does not name %q", test.name, got, test.want)
		}
	}
}

func TestAMessageOutOfItsOrderOrItsFrameTypeFails(t *testing.T) {
	cases := map[string][]byte{
		"B before M":           bodyFrame("echo: hi"),
		"S before M":           textFrame(`S{}`),
		"M in a binary frame":  serverFrame(opcodeBinary, []byte("M[]")),
		"B in a text frame":    serverFrame(opcodeText, bodyMessage([]byte("echo: hi"))),
		"C from the server":    textFrame("C"),
		"an unknown marker":    textFrame("X[]"),
		"an empty message":     textFrame(""),
		"M with no payload":    textFrame("M"),
		"M that is no array":   textFrame(`M{}`),
		"text that is no UTF8": textFrame("M[\"\xff\"]"),
		"a reserved opcode":    serverFrame(0x3, nil),
	}
	for name, frame := range cases {
		c, finish := pipeConnection(1)
		if _, err := c.frames(frame); err == nil {
			t.Fatalf("%s passed", name)
		}
		finish()
	}
	// A second M message, and an S message with no payload.
	for _, frame := range [][]byte{textFrame("M[]"), textFrame("S")} {
		failureAfterMetadata(t, true, frame)
	}
	// A message after S fails, as a message after the goodbye does.
	failureAfterMetadata(t, true, bodyFrame("echo: hi"), bodyFrame("bye after 1"), textFrame(`S{}`), textFrame(`S{}`))
}

func TestAFragmentedEchoJoinsItsFrames(t *testing.T) {
	c, finish := pipeConnection(1)
	defer finish()
	message := bodyMessage([]byte("echo: hi"))
	first := serverFrame(opcodeBinary, message[:4])
	first[0] &^= finBit
	last := serverFrame(opcodeContinuation, message[4:])
	if _, err := c.frames(joined(textFrame("M[]"), first, serverFrame(opcodePong, nil), last)); err != nil || c.echoed != 1 {
		t.Fatalf("a fragmented echo with a Pong between its frames reads as %d echoes, %v", c.echoed, err)
	}
	if _, err := c.frames(last); err == nil || !strings.Contains(err.Error(), "continuation frame with no message") {
		t.Fatalf("a continuation frame with no message fails with %v", err)
	}
	c, finishOther := pipeConnection(1)
	defer finishOther()
	if _, err := c.frames(joined(textFrame("M[]"), first, bodyFrame("echo: hi"))); err == nil {
		t.Fatal("a data frame inside a fragmented message passed")
	}
}

func TestAPingGetsAPongWithItsPayload(t *testing.T) {
	c, finish := pipeConnection(0)
	if _, err := c.frames(serverFrame(opcodePing, []byte("abc"))); err != nil {
		t.Fatal(err)
	}
	written := finish()
	// RFC 6455 §5.5.3: the Pong carries the Ping's payload, masked as each client frame is.
	if !bytes.Equal(written, appendFrame(nil, opcodePong, []byte("abc"), testKey)) {
		t.Fatalf("a Ping got %x", written)
	}
}

func TestTheClientEndsItsStreamWithC(t *testing.T) {
	c, finish := pipeConnection(0)
	if err := c.endStream(); err != nil {
		t.Fatal(err)
	}
	written := finish()
	// Connect protocol, "WebSocket-Message": C goes in a text frame, with no payload.
	if !c.closing.Load() || written[0] != finBit|opcodeText || !bytes.Equal(unmask(written[headerLenMin+maskLen:], testKey), []byte{markerClientEnd}) {
		t.Fatalf("the end of the stream wrote %x", written)
	}
}

func TestHasTokenReadsEachListMember(t *testing.T) {
	if !hasToken([]string{"keep-alive, Upgrade"}, "upgrade") || !hasToken([]string{"close", "UPGRADE"}, "upgrade") {
		t.Fatal("a Connection line with Upgrade was not read")
	}
	if hasToken([]string{"upgraded, keep-alive"}, "upgrade") || hasToken(nil, "upgrade") {
		t.Fatal("a Connection line with no Upgrade was read as one")
	}
}
