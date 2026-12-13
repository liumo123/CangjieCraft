"""死亡与重生的自测。

三个容易「看着像做了、其实没做」的点，各钉一条断言：

1. 血量归零只发 update_health 是不够的。客户端要收到 combat_die 才会弹死亡画面，
   否则画面停在游戏里、血条空着，按什么都没反应。
2. 玩家点「重生」时客户端发的是 client_command(0)。不回 respawn 包，死亡画面就下不去。
3. respawn 会让客户端丢掉整个已加载的世界。后面不补区块，玩家重生在一片虚空里。

用法：python tools/ref/verify_death.py <host> <port>
"""

import socket
import struct
import sys
import time

sys.path.insert(0, "tools/ref")
from verify_config import Cur, frame, write_varint  # noqa: E402
from verify_dig import login, read_varint, unpack_position  # noqa: E402
from verify_place import drain_until_batch_end, pack_position  # noqa: E402

ID_PLAY_SPAWN_ENTITY = 0x01
ID_PLAY_BLOCK_CHANGE = 0x09
ID_PLAY_CHUNK_BATCH_FINISHED = 0x0C
ID_PLAY_WINDOW_ITEMS = 0x13
ID_PLAY_SET_SLOT = 0x15
ID_PLAY_GAME_EVENT = 0x22
ID_PLAY_COMBAT_DIE = 0x3C
ID_PLAY_POSITION = 0x40
ID_PLAY_RESPAWN = 0x47
ID_PLAY_UPDATE_HEALTH = 0x5D

ID_PLAY_BLOCK_DIG = 0x24
ID_PLAY_CLIENT_COMMAND = 0x09      # C→S，和 S→C 的 block_change 同号但方向不同

ITEM_DIRT = 28
ENTITY_TYPE_ITEM = 58


def entity_type_of(body):
    _, i = read_varint(body, 0)
    i += 16
    t, _ = read_varint(body, i)
    return t


def death_text(body):
    """从 combat_die 里取出死因文本。

    结构是 varint 实体 id + 网络 NBT（TAG_Compound 开头，无根名）。
    里面只有一个 TAG_String 叫 text，直接按 tag 字节扫比写完整解析器省事，
    但必须校验 0x08 后面紧跟的长度，否则会把中文正文里的字节当成 tag。
    """
    _, i = read_varint(body, 0)
    if i >= len(body) or body[i] != 0x0A:
        return None
    i += 1
    if body[i] != 0x08:            # 第一个 tag 必须是 TAG_String
        return None
    name_len = struct.unpack(">H", body[i + 1:i + 3])[0]
    i += 3 + name_len
    val_len = struct.unpack(">H", body[i:i + 2])[0]
    i += 2
    return body[i:i + val_len].decode("utf-8", "replace")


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

    def respawn(self):
        self.sock.sendall(frame(ID_PLAY_CLIENT_COMMAND, write_varint(0), self.threshold))

    def pump(self, seconds, settle=0.25, on_ground=True):
        out = []
        deadline = time.time() + seconds
        while time.time() < deadline:
            self.move(*self.pos, on_ground=on_ground)
            out.extend(self.drain(settle))
        return out

    def drain(self, seconds):
        """只收不发。死后客户端不再报坐标，服务端也只在收包时才跑逻辑，
        但 close/respawn 的应答是立刻写出来的，所以这段时间收得到。"""
        out = []
        deadline = time.time() + seconds
        while time.time() < deadline:
            try:
                self.sock.settimeout(max(0.05, deadline - time.time()))
                pid, body, _, _ = self.r.packet()
                out.append((pid, body))
            except (socket.timeout, TimeoutError):
                break
        return out

    def collect(self, done, idle=2.0, total=15.0):
        """收到 done(out) 为真为止。

        区块是一批一批发的（81 个），用一个固定的时间窗去收很容易只收到一半：
        窗口关掉时正好停在中间，于是「批次结束没收到 / 位置包没收到」，
        看起来像服务端漏发，其实只是收得不够久。
        """
        out = []
        t0 = time.time()
        while time.time() - t0 < total:
            try:
                self.sock.settimeout(idle)
                pid, body, _, _ = self.r.packet()
            except (socket.timeout, TimeoutError):
                break
            out.append((pid, body))
            if done(out):
                break
        return out

    def fall_to_death(self, top_y=-34.0, ground_y=-59, step=1.0):
        """从高处一路往下掉到地面。落差 = |top - ground|，20 点血需要 23 格以上。

        注意方向：y 是往下减小，所以循环条件是 y > ground，每轮减 step。
        写成 y < ground 循环一次都不会进，然后「摔了但没掉血」——
        这种错在测试里表现为静默通过前提、在断言处才炸。
        """
        self.move(0.5, top_y, 0.5, False)
        self.pump(0.2, on_ground=False)
        y = top_y
        while y > ground_y + 0.5:
            y -= step
            self.move(0.5, y, 0.5, False)
            self.pump(0.12, on_ground=False)
        self.move(0.5, float(ground_y), 0.5, True)     # 落地，这一下结算伤害
        return self.pump(1.2)


