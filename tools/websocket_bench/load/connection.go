// One connection of the load: its TLS socket, its opening handshake, the frames and messages
// that it reads, and the end of its call. Both modes run each call through it.
package main

import (
	"bufio"
	"bytes"
	"crypto/rand"
	"crypto/sha1"
	"crypto/tls"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode/utf8"
)

// RFC 6455 §1.3: the GUID that a server appends to the key before it hashes it.
const acceptGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

// RFC 6455 §4.1: the 16 random octets of Sec-WebSocket-Key.
const nonceLen = 16

// The ALPN token of HTTP/1.1 (RFC 7301 §6).
const alpnHTTP11 = "http/1.1"

// The longest wait, after the run's time, for the echoes of the messages on their way. A test
// shortens it.
var drainWait = 5 * time.Second

const (
	// The longest wait for TCP, TLS and the opening handshake of one connection.
	handshakeWait = 10 * time.Second
	// The longest wait for the end of a call: the echoes on their way, the goodbye, S, and both
	// Close frames.
	closeWait = 5 * time.Second
	// The octets of the reader of the handshake's answer.
	handshakeBufferLen = 4096
	// The octets of each connection's read buffer beyond its longest frame.
	readSpare = 64 << 10
	// The octets of a text that a failure quotes, at most.
	quoteLenMax = 64
)

// A loop ran more passes than its time allows.
var errPasses = errors.New("a loop ran more passes than its time allows")

// The passes of a loop that runs for `span` at most. A pass reads the clock or makes a system
// call, which takes one nanosecond at least.
func passesOf(span time.Duration) int {
	return int(span.Nanoseconds()) + 1
}

// RFC 6455 §5.6, Connect protocol, "WebSocket-Message": the frame type of each message that a
// server sends, under the proto codec.
var serverFrameTypes = map[byte]byte{markerMetadata: opcodeText, markerBody: opcodeBinary, markerServerEnd: opcodeText}

type connection struct {
	conn net.Conn
	key  [maskLen]byte
	// One write at a time: a batch of the sender, or a frame of the reader.
	writing sync.Mutex
	// The B frame of the run's text, repeated for a window, and the octets of one frame.
	batch    []byte
	frameLen int
	// The octets that the socket gave and that make no whole frame yet.
	buffer []byte
	held   int
	// The message that the frames read so far carry, and the opcode of its first frame.
	partial       []byte
	partialOpcode byte
	partialSet    bool
	// The text of each echo.
	echo []byte
	// Where the call stands (Connect protocol, "Message Ordering and Cardinality"). The
	// goroutine that reads owns these fields.
	metadataRead, goodbyeRead, ended, closed bool
	echoed                                   int
	// The messages that the sender let go, which it raises before each write. A message counts
	// from then, so an echo never comes before its count.
	sent atomic.Int64
	// The client sent C, so the server's goodbye may come.
	closing atomic.Bool
	// The echoes that the reader of an open loop counted, for the sender's window.
	acked atomic.Int64
}

// Opens a connection, upgrades it, and sends the M message. `text` is the text of each message,
// and `frames` the messages of the largest batch.
func open(run *options, config *tls.Config, text []byte, frames int) (*connection, error) {
	dialer := &net.Dialer{Timeout: handshakeWait}
	conn, err := tls.DialWithDialer(dialer, "tcp", run.address, config)
	if err != nil {
		return nil, err
	}
	c := newConnection(conn, text)
	if err = c.start(run, conn.ConnectionState().NegotiatedProtocol, text, frames); err != nil {
		conn.Close()
		return nil, err
	}
	return c, nil
}

// A connection on `conn` whose messages hold `text`.
func newConnection(conn net.Conn, text []byte) *connection {
	c := &connection{conn: conn, echo: append([]byte(echoPrefix), text...), buffer: make([]byte, messageLenMax+readSpare)}
	c.partial = make([]byte, 0, messageLenMax)
	return c
}

// The parts of `open` after TLS.
func (c *connection) start(run *options, alpn string, text []byte, frames int) error {
	if alpn != alpnHTTP11 && alpn != "" {
		return fmt.Errorf("the server chose the ALPN protocol %q, not %s", alpn, alpnHTTP11)
	}
	if err := c.prepare(text, frames); err != nil {
		return err
	}
	c.conn.SetDeadline(time.Now().Add(handshakeWait))
	if err := c.handshake(run.address); err != nil {
		return err
	}
	c.conn.SetDeadline(time.Time{})
	return c.sendMetadata()
}

