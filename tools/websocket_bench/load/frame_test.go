package main

import (
	"bytes"
	"encoding/binary"
	"testing"
)

var testKey = [maskLen]byte{0x37, 0xfa, 0x21, 0x3d}

// The masked payload of a client frame, unmasked (RFC 6455 §5.3).
func unmask(masked []byte, key [maskLen]byte) []byte {
	plain := make([]byte, len(masked))
	for index, octet := range masked {
		plain[index] = octet ^ key[index%maskLen]
	}
	return plain
}

func TestFrameStatesEachLengthAndMasksThePayload(t *testing.T) {
	cases := []struct{ length, headerLen int }{{0, 6}, {125, 6}, {126, 8}, {0xffff, 8}, {0x10000, 14}}
	for _, test := range cases {
		payload := bytes.Repeat([]byte{'x'}, test.length)
		frame := appendFrame([]byte("kept"), opcodeBinary, payload, testKey)
		if !bytes.HasPrefix(frame, []byte("kept")) {
			t.Fatal("the frame did not append to its output")
		}
		frame = frame[len("kept"):]
		if frame[0] != finBit|opcodeBinary || frame[1]&maskBit == 0 || len(frame) != test.headerLen+test.length {
			t.Fatalf("a frame of %d octets starts %x and takes %d octets", test.length, frame[:2], len(frame))
		}
		if !bytes.Equal(frame[test.headerLen-maskLen:test.headerLen], testKey[:]) {
			t.Fatalf("a frame of %d octets carries no key before its payload", test.length)
		}
		if !bytes.Equal(unmask(frame[test.headerLen:], testKey), payload) {
			t.Fatalf("a frame of %d octets does not unmask to its payload", test.length)
		}
	}
	// The 16-bit and the 64-bit lengths are big-endian.
	if frame := appendFrame(nil, opcodeText, make([]byte, 300), testKey); frame[1] != maskBit|length16 || binary.BigEndian.Uint16(frame[2:]) != 300 {
		t.Fatalf("a frame of 300 octets starts %x", frame[:4])
	}
	if frame := appendFrame(nil, opcodeText, make([]byte, 0x10001), testKey); frame[1] != maskBit|length64 || binary.BigEndian.Uint64(frame[2:]) != 0x10001 {
		t.Fatalf("a frame of 65,537 octets starts %x", frame[:10])
	}
}

// A server's frame: FIN set, no mask, with the shortest length that holds `length`.
func serverFrame(opcode byte, payload []byte) []byte {
	out := []byte{finBit | opcode}
	switch {
	case len(payload) <= length7Max:
		out = append(out, byte(len(payload)))
	case len(payload) <= length16Max:
		out = binary.BigEndian.AppendUint16(append(out, length16), uint16(len(payload)))
	default:
		out = binary.BigEndian.AppendUint64(append(out, length64), uint64(len(payload)))
	}
	return append(out, payload...)
}

func TestReadHeaderOfEachLength(t *testing.T) {
	cases := []struct{ length, size int }{{0, 2}, {125, 2}, {126, 4}, {4092, 4}, {4093, 4}, {messageLenMax, 4}}
	for _, test := range cases {
		frame := serverFrame(opcodeBinary, make([]byte, test.length))
		head, whole, err := readHeader(frame)
		if err != nil || !whole || head.length != test.length || head.size != test.size || !head.fin || head.opcode != opcodeBinary {
			t.Fatalf("a frame of %d octets reads as %+v, whole %v, %v", test.length, head, whole, err)
		}
		// A header cut short is not whole, and no error.
		if _, whole, err = readHeader(frame[:test.size-1]); whole || err != nil {
			t.Fatalf("the first %d octets of a frame of %d octets read as whole", test.size-1, test.length)
		}
	}
	// A frame with no FIN starts a fragmented message.
	if head, whole, err := readHeader([]byte{opcodeBinary, 3}); err != nil || !whole || head.fin || head.length != 3 {
		t.Fatalf("a frame with no FIN reads as %+v, whole %v, %v", head, whole, err)
	}
}

func TestReadHeaderRefusesWhatAServerMustNotSend(t *testing.T) {
	refused := map[string][]byte{
		"RSV1 set":                {finBit | 0x40 | opcodeBinary, 0},
		"RSV3 set":                {finBit | 0x10 | opcodeBinary, 0},
		"a mask":                  {finBit | opcodeBinary, maskBit | 1, 0, 0, 0, 0, 'x'},
		"a fragmented Ping":       {opcodePing, 0},
		"a Close of 126 octets":   {finBit | opcodeClose, length16, 0, 126},
		"a frame past the bound":  binary.BigEndian.AppendUint16([]byte{finBit | opcodeBinary, length16}, messageLenMax+1),
		"a 64-bit length's MSB":   binary.BigEndian.AppendUint64([]byte{finBit | opcodeBinary, length64}, 1<<63),
		"a 16-bit length too far": {finBit | opcodeText, length16, 0xff, 0xff},
		// RFC 6455 §5.2: a length takes the fewest octets that hold it.
		"a 16-bit length of 125": {finBit | opcodeText, length16, 0, 125},
		"a 64-bit length of 200": binary.BigEndian.AppendUint64([]byte{finBit | opcodeBinary, length64}, 200),
	}
	for name, frame := range refused {
		if _, _, err := readHeader(frame); err == nil {
			t.Fatalf("a frame with %s passed", name)
		}
	}
}

func TestCloseCodeOfEachPayload(t *testing.T) {
	if code, reason := closeCodeOf(nil); code != closeNoStatus || reason != "" {
		t.Fatalf("an empty Close reads as %d %q", code, reason)
	}
	if code, reason := closeCodeOf([]byte{0x03, 0xe8, 'o', 'k'}); code != closeNormal || reason != "ok" {
		t.Fatalf("a Close of 1000 reads as %d %q", code, reason)
	}
	if code, _ := closeCodeOf([]byte{0x03, 0xf1}); code != 1009 {
		t.Fatalf("a Close of 1009 reads as %d", code)
	}
}

func TestServerWireLenCountsEachFragment(t *testing.T) {
	// One frame with a 7-bit length, one with a 16-bit length, and a message in two fragments:
	// 4,092 octets after a 4-octet header, then 5 after a 2-octet header.
	cases := map[int]int{1: 3, 125: 127, 126: 130, 4092: 4096, 4093: 4096 + 3, 4097: 4096 + 7, 8184: 8192, 8185: 8192 + 3}
	for payload, want := range cases {
		if got := serverWireLen(payload); got != want {
			t.Fatalf("a message of %d octets takes %d octets on the wire, not %d", payload, got, want)
		}
	}
}
