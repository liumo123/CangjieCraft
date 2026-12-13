"""掉落物的重力、落地、合堆与寿命。

之前掉落物只发一次 spawn_entity 就再没动过：挖悬空的方块，东西浮在半空；
挖一片草地，几堆同类物品并排躺着不动；地上的东西永远不消失。
四条各钉一条断言，全部用独立客户端收包判断，不共享仓颉那边的编码假设。

用法：python tools/ref/verify_items.py <host> <port>
      服务端需要带 --item-life 2 才有耐心等寿命（默认 300 秒）。
"""

import socket
import struct
import sys
import time

sys.path.insert(0, "tools/ref")
from verify_config import Cur, frame, write_varint  # noqa: E402
from verify_dig import login, read_varint, unpack_position  # noqa: E402
from verify_place import drain_until_batch_end, pack_position  # noqa: E402
from verify_death import Client, entity_type_of  # noqa: E402

ID_PLAY_SPAWN_ENTITY = 0x01
ID_PLAY_MOVE_ENTITY_POS = 0x2E
ID_PLAY_ENTITY_DESTROY = 0x42
ID_PLAY_ENTITY_METADATA = 0x58
ID_PLAY_UPDATE_HEALTH = 0x5D

ID_PLAY_BLOCK_DIG = 0x24

ENTITY_TYPE_ITEM = 58
ITEM_DIRT = 28


def spawn_info(body):
    """spawn_entity → (eid, 类型)。实体 id 是 varint，后面跟 16 字节 UUID。"""
    eid, i = read_varint(body, 0)
    i += 16
    t, _ = read_varint(body, i)
    return eid, t


def meta_slot(body):
    """entity_metadata → (eid, 数量, 物品 id)。只认「下标 8 = Slot」那一条。"""
    eid, i = read_varint(body, 0)
    idx = body[i]
    i += 1
    if idx != 8:
        return eid, None, None
    _, i = read_varint(body, i)          # 类型 7 = Slot
    count, i = read_varint(body, i)
    item, _ = read_varint(body, i)
    return eid, count, item


def move_delta(body):
    """move_entity_pos → (eid, dx, dy, dz, 落地)。位移是 i16 定点数，1 格 = 4096。"""
    eid, i = read_varint(body, 0)
    dx, dy, dz = struct.unpack(">hhh", body[i:i + 6])
    return eid, dx / 4096.0, dy / 4096.0, dz / 4096.0, bool(body[i + 6])


def destroyed(body):
    n, i = read_varint(body, 0)
    out = []
    for _ in range(n):
        eid, i = read_varint(body, i)
        out.append(eid)
    return out


