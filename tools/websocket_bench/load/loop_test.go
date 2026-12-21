package main

import (
	"encoding/binary"
	"math"
	"net"
	"strings"
	"testing"
	"time"
)

// The reads of the fake server, at most.
const fakeReadsMax = 1 << 20

// The opcode, the unmasked payload and the length of the client's frame at the start of `data`,
// and whether `data` holds it whole.
func clientFrame(data []byte) (byte, []byte, int, bool) {
	if len(data) < headerLenMin {
		return 0, nil, 0, false
	}
	length, head := int(data[1]&lengthBits), headerLenMin
	if length == length16 && len(data) >= headerLenMin+length16Len {
		length, head = int(binary.BigEndian.Uint16(data[headerLenMin:])), headerLenMin+length16Len
	}
	head += maskLen
	if length == length16 || len(data) < head+length {
		return 0, nil, 0, false
	}
	key := [maskLen]byte(data[head-maskLen : head])
	return data[0] & opcodeBits, unmask(data[head:head+length], key), head + length, true
}

// What the fake server writes for one message of the client, as examples/streaming does: M[]
// before the first echo, an echo of each B, and the goodbye, S and Close after C.
func fakeReply(payload []byte, turns *int) []byte {
	switch payload[0] {
	case markerBody:
		text, _ := chatText(payload[markerLen:])
		*turns++
		reply := bodyFrame(echoPrefix + string(text))
		if *turns == 1 {
			reply = joined(textFrame("M[]"), reply)
		}
		return reply
	case markerClientEnd:
		return joined(bodyFrame(goodbyeOf(int64(*turns))), textFrame(`S{"metadata":{"chat-turns":["some"]}}`), serverFrame(opcodeClose, []byte{0x03, 0xe8}))
	}
	return nil
}

// Serves one Chat call on `conn`, with no handshake, until the client's Close frame. After
// `echoesMax` echoes the server reads on, and writes nothing more.
func serveChat(conn net.Conn, echoesMax int) {
	defer conn.Close()
	var held []byte
	read := make([]byte, readSpare)
	turns := 0
	for range fakeReadsMax {
		count, err := conn.Read(read)
		if err != nil {
			return
		}
		held = append(held, read[:count]...)
		for range len(held) {
			opcode, payload, size, whole := clientFrame(held)
			if !whole {
				break
			}
			held = held[size:]
			if opcode == opcodeClose {
				return
			}
			if turns < echoesMax {
				conn.Write(fakeReply(payload, &turns))
			}
		}
	}
}

// A connection to a fake server on a loopback socket, which sent its M message.
func fakeConnection(t *testing.T, frames, echoesMax int) *connection {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	// The listener closes after its one Accept: a close before it would reset the connection.
	go func() {
		conn, err := listener.Accept()
		listener.Close()
		if err == nil {
			serveChat(conn, echoesMax)
		}
	}()
	conn, err := net.Dial("tcp", listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	conn.SetDeadline(time.Now().Add(10 * time.Second))
	c := newConnection(conn, []byte("hi"))
	if err = c.prepare([]byte("hi"), frames); err != nil {
		t.Fatal(err)
	}
	if err = c.sendMetadata(); err != nil {
		t.Fatal(err)
	}
	return c
}

func TestAClosedLoopCountsItsEchoesAndEndsItsCall(t *testing.T) {
	run := &options{inFlight: 4, warmUp: 30 * time.Millisecond, duration: 60 * time.Millisecond}
	c := fakeConnection(t, run.inFlight, math.MaxInt)
	count, err := c.closedRun(run, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if count.sent == 0 || count.echoed != count.sent || !c.goodbyeRead || !c.ended || !c.closed {
		t.Fatalf("the loop sent %d and read %d echoes, goodbye %v, S %v, Close %v", count.sent, count.echoed, c.goodbyeRead, c.ended, c.closed)
	}
	// The echoes of the warm-up count in no result, nor do the last ones on their way.
	if count.counted == 0 || count.echoed-count.counted <= run.inFlight {
		t.Fatalf("the loop counted %d of %d echoes", count.counted, count.echoed)
	}
}

func TestAnOpenLoopTimesEachEchoAndEndsEachCall(t *testing.T) {
	const rate, connections, window = 4000, 2, 8
	// The plan's last message leaves at 80 ms, so a turn finds it due well before the end.
	warmUp, last, span := 20*time.Millisecond, 80*time.Millisecond, 100*time.Millisecond
	total := int(rate * last.Nanoseconds() / nanosecondsPerSecond)
	all := make([]*paced, connections)
	planned := 0
	for index := range all {
		all[index] = &paced{c: fakeConnection(t, window, math.MaxInt), window: window, plan: newSchedule(rate, total, connections, index, warmUp.Nanoseconds())}
		planned += all[index].plan.planned - all[index].plan.measuredFrom
	}
	start := time.Now()
	clock := func() int64 { return time.Since(start).Nanoseconds() }
	r := startReaders(all, clock, span.Nanoseconds(), passesOf(span+drainWait+closeWait))
	whole, err := sendAll(1, all, clock, span.Nanoseconds())
	if failed := finish(all, r); err != nil || len(failed) != 0 {
		t.Fatalf("the open loop failed: %v, %v", err, failed)
	}
	for index := range r.tallies {
		whole.merge(&r.tallies[index])
	}
	// 4,000 messages a second from 20 ms to 80 ms: 240 messages count.
	if planned != 240 || whole.sent != planned || whole.echoed != planned || whole.latency.total != uint64(planned) || whole.own.total != uint64(planned) {
		t.Fatalf("of %d planned messages, %d left, %d echoed, %d timed", planned, whole.sent, whole.echoed, whole.latency.total)
	}
	// Each time counts from the message's planned instant: an echo on a loopback takes far less
	// than the 20 ms that the clock of the run reads at the warm-up's end.
	if p50 := whole.latency.percentile(0.5); p50 <= 0 || p50 >= 20_000 {
		t.Fatalf("the p50 of the echoes is %v µs", p50)
	}
	for _, p := range all {
		if !p.c.closed || p.next != p.plan.planned {
			t.Fatalf("a connection sent %d of %d messages, and its call ended: %v", p.next, p.plan.planned, p.c.closed)
		}
	}
}

func TestAConnectionWithLostEchoesClosesAtOnce(t *testing.T) {
	saved := drainWait
	drainWait = 50 * time.Millisecond
	defer func() { drainWait = saved }()
	const window, span = 8, 40 * time.Millisecond
	// The server echoes 3 of the 40 messages, and then writes nothing: no echo, goodbye or S.
	p := &paced{c: fakeConnection(t, window, 3), window: window, plan: newSchedule(1000, 40, 1, 0, 0)}
	all := []*paced{p}
	start := time.Now()
	clock := func() int64 { return time.Since(start).Nanoseconds() }
	r := startReaders(all, clock, span.Nanoseconds(), passesOf(span+drainWait+closeWait))
	if _, err := sendAll(1, all, clock, span.Nanoseconds()); err != nil {
		t.Fatal(err)
	}
	ended := time.Now()
	failed := finish(all, r)
	// The 3 echoes let 3 more messages leave, so the window's 8 messages have no echo. A C
	// frame would wait for the server's Close until the connection's deadline.
	if len(failed) != 1 || !strings.Contains(failed[0].Error(), "8 messages had no echo") || time.Since(ended) > time.Second {
		t.Fatalf("finish took %v, and returned %v", time.Since(ended), failed)
	}
}
