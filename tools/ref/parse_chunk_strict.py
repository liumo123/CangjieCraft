"""
把服务端发出的 Chunk Data 按 1.21.1 的字段顺序完整解开。

目的不是"能读"，而是"刚好读完"：任何一个字段长度算错，最后都会多出或少掉字节。
"""

import struct
import sys

from verify_config import Cur, Reader, frame, write_string, write_varint

SECTION_COUNT = 24


def parse_nbt_long_arrays(d, i):
    """只处理 heightmaps 这种扁平 compound：里面全是 LongArray。"""
    assert d[i] == 10, f"heightmaps 不是 compound: {d[i]}"
    i += 1
    out = {}
    while d[i] != 0:
        t = d[i]
        i += 1
        n = struct.unpack(">H", d[i:i + 2])[0]
        i += 2
        name = d[i:i + n].decode()
        i += n
        assert t == 12, f"{name} 不是 LongArray: {t}"
        ln = struct.unpack(">i", d[i:i + 4])[0]
        i += 4
        out[name] = ln
        i += ln * 8
    i += 1  # compound 结束
    return out, i


def parse_container(d, i, count, label, is_block):
    start = i
    bits = d[i]
    i += 1
    if bits == 0:
        v = Cur(d[i:])
        val = v.varint()
        i += v.i
        ln = Cur(d[i:]).varint()
        i += Cur(d[i:]).i
        return i, f"{label} bits=0 val={val} len={ln}"
    if bits <= 8:
        c = Cur(d[i:])
        n = c.varint()
        i += c.i
        pal = []
        for _ in range(n):
            c2 = Cur(d[i:])
            pal.append(c2.varint())
            i += c2.i
        c3 = Cur(d[i:])
        ln = c3.varint()
        i += c3.i
        i += ln * 8
        need = 1 if bits == 0 else (1 << bits)
        flag = "" if len(pal) <= (1 << bits) else "  <-- 调色板超出位宽"
        return i, f"{label} bits={bits} palette={pal[:6]}{'...' if len(pal) > 6 else ''} longs={ln}{flag}"
    c = Cur(d[i:])
    ln = c.varint()
    i += c.i
    i += ln * 8
    return i, f"{label} bits={bits} 直接容器 longs={ln}"


def parse_chunk(body):
    d = body
    x, z = struct.unpack(">ii", d[:8])
    i = 8
    print(f"  chunk ({x},{z}) 包体 {len(d)} 字节")
    hms, i = parse_nbt_long_arrays(d, i)
    print(f"  heightmaps {hms}  (37 个 long 才是对的)")

    c = Cur(d[i:])
    size = c.varint()
    i += c.i
    start = i
    print(f"  段数据 {size} 字节")
    sections = []
    for s in range(SECTION_COUNT):
        p = i
        nonair = struct.unpack(">h", d[i:i + 2])[0]
        i += 2
        i, blk = parse_container(d, i, 4096, "block", True)
        i, bio = parse_container(d, i, 64, "biome", False)
        sections.append((s, nonair, i - p))
        if nonair or s == 0:
            print(f"    section {s:2d} nonAir={nonair:4d} 段长={i - p:5d}  {blk} | {bio}")
    got = i - start
    print(f"  段数据实际 {got} 字节，与声明 {size} {'一致' if got == size else '不一致 <-- 问题'}")

    # 方块实体
    c = Cur(d[i:])
    be = c.varint()
    i += c.i
    print(f"  方块实体 {be} 个")
    if be:
        raise SystemExit("  有方块实体，本脚本不解析")

    masks = []
    for name in ("skyLightMask", "blockLightMask", "emptySkyLightMask", "emptyBlockLightMask"):
        c = Cur(d[i:])
        n = c.varint()
        i += c.i
        words = [struct.unpack(">q", d[i + k * 8:i + k * 8 + 8])[0] for k in range(n)]
        i += n * 8
        masks.append((name, words))
        print(f"  {name} n={n} {[hex(w & 0xFFFFFFFFFFFFFFFF) for w in words]}")

    for name in ("skyLight", "blockLight"):
        c = Cur(d[i:])
        n = c.varint()
        i += c.i
        lens = []
        for _ in range(n):
            c2 = Cur(d[i:])
            ln = c2.varint()
            i += c2.i
            lens.append(ln)
            i += ln
        print(f"  {name} 数组 {n} 项，长度集合 {sorted(set(lens))}")

    print(f"  解析到 {i}，包体 {len(d)}，差 {len(d) - i}")
    if i != len(d):
        raise SystemExit("  包尾没对齐 <-- 字段长度算错")


def main():
    host = sys.argv[1] if len(sys.argv) > 1 else "127.0.0.1"
    port = int(sys.argv[2]) if len(sys.argv) > 2 else 25566

    import socket
    s = socket.create_connection((host, port), timeout=15)
    r = Reader(s)
    s.sendall(frame(0x00, write_varint(767) + write_string(host) + struct.pack(">H", port) + write_varint(2), -1))
    s.sendall(frame(0x00, write_string("ChunkStrict") + bytes(16), -1))

    step = "login"
    chunk_seen = 0
    while True:
        pid, body, _, _ = r.packet()
        if step == "login":
            if pid == 0x03:
                r.threshold = Cur(body).varint()
            elif pid == 0x02:
                s.sendall(frame(0x03, b"", r.threshold))
                step = "config"
        elif step == "config":
            if pid == 0x0e:
                s.sendall(frame(0x00, write_string("zh_cn") + bytes([8, 0, 1, 0x7f, 1, 0x0f, 0, 0]), r.threshold))
                s.sendall(frame(0x02, write_string("minecraft:brand") + write_string("vanilla"), r.threshold))
                s.sendall(frame(0x07, write_varint(0), r.threshold))
            elif pid == 0x03:
                s.sendall(frame(0x03, b"", r.threshold))
                step = "play"
        else:
            if pid == 0x27:
                chunk_seen += 1
                print(f"=== 第 {chunk_seen} 个区块 ===")
                parse_chunk(body)
                if chunk_seen >= 1:
                    break


if __name__ == "__main__":
    main()
