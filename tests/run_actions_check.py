"""四条「原版行为」的自测：工具规则、放置碰撞、Q 丢东西、摔落伤害。

为什么单独一套：这四条写错了都不会断线，只会「看起来能玩」——
徒手挖石头掉圆石、能把自己封进方块里、按 Q 东西凭空消失、四格跳下来不掉血。
只有人肉玩才能发现的问题，得先用断言钉住。

用法:
    python tests/run_actions_check.py
    python tests/run_actions_check.py --port 25581
    python tests/run_actions_check.py --server server/build/server_next.exe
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
ACTIONS = ROOT / "tools" / "ref" / "verify_actions.py"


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
    ap.add_argument("--port", type=int, default=25581)
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--server", default=str(SERVER))
    args = ap.parse_args()

    server = Path(args.server)
    for p in (server, ACTIONS):
        if not p.exists():
            print(f"[x] 找不到 {p}，先跑 bash scripts/build.sh")
            return 1
    if port_open(args.host, args.port):
        print(f"[x] 端口 {args.port} 已被占用，换一个 --port")
        return 1

    log_path = ROOT / "runtime" / "actions_check.log"
    log_path.parent.mkdir(exist_ok=True)
    log = open(log_path, "wb")

    print(f"[1] 启动服务端 {server.name} :{args.port}")
    proc = subprocess.Popen([str(server), "--port", str(args.port)],
                            stdout=log, stderr=subprocess.STDOUT)
    try:
        if not wait_port(args.host, args.port):
            print("[x] 服务端 10 秒内没有监听端口")
            print(log_path.read_text(encoding="utf-8", errors="replace"))
            return 1

        print("[2] 独立客户端跑四条行为用例")
        r = subprocess.run([sys.executable, str(ACTIONS), args.host, str(args.port)],
                           capture_output=True, text=True, timeout=180)
        out = r.stdout + r.stderr
        print(out.rstrip())

        print("[3] 断言")
        checks = [
            ("空手挖石头不掉圆石", "空手挖石头：方块碎了=True，掉了东西=False"),
            ("往脚下放被拒", "往脚下放：回 ack=True，真的放了=False"),
            ("Q 丢出的物品变成实体", "地上出现物品=True"),
            ("摔落扣了血", "四格落地后血量：19.0"),
            ("地上掉落物合堆", "新生成的物品实体 2 个"),
            ("客户端自检通过", "RESULT ok"),
        ]
        bad = 0
        for name, needle in checks:
            ok = needle in out
            print(f"    {'ok ' if ok else 'FAIL'} {name}")
            if not ok:
                bad += 1

        server_log = log_path.read_text(encoding="utf-8", errors="replace")
        for name, needle in [("服务端记了需要镐", "需要镐"),
                             ("服务端记了拒绝放置", "拒绝放置"),
                             ("服务端记了丢出", "丢出 1 个物品"),
                             ("服务端记了受伤", "受伤 1.0")]:
            ok = needle in server_log
            print(f"    {'ok ' if ok else 'FAIL'} {name}（服务端侧）")
            if not ok:
                bad += 1

        if bad:
            print(f"\nFAILED（{bad} 项）")
            return 1
        print("\nALL PASS（工具规则 / 放置碰撞 / Q 丢弃 / 摔落伤害）")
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
