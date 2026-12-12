"""Paletted container 参考实现（Python 侧）。

与 mcproto/src/chunk.cj 逐行等价，但**打包器刻意用两种独立写法**：
  pack_words()  按 long 直接置位（和仓颉侧思路一致）
  pack_bitwise() 逐 bit 累加再按 long 冲刷（不同代码路径）
两者产出的字节必须相同。这样测试就不只是「同一份错误逻辑对了两遍」——
如果索引/偏移算错，两种写法会给出不同的字节流，断言当场失败。
"""

from __future__ import annotations

BLOCK_MIN_PALETTE_BITS = 4
BLOCK_MAX_PALETTE_BITS = 8
BLOCK_MAX_BITS = 15
BIOME_MIN_PALETTE_BITS = 1
BIOME_MAX_PALETTE_BITS = 3
BIOME_MAX_BITS = 8

BLOCK_COUNT = 4096
BIOME_COUNT = 64


# ---------- VarInt ----------


def write_varint(value: int) -> bytes:
    v = value & 0xFFFFFFFF
    out = bytearray()
    while True:
        b = v & 0x7F
        v >>= 7
        if v == 0:
            out.append(b)
            return bytes(out)
        out.append(b | 0x80)


def read_varint(data: bytes, pos: int) -> tuple[int, int]:
    value = 0
    shift = 0
    for _ in range(5):
        b = data[pos]
        pos += 1
        value |= (b & 0x7F) << shift
        if not (b & 0x80):
            if value >= 0x80000000:
                value -= 0x100000000
            return value, pos
        shift += 7
    raise ValueError("varint too big")


# ---------- 位打包 ----------


def pack_words(values: list[int], bits: int) -> list[int]:
    """non-spanning：每个 long 放 64//bits 个值。"""
    per = 64 // bits
    n = (len(values) + per - 1) // per
    words = [0] * n
    mask = (1 << bits) - 1
    for i, v in enumerate(values):
        words[i // per] |= (v & mask) << ((i % per) * bits)
    return words


def pack_bitwise(values: list[int], bits: int) -> list[int]:
    """逐 bit 累加，累计满 64 位冲刷成一个 long。这是独立实现，不是 pack_words 的改写。"""
    per = 64 // bits
    words: list[int] = []
    acc = 0
    acc_bits = 0
    placed = 0
    for v in values:
        for k in range(bits):
            if (v >> k) & 1:
                acc |= 1 << acc_bits
            acc_bits += 1
        placed += 1
        if placed == per:
            words.append(acc)
            acc = 0
            acc_bits = 0
            placed = 0
    if placed:
        words.append(acc)
    return words


def unpack_words(words: list[int], bits: int, count: int) -> list[int]:
    per = 64 // bits
    mask = (1 << bits) - 1
    out = []
    for i in range(count):
        w = words[i // per]
        out.append((w >> ((i % per) * bits)) & mask)
    return out


def longs_to_bytes(words: list[int]) -> bytes:
    return b"".join(w.to_bytes(8, "big") for w in words)


# ---------- 容器与 section 构造 ----------


def build_container(bits: int, values: list[int], palette: list[int] | None,
                    count: int, long_delta: int = 0) -> bytes:
    """values 是解包后的「索引」（direct 容器则直接是 ID）。"""
    out = bytearray([bits])
    if bits == 0:
        # 单值容器也要写「数据数组长度 = 0」，这一字节是实测对出来的
        out += write_varint(palette[0] if palette else values[0])
        out += write_varint(0)
        return bytes(out)

    if bits <= 8 and palette is not None:
        out += write_varint(len(palette))
        for p in palette:
            out += write_varint(p)

    words = pack_words(values, bits)
    if pack_bitwise(values, bits) != words:
        raise AssertionError("pack_words 与 pack_bitwise 结果不一致，打包逻辑有问题")
    out += write_varint(len(words) + long_delta)
    out += longs_to_bytes(words + [0] * long_delta)
    return bytes(out)


def build_section(nonair: int, block: bytes, biome: bytes) -> bytes:
    return nonair.to_bytes(2, "big", signed=True) + block + biome


# ---------- 判据 ----------


def fnv_ids(ids: list[int]) -> int:
    h = 2166136261
    for v in ids:
        h = (h ^ (v & 0xFF)) & 0xFFFFFFFF
        h = (h * 16777619) & 0xFFFFFFFF
        h = (h ^ ((v >> 8) & 0xFF)) & 0xFFFFFFFF
        h = (h * 16777619) & 0xFFFFFFFF
    return h


def resolve(container: dict, i: int) -> int:
    bits = container["bits"]
    if bits == 0:
        return container["palette"][0]
    if container["direct"]:
        return container["values"][i]
    return container["palette"][container["values"][i]]


def section_digest(block: dict, biome: dict) -> dict:
    block_ids = [resolve(block, i) for i in range(BLOCK_COUNT)]
    biome_ids = [resolve(biome, i) for i in range(BIOME_COUNT)]
    return {
        "block_fnv": fnv_ids(block_ids),
        "block_sample": block_ids[:8],
        "biome_fnv": fnv_ids(biome_ids),
    }