def main(host, port):
    ok = True
    c = Client(host, port, "ItemTest")
    drain_until_batch_end(c.r)
    c.pos = (0.5, -59.0, 0.5)

    # —— 用例 1：Q 丢出去的东西要往下掉，并且落在地上 ——
    # 先挖一格把泥土捡进背包（空手 Q 什么也丢不出来），
    # 丢完立刻把玩家报远一点：拾取半径是 2 格，站在旁边会直接把东西捡走，
    # 那就收不到落地那几步位移了。
    c.dig(0, -60, 0, status=2, seq=1)     # status 2 = 挖穿；0 只是「开始挖」，服务端不理
    c.pump(1.0)                          # 走完「生成 → 落地 → 被捡起」
    c.dig(0, -60, 0, status=4, seq=2)     # status 4 = 丢一个
    c.pos = (6.5, -59.0, 0.5)
    packets = c.pump(1.0, on_ground=False)

    thrown = None
    moves = []
    for pid, body in packets:
        if pid == ID_PLAY_SPAWN_ENTITY and entity_type_of(body) == ENTITY_TYPE_ITEM:
            thrown = spawn_info(body)[0]
        elif pid == ID_PLAY_MOVE_ENTITY_POS:
            moves.append(move_delta(body))
    mine = [m for m in moves if m[0] == thrown]
    print(f"丢弃重力：生成了 {thrown}，位移包 {len(mine)} 个")
    if thrown is None:
        print("FAIL Q 丢出的物品没生成实体")
        return 1
    if len(mine) < 3:
        print("FAIL 位移包太少，客户端看到的物品是浮在空中的")
        ok = False
    else:
        # 位置：从工具端记录的起点一路累加，和地面高度对一下
        y = -59.0 + 1.3
        z = 0.5 + 0.3
        for _, _, dy, dz, _ in mine:
            y += dy
            z += dz
        last = mine[-1]
        print(f"落地：y={y:.3f}（地面 -58.875），z={z:.3f}，落地标记={last[4]}")
        if abs(y - (-58.875)) > 0.2:
            print("FAIL 物品没有落在方块顶面上")
            ok = False
        if not last[4]:
            print("FAIL 最后一个位移包没有标成落地")
            ok = False
        if z < 1.0:
            print("FAIL 丢出的物品没有向前飞")
            ok = False

    # —— 用例 2：等寿命到了要消失 ——
    # 服务端用 --item-life 2 启动，这里等 4 秒足够。
    gone = []
    t0 = time.time()
    while time.time() - t0 < 4.0:
        for pid, body in c.pump(0.3, on_ground=False):
            if pid == ID_PLAY_ENTITY_DESTROY:
                gone.extend(destroyed(body))
        if thrown in gone:
            break
    print(f"寿命：{thrown} 是否被移除 = {thrown in gone}")
    if thrown not in gone:
        print("FAIL 地上的物品永远不会消失")
        ok = False

    # —— 用例 3：同类两堆要「飞过去」合并，不是瞬间改数字 ——
    c.pos = (0.5, -59.0, 0.5)          # 站远点，别把要观察的东西捡走
    seq = 2
    c.dig(8, -60, 0, status=2, seq=seq)
    seq += 1
    c.dig(8, -60, 1, status=2, seq=seq)
    packets = c.pump(1.6, on_ground=False)

    spawned = []
    merged_count = None
    removed = []
    fly = []
    for pid, body in packets:
        if pid == ID_PLAY_SPAWN_ENTITY and entity_type_of(body) == ENTITY_TYPE_ITEM:
            spawned.append(spawn_info(body)[0])
        elif pid == ID_PLAY_MOVE_ENTITY_POS:
            fly.append(move_delta(body))
        elif pid == ID_PLAY_ENTITY_METADATA:
            eid, count, item = meta_slot(body)
            if item == ITEM_DIRT and count == 2:
                merged_count = count
        elif pid == ID_PLAY_ENTITY_DESTROY:
            removed.extend(destroyed(body))
    print(f"合堆：生成 {spawned}，位移 {len(fly)} 个，移除 {removed}，出现数量 2 = {merged_count == 2}")
    if len(spawned) != 2:
        print("FAIL 两格应该各生成一个实体（合并要靠飞，不是生成时就吞掉）")
        ok = False
    if not fly:
        print("FAIL 没有任何位移包，合并是硬跳变")
        ok = False
    if merged_count != 2:
        print("FAIL 没有出现数量 2 的堆")
        ok = False
    if not removed:
        print("FAIL 合堆后那个空实体没有被移除")
        ok = False

    # —— 用例 4：虚空扣血不能一次扣光 ——
    # 原版每 10 tick（0.5 秒）扣 4 点。按包扣就是秒杀：
    # 客户端一 tick 发两三个包，20 点血半秒内清零。
    # 判据是「1 秒内收到几个 update_health」：按包扣会跟着包数涨（4 个以上），
    # 按时间节流最多 2 个。只看血量不行——两种都掉了 16 点，数值撞在一起。
    c.pos = (0.5, -70.0, 0.5)
    health = None
    hits = 0
    for pid, body in c.pump(1.0, on_ground=False):
        if pid == ID_PLAY_UPDATE_HEALTH:
            health = struct.unpack(">f", body[:4])[0]
            hits += 1
    print(f"虚空 1 秒：扣血包 {hits} 个，血量 {health}")
    if hits > 3:
        print("FAIL 虚空扣血跟着包数走，还是秒杀式的")
        ok = False

    c.sock.close()
    print("RESULT ok" if ok else "RESULT fail")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1], int(sys.argv[2])))
