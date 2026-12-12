#!/usr/bin/env python3
"""调色板容器 / 区块 section 差分测试。

Python 造 fixture（字节流） → 仓颉 chunkcheck 解析 → 字段级比对。

判据不是「能解析」，而是：
  - bitsPerEntry / 调色板内容 / 解包后 4096 格的哈希 逐项一致
  - rest=0（报文被精确消费完，没有多读少读）

位打包最容易错的地方是「值跨 long 时怎么处理」。这里 Python 侧用两种独立打包器
（按 long 置位 / 逐 bit 累加）互相校验，任一索引算错，字节流就对不上。

跑法: python tests/run_chunk_check.py
"""

from __future__ import annotations

import random
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools" / "ref"))

import chunk_ref as cr  # noqa: E402

CHUNKCHECK = ROOT / "tools" / "chunkcheck" / "build" / (
    "chunkcheck.exe" if sys.platform == "win32" else "chunkcheck"
)


def container(bits: int, values: list[int], palette: list[int] | None) -> dict:
    """返回 (model, bytes)。model 供 Python 侧独立算期望值。"""
    return {
        "bits": bits,
        "palette": palette if palette is not None else [],
        "values": values,
        "direct": bits > 8 or (bits > 3 and palette is None),
        "raw": cr.build_container(bits, values, palette, len(values)),
    }


def pal_str(p: list[int]) -> str:
    if not p:
        return "-"
    s = "[" + ",".join(str(x) for x in p[:32])
    if len(p) > 32:
        s += ",..."
    return s + "]"


def run(fixture: Path) -> tuple[int, dict[str, str], str]:
    proc = subprocess.run([str(CHUNKCHECK), str(fixture)], capture_output=True,
                          encoding="utf-8", errors="replace", timeout=120)
    fields: dict[str, str] = {}
    for line in proc.stdout.splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            fields[k.strip()] = v.strip()
    return proc.returncode, fields, (proc.stdout + proc.stderr).strip()


def check_section(tmp: Path, name: str, block: dict, biome: dict) -> list[str]:
    raw = cr.build_section(0, block["raw"], biome["raw"])
    nonair = raw[:2]
    f = tmp / f"{name}.bin"
    f.write_bytes(raw)
    rc, got, out = run(f)
    if rc != 0:
        return [f"{name}: rc={rc} {out[:200]}"]

    dig = cr.section_digest(block, biome)
    expect = {
        "nonair": str(int.from_bytes(nonair, "big", signed=True)),
        "block_bits": str(block["bits"]),
        "block_palette": pal_str(block["palette"]),
        "block_size": "4096",
        "block_fnv": str(dig["block_fnv"]),
        "block_sample": "[" + ",".join(str(x) for x in dig["block_sample"]) + "]",
        "biome_bits": str(biome["bits"]),
        "biome_palette": pal_str(biome["palette"]),
        "biome_fnv": str(dig["biome_fnv"]),
        "rest": "0",
    }
    fails = []
    for k, v in expect.items():
        if got.get(k) != v:
            fails.append(f"{name}: {k} 期望 {v} 实际 {got.get(k)}")
    if not fails:
        print(f"    ok {name:22s} bits={block['bits']:>2} fnv={got['block_fnv']}")
    return fails


def check_reject(tmp: Path, name: str, raw: bytes) -> list[str]:
    f = tmp / f"bad_{name}.bin"
    f.write_bytes(raw)
    rc, _got, out = run(f)
    # 必须是「解析失败」（rc=2 且输出 ERROR），rc=1 只是参数错，不能算样本被拒绝
    if rc != 2 or not out.startswith("ERROR"):
        return [f"畸形样本 {name} 未被正确拒绝: rc={rc} {out[:120]}"]
    print(f"    ok 拒绝 {name:22s} {out.splitlines()[0][:70]}")
    return []


