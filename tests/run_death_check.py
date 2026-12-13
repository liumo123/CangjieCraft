"""死亡与重生的链路测试。

三个「不做就只是少一点手感」的地方，做错了会直接把人卡住：
血量归零不弹死亡画面、点重生没回包（界面下不去）、重生后不补区块（掉进虚空）。
三条各钉一条断言。

用法:
    python tests/run_death_check.py
    python tests/run_death_check.py --port 25584
    python tests/run_death_check.py --server server/build/server_next.exe
"""

from __future__ import annotations

import argparse
import socket
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SERVER = ROOT / "server" / "build" / "server.exe"
DEATH = ROOT / "tools" / "ref" / "verify_death.py"


def port_open(host: str, port: int, timeout: float = 0.5) -> bool:
    try:
        with socket.create_connection((host, port), timeout=timeout):
            return True
    except OSError:
        return False


def wait_port(host: str, port: int, seconds: float = 10.0) -> bool:
    deadline = time.time() + seconds
    while time.time() < deadline:
        if port_open(host, port):
            return True
        time.sleep(0.2)
    return False


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=25584)
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--server", default=str(SERVER))
    args = ap.parse_args()

    server = Path(args.server)
    for p in (server, DEATH):
        if not p.exists():
            print(f"[x] 找不到 {p}，先跑 bash scripts/build.sh")
            return 1
    if port_open(args.host, args.port):
        print(f"[x] 端口 {args.port} 已被占用，换一个 --port")
        return 1

    log_path = ROOT / "runtime" / "death_check.log"
    log_path.parent.mkdir(exist_ok=True)
    log = open(log_path, "wb")

    print(f"[1] 启动服务端 {server.name} :{args.port}（生存模式）")
    proc = subprocess.Popen([str(server), "--port", str(args.port), "--gamemode", "survival"],
                            stdout=log, stderr=subprocess.STDOUT)
    try:
        if not wait_port(args.host, args.port):
            print("[x] 服务端 10 秒内没有监听端口")
            print(log_path.read_text(encoding="utf-8", errors="replace"))
            return 1

        print("[2] 独立客户端跑死亡与重生")
        r = subprocess.run([sys.executable, str(DEATH), args.host, str(args.port)],
                           capture_output=True, text=True, timeout=180)
        out = r.stdout + r.stderr
        print(out.rstrip())

        print("[3] 断言")
        checks = [
            ("进服传送不算坠落", "进服传送：摔死=False，掉血=False"),
            ("收到 combat_die", "收到 1 个，血量归零=0.0"),
            ("死因文本是摔落", "死因文本='你死于摔落，落差 25 格'"),
            ("背包倒在地上", "掉落实体"),
            ("死亡后背包清空", "槽位清空"),
            ("重生包内容正确", "内容=(0, 'minecraft:overworld', 0, 0, 1, 0, 0)"),
            ("重生后重发了区块", "批次结束=True"),
            ("重生发了 game_event 13/11", "重生后的 game_event：[13, 11]"),
            ("重生回出生点", "坐标=(0.5, -59.0, 0.5)"),
            ("重生满血", "血量=20.0"),
            ("重生后能挖方块", "碎了=True"),
            ("客户端自检通过", "RESULT ok"),
        ]
        bad = 0
        for name, needle in checks:
            ok = needle in out
            print(f"    {'ok ' if ok else 'FAIL'} {name}")
            if not ok:
                bad += 1

        server_log = log_path.read_text(encoding="utf-8", errors="replace")
        for name, needle in [("服务端记了死亡", "死亡（摔落，落差 25 格）"),
                             ("服务端记了死亡掉落", "死亡掉落"),
                             ("服务端记了重生", "已重生到 (0.500000,-59.000000,0.500000)")]:
            ok = needle in server_log
            print(f"    {'ok ' if ok else 'FAIL'} {name}（服务端侧）")
            if not ok:
                bad += 1

        if bad:
            print(f"\nFAILED（{bad} 项）")
            return 1
        print("\nALL PASS（死亡画面 / 背包掉落 / 重生 / 区块重发）")
        return 0
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
        log.close()


if __name__ == "__main__":
    sys.exit(main())
