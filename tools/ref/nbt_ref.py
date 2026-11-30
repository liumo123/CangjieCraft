#!/usr/bin/env python3
"""NBT 参照实现（只做编码，供差分测试造样本）。

设计：值与 mcproto/src/nbt.cj 的 `Nbt` 枚举一一对应，用元组表示。
    ('byte', 5) ('short', 5) ('int', 5) ('long', 5)
    ('float', 1.5) ('double', 1.5) ('string', 'x')
    ('bytearray', b'..') ('intarray', [1,2]) ('longarray', [1,2])
    ('list', elem_tag, [值...])
    ('compound', [(名字, 值), ...])     ← 保序，这点决定了往返能否逐字节还原

编码只做「写」，解码在仓颉侧，两边独立实现才是真正的差分。
"""

from __future__ import annotations

import struct

TAG_OF = {
    "byte": 1, "short": 2, "int": 3, "long": 4,
    "float": 5, "double": 6, "bytearray": 7, "string": 8,
    "list": 9, "compound": 10, "intarray": 11, "longarray": 12,
}

FMT = {"short": ">h", "int": ">i", "long": ">q", "float": ">f", "double": ">d"}


def tag_of(v: tuple) -> int:
    return TAG_OF[v[0]]


def _str(s: str) -> bytes:
    raw = s.encode("utf-8")
    if len(raw) > 32767:
        raise ValueError("string too long")
    return struct.pack(">H", len(raw)) + raw


def payload(v: tuple) -> bytes:
    kind = v[0]
    if kind == "byte":
        return struct.pack(">b", v[1])
    if kind in FMT:
        return struct.pack(FMT[kind], v[1])
    if kind == "string":
        return _str(v[1])
    if kind == "bytearray":
        return struct.pack(">i", len(v[1])) + bytes(v[1])
    if kind == "intarray":
        return struct.pack(">i", len(v[1])) + b"".join(struct.pack(">i", x) for x in v[1])
    if kind == "longarray":
        return struct.pack(">i", len(v[1])) + b"".join(struct.pack(">q", x) for x in v[1])
    if kind == "list":
        elem_tag, items = v[1], v[2]
        return bytes([elem_tag]) + struct.pack(">i", len(items)) + b"".join(payload(i) for i in items)
    if kind == "compound":
        out = bytearray()
        for name, child in v[1]:
            out.append(tag_of(child))
            out += _str(name)
            out += payload(child)
        out.append(0)
        return bytes(out)
    raise ValueError(f"unknown kind {kind}")


def encode_network(v: tuple) -> bytes:
    """1.20.2+ Network NBT：tag 字节 + payload，无根名。"""
    return bytes([tag_of(v)]) + payload(v)


def encode_named(name: str, v: tuple) -> bytes:
    """传统 NBT：tag 字节 + 根名 + payload。"""
    return bytes([tag_of(v)]) + _str(name) + payload(v)
