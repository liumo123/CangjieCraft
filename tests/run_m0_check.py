#!/usr/bin/env python3
"""M0 自检：VarInt 编码表 + Status 链路端到端。

跑法:
    python tests/run_m0_check.py

为什么用 Python 跑：本机仓颉运行时启动即崩（见 docs/02-工具链现状与修复.md），
仓颉侧只能做到「编译通过」。这里的用例是 codec.cj / status.cj 的逐行等价实现，
用来锁住协议语义；仓颉运行时恢复后，mcping.exe 必须给出同样的结果。
"""

from __future__ import annotations

import socket
import sys
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools" / "ref"))
sys.path.insert(0, str(ROOT / "tests"))

import mcping_ref  # noqa: E402
import mock_server  # noqa: E402

# Java 版协议文档给出的标准编码表
VARINT_CASES = [
    (0, "00"),
    (1, "01"),
    (2, "02"),
    (127, "7f"),
    (128, "8001"),
    (255, "ff01"),
    (300, "ac02"),
    (2097151, "ffff7f"),
    (2147483647, "ffffffff07"),
    (-1, "ffffffff0f"),
    (-2147483648, "8080808008"),
]


def check_varint() -> list[str]:
    fails = []
    for value, expect_hex in VARINT_CASES:
        got = mcping_ref.write_varint(value).hex()
        if got != expect_hex:
            fails.append(f"write_varint({value}) = {got}, expect {expect_hex}")

        cur = mcping_ref.Cursor(mcping_ref.write_varint(value))
        back = cur.read_varint()
        if back != value:
            fails.append(f"roundtrip({value}) -> {back}")

    # 越界保护：6 字节的畸形 varint 必须报错而不是死循环
    cur = mcping_ref.Cursor(bytes([0x80] * 6))
    try:
        cur.read_varint()
        fails.append("6-byte varint 未报错")
    except mcping_ref.ProtocolError:
        pass
    return fails


def start_mock(port: int):
    """在主线程完成 bind/listen，把已就绪的监听套接字交给后台线程 accept。

    不要用「先连一次探测是否就绪」的做法：listen(1) 的桩会被探测连接占掉。
    """
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", port))
    srv.listen(1)

    def serve() -> None:
        try:
            conn, _ = srv.accept()
            with conn:
                conn.settimeout(5)
                mock_server.handle(conn, "test")
        finally:
            srv.close()

    t = threading.Thread(target=serve, daemon=True)
    t.start()
    return t


def check_status() -> list[str]:
    fails = []
    port = 25566
    t = start_mock(port)

    try:
        latency, payload = mcping_ref.server_list_ping("127.0.0.1", port)
    except Exception as exc:  # noqa: BLE001
        return [f"status 链路失败: {type(exc).__name__}: {exc}"]
    finally:
        t.join(timeout=3)

    for key in ('"version"', '"players"', '"description"'):
        if key not in payload:
            fails.append(f"status JSON 缺少 {key}")
    if latency < 0:
        fails.append(f"延迟为负: {latency}")
    print(f"    status payload: {payload[:120]}")
    print(f"    latency: {latency} ms")
    return fails


def main() -> int:
    print("[1/2] VarInt 编码表")
    fails = check_varint()
    print(f"    {len(VARINT_CASES)} 组用例, 失败 {len(fails)}")

    print("[2/2] Status 端到端（mock 服务端）")
    fails += check_status()

    if fails:
        print("\nFAILED:")
        for f in fails:
            print(f"  - {f}")
        return 1
    print("\nALL PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
