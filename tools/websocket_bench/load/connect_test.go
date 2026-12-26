package main

import (
	"bytes"
	"strings"
	"testing"
)

func TestClientMessagesStartWithTheirMarker(t *testing.T) {
	// Connect protocol, "WebSocket-Metadata": empty metadata is [], after the marker M.
	if metadataMessage != "M[]" || metadataMessage[0] != markerMetadata || clientEndMessage != "C" || clientEndMessage[0] != markerClientEnd {
		t.Fatalf("the client's M and C messages are %q and %q", metadataMessage, clientEndMessage)
	}
	// field 1, wire type 2, is the tag 0x0a; then the length and the text.
	if got := bodyMessage([]byte("hi")); !bytes.Equal(got, []byte("B\x0a\x02hi")) {
		t.Fatalf("the B message of \"hi\" is %q", got)
	}
	long := bytes.Repeat([]byte{'x'}, 200)
	got := bodyMessage(long)
	if !bytes.Equal(got[:4], []byte{markerBody, 0x0a, 0xc8, 0x01}) || !bytes.Equal(got[4:], long) {
		t.Fatalf("the B message of 200 octets starts %x", got[:4])
	}
	if len(got)-markerLen != chatLen(len(long)) {
		t.Fatalf("chatLen says %d octets for a message of %d", chatLen(len(long)), len(got)-markerLen)
	}
}

func TestVarintsOfEachLength(t *testing.T) {
	for _, value := range []uint64{0, 1, 127, 128, 300, 16383, 16384, 1<<35 + 3, 1<<64 - 1} {
		encoded := appendVarint(nil, value)
		if len(encoded) != varintLen(value) {
			t.Fatalf("%d takes %d octets, and varintLen says %d", value, len(encoded), varintLen(value))
		}
		read, length, err := readVarint(append(encoded, 0xff))
		if err != nil || read != value || length != len(encoded) {
			t.Fatalf("%d reads back as %d in %d octets, %v", value, read, length, err)
		}
	}
	if _, _, err := readVarint([]byte{0x80, 0x80}); err == nil {
		t.Fatal("a varint that does not end passed")
	}
	if _, _, err := readVarint(bytes.Repeat([]byte{0xff}, varintLenMax+1)); err == nil {
		t.Fatal("a varint of eleven octets passed")
	}
}

func TestChatTextSkipsOtherFieldsAndTakesTheLastText(t *testing.T) {
	encoded := []byte{
		0x0a, 0x03, 'o', 'n', 'e', // field 1: "one"
		0x10, 0x96, 0x01, // field 2, a varint
		0x19, 1, 2, 3, 4, 5, 6, 7, 8, // field 3, fixed64
		0x25, 1, 2, 3, 4, // field 4, fixed32
		0x2a, 0x01, 'z', // field 5, a string
		0x0a, 0x03, 't', 'w', 'o', // field 1 again: the last one wins
	}
	text, err := chatText(encoded)
	if err != nil || string(text) != "two" {
		t.Fatalf("the text reads as %q, %v", text, err)
	}
	if text, err = chatText(nil); err != nil || text != nil {
		t.Fatalf("an empty message reads as %q, %v", text, err)
	}
	refused := map[string][]byte{
		"a field past the end": {0x0a, 0x05, 'a'},
		"a cut varint":         {0x10, 0x96},
		"a cut fixed64":        {0x19, 1, 2},
		"field number 0":       {0x02, 0x00},
		"a group":              {0x0b},
		"wire type 7":          {0x0f},
	}
	for name, wrong := range refused {
		if _, err := chatText(wrong); err == nil {
			t.Fatalf("a message with %s passed", name)
		}
	}
}

func TestReadEndFailsOnAnError(t *testing.T) {
	end, err := readEnd([]byte(`{"metadata":{"chat-turns":["some"],"call-received":["3"]}}`))
	if err != nil || end.Metadata["call-received"][0] != "3" {
		t.Fatalf("an S message with metadata reads as %+v, %v", end, err)
	}
	if _, err = readEnd([]byte(`{}`)); err != nil {
		t.Fatalf("an empty S message fails: %v", err)
	}
	_, err = readEnd([]byte(`{"error":{"code":"resource_exhausted","message":"no space"}}`))
	if err == nil || !strings.Contains(err.Error(), "resource_exhausted") || !strings.Contains(err.Error(), "no space") {
		t.Fatalf("an S message with an error reads as %v", err)
	}
	if _, err = readEnd([]byte(`{"error":`)); err == nil {
		t.Fatal("an S message that is no JSON passed")
	}
}

func TestTheLongestTextAndItsEchoFitTheServer(t *testing.T) {
	// The echo of 4,087 octets is "echo: " and the text, 4,093 octets: its tag, its two-octet
	// length and its text take the 4,096 octets of the server's reply.
	if sizeMax() != 4087 || chatLen(len(echoPrefix)+4087) != messageBytes || chatLen(len(echoPrefix)+4088) <= messageBytes {
		t.Fatalf("the longest text is %d octets", sizeMax())
	}
	if echoPayloadLen(64) != 73 || echoPayloadLen(4087) != 4097 {
		t.Fatalf("the echoes of 64 and 4,087 octets take %d and %d octets", echoPayloadLen(64), echoPayloadLen(4087))
	}
	if goodbyeOf(12) != "bye after 12" {
		t.Fatalf("the goodbye after 12 messages is %q", goodbyeOf(12))
	}
}

func TestWindowFitsTheServersResponseMemory(t *testing.T) {
	// An echo of a 64-octet text takes 75 octets on the wire, and 15,360 octets hold 204 of them.
	// One of 4,087 octets takes 4,103, so 3 fit. One of 1 octet takes 12, so 1,280 fit.
	cases := []struct{ size, most int }{{64, 204}, {4087, 3}, {1, 1280}}
	for _, test := range cases {
		if err := checkWindow("-window", test.most, test.size); err != nil {
			t.Fatalf("%d echoes of %d octets do not fit: %v", test.most, test.size, err)
		}
		if err := checkWindow("-window", test.most+1, test.size); err == nil {
			t.Fatalf("%d echoes of %d octets fit", test.most+1, test.size)
		}
	}
	if err := checkWindow("-in-flight", 0, 64); err == nil || !strings.Contains(err.Error(), "-in-flight") {
		t.Fatalf("a window of 0 reads as %v", err)
	}
}