// Takes the connection's masking key, and writes the B frame of `text` for a batch of `frames`
// messages.
func (c *connection) prepare(text []byte, frames int) error {
	if _, err := rand.Read(c.key[:]); err != nil {
		return err
	}
	one := appendFrame(nil, opcodeBinary, bodyMessage(text), c.key)
	c.frameLen, c.batch = len(one), bytes.Repeat(one, frames)
	return nil
}

// Connect protocol, "Message Ordering and Cardinality": the client's first message is M.
func (c *connection) sendMetadata() error {
	return c.send(appendFrame(nil, opcodeText, []byte(metadataMessage), c.key))
}

// RFC 6455 §4.1 and Connect protocol, "WebSocket-Request": the opening handshake on the
// method's path, with the subprotocol of the proto codec. It sends no Origin, which a client that
// is no browser may omit (Connect protocol, "Origin Validation"), and offers no extension.
func (c *connection) handshake(host string) error {
	nonce := make([]byte, nonceLen)
	if _, err := rand.Read(nonce); err != nil {
		return err
	}
	key := base64.StdEncoding.EncodeToString(nonce)
	request := "GET " + chatPath + " HTTP/1.1\r\nHost: " + host + "\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" +
		"Sec-WebSocket-Key: " + key + "\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: " + subprotocol + "\r\n\r\n"
	if _, err := io.WriteString(c.conn, request); err != nil {
		return err
	}
	reader := bufio.NewReaderSize(c.conn, handshakeBufferLen)
	response, err := http.ReadResponse(reader, nil)
	if err != nil {
		return err
	}
	if err = checkAnswer(response, key); err != nil {
		return err
	}
	// The octets after the answer start the server's frames.
	early, _ := reader.Peek(reader.Buffered())
	c.held = copy(c.buffer, early)
	return nil
}

// RFC 6455 §4.1: the client's checks of the server's answer.
func checkAnswer(response *http.Response, key string) error {
	if response.StatusCode != http.StatusSwitchingProtocols {
		return fmt.Errorf("the handshake's answer is %s", response.Status)
	}
	if !strings.EqualFold(response.Header.Get("Upgrade"), "websocket") || !hasToken(response.Header.Values("Connection"), "upgrade") {
		return errors.New("the handshake's answer has no Upgrade: websocket or no Connection: Upgrade")
	}
	digest := sha1.Sum([]byte(key + acceptGUID))
	if response.Header.Get("Sec-WebSocket-Accept") != base64.StdEncoding.EncodeToString(digest[:]) {
		return errors.New("the handshake's Sec-WebSocket-Accept is not the key's")
	}
	if extensions := response.Header.Get("Sec-WebSocket-Extensions"); extensions != "" {
		return fmt.Errorf("the server agreed the extension %q, which the client did not offer", extensions)
	}
	// Connect protocol, "WebSocket-Response": the server echoes the token that it selected, and
	// a client fails the handshake on no token, or on a token that it did not offer.
	if chosen := response.Header.Get("Sec-WebSocket-Protocol"); chosen != subprotocol {
		return fmt.Errorf("the server chose the subprotocol %q, not %s", chosen, subprotocol)
	}
	return nil
}

// Whether one of the comma-separated lists of `values` holds `token`, in any case (RFC 9110
// §5.6.1, §7.6.1).
func hasToken(values []string, token string) bool {
	for _, value := range values {
		for _, member := range strings.Split(value, ",") {
			if strings.EqualFold(strings.TrimSpace(member), token) {
				return true
			}
		}
	}
	return false
}

// Writes `octets` in one write.
func (c *connection) send(octets []byte) error {
	c.writing.Lock()
	defer c.writing.Unlock()
	_, err := c.conn.Write(octets)
	return err
}

// Sends `count` B messages of the run's text in one write.
func (c *connection) sendBodies(count int) error {
	if count < 1 || count*c.frameLen > len(c.batch) {
		panic("a batch past the window")
	}
	c.sent.Add(int64(count))
	return c.send(c.batch[:count*c.frameLen])
}

