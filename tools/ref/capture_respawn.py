"""在真 Paper 上死一次，把「死亡 → 点重生」之间的包全抓下来。

抓这个是为了回答一个只能靠实测回答的问题：客户端收到 respawn 之后，
到底在等哪个包才肯离开「加载世界中」的界面？

自己猜过的两个方向都不对：
  - 只补区块（我们已经这么做了）→ 客户端还卡在加载界面
  - 补 game_event 13 → 没验证过，不知道够不够

所以起一个 Paper、用控制台 kill 掉测试号，然后把它发的东西按顺序记下来。
Paper 的字节就是 1.21.1 客户端的真值，照着补不会错。

用法：python tools/ref/capture_respawn.py
产物：runtime/capture_respawn/<序号>-<包ID>.bin
"""

import socket
import struct
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
sys.path.insert(0, str(ROOT / "tools" / "ref"))
from verify_config import Cur, Reader, client_information, frame, write_string, write_varint  # noqa: E402

PAPER_DIR = ROOT / "runtime" / "paper"
JAVA = "E:/DevEco Studio/jbr/bin/java.exe"
JAR = "paper-1.21.1-133.jar"
PORT = 25565
NAME = "RespawnCap"

ID_PLAY_LOGIN = 0x2B
ID_PLAY_POSITION = 0x40
ID_PLAY_KEEP_ALIVE = 0x26
ID_PLAY_ACK_KEEP_ALIVE = 0x18
ID_PLAY_COMBAT_DIE = 0x3C
ID_PLAY_RESPAWN = 0x47
ID_PLAY_CLIENT_COMMAND = 0x09


def login(sock, host, port, name):
    """登录到拿到第一个位置包为止。中途要回心跳，否则 Paper 30 秒后踢人。"""
    r = Reader(sock)
    hello = write_varint(767) + write_string(host) + struct.pack(">H", port) + write_varint(2)
    sock.sendall(frame(0x00, hello, -1))
    sock.sendall(frame(0x00, write_string(name) + bytes(16), -1))
    step = "login"
    while True:
        pid, body, _, _ = r.packet()
        if pid == ID_PLAY_KEEP_ALIVE:
            sock.sendall(frame(ID_PLAY_ACK_KEEP_ALIVE, body[:8], r.threshold))
        if step == "login":
            if pid == 0x03:
                r.threshold = Cur(body).varint()
            elif pid == 0x02:
                sock.sendall(frame(0x03, b"", r.threshold))
                step = "config"
        elif step == "config":
            if pid == 0x0E:
                sock.sendall(frame(0x00, client_information(r.threshold), r.threshold))
                sock.sendall(frame(0x02, write_string("minecraft:brand") + write_string("respawncap"),
                                    r.threshold))
                sock.sendall(frame(0x07, write_varint(0), r.threshold))
            elif pid == 0x03:
                sock.sendall(frame(0x03, b"", r.threshold))
                step = "play"
        else:
            if pid == ID_PLAY_POSITION:
                return r, struct.unpack(">ddd", body[:24])


def main():
    outdir = ROOT / "runtime" / "capture_respawn"
    outdir.mkdir(parents=True, exist_ok=True)
    for f in outdir.glob("*.bin"):
        f.unlink()

    log_path = ROOT / "runtime" / "paper_respawn.log"
    log = open(log_path, "wb")
    print("[1] 启动 Paper")
    proc = subprocess.Popen(
        [JAVA, "-Xms512M", "-Xmx1536M", "-jar", JAR, "--nogui"],
        cwd=str(PAPER_DIR), stdin=subprocess.PIPE, stdout=log, stderr=subprocess.STDOUT,
        text=True, bufsize=1)
    seq = 0

    def save(pid, body):
        nonlocal seq
        seq += 1
        (outdir / f"{seq:03d}-{pid:02x}.bin").write_bytes(body)

    try:
        deadline = time.time() + 180
        while time.time() < deadline:
            try:
                socket.create_connection(("127.0.0.1", PORT), timeout=1).close()
                break
            except OSError:
                if proc.poll() is not None:
                    print("[x] Paper 退出了，看 runtime/paper_respawn.log")
                    return 1
                time.sleep(1)
        else:
            print("[x] Paper 180 秒没起来")
            return 1
        print("[2] Paper 已监听，登录测试号")
        time.sleep(3)

        s = socket.create_connection(("127.0.0.1", PORT), timeout=20)
        r, pos = login(s, "127.0.0.1", PORT, NAME)
        print(f"    出生位置 {pos}")

        # 进服后的杂包先吃掉，别混进死亡序列
        s.settimeout(0.4)
        t0 = time.time()
        while time.time() - t0 < 2.0:
            try:
                pid, body, _, _ = r.packet()
            except (socket.timeout, TimeoutError):
                continue
            if pid == ID_PLAY_KEEP_ALIVE:
                s.sendall(frame(ID_PLAY_ACK_KEEP_ALIVE, body[:8], r.threshold))

        print("[3] 用控制台 kill 掉测试号")
        proc.stdin.write(f"kill {NAME}\n")
        proc.stdin.flush()

        died = []
        s.settimeout(0.5)
        t0 = time.time()
        while time.time() - t0 < 8.0:
            try:
                pid, body, _, _ = r.packet()
            except (socket.timeout, TimeoutError):
                if died:
                    break
                continue
            if pid == ID_PLAY_KEEP_ALIVE:
                s.sendall(frame(ID_PLAY_ACK_KEEP_ALIVE, body[:8], r.threshold))
            if pid == ID_PLAY_COMBAT_DIE:
                died.append(body)
                print(f"    收到 combat_die，{len(body)} 字节")
                break
        if not died:
            print("[x] 没等到 combat_die，kill 可能没生效")
            return 1

        print("[4] 发 client_command(0) 请求重生，记录之后的每一个包")
        s.sendall(frame(ID_PLAY_CLIENT_COMMAND, write_varint(0), r.threshold))
        s.settimeout(0.8)
        t0 = time.time()
        ids = []
        while time.time() - t0 < 12.0:
            try:
                pid, body, _, _ = r.packet()
            except (socket.timeout, TimeoutError):
                if ids:
                    break
                continue
            save(pid, body)
            ids.append(pid)
            if pid == ID_PLAY_KEEP_ALIVE:
                s.sendall(frame(ID_PLAY_ACK_KEEP_ALIVE, body[:8], r.threshold))

        print(f"[5] 重生后共 {len(ids)} 个包，按顺序：")
        print("    " + " ".join(f"{p:02x}" for p in ids[:60]))
        if len(ids) > 60:
            print(f"    ...（还有 {len(ids) - 60} 个，多数是区块）")
        s.close()
        return 0
    finally:
        try:
            proc.stdin.write("stop\n")
            proc.stdin.flush()
            proc.wait(timeout=30)
        except Exception:
            proc.kill()
        log.close()


if __name__ == "__main__":
    sys.exit(main())
