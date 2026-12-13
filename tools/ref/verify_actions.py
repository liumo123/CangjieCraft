"""四条「原版行为」的自测：工具规则、Q 键丢东西、放置碰撞、摔落伤害。

这四条的共同点：写错了都不会断线，只会「看起来能玩」。
徒手挖石头掉圆石、按 Q 东西凭空消失、能把自己封进方块里、从四格高跳下来不掉血——
全是靠人肉玩才能发现的，所以这里用独立客户端把它们钉成断言。

用法：python tools/ref/verify_actions.py <host> <port>
"""

import socket
import struct
import sys
import time

sys.path.insert(0, "tools/ref")
from verify_config import Cur, frame, write_string, write_varint  # noqa: E402
from verify_dig import login, read_varint, unpack_position  # noqa: E402
from verify_place import drain_until_batch_end, pack_position  # noqa: E402

ID_PLAY_SPAWN_ENTITY = 0x01
ID_PLAY_BLOCK_CHANGE = 0x09
ID_PLAY_ACK_DIGGING = 0x05
ID_PLAY_SET_SLOT = 0x15
ID_PLAY_UPDATE_HEALTH = 0x5D
ID_PLAY_BLOCK_DIG = 0x24
ID_PLAY_HELD_ITEM_SLOT = 0x2F
ID_PLAY_USE_ITEM_ON = 0x38

ITEM_DIRT = 28
ITEM_COBBLESTONE = 35
ENTITY_TYPE_ITEM = 58


def entity_type_of(body):
    """从 spawn_entity 包里取实体类型。

    eid 是 VarInt，长度不定（100000 要 3 字节），所以 uuid 的起点不能写死成 1。
    写死 16 会读到 uuid 中间的垃圾，判定成「不是物品实体」——
    这就是那种「服务端明明发了，测试却说不存在」的假失败。
    """
    _, i = read_varint(body, 0)
    i += 16                      # uuid
    t, _ = read_varint(body, i)
    return t


class Client:
    def __init__(self, host, port, name):
        self.sock = socket.create_connection((host, port), timeout=15)
        self.r = login(self.sock, host, port, name)
        self.threshold = self.r.threshold
        self.pos = (0.5, -59.0, 0.5)

    def move(self, x, y, z, on_ground):
        self.pos = (x, y, z)
        body = struct.pack(">ddd", x, y, z) + bytes([1 if on_ground else 0])
        self.sock.sendall(frame(0x1A, body, self.threshold))

    def dig(self, x, y, z, status, seq):
        body = (write_varint(status) + struct.pack(">q", pack_position(x, y, z))
                + bytes([1]) + write_varint(seq))
        self.sock.sendall(frame(ID_PLAY_BLOCK_DIG, body, self.threshold))

    def select(self, hotbar):
        self.sock.sendall(frame(ID_PLAY_HELD_ITEM_SLOT, struct.pack(">h", hotbar), self.threshold))

    def use_on(self, x, y, z, face, seq):
        body = (write_varint(0) + struct.pack(">q", pack_position(x, y, z))
                + write_varint(face) + struct.pack(">fff", 0.5, 1.0, 0.5)
                + bytes([0]) + write_varint(seq))
        self.sock.sendall(frame(ID_PLAY_USE_ITEM_ON, body, self.threshold))

    def pump(self, seconds, settle=0.3, on_ground=True):
        """在这个窗口里持续发位置包（服务端只在收到包时才跑逻辑），把回包收下来。

        on_ground 必须能关掉：摔落伤害靠落地标记结算，中途若一直报「踩在地上」，
        落差会被每 tick 清零，永远掉不了血。
        """
        out = []
        deadline = time.time() + seconds
        while time.time() < deadline:
            self.move(*self.pos, on_ground=on_ground)
            try:
                self.sock.settimeout(settle)
                pid, body, _, _ = self.r.packet()
                out.append((pid, body))
            except (socket.timeout, TimeoutError):
                continue
        return out

    def slot_of(self, body):
        c = Cur(body[1:])
        c.varint()
        rest = c.rest()
        slot = struct.unpack(">h", rest[:2])[0]
        cnt, i = read_varint(rest, 2)
        if cnt <= 0:
            return slot, 0, 0
        item, _ = read_varint(rest, i)
        return slot, cnt, item