def good_cases() -> list[tuple[str, dict, dict]]:
    rnd = random.Random(20261211)

    # 1. 单值容器：整段同一种方块（1.18+ 空区块的常态）
    single_block = container(0, [0] * cr.BLOCK_COUNT, [9])
    single_biome = container(0, [0] * cr.BIOME_COUNT, [1])

    # 2. 小调色板 bits=4
    p4 = [0, 1, 2]
    v4 = [rnd.choice([0, 0, 0, 1, 2]) for _ in range(cr.BLOCK_COUNT)]
    c4 = container(4, v4, p4)

    # 3. bits=8，调色板塞满到接近上限
    p8 = list(range(0, 400, 2))
    v8 = [rnd.randrange(len(p8)) for _ in range(cr.BLOCK_COUNT)]
    c8 = container(8, v8, p8)

    # 4. direct 容器 bits=15：值即注册表 ID，无调色板
    v15 = [rnd.randrange(1 << 15) for _ in range(cr.BLOCK_COUNT)]
    c15 = container(15, v15, None)

    # 5. bits=5（不是 4 的倍数，最容易暴露每 long 元素数算错）
    p5 = list(range(20))
    v5 = [rnd.randrange(20) for _ in range(cr.BLOCK_COUNT)]
    c5 = container(5, v5, p5)

    biome1 = container(1, [rnd.randrange(2) for _ in range(cr.BIOME_COUNT)], [1, 3])
    biome3 = container(3, [rnd.randrange(5) for _ in range(cr.BIOME_COUNT)], [0, 1, 2, 4, 7])
    # 生物群系 direct（bits=5 > 3 且 <= 8），只跟 64 格
    biome5 = container(5, [rnd.randrange(1 << 5) for _ in range(cr.BIOME_COUNT)], None)

    # 6. 更像真实区块的分布：绝大部分空气 + 一层石头
    air, stone, dirt = 0, 10, 11
    real = []
    for y in range(16):
        for _z in range(16):
            for _x in range(16):
                real.append(air if y > 3 else (stone if y < 3 else dirt))
    creal = container(4, [ {air: 0, stone: 1, dirt: 2}[v] for v in real], [air, stone, dirt])

    return [
        ("single-value", single_block, single_biome),
        ("palette-bits4", c4, single_biome),
        ("palette-bits8-200", c8, biome1),
        ("direct-bits15", c15, biome3),
        ("palette-bits5", c5, biome5),
        ("realistic-section", creal, biome1),
    ]


def bad_cases() -> list[tuple[str, bytes]]:
    ok_block = cr.build_container(4, [0] * cr.BLOCK_COUNT, [0], cr.BLOCK_COUNT)
    ok_biome = cr.build_container(0, [0] * cr.BIOME_COUNT, [1], cr.BIOME_COUNT)
    good = cr.build_section(0, ok_block, ok_biome)

    long_wrong = cr.build_container(4, [0] * cr.BLOCK_COUNT, [0], cr.BLOCK_COUNT, long_delta=1)
    # 调色板只有 1 项，但索引写成 5，超出调色板长度
    oob_bytes = cr.build_container(4, [5] * cr.BLOCK_COUNT, [0], cr.BLOCK_COUNT)

    # 单值容器：长度字段必须存在且为 0
    single_nonzero_len = bytes([0]) + cr.write_varint(7) + cr.write_varint(3)
    single_missing_len = bytes([0]) + cr.write_varint(7)

    return [
        ("single-value-nonzero-len", cr.build_section(0, single_nonzero_len, ok_biome)),
        ("long-count-mismatch", cr.build_section(0, long_wrong, ok_biome)),
        ("block-bits3", cr.build_section(0, bytes([3]) + b"\x00" * 8, ok_biome)),
        ("block-bits16", cr.build_section(0, bytes([16]) + b"\x00" * 8, ok_biome)),
        ("palette-index-oob", cr.build_section(0, oob_bytes, ok_biome)),
        ("truncated", good[:-9]),
        ("nonair-out-of-range", cr.build_section(5000, ok_block, ok_biome)),
        ("biome-bits9", cr.build_section(0, ok_block, bytes([9]) + b"\x00" * 8)),
        ("palette-len-zero", cr.build_section(0, bytes([4]) + cr.write_varint(0), ok_biome)),
        ("single-value-missing-len", cr.build_section(0, single_missing_len, ok_biome)),
        ("empty", b""),
    ]


def main() -> int:
    if not CHUNKCHECK.exists():
        print(f"[x] 找不到 {CHUNKCHECK}，先跑 bash scripts/build.sh", file=sys.stderr)
        return 1

    fails: list[str] = []
    with tempfile.TemporaryDirectory(prefix="cangjiecraft-chunk-") as td:
        tmp = Path(td)
        for name, block, biome in good_cases():
            fails += check_section(tmp, name, block, biome)
        for name, raw in bad_cases():
            fails += check_reject(tmp, name, raw)

    if fails:
        print("\nFAILED:")
        for f in fails:
            print(f"  - {f}")
        return 1
    print("\nALL PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
