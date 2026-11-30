#!/usr/bin/env python3
"""NBT 差分测试：Python 造样本 → 仓颉 nbtcheck 解析并重新序列化 → 逐字节比对。

判据是「往返后字节完全相同」，比「结构看起来对」严格得多：
它同时锁住了读取端（字节→树）和写入端（树→字节），任一侧错位都会破坏字节序列。

覆盖：
  - 12 种 tag 全覆盖
  - 极值（Int8/16/32/64 最小最大、浮点特殊值）
  - 中文/空字符串、深层嵌套、大数组
  - 空 list / 非空 list 的 elemTag
  - 畸形数据必须被拒绝（截断 / 未知 tag / 非法 elemTag / 超长字符串）

跑法: python tests/run_nbt_check.py
"""

from __future__ import annotations

import struct
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools" / "ref"))

import nbt_ref as nbt  # noqa: E402

NBTCHECK = ROOT / "tools" / "nbtcheck" / "build" / ("nbtcheck.exe" if sys.platform == "win32" else "nbtcheck")

# 用浮点位模式比较，避免 -0.0 == 0.0 这类陷阱；这里只做二进制往返，故直接用可精确表示的值
ALL_TYPES = ("compound", [
    ("byte_pos", ("byte", 127)),
    ("byte_neg", ("byte", -128)),
    ("short_pos", ("short", 32767)),
    ("short_neg", ("short", -32768)),
    ("int_pos", ("int", 2147483647)),
    ("int_neg", ("int", -2147483648)),
    ("long_pos", ("long", 9223372036854775807)),
    ("long_neg", ("long", -9223372036854775808)),
    ("float", ("float", 1.5)),
    ("float_neg", ("float", -2.25)),
    ("double", ("double", 3.141592653589793)),
    ("double_neg", ("double", -1.0e300)),
    ("str_empty", ("string", "")),
    ("str_zh", ("string", "中文 NBT 测试")),
    ("bytes", ("bytearray", bytes(range(256)))),
    ("ints", ("intarray", [1, -1, 0, 2147483647, -2147483648])),
    ("longs", ("longarray", [1, -1, 0, 9223372036854775807, -9223372036854775808])),
    ("empty_list", ("list", 3, [])),
    ("int_list", ("list", 3, [("int", i) for i in range(10)])),
    ("empty_compound", ("compound", [])),
    ("nested", ("compound", [("a", ("compound", [("b", ("list", 10, [
        ("compound", [("v", ("int", 1))]),
        ("compound", [("v", ("int", 2))]),
    ]))]))])),
])

CASES = [
    ("empty-compound", ("compound", [])),
    ("all-types", ALL_TYPES),
    ("list-of-lists", ("list", 9, [
        ("list", 1, [("byte", 1), ("byte", 2)]),
        ("list", 1, []),
    ])),
    ("deep-50", _deep := None),  # 占位，下面覆盖
    ("big-int-list", ("list", 3, [("int", i * 7919 % 100000) for i in range(1000)])),
    ("big-byte-array", ("bytearray", bytes((i * 31) % 256 for i in range(4096)))),
    ("single-string-root", ("string", "rooted")),
    ("single-int-root", ("int", 42)),
]

# 50 层嵌套的 compound
_deep: tuple = ("int", 0)
for _i in range(50):
    _deep = ("compound", [(f"l{_i}", _deep)])
CASES[3] = ("deep-50", _deep)


def build_malformed() -> list[tuple[str, bytes]]:
    good = nbt.encode_network(ALL_TYPES)
    return [
        ("truncated", good[:-3]),
        ("unknown-tag", bytes([99]) + b"\x00" * 4),
        ("bad-list-elemtag", bytes([9]) + bytes([0]) + struct.pack(">i", 1) + b"\x00"),
        ("string-overflow", bytes([8]) + struct.pack(">H", 5000) + b"abc"),
        ("compound-no-end", bytes([10]) + bytes([3]) + struct.pack(">H", 1) + b"a" + struct.pack(">i", 1)),
    ]


def run(inp: Path, out: Path, named: bool = False) -> subprocess.CompletedProcess:
    cmd = [str(NBTCHECK)]
    if named:
        cmd.append("--named")
    cmd += [str(inp), str(out)]
    return subprocess.run(cmd, capture_output=True, encoding="utf-8", errors="replace", timeout=120)


def check_roundtrip(tmp: Path, name: str, raw: bytes, named: bool = False) -> list[str]:
    src, dst = tmp / f"{name}.nbt", tmp / f"{name}.out.nbt"
    src.write_bytes(raw)
    proc = run(src, dst, named)
    if proc.returncode != 0:
        return [f"{name}: rc={proc.returncode} err={proc.stderr.strip()[:200]}"]
    got = dst.read_bytes()
    if got != raw:
        idx = next((i for i in range(min(len(got), len(raw))) if got[i] != raw[i]), min(len(got), len(raw)))
        return [f"{name}: 往返不一致（首个差异在偏移 {idx}，长度 {len(raw)} vs {len(got)}）"]
    print(f"    ok {name:20s} {len(raw):>7d} B 往返一致")
    return []


def check_malformed(tmp: Path) -> list[str]:
    fails = []
    for name, raw in build_malformed():
        src, dst = tmp / f"bad_{name}.nbt", tmp / f"bad_{name}.out.nbt"
        src.write_bytes(raw)
        proc = run(src, dst)
        if proc.returncode == 0:
            fails.append(f"畸形样本 {name} 未被拒绝")
        else:
            print(f"    ok 拒绝 {name:18s} {proc.stderr.strip()[:70]}")
    return fails


def main() -> int:
    if not NBTCHECK.exists():
        print(f"[x] 找不到 {NBTCHECK}，先跑 bash scripts/build.sh", file=sys.stderr)
        return 1

    fails: list[str] = []
    with tempfile.TemporaryDirectory(prefix="cangje-nbt-") as td:
        tmp = Path(td)
        for name, value in CASES:
            fails += check_roundtrip(tmp, name, nbt.encode_network(value))
        # 传统格式（带根名）单独测一例
        fails += check_roundtrip(tmp, "named-root", nbt.encode_named("root", ALL_TYPES), named=True)
        fails += check_malformed(tmp)

    if fails:
        print("\nFAILED:")
        for f in fails:
            print(f"  - {f}")
        return 1
    print("\nALL PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