def main():
    host = sys.argv[1] if len(sys.argv) > 1 else "127.0.0.1"
    port = int(sys.argv[2]) if len(sys.argv) > 2 else 25566
    ok = True

    c = Client(host, port, "ActionTest")
    drain_until_batch_end(c.r)
    print("进入 Play")

    # —— 准备：挖两格草方块，各捡一个泥土 ——
    c.move(0.5, -60.0, 0.5, True)
    c.dig(0, -60, 0, status=0, seq=1)
    c.dig(0, -60, 0, status=2, seq=2)
    c.pump(1.2)
    c.move(2.5, -60.0, 0.5, True)
    c.dig(2, -60, 0, status=0, seq=3)
    c.dig(2, -60, 0, status=2, seq=4)
    got = [p for p in c.pump(1.5) if p[0] == ID_PLAY_SET_SLOT]
    dirt = [c.slot_of(b) for _, b in got]
    dirt = [x for x in dirt if x[2] == ITEM_DIRT]
    print(f"背包里的泥土：{dirt}")
    if not dirt or dirt[-1][1] < 2:
        print("FAIL 没能凑到 2 个泥土，后面的用例没法跑")
        return 1
    slot, count, _ = dirt[-1]

    # —— 用例 1：空手挖石头不掉东西 ——
    c.move(0.5, -60.0, 0.5, True)
    c.select(7)                      # 换到空格，手里没有镐
    c.dig(0, -62, 0, status=0, seq=5)
    c.dig(0, -62, 0, status=2, seq=6)
    packets = c.pump(1.5)
    broke = any(p[0] == ID_PLAY_BLOCK_CHANGE for p in packets)
    dropped = False
    for pid, body in packets:
        if pid == ID_PLAY_SPAWN_ENTITY and entity_type_of(body) == ENTITY_TYPE_ITEM:
            dropped = True
    print(f"空手挖石头：方块碎了={broke}，掉了东西={dropped}")
    if not broke:
        print("FAIL 石头没被挖掉，用例前提不成立")
        ok = False
    if dropped:
        print("FAIL 空手挖石头掉了东西，工具规则没生效")
        ok = False

    # —— 用例 2：站在坑里往脚下那格放，必须被拒 ——
    c.select(0)                      # 拿回泥土
    c.use_on(0, -61, 0, face=1, seq=7)   # 点脚下石头的上表面，目标格 = 自己站的那格
    packets = c.pump(1.2)
    acked = any(p[0] == ID_PLAY_ACK_DIGGING and Cur(p[1]).varint() == 7 for p in packets)
    placed = False
    for pid, body in packets:
        if pid == ID_PLAY_BLOCK_CHANGE:
            pos = unpack_position(struct.unpack(">q", body[:8])[0])
            if pos == (0, -60, 0):
                placed = True
    print(f"往脚下放：回 ack={acked}，真的放了={placed}")
    if not acked:
        print("FAIL 放置没有被 ack")
        ok = False
    if placed:
        print("FAIL 方块放进了自己的碰撞箱里，碰撞检查没生效")
        ok = False

    # —— 用例 3：Q 丢一个，物品要从背包出去并变成实体 ——
    c.dig(0, -60, 5, status=4, seq=8)     # status 4 = 丢一个
    packets = c.pump(0.8)
    spawned = any(pid == ID_PLAY_SPAWN_ENTITY and entity_type_of(body) == ENTITY_TYPE_ITEM
                  for pid, body in packets)
    # 只看第一条 set_slot：丢出去的东西落在脚边，过了 300ms 的拾取保护期
    # 会被自己再捡回来，那之后还会有一条「数量回到 2」的更新，不能拿它当结论。
    slot_after = next((c.slot_of(b) for pid, b in packets if pid == ID_PLAY_SET_SLOT), None)
    print(f"Q 丢一个：地上出现物品={spawned}，背包那格变成 {slot_after}")
    if not spawned:
        print("FAIL 丢出去的物品没变成实体，客户端只能看见它消失")
        ok = False
    if slot_after is None or slot_after[1] != count - 1:
        print(f"FAIL 背包数量应该是 {count - 1}，实际 {slot_after}")
        ok = False

    # —— 用例 4：从四格高落地要掉血 ——
    # 服务端只在受伤时才发 update_health，收不到就是没扣血。
    health = None
    c.move(0.5, -55.0, 0.5, True)     # 先「站」在空中四格高的位置
    c.pump(0.3)
    for y in (-56.0, -57.0, -58.0, -59.0):
        c.move(0.5, y, 0.5, False)    # 往下掉，落地标记 false
        c.pump(0.15, on_ground=False)
    c.move(0.5, -60.0, 0.5, True)     # 落地
    for pid, body in c.pump(1.2):
        if pid == ID_PLAY_UPDATE_HEALTH:
            health = struct.unpack(">f", body[:4])[0]
    print(f"四格落地后血量：{health}")
    if health is None:
        print("FAIL 摔落没有扣血（没收到 update_health）")
        ok = False
    elif health >= 20.0:
        print("FAIL 血量没变，摔落伤害判定没生效")
        ok = False

    # —— 用例 5：相邻两格挖出来的同类掉落物要合堆 ——
    # 位置挑得离玩家远一点（拾取半径 2 格），否则刚掉下来就被自己捡走，看不出合没合。
    for i, (bx, seq) in enumerate([(9, 31), (10, 33)]):
        c.dig(bx, -60, 9, status=0, seq=seq)
        c.dig(bx, -60, 9, status=2, seq=seq + 1)
    packets = c.pump(0.9)
    spawns = 0
    counts = []
    for pid, body in packets:
        if pid == ID_PLAY_SPAWN_ENTITY and entity_type_of(body) == ENTITY_TYPE_ITEM:
            spawns += 1
        elif pid == 0x58:                    # entity_metadata
            cur = Cur(body)
            cur.varint()
            rest = cur.rest()
            if rest[0] == 8 and rest[1] == 7:
                cnt, _ = read_varint(rest, 2)
                counts.append(cnt)
    print(f"相邻两格挖草：新生成的物品实体 {spawns} 个，数量变化 {counts}")
    # 两格各生成一个实体，第二个飞过去之后才合并——所以这里应该看到 2 个实体，
    # 和「数量变成 2」的那次 metadata 更新。以前是生成时就并进第一堆（只 1 个实体），
    # 手感和原版对不上：堆叠是「吸过去」，不是凭空多一个。
    if spawns != 2:
        print(f"FAIL 两格应该各生成一个实体（合并靠飞过去），实际 {spawns}")
        ok = False
    if 2 not in counts:
        print("FAIL 没有收到「数量变成 2」的更新，地上没合堆")
        ok = False

    c.sock.close()
    print("RESULT ok" if ok else "RESULT fail")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
