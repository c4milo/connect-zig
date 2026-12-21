// The Connect messages of the load (Connect protocol, "WebSocket-Message"): the marker of each
// message, the client's M and C messages, the B message of a ChatMessage, and the server's S
// message. It also holds the sizes of the texts that the server echoes.
package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"strconv"
)

// Connect protocol, "WebSocket-Message": the first octet of each message.
const (
	markerMetadata  = 'M'
	markerBody      = 'B'
	markerClientEnd = 'C'
	markerServerEnd = 'S'
)

// The octets of a marker.
const markerLen = 1

// Connect protocol, "WebSocket-Metadata": a client's M message with no metadata. Connect
// protocol, "Message Ordering and Cardinality": each peer sends its M message first.
const metadataMessage = "M[]"

// Connect protocol, "End of Stream and Cancellation": the client ends its stream with C, which
// has no payload.
const clientEndMessage = "C"

// Connect protocol, "WebSocket-Request": the path of the method, and the subprotocol of the
// proto codec. Connect protocol, "WebSocket-Message": with a binary codec, B goes in a binary
// frame, and M, S and C in text frames.
const (
	chatPath    = "/streaming.v1.StreamingService/Chat"
	subprotocol = "connectrpc.1+proto"
)

// What the server writes before the text of an echo, and before the count of its goodbye
// (examples/streaming/src/service/service.zig, chat_message and chat_end).
const (
	echoPrefix    = "echo: "
	goodbyePrefix = "bye after "
)

// The protobuf encoding of ChatMessage (examples/streaming/proto/streaming/v1/streaming.proto):
// field 1, text, is a string. The protobuf encoding guide, "Message Structure": a tag is the
// field number shifted left by 3, joined with the wire type.
const (
	textField   = 1
	wireVarint  = 0
	wireFixed64 = 1
	wireLen     = 2
	wireFixed32 = 5
	tagShift    = 3
	wireBits    = 0x7
	fixed64Len  = 8
	fixed32Len  = 4
)

// The protobuf encoding guide, "Base 128 Varints": seven bits an octet, low group first, with
// the high bit set on each octet but the last. A 64-bit value takes ten octets at most.
const (
	varintMore   = 0x80
	varintBits   = 0x7f
	varintShift  = 7
	varintLenMax = 10
)

func varintLen(value uint64) int {
	length := 1
	// Bounded: a 64-bit value takes ten groups at most.
	for range varintLenMax {
		if value < varintMore {
			return length
		}
		value >>= varintShift
		length++
	}
	return length
}

func appendVarint(out []byte, value uint64) []byte {
	// Bounded: a 64-bit value takes ten groups at most.
	for range varintLenMax {
		if value < varintMore {
			break
		}
		out = append(out, byte(value)|varintMore)
		value >>= varintShift
	}
	return append(out, byte(value))
}

// Reads a varint at the start of `data`, and returns it with its length in octets.
func readVarint(data []byte) (uint64, int, error) {
	value := uint64(0)
	for index := range min(len(data), varintLenMax) {
		value |= uint64(data[index]&varintBits) << (varintShift * index)
		if data[index]&varintMore == 0 {
			return value, index + 1, nil
		}
	}
	return 0, 0, errors.New("a varint that does not end")
}

// The B message of a ChatMessage that holds `text`: the marker, then the message.
func bodyMessage(text []byte) []byte {
	out := []byte{markerBody}
	out = appendVarint(out, textField<<tagShift|wireLen)
	out = appendVarint(out, uint64(len(text)))
	return append(out, text...)
}

// The text of an encoded ChatMessage. The protobuf encoding guide: a parser skips a field that
// it does not know, and when a field of one value appears more than once, the last one wins.
func chatText(encoded []byte) ([]byte, error) {
	var text []byte
	// Bounded: each field takes one octet at least.
	for range len(encoded) {
		if len(encoded) == 0 {
			break
		}
		tag, length, err := readVarint(encoded)
		if err != nil {
			return nil, err
		}
		if tag>>tagShift == 0 {
			return nil, errors.New("a field with the number 0")
		}
		value, rest, err := fieldValue(tag&wireBits, encoded[length:])
		if err != nil {
			return nil, err
		}
		if tag == textField<<tagShift|wireLen {
			text = value
		}
		encoded = rest
	}
	return text, nil
}

// The value of a field of the wire type `wire` at the start of `data`, and the octets after it.
func fieldValue(wire uint64, data []byte) ([]byte, []byte, error) {
	length := 0
	switch wire {
	case wireVarint:
		_, read, err := readVarint(data)
		if err != nil {
			return nil, nil, err
		}
		length = read
	case wireFixed64:
		length = fixed64Len
	case wireFixed32:
		length = fixed32Len
	case wireLen:
		size, read, err := readVarint(data)
		if err != nil || size > uint64(len(data)-read) {
			return nil, nil, errors.New("a field longer than its message")
		}
		data = data[read:]
		length = int(size)
	default:
		// The protobuf encoding guide: wire types 3 and 4 are groups, which proto3 has not, and
		// 6 and 7 are no wire type.
		return nil, nil, fmt.Errorf("a field of the wire type %d", wire)
	}
	if length > len(data) {
		return nil, nil, errors.New("a field longer than its message")
	}
	return data[:length], data[length:], nil
}

// The EndStreamResponse of an S message: an optional "error" object and an optional "metadata"
// object (Connect protocol, "Streaming-Response" and "Error End-Stream").
type endStream struct {
	Error *struct {
		Code    string `json:"code"`
		Message string `json:"message"`
	} `json:"error"`
	Metadata map[string][]string `json:"metadata"`
}

// Reads the payload of an S message. An error in it fails the call.
func readEnd(payload []byte) (endStream, error) {
	var end endStream
	if err := json.Unmarshal(payload, &end); err != nil {
		return end, fmt.Errorf("an S message that is no EndStreamResponse: %w", err)
	}
	if end.Error != nil {
		return end, fmt.Errorf("an S message with the error %s: %q", end.Error.Code, end.Error.Message)
	}
	return end, nil
}

// The text of the server's goodbye after `turns` messages.
func goodbyeOf(turns int64) string {
	return goodbyePrefix + strconv.FormatInt(turns, 10)
}

// The octets of a ChatMessage that holds a text of `size` octets.
func chatLen(size int) int {
	return varintLen(textField<<tagShift|wireLen) + varintLen(uint64(size)) + size
}

// The octets of the B message of an echo of a text of `size` octets.
func echoPayloadLen(size int) int {
	return markerLen + chatLen(len(echoPrefix)+size)
}

// The longest text whose message and echo each fit `messageBytes`. The server writes each
// reply into `messageBytes` octets (route.zig, reply_bytes), so a longer echo fails the call.
func sizeMax() int {
	// Bounded: the loop counts down from the longest message.
	for size := messageBytes; size > 0; size-- {
		if chatLen(len(echoPrefix)+size) <= messageBytes && chatLen(size) <= messageBytes {
			return size
		}
	}
	return 0
}
