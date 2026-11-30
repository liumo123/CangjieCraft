#!/usr/bin/env python3
"""inflate 差分测试：Python zlib 压缩 → 仓颉 zlibcheck.exe 解压 → 逐字节比对。

覆盖点：
  - 三种 deflate 块类型（stored / 固定 Huffman / 动态 Huffman）
  - 空输入、单字节、高重复、高熵、超长
  - zlib 级别 0..9
  - 损坏数据必须被 adler32 拦住

跑法: python tests/run_zlib_check.py
"""

from __future__ import annotations

import os
import random
import subprocess
import sys
import tempfile
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ZLIBCHECK = ROOT / "tools" / "zlibcheck" / "build" / ("zlibcheck.exe" if sys.platform == "win32" else "zlibcheck")


def cases() -> list[tuple[str, bytes, int, int]]:
    rng = random.Random(20261130)
    random_bytes = bytes(rng.randrange(256) for _ in range(100_000))
    text = ("仓颉语言实现的 Minecraft 协议栈。".encode("utf-8") + b"the quick brown fox jumps over the lazy dog.\n") * 2000
    return [
        ("empty", b"", 6, zlib.Z_DEFAULT_STRATEGY),
        ("one-byte", b"a", 6, zlib.Z_DEFAULT_STRATEGY),
        ("stored-level0", b"x" * 5000 + os.urandom(0), 0, zlib.Z_DEFAULT_STRATEGY),
        ("repetitive-text", text, 6, zlib.Z_DEFAULT_STRATEGY),
        ("high-entropy", random_bytes, 6, zlib.Z_DEFAULT_STRATEGY),
        ("high-entropy-level9", random_bytes[:30000], 9, zlib.Z_DEFAULT_STRATEGY),
        ("zeros-40k", b"\x00" * 40000, 9, zlib.Z_DEFAULT_STRATEGY),
        ("fixed-huffman", text[:20000], 6, zlib.Z_FIXED),
        ("fixed-huffman-small", b"abcabcabc" * 100, 6, zlib.Z_FIXED),
        ("byte-ramp", bytes(range(256)) * 200, 6, zlib.Z_DEFAULT_STRATEGY),
        ("big-text-500k", text[:500_000], 9, zlib.Z_DEFAULT_STRATEGY),
        ("filtered", bytes(rng.randrange(8) for _ in range(60000)), 6, zlib.Z_FILTERED),
    ]


def compress(data: bytes, level: int, strategy: int) -> bytes:
    co = zlib.compressobj(level, zlib.DEFLATED, 15, 8, strategy)
    return co.compress(data) + co.flush()


def run_case(tmp: Path, name: str, data: bytes, level: int, strategy: int) -> list[str]:
    fails = []
    packed = compress(data, level, strategy)
    src = tmp / f"{name}.zlib"
    dst = tmp / f"{name}.bin"
    src.write_bytes(packed)

    proc = subprocess.run(
        [str(ZLIBCHECK), str(src), str(dst)],
        capture_output=True, encoding="utf-8", errors="replace", timeout=120,
    )
    if proc.returncode != 0:
        return [f"{name}: zlibcheck rc={proc.returncode} err={proc.stderr.strip()[:200]}"]

    got = dst.read_bytes()
    if got != data:
        fails.append(f"{name}: 解压结果不一致 (期望 {len(data)} 字节, 实际 {len(got)} 字节)")
    else:
        ratio = len(packed) / max(len(data), 1)
        print(f"    ok {name:22s} {len(data):>7d} B -> {len(packed):>7d} B ({ratio:.2f})")
    return fails


def check_corrupt(tmp: Path) -> list[str]:
    """故意改坏 adler32，必须报错而不是静默返回错误数据。"""
    src = tmp / "corrupt.zlib"
    dst = tmp / "corrupt.bin"
    packed = bytearray(compress(b"integrity matters", 6, zlib.Z_DEFAULT_STRATEGY))
    packed[-1] ^= 0xFF
    src.write_bytes(bytes(packed))
    proc = subprocess.run(
        [str(ZLIBCHECK), str(src), str(dst)],
        capture_output=True, encoding="utf-8", errors="replace", timeout=60,
    )
    if proc.returncode == 0:
        return ["corrupt: 损坏数据未被拦住（应当 adler32 校验失败）"]
    print(f"    ok corrupt-adler32      被正确拒绝: {proc.stderr.strip()[:80]}")
    return []


def main() -> int:
    if not ZLIBCHECK.exists():
        print(f"[x] 找不到 {ZLIBCHECK}，先跑 bash scripts/build.sh", file=sys.stderr)
        return 1

    fails: list[str] = []
    with tempfile.TemporaryDirectory(prefix="cangje-zlib-") as td:
        tmp = Path(td)
        for name, data, level, strategy in cases():
            fails += run_case(tmp, name, data, level, strategy)
        fails += check_corrupt(tmp)

    if fails:
        print("\nFAILED:")
        for f in fails:
            print(f"  - {f}")
        return 1
    print("\nALL PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
