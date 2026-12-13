"""连上自建服务端，把捡到的泥土放到旁边一格，看服务端认不认。

验五件事：
  1. use_item_on 有没有被回 ack，且 sequence 原样返回（和挖掘共用一套确认）
  2. 目标格是从「点中的那一面」往外算的：点草方块的上表面，方块应该出现在 y+1
  3. 收到的 block_change 是泥土（方块状态 10），不是泥土物品 id 28
  4. 手里那一格被扣掉，数量归零后整格清空
  5. 重新登录读区块，那一格还是泥土——说明世界真改了，不只是客户端幻觉

做法和 verify_dig.py 一样：只用标准库手写协议，不碰仓颉那边的任何编码假设。

用法：python tools/ref/verify_place.py <host> <port>
"""

import socket
import struct
import sys

sys.path.insert(0, "tools/ref")
from verify_config import Cur, frame, write_string, write_varint  # noqa: E402
from verify_dig import block_state_at, dig, login, read_varint, unpack_position  # noqa: E402

ID_PLAY_BLOCK_CHANGE = 0x09
ID_PLAY_ACK_DIGGING = 0x05
ID_PLAY_HELD_ITEM_SLOT = 0x2F
ID_PLAY_USE_ITEM_ON = 0x38
ID_PLAY_SET_SLOT = 0x15
ID_PLAY_COLLECT = 0x6F

# 泥土：物品 id 28，方块状态 id 10。这两个数字不是一个体系，写错不会断线，
# 只会把一格泥土放成空气之外的其他东西，所以测试里必须逐字写死来对照。
ITEM_DIRT = 28
STATE_DIRT = 10
STATE_AIR = 0


def pack_position(x, y, z):
    return ((x & 0x3FFFFFF) << 38) | ((z & 0x3FFFFFF) << 12) | (y & 0xFFF)


def drain_until_batch_end(r, limit=400):
    """服务端在 Join Game 之后连发 81 个区块，这期间不读包，得先让它写完。"""
    chunk00 = None
    for n in range(limit):
        pid, body, _, _ = r.packet()
        if pid == 0x27 and struct.unpack(">i", body[0:4])[0] == 0 and struct.unpack(">i", body[4:8])[0] == 0:
            chunk00 = body
        if pid == 0x0C:
            return chunk00, n + 1
    raise RuntimeError("等不到区块批次结束")