def slot_of(body):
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

    c = Client(host, port, "DeathTest")
    drain_until_batch_end(c.r)
    print("进入 Play")

    # —— 用例 0：进服那一下「传送」不能被当成坠落 ——
    # 真实客户端在收到我们的位置包之前会先按自己的默认高度报一次（y≈65），
    # 然后再报我们给的 -59。差值 124 格，当成坠落就是一进服直接摔死。
    c.move(0.5, 65.0, 0.5, False)
    c.pump(0.3, on_ground=False)
    c.move(0.5, -59.0, 0.5, True)
    early = c.pump(1.2)
    join_died = any(pid == ID_PLAY_COMBAT_DIE for pid, _ in early)
    join_hurt = any(pid == ID_PLAY_UPDATE_HEALTH for pid, _ in early)
    print(f"进服传送：摔死={join_died}，掉血={join_hurt}")
    if join_died or join_hurt:
        print("FAIL 进服时的传送被算成了坠落，一进服就摔死")
        ok = False

    # —— 准备：挖两格草，凑一点东西在背包里，死亡后要全部倒出来 ——
    c.move(0.5, -60.0, 0.5, True)
    c.dig(0, -60, 0, status=0, seq=1)
    c.dig(0, -60, 0, status=2, seq=2)
    c.pump(1.0)
    c.move(2.5, -60.0, 0.5, True)
    c.dig(2, -60, 0, status=0, seq=3)
    c.dig(2, -60, 0, status=2, seq=4)
    got = [slot_of(b) for pid, b in c.pump(1.2) if pid == ID_PLAY_SET_SLOT]
    dirt = [x for x in got if x[2] == ITEM_DIRT and x[1] > 0]
    print(f"背包里的泥土：{dirt}")
    if not dirt:
        print("FAIL 没挖到泥土，死亡掉落无从验证")
        return 1

    # —— 用例 1：摔到 0 血，必须收到 combat_die ——
    packets = c.fall_to_death()
    died = [(b) for pid, b in packets if pid == ID_PLAY_COMBAT_DIE]
    health_at_death = None
    for pid, body in packets:
        if pid == ID_PLAY_UPDATE_HEALTH:
            health_at_death = struct.unpack(">f", body[:4])[0]
    text = death_text(died[0]) if died else None
    print(f"死亡包：收到 {len(died)} 个，血量归零={health_at_death}，死因文本={text!r}")
    if not died:
        print("FAIL 没收到 combat_die，客户端不会弹死亡画面")
        return 1
    if health_at_death != 0.0:
        print(f"FAIL 死亡时血量应该是 0，实际 {health_at_death}")
        ok = False
    if not text or "摔落" not in text:
        print("FAIL 死因文本里没有摔落，NBT 编码可能不对")
        ok = False

    # —— 用例 2：背包倒在地上，并且没有立刻被自己捡回去 ——
    # 死亡相关的包全在落地那次 pump 里就到了，再 drain 一次只会收到空列表，
    # 所以这里必须复用同一批 packets，不能另开一个收包窗口。
    checks = []
    for pid, body in packets:
        if pid == ID_PLAY_SPAWN_ENTITY and entity_type_of(body) == ENTITY_TYPE_ITEM:
            checks.append("掉落实体")
        elif pid == ID_PLAY_SET_SLOT:
            s = slot_of(body)
            # 清空那一格时协议里只写数量 0，后面没有物品 id，
            # 所以判「清空」只能看数量，不能等 item == 28。
            if s[1] == 0:
                checks.append("槽位清空")
            elif s[2] == ITEM_DIRT:
                checks.append(f"又捡回来 {s[1]} 个")
    print(f"死亡后：{checks}")
    if "掉落实体" not in checks:
        print("FAIL 背包没有倒出来（没收到物品实体）")
        ok = False
    if "槽位清空" not in checks:
        print("FAIL 死亡后背包没清空")
        ok = False
    if any("又捡回来" in x for x in checks):
        print("FAIL 掉出来的东西被死者自己捡回去了")
        ok = False

    # —— 用例 3：点重生，要收到 respawn + 区块 + 出生点位置 + 满血 ——
    c.respawn()
    respawns = []
    batch_done = False
    chunk_count = 0
    pos = None
    health = None

    got_respawn_screen = False

    def enough(seen):
        """只看刚收到的那一个包：用整个列表重算会把区块数重复累加。

        收完位置包还不能停：Paper 的 game_event(11)（重新允许死亡画面）
        是在位置包之后才发的，停早了就看不到它。
        """
        nonlocal batch_done, chunk_count, pos, got_respawn_screen
        pid, body = seen[-1]
        if pid == ID_PLAY_CHUNK_BATCH_FINISHED:
            batch_done = True
        elif pid == 0x27:                     # map_chunk
            chunk_count += 1
        elif pid == ID_PLAY_POSITION:
            pos = (struct.unpack(">d", body[0:8])[0],
                   struct.unpack(">d", body[8:16])[0],
                   struct.unpack(">d", body[16:24])[0])
        elif pid == ID_PLAY_GAME_EVENT and body[0] == 11:
            got_respawn_screen = True
        return batch_done and pos is not None and got_respawn_screen

    events = []
    for pid, body in c.collect(enough):
        if pid == ID_PLAY_RESPAWN:
            respawns.append(body)
        elif pid == ID_PLAY_UPDATE_HEALTH:
            health = struct.unpack(">f", body[:4])[0]
        elif pid == ID_PLAY_GAME_EVENT:
            events.append(body[0])

    world = None
    if respawns:
        cur = Cur(respawns[0])
        dim = cur.varint()
        name = cur.string()
        cur.i += 8                            # hashed seed
        gamemode = struct.unpack(">b", cur.d[cur.i:cur.i + 1])[0]
        cur.i += 1
        cur.i += 1                            # previous gamemode
        is_debug = cur.d[cur.i]
        is_flat = cur.d[cur.i + 1]
        has_death = cur.d[cur.i + 2]
        cur.i += 3
        portal = cur.varint()
        world = (dim, name, gamemode, is_debug, is_flat, has_death, portal)

    print(f"重生包：{len(respawns)} 个，内容={world}")
    print(f"重生后：区块 {chunk_count} 个，批次结束={batch_done}，坐标={pos}，血量={health}")
    if not respawns:
        print("FAIL 没有回 respawn，死亡画面下不去")
        return 1
    if world != (0, "minecraft:overworld", 0, 0, 1, 0, 0):
        print(f"FAIL respawn 的世界状态不对：{world}")
        ok = False
    if chunk_count == 0 or not batch_done:
        print("FAIL 重生后没有重发区块，玩家会掉进空世界")
        ok = False
    if pos is None or abs(pos[0] - 0.5) > 0.01 or abs(pos[1] - (-59.0)) > 0.01 or abs(pos[2] - 0.5) > 0.01:
        print(f"FAIL 重生坐标不是出生点 (0.5,-59,0.5)，实际 {pos}")
        ok = False
    # game_event 13 = 开始等区块。少它客户端永远停在「加载地形」。
    # game_event 11 = 重新允许死亡画面，第二次死亡才会弹界面。
    print(f"重生后的 game_event：{events}")
    if 13 not in events:
        print("FAIL 没发 game_event 13，客户端会卡在加载世界")
        ok = False
    if 11 not in events:
        print("FAIL 没发 game_event 11，第二次死亡不会弹界面")
        ok = False
    if health != 20.0:
        print(f"FAIL 重生后血量应该是 20，实际 {health}")
        ok = False

    # —— 用例 4：重生后能正常走动、能挖方块，不能还挂着「死亡」状态 ——
    c.move(0.5, -60.0, 0.5, True)
    c.dig(0, -60, 0, status=0, seq=11)
    c.dig(0, -60, 0, status=2, seq=12)
    packets = c.pump(1.2)
    broke = False
    for pid, body in packets:
        if pid == ID_PLAY_BLOCK_CHANGE:
            broke = unpack_position(struct.unpack(">q", body[:8])[0]) == (0, -60, 0)
    print(f"重生后挖方块：碎了={broke}")
    if not broke:
        print("FAIL 重生后挖不动方块，dead 标记没清掉")
        ok = False

    # —— 用例 5：掉进虚空要死。世界底部没有方块，落地标记永远是 false，
    # 只靠「落地结算」的模型会让人永远下坠。 ——
    # 扣血是每 0.5 秒 4 点（原版节奏），满血 20 点要 2.5 秒才归零，不能只等 1 秒。
    c.move(0.5, -70.0, 0.5, False)
    void_die = []
    t0 = time.time()
    while time.time() - t0 < 6.0:
        for pid, body in c.pump(0.3, on_ground=False):
            if pid == ID_PLAY_COMBAT_DIE:
                void_die.append(body)
        if void_die:
            break
    void_text = death_text(void_die[0]) if void_die else None
    print(f"掉进虚空：收到死亡包 {len(void_die)} 个，死因={void_text!r}")
    if not void_die:
        print("FAIL 掉进虚空不会死，会永远下坠")
        ok = False
    elif void_text is None or "虚空" not in void_text:
        print("FAIL 虚空死亡有包但死因文本不对")
        ok = False

    # 重生一次，确认 dead 标记可以反复循环（第二次也要能回 respawn）
    c.respawn()
    second = c.collect(lambda seen: seen[-1][0] == ID_PLAY_RESPAWN, idle=1.5, total=6.0)
    if not any(pid == ID_PLAY_RESPAWN for pid, _ in second):
        print("FAIL 第二次重生没有回 respawn 包")
        ok = False

    c.sock.close()
    print("RESULT ok" if ok else "RESULT fail")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