// Reads once from the socket, and takes each whole frame of the octets that arrived.
func (c *connection) receive() error {
	if c.held == len(c.buffer) {
		return errors.New("a frame longer than the read buffer")
	}
	count, readErr := c.conn.Read(c.buffer[c.held:])
	rest, err := c.frames(c.buffer[:c.held+count])
	if err != nil {
		return err
	}
	c.held = copy(c.buffer, rest)
	return readErr
}

// Takes each whole frame of `data`, and returns the octets of the frame that is not whole yet.
func (c *connection) frames(data []byte) ([]byte, error) {
	// Bounded: each frame takes two octets at least.
	for range len(data)/headerLenMin + 1 {
		// RFC 6455 §5.5.1: the server sends no frame after its Close frame.
		if c.closed {
			return nil, nil
		}
		head, whole, err := readHeader(data)
		if err != nil {
			return nil, err
		}
		if !whole || len(data) < head.size+head.length {
			return data, nil
		}
		if err = c.take(head, data[head.size:head.size+head.length]); err != nil {
			return nil, err
		}
		data = data[head.size+head.length:]
	}
	return data, nil
}

// Takes one frame of the server (RFC 6455 §5.4 to §5.6).
func (c *connection) take(head header, payload []byte) error {
	switch head.opcode {
	case opcodeText, opcodeBinary:
		// RFC 6455 §5.4: the frames of other messages do not go between the fragments of one.
		if c.partialSet {
			return errors.New("a data frame inside a fragmented message")
		}
		if head.fin {
			return c.message(head.opcode, payload)
		}
		c.partial, c.partialOpcode, c.partialSet = append(c.partial[:0], payload...), head.opcode, true
	case opcodeContinuation:
		return c.continuation(head.fin, payload)
	case opcodePing:
		// RFC 6455 §5.5.2: an endpoint answers a Ping with a Pong of the same payload.
		return c.send(appendFrame(nil, opcodePong, payload, c.key))
	case opcodePong:
		// RFC 6455 §5.5.3: a Pong that answers no Ping needs no answer.
	case opcodeClose:
		return c.closeFrame(payload)
	default:
		// RFC 6455 §5.2: a receiver fails the connection on a reserved opcode.
		return fmt.Errorf("a frame with the reserved opcode %#x", head.opcode)
	}
	return nil
}

// A continuation frame (RFC 6455 §5.4): its payload joins the message that a frame started.
func (c *connection) continuation(fin bool, payload []byte) error {
	if !c.partialSet {
		return errors.New("a continuation frame with no message")
	}
	if len(c.partial)+len(payload) > messageLenMax {
		return fmt.Errorf("a message longer than %d octets", messageLenMax)
	}
	c.partial = append(c.partial, payload...)
	if !fin {
		return nil
	}
	c.partialSet = false
	return c.message(c.partialOpcode, c.partial)
}

// RFC 6455 §5.5.1 and Connect protocol, "Connection Closure": the server closes with 1000 after
// its S message. A Close frame before S fails the call.
func (c *connection) closeFrame(payload []byte) error {
	code, reason := closeCodeOf(payload)
	if !c.ended {
		return fmt.Errorf("the server closed the connection before its S message, with %d %q", code, reason)
	}
	if code != closeNormal {
		return fmt.Errorf("the server closed the connection with %d %q after its S message", code, reason)
	}
	c.closed = true
	return nil
}

// One whole message of the server, read by its marker (Connect protocol, "WebSocket-Message").
func (c *connection) message(opcode byte, payload []byte) error {
	if err := c.checkMessage(opcode, payload); err != nil {
		return err
	}
	switch payload[0] {
	case markerMetadata:
		c.metadataRead = true
		// Connect protocol, "WebSocket-Metadata": Metadata-JSON is a JSON array.
		if !json.Valid(payload[markerLen:]) || payload[markerLen] != '[' {
			return fmt.Errorf("an M message that holds no JSON array: %q", quote(payload))
		}
		return nil
	case markerBody:
		return c.body(payload[markerLen:])
	}
	return c.end(payload[markerLen:])
}

