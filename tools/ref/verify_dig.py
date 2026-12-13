"""连上自建服务端，挖一格方块，看服务端认不认。

验三件事：
  1. block_dig 有没有被回 ack，且 sequence 原样返回
  2. 有没有回 block_change，那格变成空气
  3. 世界真改了（服务端日志会记一行「挖掉」）

用法：python tools/ref/verify_dig.py <host> <port>
"""

import socket
import struct
import sys

sys.path.insert(0, "tools/ref")
from verify_config import Cur, Reader, frame, write_string, write_varint  # noqa: E402

ID_PLAY_LOGIN = 0x2B
ID_PLAY_BLOCK_CHANGE = 0x09
ID_PLAY_ACK_DIGGING = 0x05
ID_PLAY_BLOCK_DIG = 0x24


def pack_position(x, y, z):
    return ((x & 0x3FFFFFF) << 38) | ((z & 0x3FFFFFF) << 12) | (y & 0xFFF)


def sext(v, bits):
    """取低 bits 位并按二进制补码还原成有符号数。Python 的 int 不会自己符号扩展。"""
    m = 1 << (bits - 1)
    return (v & ((1 << bits) - 1) ^ m) - m


def unpack_position(v):
    return sext(v >> 38, 26), sext(v, 12), sext(v >> 12, 26)


def login(sock, host, port, name):
    """握手 → 登录 → 配置 → Play，返回 Reader 停在 Join Game 之后。"""
    r = Reader(sock)
    hello = write_varint(767) + write_string(host) + struct.pack(">H", port) + write_varint(2)
    sock.sendall(frame(0x00, hello, -1))
    sock.sendall(frame(0x00, write_string(name) + bytes(16), -1))
    step = "login"
    while True:
        pid, body, _, _ = r.packet()
        if step == "login":
            if pid == 0x03:
                r.threshold = Cur(body).varint()
            elif pid == 0x02:
                sock.sendall(frame(0x03, b"", r.threshold))
                step = "config"
        elif step == "config":
            if pid == 0x0E:
                sock.sendall(frame(0x00, write_string("zh_cn") + bytes([8, 0, 1, 0x7F, 1, 0x0F, 0, 0]), r.threshold))
                sock.sendall(frame(0x02, write_string("minecraft:brand") + write_string("dig"), r.threshold))
                sock.sendall(frame(0x07, write_varint(0), r.threshold))
            elif pid == 0x03:
                sock.sendall(frame(0x03, b"", r.threshold))
                step = "play"
        else:
            if pid == ID_PLAY_LOGIN:
                return r


def skip_nbt_payload(d, i, t):
    if t == 1: return i + 1
    if t == 2: return i + 2
    if t == 3: return i + 4
    if t == 4: return i + 8
    if t == 5: return i + 4
    if t == 6: return i + 8
    if t == 7:
        n = struct.unpack(">i", d[i:i + 4])[0]
        return i + 4 + n
    if t == 8:
        n = struct.unpack(">H", d[i:i + 2])[0]
        return i + 2 + n
    if t in (9, 10):
        if t == 9:
            et = d[i]
            n = struct.unpack(">i", d[i + 1:i + 5])[0]
            i += 5
            for _ in range(n):
                i = skip_nbt_payload(d, i, et)
            return i
        while d[i] != 0:
            tt = d[i]
            i += 1
            n = struct.unpack(">H", d[i:i + 2])[0]
            i += 2 + n
            i = skip_nbt_payload(d, i, tt)
        return i + 1
    if t == 11:
        n = struct.unpack(">i", d[i:i + 4])[0]
        return i + 4 + n * 4
    if t == 12:
        n = struct.unpack(">i", d[i:i + 4])[0]
        return i + 4 + n * 8
    raise ValueError(f"未知 NBT tag {t}")


def read_varint(d, i):
    v = 0
    s = 0
    while True:
        b = d[i]
        i += 1
        v |= (b & 0x7F) << s
        if not b & 0x80:
            return v, i
        s += 7


