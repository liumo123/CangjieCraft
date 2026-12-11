#!/usr/bin/env python3
"""MD5 / 离线 UUID 差分测试：Python hashlib 造答案，仓颉 hashcheck 交卷。

MD5 是最容易被「看起来对」骗过去的算法之一：补位长度差一位、字序当成大端、
循环移位写成普通左移，都会得到一个稳定但完全错误的摘要，而且不会崩。
所以这里不比对结构，只比对 32 位十六进制串。

覆盖：
  - RFC 1321 官方测试向量（空串、a、abc、message digest、字母表、数字串）
  - 长度环绕：55/56/57/63/64/65 字节（补位从「多加一块」切到「正好」的边界）
  - 中文、随机长文本、二进制全字节
  - 离线 UUID：UUIDv3("OfflinePlayer:" + 昵称)，含中文与空昵称

跑法: python tests/run_md5_check.py
"""

from __future__ import annotations

import hashlib
import os
import random
import subprocess
import sys
import tempfile
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

HASHCHECK = ROOT / "tools" / "hashcheck" / "build" / (
    "hashcheck.exe" if sys.platform == "win32" else "hashcheck"
)

RFC_VECTORS = [
    b"",
    b"a",
    b"abc",
    b"message digest",
    b"abcdefghijklmnopqrstuvwxyz",
    b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789",
    b"1234567890" * 8,
]


def run(args: list[str]) -> subprocess.CompletedProcess:
    return subprocess.run([str(HASHCHECK), *args], capture_output=True,
                          encoding="utf-8", errors="replace", timeout=120)


def field(out: str, key: str) -> str:
    for line in out.splitlines():
        k, _, v = line.partition("=")
        if k.strip() == key:
            return v.strip()
    return ""


def check_file(tmp: Path, name: str, raw: bytes) -> list[str]:
    f = tmp / f"{name}.bin"
    f.write_bytes(raw)
    proc = run([str(f)])
    if proc.returncode != 0:
        return [f"{name}: rc={proc.returncode} {proc.stdout.strip()[:150]}"]
    got = field(proc.stdout, "md5")
    want = hashlib.md5(raw).hexdigest()
    if got != want:
        return [f"{name}: md5 期望 {want} 实际 {got}（{len(raw)} 字节）"]
    print(f"    ok {name:22s} {len(raw):>6d} B {got}")
    return []


def offline_uuid_ref(nick: str) -> tuple[str, str]:
    """离线 UUID 的独立参照：hashlib 算 MD5，再按 UUIDv3 覆写版本位与变体位。"""
    digest = bytearray(hashlib.md5(("OfflinePlayer:" + nick).encode("utf-8")).digest())
    digest[6] = (digest[6] & 0x0F) | 0x30
    digest[8] = (digest[8] & 0x3F) | 0x80
    return str(uuid.UUID(bytes=bytes(digest))), bytes(digest).hex()


def check_uuid(tmp: Path, name: str, nick: str) -> list[str]:
    # 仓颉 1.2.1 在 Windows 上解码 argv 只接受 ASCII，非 ASCII 直接抛
    # 「Invalid unicode scalar value」，所以中文昵称走 --name-hex 传 UTF-8 字节
    if nick.isascii():
        proc = run(["--name", nick])
    else:
        proc = run(["--name-hex", nick.encode("utf-8").hex()])
    if proc.returncode != 0:
        return [f"{name}: rc={proc.returncode} {proc.stdout.strip()[:150]}"]
    got_text = field(proc.stdout, "uuid")
    got_bytes = field(proc.stdout, "uuid_bytes")
    want_text, want_bytes = offline_uuid_ref(nick)
    fails = []
    if got_text != want_text:
        fails.append(f"{name}: uuid 期望 {want_text} 实际 {got_text}")
    if got_bytes != want_bytes:
        fails.append(f"{name}: uuid_bytes 期望 {want_bytes} 实际 {got_bytes}")
    if not fails:
        print(f"    ok {name:22s} {got_text}")
    return fails


def main() -> int:
    if not HASHCHECK.exists():
        print(f"[x] 找不到 {HASHCHECK}，先跑 bash scripts/build.sh", file=sys.stderr)
        return 1

    rnd = random.Random(20261211)
    fails: list[str] = []
    with tempfile.TemporaryDirectory(prefix="cangjiecraft-md5-") as td:
        tmp = Path(td)

        for i, raw in enumerate(RFC_VECTORS):
            fails += check_file(tmp, f"rfc-{i}", raw)

        # 补位边界：55 字节时长度字段刚好塞进本块，56 字节就要多补一块
        for n in (55, 56, 57, 63, 64, 65, 127, 128, 129):
            fails += check_file(tmp, f"len-{n}", bytes((i * 37 + 11) % 256 for i in range(n)))

        fails += check_file(tmp, "all-bytes", bytes(range(256)))
        fails += check_file(tmp, "zh-utf8", "离线模式，仓颉，方块".encode("utf-8"))
        fails += check_file(tmp, "random-10k", bytes(rnd.randrange(256) for _ in range(10_000)))

        for nick in ("Bot", "UpLiu", "玩家一", "Player_01", "方块仓abc"):
            fails += check_uuid(tmp, f"uuid-{nick or 'empty'}", nick)

    if fails:
        print("\nFAILED:")
        for f in fails:
            print(f"  - {f}")
        return 1
    print("\nALL PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
