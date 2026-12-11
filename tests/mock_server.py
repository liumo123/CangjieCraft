#!/usr/bin/env python3
"""最小 Minecraft Java 版 Status 服务端，用于协议联调。

它只实现两条链路：Handshake -> Status Request -> Status Response。
作用是把「客户端实现是否正确」和「真实服务端是否在线/版本是否匹配」这两件事解耦：
仓颉侧改协议时，先对着它跑通，再去连真服。

用法:
    python tests/mock_server.py [--port 25566] [--once]

注意: 这是测试桩，不是可玩的服务端。
"""

from __future__ import annotations

import argparse
import json
import socket
import struct
import sys

MOTD = {
    "version": {"name": "CangjieCraft mock", "protocol": 0},
    "players": {"max": 20, "online": 1, "sample": [{"name": "mock_bot", "id": "0" * 32}]},
    "description": {"text": "CangjieCraft protocol test stub"},
}


def read_varint(sock: socket.socket) -> int:
    value = 0
    shift = 0
    for _ in range(5):
        b = sock.recv(1)
        if not b:
            raise ConnectionError("connection closed while reading varint")
        byte = b[0]
        value |= (byte & 0x7F) << shift
        if not byte & 0x80:
            # 与 Java int 对齐：最高位置位视为负数
            return value - (1 << 32) if value >= 0x80000000 else value
        shift += 7
    raise ValueError("varint too long")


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


def read_exactly(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ConnectionError(f"connection closed at {len(buf)}/{n} bytes")
        buf.extend(chunk)
    return bytes(buf)


def read_frame(sock: socket.socket) -> bytes:
    length = read_varint(sock)
    if length <= 0 or length > 1 << 20:
        raise ValueError(f"suspicious frame length {length}")
    return read_exactly(sock, length)


class Cursor:
    def __init__(self, data: bytes) -> None:
        self.data = data
        self.pos = 0

    def varint(self) -> int:
        value = 0
        shift = 0
        while True:
            byte = self.data[self.pos]
            self.pos += 1
            value |= (byte & 0x7F) << shift
            if not byte & 0x80:
                return value - (1 << 32) if value >= 0x80000000 else value
            shift += 7

    def string(self) -> str:
        n = self.varint()
        s = self.data[self.pos:self.pos + n].decode("utf-8", "replace")
        self.pos += n
        return s

    def ushort(self) -> int:
        v = struct.unpack(">H", self.data[self.pos:self.pos + 2])[0]
        self.pos += 2
        return v


def handle(conn: socket.socket, peer: str) -> str:
    handshake = Cursor(read_frame(conn))
    packet_id = handshake.varint()
    if packet_id != 0:
        raise ValueError(f"expected handshake 0x00, got 0x{packet_id:02x}")
    protocol = handshake.varint()
    host = handshake.string()
    port = handshake.ushort()
    next_state = handshake.varint()

    if next_state != 1:
        raise NotImplementedError(
            f"nextState={next_state}（登录流程未实现，M1 再做）"
        )

    req = Cursor(read_frame(conn))
    if req.varint() != 0:
        raise ValueError("expected status request 0x00")

    payload = bytearray()
    payload.extend(write_varint(0))
    body = json.dumps(MOTD, ensure_ascii=False).encode("utf-8")
    payload.extend(write_varint(len(body)))
    payload.extend(body)
    conn.sendall(write_varint(len(payload)) + bytes(payload))
    return f"handshake ok: protocol={protocol} host={host} port={port}"


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=25566)
    ap.add_argument("--once", action="store_true", help="只处理一个连接后退出")
    args = ap.parse_args()

    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", args.port))
    srv.listen(1)
    print(f"[mock] listening on 127.0.0.1:{args.port}", flush=True)

    while True:
        conn, addr = srv.accept()
        peer = f"{addr[0]}:{addr[1]}"
        with conn:
            conn.settimeout(10)
            try:
                info = handle(conn, peer)
                print(f"[mock] {peer} {info}", flush=True)
            except Exception as exc:  # noqa: BLE001 - 测试桩，只打印不抛出
                print(f"[mock] {peer} FAILED: {type(exc).__name__}: {exc}", flush=True)
                if args.once:
                    return 1
        if args.once:
            return 0


if __name__ == "__main__":
    sys.exit(main())
