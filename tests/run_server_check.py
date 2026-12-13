"""对仓颉自己的服务端跑一遍完整链路。

M2 的验收是「原版客户端能连上、站平地、能走动」。原版客户端没法塞进自动化里，
所以这里退一步：用 mcjoin 这个协议探针当客户端，把「连上、进服、收地形、站一会儿」
四件事串起来跑。探针能过，说明协议侧没有硬伤；剩下的事情（客户端渲染、物理、手感）
只能靠人开游戏验。

和 run_paper_live.py 的分工：
    run_paper_live.py  验证「我的解析器 ↔ 真服务端」
    run_server_check.py 验证「我的编码器 ↔ 我的解析器」

两边都过，才说明服务端发的东西是真能被这套解析器接受的；两个都只过一边，
说明有地方自洽但不合规。

用法:
    python tests/run_server_check.py
    python tests/run_server_check.py --stay 30 --port 25577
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
MCJOIN = ROOT / "tools" / "mcjoin" / "build" / "mcjoin.exe"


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
    ap.add_argument("--port", type=int, default=25577)
    ap.add_argument("--stay", type=int, default=8)
    ap.add_argument("--host", default="127.0.0.1")
    args = ap.parse_args()

    if not SERVER.exists():
        print(f"[x] 找不到 {SERVER}，先跑 bash scripts/build.sh")
        return 1
    if not MCJOIN.exists():
        print(f"[x] 找不到 {MCJOIN}，先跑 bash scripts/build.sh")
        return 1
    if port_open(args.host, args.port):
        print(f"[x] 端口 {args.port} 已被占用，换一个 --port")
        return 1

    log_path = ROOT / "runtime" / "server_check.log"
    log_path.parent.mkdir(exist_ok=True)
    log = open(log_path, "wb")

    print(f"[1] 启动服务端 :{args.port}")
    proc = subprocess.Popen(
        [str(SERVER), "--port", str(args.port)],
        stdout=log,
        stderr=subprocess.STDOUT,
    )
    try:
        if not wait_port(args.host, args.port):
            print("[x] 服务端 10 秒内没有监听端口")
            print(log_path.read_text(encoding="utf-8", errors="replace"))
            return 1

        print(f"[2] 探针连入，停留 {args.stay} 秒")
        r = subprocess.run(
            [str(MCJOIN), args.host, str(args.port), "Bot", "--protocol", "767",
             "--stay", str(args.stay)],
            capture_output=True,
            text=True,
            timeout=args.stay + 60,
        )
        out = r.stdout + r.stderr
        print(out.rstrip())

        print("[3] 断言")
        checks = [
            ("进服", "JOIN_REST rest=0"),
            ("区块段数", "sections=24"),
            ("非空段", "non_empty=1"),
            ("地形拿到", "MILESTONE join_game + chunk_data 都拿到了"),
            ("停留未断线", "STAY done"),
            ("探针收尾", "RESULT ok"),
        ]
        bad = 0
        for name, needle in checks:
            ok = needle in out
            print(f"    {'ok ' if ok else 'FAIL'} {name}")
            if not ok:
                bad += 1

        # 一套配置包 = 11 张注册表 + brand + feature flags + tags。
        # 少一张真客户端不一定当场断，但会等到用的时候才炸，所以这里数一下。
        cfg_packets = out.count("CONFIG registry_data") + out.count("CONFIG tags")
        for name, ok in [("配置包数量（>=12）", cfg_packets >= 12)]:
            print(f"    {'ok ' if ok else 'FAIL'} {name}（实际 {cfg_packets}）")
            if not ok:
                bad += 1

        # 服务端侧也要有对应的痕迹，不然「客户端过了」可能只是假象
        server_log = log_path.read_text(encoding="utf-8", errors="replace")
        for name, needle in [("服务端进 Play", "进入 Play"),
                             ("服务端发区块", "已发送 81 个区块")]:
            ok = needle in server_log
            print(f"    {'ok ' if ok else 'FAIL'} {name}（服务端侧）")
            if not ok:
                bad += 1

        if bad:
            print(f"\nFAILED（{bad} 项）")
            return 1
        print("\nALL PASS（仓颉服务端自测）")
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
