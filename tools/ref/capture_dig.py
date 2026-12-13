"""在真 Paper 服务端挖一格方块，把服务端随后发的包全抓下来。

目的不是"看能不能挖"，是拿到三样东西的字节真值：
  1. 掉落的物品实体怎么生成（spawn_entity 的 type 字段、velocity）
  2. 物品数据怎么带（set_entity_data 里的 index / type / 槽格式）
  3. 被捡起来时服务端发什么（take_item_entity + set_slot 的槽位与 state id）

这三样靠文档猜不出来，抓一遍就有。

用法：python tools/ref/capture_dig.py [host] [port] [输出目录]
"""

import socket
import struct
import sys
import time
from pathlib import Path

sys.path.insert(0, "tools/ref")
from verify_config import Cur, Reader, client_information, frame, write_string, write_varint  # noqa: E402

ID_PLAY_LOGIN = 0x2B
ID_PLAY_POSITION = 0x40
ID_PLAY_KEEP_ALIVE = 0x26
ID_PLAY_ACK_KEEP_ALIVE = 0x18


def pack_position(x, y, z):
    return ((x & 0x3FFFFFF) << 38) | ((z & 0x3FFFFFF) << 12) | (y & 0xFFF)


def login(sock, host, port, name):
    r = Reader(sock)
    hello = write_varint(767) + write_string(host) + struct.pack(">H", port) + write_varint(2)
    sock.sendall(frame(0x00, hello, -1))
    sock.sendall(frame(0x00, write_string(name) + bytes(16), -1))
    step = "login"
    pos = None
    keep_alives = [0]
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
                sock.sendall(frame(0x00, client_information(r.threshold), r.threshold))
                sock.sendall(frame(0x02, write_string("minecraft:brand") + write_string("digcap"), r.threshold))
                sock.sendall(frame(0x07, write_varint(0), r.threshold))
            elif pid == 0x03:
                sock.sendall(frame(0x03, b"", r.threshold))
                step = "play"
        else:
            if pid == ID_PLAY_KEEP_ALIVE:
                sock.sendall(frame(ID_PLAY_ACK_KEEP_ALIVE, body[:8], r.threshold))
                keep_alives[0] += 1
            if pid == ID_PLAY_POSITION:
                # Paper 不发区块批次包，所以只能等位置包。位置一到，客户端就能动了。
                return r, struct.unpack(">ddd", body[:24]), keep_alives


def main():
    host = sys.argv[1] if len(sys.argv) > 1 else "127.0.0.1"
    port = int(sys.argv[2]) if len(sys.argv) > 2 else 25565
    outdir = Path(sys.argv[3] if len(sys.argv) > 3 else "runtime/capture_dig")
    outdir.mkdir(parents=True, exist_ok=True)
    for f in outdir.glob("*.bin"):
        f.unlink()

    s = socket.create_connection((host, port), timeout=20)
    r, pos, keep_alives = login(s, host, port, "DigCap")
    if pos is None:
        pos = (0.5, 65.0, 0.5)
    px, py, pz = pos
    print(f"出生位置 {pos}")

    # 挖脚下这一格。人会跟着掉进洞里，正好站在物品上面，捡起来的过程也能抓到。
    bx = int(px)
    by = int(py) - 1
    bz = int(pz)
    print(f"目标方块 ({bx},{by},{bz})")

    seq = 1

    def drain(seconds, tag):
        deadline = time.time() + seconds
        n = 0
        s.settimeout(0.3)
        while time.time() < deadline:
            try:
                pid, body, _, _ = r.packet()
            except (socket.timeout, TimeoutError):
                continue
            if pid == ID_PLAY_KEEP_ALIVE:
                s.sendall(frame(ID_PLAY_ACK_KEEP_ALIVE, body[:8], r.threshold))
                keep_alives[0] += 1
            n += 1
            (outdir / f"{tag}-{n:03d}-{pid:02x}.bin").write_bytes(body)
        s.settimeout(20)
        print(f"  [{tag}] 收到 {n} 个包，心跳 {keep_alives[0]} 次")
        return n

    drain(1.6, "0-idle")

    body = write_varint(0) + struct.pack(">q", pack_position(bx, by, bz)) + bytes([1]) + write_varint(seq)
    s.sendall(frame(0x24, body, r.threshold))
    print("已发 START_DESTROY_BLOCK")
    seq += 1
    drain(1.6, "1-digging")

    body = write_varint(2) + struct.pack(">q", pack_position(bx, by, bz)) + bytes([1]) + write_varint(seq)
    s.sendall(frame(0x24, body, r.threshold))
    print("已发 STOP_DESTROY_BLOCK")
    drain(2.0, "2-broken")

    # 走过去捡。物品在洞里，站到它上方就行。
    # move_player_pos 只有三轴坐标 + 落地标记，没有视角，多写一个 float 就会被 Paper 断开
    # 站进洞里：脚落在 by 这一层，物品就在脚边，才会被捡起来
    move = struct.pack(">ddd", bx + 0.5, float(by), bz + 0.5) + bytes([0])
    s.sendall(frame(0x1A, move, r.threshold))
    print(f"已移动到 ({bx + 0.5},{by + 1.0},{bz + 0.5})")
    drain(4.0, "3-pickup")

    s.close()
    print(f"包体都写到 {outdir}")


if __name__ == "__main__":
    main()
