"""掉落物的重力 / 落地 / 合堆 / 寿命。

这四条都是「不做也能玩，但一眼能看出不对」的东西：
东西浮在半空、两堆并排不动、地上的东西永不消失、虚空扣血像秒杀。
服务端带 --item-life 2 启动，寿命测试才等得起。

用法:
    python tests/run_items_check.py
    python tests/run_items_check.py --server server/build/server_next.exe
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
ITEMS = ROOT / "tools" / "ref" / "verify_items.py"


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
    ap.add_argument("--port", type=int, default=25585)
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--server", default=str(SERVER))
    args = ap.parse_args()

    server = Path(args.server)
    for p in (server, ITEMS):
        if not p.exists():
            print(f"[x] 找不到 {p}，先跑 bash scripts/build.sh")
            return 1
    if port_open(args.host, args.port):
        print(f"[x] 端口 {args.port} 已被占用，换一个 --port")
        return 1

    log_path = ROOT / "runtime" / "items_check.log"
    log_path.parent.mkdir(exist_ok=True)
    log = open(log_path, "wb")

    print(f"[1] 启动服务端 {server.name} :{args.port}（生存 + 掉落物寿命 2 秒）")
    proc = subprocess.Popen([str(server), "--port", str(args.port),
                             "--gamemode", "survival", "--item-life", "2"],
                            stdout=log, stderr=subprocess.STDOUT)
    try:
        if not wait_port(args.host, args.port):
            print("[x] 服务端 10 秒内没有监听端口")
            print(log_path.read_text(encoding="utf-8", errors="replace"))
            return 1

        print("[2] 独立客户端观察掉落物")
        r = subprocess.run([sys.executable, str(ITEMS), args.host, str(args.port)],
                           capture_output=True, text=True, timeout=180)
        out = r.stdout + r.stderr
        print(out.rstrip())

        print("[3] 断言")
        checks = [
            ("丢出的物品会下落", "位移包"),
            ("落在了方块顶面", "落地："),
            ("寿命到了会消失", "是否被移除 = True"),
            ("两格各生成一个实体", "出现数量 2 = True"),
            ("合并是靠位移飞过去", "位移"),
            ("虚空扣血按时间节流", "扣血包"),
            ("客户端自检通过", "RESULT ok"),
        ]
        bad = 0
        for name, needle in checks:
            ok = needle in out
            print(f"    {'ok ' if ok else 'FAIL'} {name}")
            if not ok:
                bad += 1

        server_log = log_path.read_text(encoding="utf-8", errors="replace")
        for name, needle in [("服务端记了寿命到期", "到寿命，消失")]:
            ok = needle in server_log
            print(f"    {'ok ' if ok else 'FAIL'} {name}（服务端侧）")
            if not ok:
                bad += 1

        if bad:
            print(f"\nFAILED（{bad} 项）")
            return 1
        print("\nALL PASS（重力 / 落地 / 合堆 / 寿命 / 虚空节流）")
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
