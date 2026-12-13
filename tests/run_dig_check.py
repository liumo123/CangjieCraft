"""挖方块这条链路的自测：挖掉 → 掉落 → 捡起 → 重登还在。

为什么单独一套：这条链路里有四个包（block_dig / ack / spawn_entity /
entity_metadata / collect）和两套编号（方块状态 id、物品 id），
任何一个错位都不会断线，只会表现成「方块挖了、东西没掉」或者
「掉了但捡起来是别的东西」。整套跑一遍才能确认。

做法：起一个干净的服务端，用 tools/ref/verify_dig.py 这个独立客户端去挖，
它不共享仓颉那边的任何编码假设。

用法:
    python tests/run_dig_check.py
    python tests/run_dig_check.py --port 25579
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
DIG = ROOT / "tools" / "ref" / "verify_dig.py"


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
    ap.add_argument("--port", type=int, default=25579)
    ap.add_argument("--host", default="127.0.0.1")
    args = ap.parse_args()

    for p in (SERVER, DIG):
        if not p.exists():
            print(f"[x] 找不到 {p}，先跑 bash scripts/build.sh")
            return 1
    if port_open(args.host, args.port):
        print(f"[x] 端口 {args.port} 已被占用，换一个 --port")
        return 1

    log_path = ROOT / "runtime" / "dig_check.log"
    log_path.parent.mkdir(exist_ok=True)
    log = open(log_path, "wb")

    print(f"[1] 启动服务端 :{args.port}")
    proc = subprocess.Popen([str(SERVER), "--port", str(args.port)],
                            stdout=log, stderr=subprocess.STDOUT)
    try:
        if not wait_port(args.host, args.port):
            print("[x] 服务端 10 秒内没有监听端口")
            print(log_path.read_text(encoding="utf-8", errors="replace"))
            return 1

        print("[2] 独立客户端挖一格草方块")
        r = subprocess.run([sys.executable, str(DIG), args.host, str(args.port)],
                           capture_output=True, text=True, timeout=120)
        out = r.stdout + r.stderr
        print(out.rstrip())

        print("[3] 断言")
        checks = [
            ("挖掉回 ack", "ack 序列 [6, 7]"),
            ("方块变空气", "状态 空气"),
            ("掉落泥土", "一个泥土（物品 id 28）"),
            ("被收走", "collect 收走实体"),
            ("进背包", "背包更新：第 36 格，1 个物品 28"),
            ("重登还是空气", "目标格状态 0"),
            ("对照格没被动", "旁边一格状态 9"),
            ("客户端自检通过", "RESULT ok"),
        ]
        bad = 0
        for name, needle in checks:
            ok = needle in out
            print(f"    {'ok ' if ok else 'FAIL'} {name}")
            if not ok:
                bad += 1

        server_log = log_path.read_text(encoding="utf-8", errors="replace")
        for name, needle in [("服务端记了挖掉", "挖掉 ("),
                             ("服务端记了捡起", "捡起物品 28")]:
            ok = needle in server_log
            print(f"    {'ok ' if ok else 'FAIL'} {name}（服务端侧）")
            if not ok:
                bad += 1

        if bad:
            print(f"\nFAILED（{bad} 项）")
            return 1
        print("\nALL PASS（挖方块 → 掉落 → 拾取）")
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