def block_state_at(body, cx, cz, bx, by, bz):
    """从 map_chunk 包体里取某格方块的调色板值。只支持 y 落在第一个 section 里的情况。"""
    x = struct.unpack(">i", body[0:4])[0]
    z = struct.unpack(">i", body[4:8])[0]
    assert (x, z) == (cx, cz), f"区块坐标 {x},{z} 不是 {cx},{cz}"
    i = 8
    if body[i] != 10:
        raise ValueError(f"高度图不是 compound：{body[i]}")
    i = skip_nbt_payload(body, i + 1, 10)

    size, i = read_varint(body, i)
    start = i
    # section 0
    non_air = struct.unpack(">h", body[i:i + 2])[0]
    bits = body[i + 2]
    i += 3
    if bits == 0:
        value, i = read_varint(body, i)
        _, i = read_varint(body, i)
        state = value
    else:
        if bits <= 8:
            n, i = read_varint(body, i)
            palette = []
            for _ in range(n):
                v, i = read_varint(body, i)
                palette.append(v)
        else:
            palette = None
        n, i = read_varint(body, i)
        longs = [struct.unpack(">q", body[i + k * 8:i + k * 8 + 8])[0] for k in range(n)]
        ly = by + 64 - 0
        idx = (ly * 16 + bz) * 16 + bx
        per = 64 // bits
        word = longs[idx // per] & 0xFFFFFFFFFFFFFFFF
        raw = (word >> ((idx % per) * bits)) & ((1 << bits) - 1)
        if palette is None:
            state = raw
        else:
            state = palette[raw]
    return state, non_air, bits, size, start


def dig(sock, r, x, y, z, status, seq):
    body = write_varint(status) + struct.pack(">q", pack_position(x, y, z)) + bytes([1]) + write_varint(seq)
    sock.sendall(frame(ID_PLAY_BLOCK_DIG, body, r.threshold))


def main():
    host = sys.argv[1] if len(sys.argv) > 1 else "127.0.0.1"
    port = int(sys.argv[2]) if len(sys.argv) > 2 else 25566

    s = socket.create_connection((host, port), timeout=15)
    r = login(s, host, port, "DigTest")
    print("进入 Play")

    # 服务端在 Join Game 之后还要发 81 个区块。这期间它不读包，
    # 所以必须先等批次结束（chunk_batch_finished），否则 block_dig 只是躺在缓冲里。
    drained = 0
    chunk00 = None
    while True:
        pid, body, _, _ = r.packet()
        drained += 1
        if pid == 0x27 and struct.unpack(">i", body[0:4])[0] == 0 and struct.unpack(">i", body[4:8])[0] == 0:
            chunk00 = body
        if pid == 0x0C:
            break
        if drained > 400:
            raise RuntimeError("等不到区块批次结束")
    print(f"区块批次结束（前面收了 {drained} 个包）")

    # 世界是跨连接留着的，上次挖的坑还在。所以先读区块，挑一格还是草的位置来挖，
    # 这样同一台服务端可以连跑多次，不会第二次就挖到空气。
    target = None
    witness = (0, -60, 0)
    holes = 0
    if chunk00 is not None:
        grass = []
        for z in range(16):
            for x in range(16):
                state, _, _, _, _ = block_state_at(chunk00, 0, 0, x, -60, z)
                if state == 0:
                    holes += 1
                else:
                    grass.append((x, -60, z))
        if grass:
            target = grass[0]
            if len(grass) > 1:
                witness = grass[len(grass) // 2]
    if target is None:
        target = (0, -60, 0)
    if witness == target:
        witness = (target[0] + 1 if target[0] < 15 else target[0] - 1, -60, target[2])
    print(f"目标格 {target}，对照格 {witness}，挖之前已有 {holes} 个洞")

    dig(s, r, *target, status=0, seq=6)
    dig(s, r, *target, status=2, seq=7)
    print("已发送 block_dig status=0/2，sequence 6/7")

    s.settimeout(5)
    acks = []
    change = None
    drop_eid = None
    drop_item = None
    for _ in range(200):
        pid, body, _, _ = r.packet()
        if pid == ID_PLAY_ACK_DIGGING:
            acks.append(Cur(body).varint())
        elif pid == ID_PLAY_BLOCK_CHANGE:
            raw = body
            pos = unpack_position(struct.unpack(">q", raw[:8])[0])
            state = Cur(raw[8:]).varint()
            change = (pos, state)
        elif pid == 0x01:  # spawn_entity
            c = Cur(body)
            eid = c.varint()
            raw = c.rest()
            etype, _ = read_varint(raw, 16)
            if etype == 58:
                drop_eid = eid
        elif pid == 0x58 and drop_eid is not None:  # entity_metadata
            c = Cur(body)
            eid = c.varint()
            rest = c.rest()
            if eid == drop_eid and rest[0] == 8 and rest[1] == 7:
                count, i = read_varint(rest, 2)
                item, _ = read_varint(rest, i)
                drop_item = (count, item)
        if len(acks) >= 2 and change is not None and drop_item is not None:
            break

    ok = True
    if acks != [6, 7]:
        print(f"FAIL ack 序列 期望 [6, 7]，实际 {acks}")
        ok = False
    else:
        print(f"ack 序列 {acks}")

    if change is None:
        print("FAIL 没有收到 block_change")
        ok = False
    elif change[0] != target:
        print(f"FAIL block_change 位置 {change[0]} 不是 {target}")
        ok = False
    elif change[1] != 0:
        print(f"FAIL block_change 状态 {change[1]} 不是空气")
        ok = False
    else:
        print(f"block_change 位置 {change[0]} 状态 空气")

    # 掉落物：挖草方块应该掉泥土（物品 id 28），不是草方块本身
    if drop_eid is None:
        print("FAIL 没有生成掉落物实体")
        ok = False
    elif drop_item is None:
        print(f"FAIL 掉落物实体 {drop_eid} 没有带上物品数据")
        ok = False
    elif drop_item != (1, 28):
        print(f"FAIL 掉落物是 {drop_item}，期望 (1, 28) 即一个泥土")
        ok = False
    else:
        print(f"掉落物实体 {drop_eid}，一个泥土（物品 id 28）")

    # 站进坑里，看能不能捡起来
    move = struct.pack(">ddd", target[0] + 0.5, -60.0, target[2] + 0.5) + bytes([0])
    got_collect = None
    got_slot = None
    for _ in range(40):
        s.sendall(frame(0x1A, move, r.threshold))
        try:
            s.settimeout(0.4)
            pid, body, _, _ = r.packet()
        except (socket.timeout, TimeoutError):
            continue
        if pid == 0x6F:  # collect
            c = Cur(body)
            got_collect = (c.varint(), c.varint(), c.varint())
        elif pid == 0x15:  # set_slot
            raw = body
            state_id = Cur(raw[1:])
            sid = state_id.varint()
            rest = state_id.rest()
            slot = struct.unpack(">h", rest[:2])[0]
            cnt, i = read_varint(rest, 2)
            item, _ = read_varint(rest, i)
            got_slot = (slot, cnt, item)
        if got_collect is not None and got_slot is not None:
            break
    s.settimeout(15)
    s.close()

    if got_collect is None:
        print("FAIL 站到物品上没有被收走")
        ok = False
    elif got_collect[0] != drop_eid:
        print(f"FAIL collect 收的实体是 {got_collect[0]}，不是 {drop_eid}")
        ok = False
    else:
        print(f"collect 收走实体 {got_collect[0]}，数量 {got_collect[2]}")

    if got_slot is None:
        print("FAIL 没有收到背包更新")
        ok = False
    elif got_slot[2] != 28:
        print(f"FAIL 进背包的物品是 {got_slot[2]}，期望 28")
        ok = False
    else:
        print(f"背包更新：第 {got_slot[0]} 格，{got_slot[1]} 个物品 {got_slot[2]}")

    # 第二阶段：重新登录，读区块，确认那一格真的是空气而不是客户端幻觉。
    s2 = socket.create_connection((host, port), timeout=15)
    r2 = login(s2, host, port, "DigTest2")
    chunk00 = None
    for _ in range(200):
        pid, body, _, _ = r2.packet()
        if pid == 0x27 and struct.unpack(">i", body[0:4])[0] == 0 and struct.unpack(">i", body[4:8])[0] == 0:
            chunk00 = body
            break
    s2.close()

    if chunk00 is None:
        print("FAIL 没能取到区块 (0,0)")
        ok = False
    else:
        broken, non_air, bits, size, start = block_state_at(chunk00, 0, 0, target[0], -60, target[2])
        intact, _, _, _, _ = block_state_at(chunk00, 0, 0, witness[0], -60, witness[2])
        print(f"重新登录后：目标格状态 {broken}（0 是空气），旁边一格状态 {intact}（9 是草方块）")
        print(f"  这段 {bits} bit，非空气 {non_air} 格，数据 {size} 字节")
        if broken != 0:
            print("FAIL 目标格重登后又变回实心，改动没落盘")
            ok = False
        if intact != 9:
            print(f"FAIL 旁边一格变成了 {intact}，不该被改")
            ok = False
        # 4 层石头 + 1 层草 = 5 层 × 256 格，再减掉之前挖过的洞和这次挖的一格
        expect = 5 * 256 - holes - 1
        if non_air != expect:
            print(f"FAIL 非空气格数 {non_air}，期望 {expect}")
            ok = False

    print("RESULT ok" if ok else "RESULT fail")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