// Checks a message's marker, its frame type, its payload and its place (Connect protocol,
// "WebSocket-Message" and "Message Ordering and Cardinality").
func (c *connection) checkMessage(opcode byte, payload []byte) error {
	if len(payload) == 0 {
		return errors.New("a message with no marker")
	}
	want, known := serverFrameTypes[payload[0]]
	if !known {
		return fmt.Errorf("a message with the marker %q, which a server never sends", payload[0])
	}
	if opcode != want {
		return fmt.Errorf("a %q message in a frame of opcode %#x", payload[0], opcode)
	}
	// RFC 6455 §8.1: a text message is UTF-8.
	if opcode == opcodeText && (!utf8.Valid(payload) || len(payload) == markerLen) {
		return fmt.Errorf("a %q message with no payload, or whose payload is not UTF-8", payload[0])
	}
	if c.ended {
		return fmt.Errorf("a %q message after the S message", payload[0])
	}
	// The first message is M, and no M follows it.
	if (payload[0] == markerMetadata) == c.metadataRead {
		return fmt.Errorf("a %q message where the order of the stream takes another", payload[0])
	}
	return nil
}

// A B message: an echo of a message on its way, or the goodbye after the client's C.
func (c *connection) body(encoded []byte) error {
	text, err := chatText(encoded)
	if err != nil {
		return err
	}
	if c.goodbyeRead {
		return fmt.Errorf("the message %q after the goodbye", quote(text))
	}
	if bytes.Equal(text, c.echo) {
		if int64(c.echoed) >= c.sent.Load() {
			return errors.New("an echo of no message on its way")
		}
		c.echoed++
		return nil
	}
	if c.closing.Load() && string(text) == goodbyeOf(c.sent.Load()) {
		c.goodbyeRead = true
		// The server answers in order, so each echo comes before the goodbye.
		if int64(c.echoed) != c.sent.Load() {
			return fmt.Errorf("the goodbye after %d echoes of %d messages", c.echoed, c.sent.Load())
		}
		return nil
	}
	return fmt.Errorf("the message %q, which is neither the echo %q nor the goodbye after %d messages", quote(text), quote(c.echo), c.sent.Load())
}

// An S message: the end of the call, after the goodbye.
func (c *connection) end(payload []byte) error {
	if _, err := readEnd(payload); err != nil {
		return err
	}
	if !c.goodbyeRead {
		return errors.New("an S message before the goodbye")
	}
	c.ended = true
	return nil
}

// Ends the client's stream once each message has its echo (Connect protocol, "End of Stream and
// Cancellation"). The server then sends its goodbye, its S message and its Close frame.
func (c *connection) endStream() error {
	c.closing.Store(true)
	return c.send(appendFrame(nil, opcodeText, []byte(clientEndMessage), c.key))
}

// Reads until the server's Close frame, and answers it.
func (c *connection) readToClose() error {
	// Bounded: the read deadline ends the wait.
	for range passesOf(drainWait + closeWait) {
		if c.closed {
			return c.answerClose()
		}
		if err := c.receive(); err != nil {
			return err
		}
	}
	return errPasses
}

// RFC 6455 §5.5.1 and §7.1.1: the client answers the server's Close frame with its own, and then
// waits for the server to close the TCP connection first.
func (c *connection) answerClose() error {
	code := []byte{closeNormal >> 8, closeNormal & 0xff}
	if err := c.send(appendFrame(nil, opcodeClose, code, c.key)); err != nil {
		return err
	}
	c.conn.SetReadDeadline(time.Now().Add(closeWait))
	io.Copy(io.Discard, io.LimitReader(c.conn, messageLenMax))
	return nil
}

// Opens each connection of a run, each with batches of `frames` messages at most.
func connectAll(run *options, frames int) ([]*connection, error) {
	config, err := tlsConfig(run)
	if err != nil {
		return nil, err
	}
	text := bytes.Repeat([]byte{'x'}, run.size)
	connections := make([]*connection, 0, run.connections)
	for range run.connections {
		c, err := open(run, config, text, frames)
		if err != nil {
			closeAll(connections)
			return nil, err
		}
		connections = append(connections, c)
	}
	return connections, nil
}

func closeAll(connections []*connection) {
	for _, c := range connections {
		c.conn.Close()
	}
}

// `text`, cut to quoteLenMax octets, for a failure's message.
func quote(text []byte) string {
	if len(text) > quoteLenMax {
		return string(text[:quoteLenMax]) + "..."
	}
	return string(text)
}
