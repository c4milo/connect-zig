"""Reads notes from FollowNotes of examples/waiting over one WebSocket connection, and prints each text.

It sends the id to start after, and then sends nothing until it has read <count> notes (decision 60). It
implements the parts of RFC 6455 and of Connect's "WebSocket Streaming RPCs" that this check needs, and
shares no code with connect-zig, so it also finds a fault that connect-zig's client and server share. It
answers no Ping, so it is for calls shorter than the server's idle timeout. Usage: websocket_follow_notes.py <port> <ca file> <after id> <count>
"""

import base64
import json
import os
import socket
import ssl
import sys

TIMEOUT_S = 30
TEXT = 0x1
CLOSE = 0x8
FIN = 0x80
MASKED = 0x80
EXTENDED_LENGTH_16 = 126
EXTENDED_LENGTH_64 = 127


def connect(port, ca):
    """Opens the tunnel of FollowNotes, in JSON."""
    context = ssl.create_default_context(cafile=ca)
    context.set_alpn_protocols(["http/1.1"])
    raw = socket.create_connection(("127.0.0.1", port), timeout=TIMEOUT_S)
    stream = context.wrap_socket(raw, server_hostname="127.0.0.1")
    key = base64.b64encode(os.urandom(16)).decode()
    lines = [
        "GET /waiting.v1.BoardService/FollowNotes HTTP/1.1",
        f"Host: 127.0.0.1:{port}",
        "Connection: Upgrade",
        "Upgrade: websocket",
        f"Sec-WebSocket-Key: {key}",
        "Sec-WebSocket-Version: 13",
        "Sec-WebSocket-Protocol: connectrpc.1+json",
    ]
    stream.sendall("\r\n".join([*lines, "", ""]).encode())
    reader = stream.makefile("rb")
    status = reader.readline().decode()
    if " 101 " not in status:
        sys.exit(f"the handshake got {status.strip()}")
    while reader.readline() not in (b"\r\n", b""):
        pass
    return stream, reader


def send(stream, text):
    """Sends one text message of 125 bytes at most, in one masked frame (RFC 6455 section 5.2)."""
    payload = text.encode()
    mask = os.urandom(4)
    masked = bytes(byte ^ mask[index % 4] for index, byte in enumerate(payload))
    stream.sendall(bytes([FIN | TEXT, MASKED | len(payload)]) + mask + masked)


def read_frame(reader):
    """Reads one frame of the server, which has no mask."""
    first, length = reader.read(2)
    if length == EXTENDED_LENGTH_16:
        length = int.from_bytes(reader.read(2), "big")
    elif length == EXTENDED_LENGTH_64:
        length = int.from_bytes(reader.read(8), "big")
    return first & 0x0F, reader.read(length)


def read_notes(stream, reader, after_id, count):
    """Prints each note, and ends the stream after the last one."""
    send(stream, "M[]")
    send(stream, "B" + json.dumps({"afterId": after_id}))
    notes = 0
    while True:
        opcode, payload = read_frame(reader)
        if opcode == CLOSE:
            print(f"close {int.from_bytes(payload[:2], 'big')}", flush=True)
            return
        if opcode != TEXT:
            continue
        text = payload.decode()
        if text.startswith("B"):
            print(json.loads(text[1:])["note"]["text"], flush=True)
            notes += 1
            if notes == count:
                send(stream, "C")
        elif text.startswith("S"):
            print(text, flush=True)


if __name__ == "__main__":
    read_notes(*connect(int(sys.argv[1]), sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]))
