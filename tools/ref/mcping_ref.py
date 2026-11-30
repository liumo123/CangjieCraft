#!/usr/bin/env python3
"""mcproto 的 Python 参照实现（差分测试用）。

逐行对应 mcproto/src/status.cj 与 codec.cj 的逻辑。存在的意义：
仓颉运行时在部分机器上不可用时，用它证明「协议算法本身是对的」，
等运行时恢复后，把同样参数喂给 mcping.exe，两边输出必须一致。

用法:
    python tools/ref/mcping_ref.py <host> [port] [--protocol N]
"""

from __future__ import annotations

import socket
import sys
import time

MAX_VARINT_BYTES = 5


class ProtocolError(Exception):
    pass


def write_varint(value: int) -> bytes:
    value &= 0xFFFFFFFF
    out = bytearray()
    while True:
        b = value & 0x7F
        value >>= 7
        if value == 0:
            out.append(b)
            return bytes(out)
        out.append(b | 0x80)


def write_string(s: str) -> bytes:
    raw = s.encode("utf-8")
    if len(raw) > 32767 * 4:
        raise ProtocolError(f"string too long: {len(raw)} bytes")
    return write_varint(len(raw)) + raw


def write_ushort(v: int) -> bytes:
    return bytes([(v >> 8) & 0xFF, v & 0xFF])


def frame(body: bytes) -> bytes:
    return write_varint(len(body)) + body


def read_varint_stream(sock: socket.socket) -> int:
    value = 0
    shift = 0
    for _ in range(MAX_VARINT_BYTES):
        b = sock.recv(1)
        if not b:
            raise ProtocolError("connection closed while reading frame length")
        byte = b[0]
        value |= (byte & 0x7F) << shift
        if not byte & 0x80:
            return value - (1 << 32) if value >= 0x80000000 else value
        shift += 7
    raise ProtocolError(f"frame length varint exceeds {MAX_VARINT_BYTES} bytes")


def read_exactly(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ProtocolError(f"connection closed at {len(buf)}/{n} bytes")
        buf.extend(chunk)
    return bytes(buf)


class Cursor:
    def __init__(self, data: bytes) -> None:
        self.data = data
        self.pos = 0

    def read_varint(self) -> int:
        value = 0
        shift = 0
        for _ in range(MAX_VARINT_BYTES):
            if self.pos >= len(self.data):
                raise ProtocolError(f"unexpected end of packet at offset {self.pos}")
            byte = self.data[self.pos]
            self.pos += 1
            value |= (byte & 0x7F) << shift
            if not byte & 0x80:
                return value - (1 << 32) if value >= 0x80000000 else value
            shift += 7
        raise ProtocolError(f"varint too big (more than {MAX_VARINT_BYTES} bytes)")

    def read_string(self) -> str:
        n = self.read_varint()
        if n < 0 or n > len(self.data) - self.pos:
            raise ProtocolError(f"read {n} bytes but only {len(self.data) - self.pos} available")
        s = self.data[self.pos:self.pos + n].decode("utf-8", "replace")
        self.pos += n
        return s


def server_list_ping(host: str, port: int = 25565, protocol_version: int = 0):
    if not 1 <= port <= 65535:
        raise ProtocolError(f"port out of range: {port}")
    sock = socket.create_connection((host, port), timeout=10)
    try:
        handshake = (
            write_varint(0x00)
            + write_varint(protocol_version)
            + write_string(host)
            + write_ushort(port)
            + write_varint(1)
        )
        sock.sendall(frame(handshake))

        t0 = time.perf_counter()
        sock.sendall(frame(write_varint(0x00)))

        frame_len = read_varint_stream(sock)
        if frame_len <= 0 or frame_len > 32767 * 4:
            raise ProtocolError(f"suspicious status frame length: {frame_len}")
        payload = read_exactly(sock, frame_len)
        latency_ms = int((time.perf_counter() - t0) * 1000)

        cur = Cursor(payload)
        packet_id = cur.read_varint()
        if packet_id != 0x00:
            raise ProtocolError(f"expected status response 0x00, got 0x{packet_id:02x}")
        return latency_ms, cur.read_string()
    finally:
        sock.close()


def main(argv: list[str]) -> int:
    host = ""
    port = 25565
    proto = 0
    i = 0
    while i < len(argv):
        a = argv[i]
        if a in ("--protocol", "-P"):
            i += 1
            if i >= len(argv):
                print("--protocol 需要一个数字参数", file=sys.stderr)
                return 2
            proto = int(argv[i])
        elif a.startswith("-"):
            print(f"未知参数: {a}", file=sys.stderr)
            return 2
        elif host == "":
            host = a
        else:
            port = int(a)
        i += 1

    if host == "":
        print("用法: mcping_ref.py <host> [port] [--protocol N]", file=sys.stderr)
        return 2

    print(f"-> {host}:{port} (protocol={proto})")
    try:
        latency_ms, payload = server_list_ping(host, port, proto)
    except ProtocolError as exc:
        print(f"[协议错误] {exc}", file=sys.stderr)
        return 1
    except OSError as exc:
        print(f"[连接失败] {exc}", file=sys.stderr)
        return 1

    print(f"<- {latency_ms} ms")
    print(payload)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
