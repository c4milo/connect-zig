// The frames of the load (RFC 6455 §5): a client's frame, which the tool masks, and the header of
// a server's frame, which the tool reads.
package main

import (
	"encoding/binary"
	"errors"
	"fmt"
)

// RFC 6455 §5.2: the opcodes of the frames.
const (
	opcodeContinuation = 0x0
	opcodeText         = 0x1
	opcodeBinary       = 0x2
	opcodeClose        = 0x8
	opcodePing         = 0x9
	opcodePong         = 0xA
)

// RFC 6455 §5.2: the bits of a frame's first two octets, and the codes of its length.
const (
	finBit       = 0x80
	reservedBits = 0x70
	opcodeBits   = 0x0f
	maskBit      = 0x80
	lengthBits   = 0x7f
	// An opcode with this bit set is a control frame's (§5.5).
	controlBit = 0x8
	// A 7-bit length of 126 means that a 16-bit length follows, and 127 a 64-bit one.
	length16 = 126
	length64 = 127
	// The longest payload of a 7-bit length and of a 16-bit length.
	length7Max  = 125
	length16Max = 0xffff
	// The octets of a 16-bit length and of a 64-bit length.
	length16Len = 2
	length64Len = 8
	// The two octets of the shortest header.
	headerLenMin = 2
	// The masking key (§5.3).
	maskLen = 4
)

// RFC 6455 §5.5: a control frame carries 125 octets of payload at most.
const controlPayloadMax = 125

// RFC 6455 §7.4.1: the status code of a normal closure, and the code that a receiver reports for
// a Close frame with no status code (§7.1.5).
const (
	closeNormal   = 1000
	closeNoStatus = 1005
	closeCodeLen  = 2
)

// The longest message that the tool reads from the server: the server's whole response memory.
const messageLenMax = responseBytes

// Appends one client frame with FIN set, masked with `key` (RFC 6455 §5.2, §5.3).
//
// RFC 6455 §5.3 asks for a new key for each frame, so that a script in a browser cannot choose
// the octets on the wire (§10.3). The tool is no browser, and reuses the key of its connection:
// so it writes a batch of messages from octets that it prepared once, as colibri's load does.
func appendFrame(out []byte, opcode byte, payload []byte, key [maskLen]byte) []byte {
	out = append(out, finBit|opcode)
	switch {
	case len(payload) <= length7Max:
		out = append(out, maskBit|byte(len(payload)))
	case len(payload) <= length16Max:
		out = append(out, maskBit|length16)
		out = binary.BigEndian.AppendUint16(out, uint16(len(payload)))
	default:
		out = append(out, maskBit|length64)
		out = binary.BigEndian.AppendUint64(out, uint64(len(payload)))
	}
	out = append(out, key[:]...)
	for index, octet := range payload {
		out = append(out, octet^key[index%maskLen])
	}
	return out
}

// The header of a server's frame. size counts the header's octets.
type header struct {
	fin    bool
	opcode byte
	length int
	size   int
}

// Reads the header of the server's frame at the start of `data`. `whole` is false while `data`
// holds less than the header.
func readHeader(data []byte) (head header, whole bool, err error) {
	if len(data) < headerLenMin {
		return header{}, false, nil
	}
	head = header{fin: data[0]&finBit != 0, opcode: data[0] & opcodeBits, size: headerLenMin}
	// RFC 6455 §5.2: with no extension agreed, RSV1, RSV2 and RSV3 are 0.
	if data[0]&reservedBits != 0 {
		return head, false, errors.New("a frame with a reserved bit set, and no extension agreed")
	}
	// RFC 6455 §5.1: a server masks no frame.
	if data[1]&maskBit != 0 {
		return head, false, errors.New("a masked frame from the server")
	}
	code := data[1] & lengthBits
	switch code {
	case length16:
		head.size += length16Len
	case length64:
		head.size += length64Len
	}
	if len(data) < head.size {
		return head, false, nil
	}
	length := uint64(code)
	switch code {
	case length16:
		length = uint64(binary.BigEndian.Uint16(data[headerLenMin:]))
	case length64:
		length = binary.BigEndian.Uint64(data[headerLenMin:])
	}
	// RFC 6455 §5.2: the length takes the fewest octets that hold it.
	if (code == length16 && length <= length7Max) || (code == length64 && length <= length16Max) {
		return head, false, fmt.Errorf("a length of %d octets in more octets than it takes", length)
	}
	if err = checkLength(head, length); err != nil {
		return head, false, err
	}
	head.length = int(length)
	return head, true, nil
}

// Checks the payload length of a frame.
func checkLength(head header, length uint64) error {
	// RFC 6455 §5.5: a control frame is not fragmented, and carries 125 octets at most.
	if head.opcode&controlBit != 0 && (!head.fin || length > controlPayloadMax) {
		return fmt.Errorf("a control frame of opcode %#x with %d octets, FIN %v", head.opcode, length, head.fin)
	}
	// The bound also refuses a 64-bit length with its high bit set (RFC 6455 §5.2).
	if length > messageLenMax {
		return fmt.Errorf("a frame of %d octets, past the %d of the server's response memory", length, messageLenMax)
	}
	return nil
}

// The status code and the reason of a Close frame's payload (RFC 6455 §5.5.1, §7.1.5).
func closeCodeOf(payload []byte) (int, string) {
	if len(payload) < closeCodeLen {
		return closeNoStatus, ""
	}
	return int(binary.BigEndian.Uint16(payload)), string(payload[closeCodeLen:])
}

// The octets that the server writes for one message of `payload` octets. The server writes
// frames of websocket_frame_bytes at most, header included, so a longer message leaves in
// fragments (src/connect_colibri/constants.zig and websocket_tunnel.zig).
func serverWireLen(payload int) int {
	total := 0
	// Bounded: each pass takes one octet of the payload at least.
	for range payload + 1 {
		head := headerLenMin
		if payload > length7Max {
			head += length16Len
		}
		piece := min(payload, serverFrameBytes-head)
		total += head + piece
		payload -= piece
		if payload == 0 {
			return total
		}
	}
	return total
}

// websocket_frame_bytes (src/connect_colibri/constants.zig): the longest frame that the server
// writes, header included.
const serverFrameBytes = 4096