def main():
    host = sys.argv[1] if len(sys.argv) > 1 else "127.0.0.1"
    port = int(sys.argv[2]) if len(sys.argv) > 2 else 25566
    ok = True

    s = socket.create_connection((host, port), timeout=15)
    r = login(s, host, port, "PlaceTest")
    chunk00, drained = drain_until_batch_end(r)
    print(f"进入 Play，收了 {drained} 个包，区块批次已结束")
    if chunk00 is None:
        print("FAIL 没收到区块 (0,0)")
        return 1

    # 挑一格还是草方块的位置来挖，旁边再挑一格当「放方块的底座」。
    # 世界是跨连接留着的，所以不能假设 (0,-60,0) 还是实心。
    grass = []
    for z in range(16):
        for x in range(16):
            state, _, _, _, _ = block_state_at(chunk00, 0, 0, x, -60, z)
            if state != STATE_AIR:
                grass.append((x, -60, z))
    if not grass:
        print("FAIL 区块 (0,0) 里没有可挖的方块")
        return 1
    dig_at = grass[0]
    # 底座要离挖的位置远一点，免得挖出的坑和要放的格子互相干扰
    base = None
    for cand in grass:
        if abs(cand[0] - dig_at[0]) + abs(cand[2] - dig_at[2]) >= 2:
            base = cand
            break
    if base is None:
        base = grass[-1]
    place_at = (base[0], base[1] + 1, base[2])
    print(f"挖 {dig_at}，底座 {base}，准备放到 {place_at}")

    # —— 先挖一格，拿到一个泥土 ——
    dig(s, r, *dig_at, status=0, seq=6)
    dig(s, r, *dig_at, status=2, seq=7)

    s.settimeout(5)
    got_item = None

    def read_set_slot(body):
        c = Cur(body[1:])
        c.varint()                    # state id
        rest = c.rest()
        slot = struct.unpack(">h", rest[:2])[0]
        cnt, i = read_varint(rest, 2)
        if cnt <= 0:
            return slot, cnt, 0
        item, _ = read_varint(rest, i)
        return slot, cnt, item

    # 服务端只在收到包时才跑一次拾取判定，所以这里必须自己发移动包把它推起来。
    # 掉落物还有 300ms 的「刚生成」保护期，所以至少得刷一会儿。
    move = struct.pack(">ddd", dig_at[0] + 0.5, float(dig_at[1]), dig_at[2] + 0.5) + bytes([0])
    for _ in range(80):
        s.sendall(frame(0x1A, move, r.threshold))
        try:
            s.settimeout(0.3)
            pid, body, _, _ = r.packet()
        except (socket.timeout, TimeoutError):
            continue
        if pid == ID_PLAY_SET_SLOT:
            slot, cnt, item = read_set_slot(body)
            if item == ITEM_DIRT and cnt > 0:
                got_item = (slot, cnt, item)
                break
    if got_item is None:
        print("FAIL 没拿到泥土，放置无从谈起")
        return 1
    print(f"拿到泥土：背包槽 {got_item[0]}，{got_item[1]} 个，物品 id {got_item[2]}")

    # —— 选中那一格，然后右键底座的上表面 ——
    menu_slot = got_item[0]
    hotbar = menu_slot - 36 if menu_slot >= 36 else 0
    s.sendall(frame(ID_PLAY_HELD_ITEM_SLOT, struct.pack(">h", hotbar), r.threshold))

    body = (write_varint(0)                       # hand = 主手
            + struct.pack(">q", pack_position(*base))
            + write_varint(1)                     # direction = 1 上表面
            + struct.pack(">fff", 0.5, 1.0, 0.5)  # cursor：面中心
            + bytes([0])                          # insideBlock = false
            + write_varint(11))                   # sequence
    s.sendall(frame(ID_PLAY_USE_ITEM_ON, body, r.threshold))
    print(f"已发送 use_item_on：底座 {base} 上表面，sequence 11")

    acks = []
    change = None
    cleared = None
    s.settimeout(5)
    for _ in range(60):
        pid, body, _, _ = r.packet()
        if pid == ID_PLAY_ACK_DIGGING:
            acks.append(Cur(body).varint())
        elif pid == ID_PLAY_BLOCK_CHANGE:
            pos = unpack_position(struct.unpack(">q", body[:8])[0])
            state = Cur(body[8:]).varint()
            # 挖那边也会发一条 block_change（空气），只认放置这一条
            if state != STATE_AIR:
                change = (pos, state)
        elif pid == ID_PLAY_SET_SLOT:
            c = Cur(body[1:])
            c.varint()
            rest = c.rest()
            slot = struct.unpack(">h", rest[:2])[0]
            cnt, _ = read_varint(rest, 2)
            if slot == menu_slot and cnt == 0:
                cleared = slot
        if 11 in acks and change is not None and cleared is not None:
            break

    if 11 not in acks:
        print(f"FAIL 没有回 sequence 11 的 ack，实际 {acks}")
        ok = False
    else:
        print(f"ack 序列 {acks}")

    if change is None:
        print("FAIL 没有收到放置的 block_change")
        ok = False
    elif change[0] != place_at:
        print(f"FAIL 方块放到了 {change[0]}，期望 {place_at}（点哪一面就往那一面挪一格）")
        ok = False
    elif change[1] != STATE_DIRT:
        print(f"FAIL 放下的方块状态是 {change[1]}，期望 {STATE_DIRT}（泥土方块，不是物品 28）")
        ok = False
    else:
        print(f"block_change 位置 {change[0]} 状态 {change[1]}（泥土）")

    if cleared is None:
        print("FAIL 手里的那一格没有被扣掉")
        ok = False
    else:
        print(f"背包槽 {cleared} 已扣到 0 并清空")

    # —— 重登读区块，确认这一格真的进世界了 ——
    s.close()
    s2 = socket.create_connection((host, port), timeout=15)
    r2 = login(s2, host, port, "PlaceTest2")
    chunk00b, _ = drain_until_batch_end(r2)
    if chunk00b is None:
        print("FAIL 重登后没收到区块 (0,0)")
        return 1
    state, non_air, bits, size, _ = block_state_at(chunk00b, 0, 0, place_at[0], place_at[1], place_at[2])
    print(f"重登后：{place_at} 状态 {state}（10 是泥土），这段 {bits} bit，非空气 {non_air} 格")
    if state != STATE_DIRT:
        print("FAIL 重登后那一格不是泥土，放置没落盘")
        ok = False

    # —— 把刚放的这一格再挖掉，确认「自己放的方块也会掉东西」 ——
    # 这条单独立项是因为它踩的是另一张表：dropItemFor 以前只认石头和草方块，
    # 放置出来的泥土（10）和圆石（14）落在表外，挖了就什么都不掉。
    # 直接复用上面这条重登的连接，不必再开一条。
    s2.settimeout(15)
    body = (write_varint(0) + struct.pack(">q", pack_position(*place_at))
            + bytes([1]) + write_varint(21))
    s2.sendall(frame(0x24, body, r2.threshold))
    body = (write_varint(2) + struct.pack(">q", pack_position(*place_at))
            + bytes([1]) + write_varint(22))
    s2.sendall(frame(0x24, body, r2.threshold))

    dropped_item = None
    s2.settimeout(4)
    for _ in range(60):
        pid, b, _, _ = r2.packet()
        if pid == 0x01:                      # spawn_entity
            _, i = read_varint(b, 0)
            etype, _ = read_varint(b, i + 16)
            if etype == 58:
                dropped_item = -1
        elif pid == 0x58 and dropped_item == -1:   # entity_metadata
            c = Cur(b)
            c.varint()
            rest = c.rest()
            if rest[0] == 8 and rest[1] == 7:
                cnt, i = read_varint(rest, 2)
                item, _ = read_varint(rest, i)
                dropped_item = (cnt, item)
                break
    s2.close()
    print(f"把放下的那格再挖掉，掉出：{dropped_item}")
    if dropped_item in (None, -1):
        print("FAIL 自己放下的方块挖掉后什么都没掉")
        ok = False
    elif dropped_item[1] != ITEM_DIRT:
        print(f"FAIL 掉的是 {dropped_item[1]}，期望泥土 {ITEM_DIRT}")
        ok = False

    print("RESULT ok" if ok else "RESULT fail")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
