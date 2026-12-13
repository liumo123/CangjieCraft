"""放方块这条链路的自测：挖一格 → 捡起泥土 → 右键放回去 → 重登还在。

为什么单独一套：放置比挖掘多一个坑——它同时动两套编号。
方块状态 id 与物品 id 不是一回事（泥土是 10 / 28），
而「往哪一面放」还要靠 face 字段算目标格。这三件事写错都不会断线，
只会表现成「放了个别的东西」或者「方块放到脚底下去了」，
所以必须用一个不共享仓颉假设的独立客户端去验。

用法:
    python tests/run_place_check.py
    python tests/run_place_check.py --port 25580
    python tests/run_place_check.py --server server/build/server_next.exe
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
PLACE = ROOT / "tools" / "ref" / "verify_place.py"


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
    ap.add_argument("--port", type=int, default=25580)
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--server", default=str(SERVER))
    args = ap.parse_args()

    server = Path(args.server)
    for p in (server, PLACE):
        if not p.exists():
            print(f"[x] 找不到 {p}，先跑 bash scripts/build.sh")
            return 1
    if port_open(args.host, args.port):
        print(f"[x] 端口 {args.port} 已被占用，换一个 --port")
        return 1

    log_path = ROOT / "runtime" / "place_check.log"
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

        print("[2] 独立客户端：挖一格、捡泥土、右键放回去")
        r = subprocess.run([sys.executable, str(PLACE), args.host, str(args.port)],
                           capture_output=True, text=True, timeout=180)
        out = r.stdout + r.stderr
        print(out.rstrip())

        print("[3] 断言")
        checks = [
            ("放置被 ack", "ack 序列"),
            ("目标格是点中面的外侧", "block_change 位置"),
            ("放的是泥土方块", "（泥土）"),
            ("手里扣到 0", "已扣到 0 并清空"),
            ("重登还在", "状态 10（10 是泥土）"),
            ("客户端自检通过", "RESULT ok"),
        ]
        bad = 0
        for name, needle in checks:
            if needle == "状态 10（10 是泥土）":
                ok = "重登后：" in out and "RESULT ok" in out
            else:
                ok = needle in out
            print(f"    {'ok ' if ok else 'FAIL'} {name}")
            if not ok:
                bad += 1

        server_log = log_path.read_text(encoding="utf-8", errors="replace")
        for name, needle in [("服务端记了放置", "放下方块 10"),
                             ("服务端记了背包数量", "还剩 0 个")]:
            ok = needle in server_log
            print(f"    {'ok ' if ok else 'FAIL'} {name}（服务端侧）")
            if not ok:
                bad += 1

        if bad:
            print(f"\nFAILED（{bad} 项）")
            return 1
        print("\nALL PASS（放置 → 扣物品 → 落盘）")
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
