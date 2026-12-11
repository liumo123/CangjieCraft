#!/usr/bin/env python3
"""仓颉产物的端到端验证（M0 验收）。

与 run_m0_check.py 的分工：
  run_m0_check.py     验证「协议算法」——不需要仓颉运行时，纯 Python 等价实现
  run_cangjie_e2e.py  验证「仓颉产物」——跑真实的 mcping.exe，对 mock 与真实服务器

跑法:
    python tests/run_cangjie_e2e.py            # 只测 mock（离线，必过）
    python tests/run_cangjie_e2e.py --real     # 追加真实服务器差分测试（需外网）
"""

from __future__ import annotations

import argparse
import socket
import subprocess
import sys
import threading
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tests"))
sys.path.insert(0, str(ROOT / "tools" / "ref"))

import mock_server  # noqa: E402
import mcping_ref  # noqa: E402

MCPING = ROOT / "tools" / "mcping" / "build" / ("mcping.exe" if sys.platform == "win32" else "mcping")


def run_mcping(host: str, port: int, timeout: float = 20.0) -> tuple[int, str, str]:
    proc = subprocess.run(
        [str(MCPING), host, str(port)],
        capture_output=True,
        timeout=timeout,
        encoding="utf-8",
        errors="replace",
    )
    return proc.returncode, proc.stdout or "", proc.stderr or ""


def start_mock(port: int) -> threading.Thread:
    """主线程 bind/listen，后台线程 accept —— 保证 spawn 时端口已就绪。"""
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", port))
    srv.listen(1)

    def serve() -> None:
        try:
            conn, _ = srv.accept()
            with conn:
                conn.settimeout(10)
                mock_server.handle(conn, "cangjie")
        finally:
            srv.close()

    t = threading.Thread(target=serve, daemon=True)
    t.start()
    return t


def check_mock() -> list[str]:
    fails = []
    port = 25566
    t = start_mock(port)
    try:
        rc, out, err = run_mcping("127.0.0.1", port)
    finally:
        t.join(timeout=5)

    if rc != 0:
        fails.append(f"mcping 对 mock 返回 rc={rc}, stderr={err.strip()[:200]}")
    if "CangjieCraft mock" not in out:
        fails.append(f"输出里没有 mock 的 MOTD，实际: {out.strip()[:200]}")
    if "<-" not in out:
        fails.append("输出里没有延迟行")
    print(f"    rc={rc}")
    print(f"    输出: {out.strip()[:200]}")
    return fails


def check_real(host: str = "mc.hypixel.net", port: int = 25565) -> list[str]:
    """差分测试：仓颉 exe 与 Python 参照实现对同一台服务器，语义必须一致。"""
    fails = []
    try:
        rc, out, err = run_mcping(host, port)
    except subprocess.TimeoutExpired:
        return [f"mcping 连接 {host} 超时（可能是网络不通）"]

    if rc != 0:
        return [f"mcping 对真实服务器返回 rc={rc}, stderr={err.strip()[:200]}"]
    if '"version"' not in out:
        fails.append(f"真实服务器返回里没有 version 字段: {out.strip()[:200]}")

    try:
        _, ref_payload = mcping_ref.server_list_ping(host, port)
    except Exception as exc:  # noqa: BLE001
        print(f"    (跳过差分：参照实现连不上 {type(exc).__name__})")
        print(f"    输出: {out.strip()[:200]}")
        return fails

    # 只比对稳定字段：version.name / version.protocol / players.max。
    # online 人数在两次调用之间会变（真实服务器一直在动），不能用来判等。
    import json

    def parse_json_line(text: str) -> dict | None:
        for line in text.splitlines():
            line = line.strip()
            if line.startswith("{"):
                try:
                    return json.loads(line)
                except json.JSONDecodeError:
                    continue
        return None

    got, ref = parse_json_line(out), parse_json_line(ref_payload)
    if got is None:
        return [f"仓颉输出里解析不出 JSON: {out.strip()[:200]}"]
    if ref is None:
        print("    (跳过差分：参照实现返回的不是 JSON)")
        return fails

    for path in (("version", "name"), ("version", "protocol"), ("players", "max")):
        a = got.get(path[0], {})
        b = ref.get(path[0], {})
        a = a.get(path[1]) if isinstance(a, dict) else None
        b = b.get(path[1]) if isinstance(b, dict) else None
        if a != b:
            fails.append(f"{'.'.join(path)} 不一致：cangjie={a!r} python={b!r}")

    print(f"    差分一致: version.name={got.get('version', {}).get('name')!r}, "
          f"protocol={got.get('version', {}).get('protocol')}, "
          f"max={got.get('players', {}).get('max')}")
    return fails


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--real", action="store_true", help="追加真实服务器差分测试")
    args = ap.parse_args()

    if not MCPING.exists():
        print(f"[x] 找不到 {MCPING}，先跑 bash scripts/build.sh", file=sys.stderr)
        return 1

    print(f"[使用] {MCPING.relative_to(ROOT)}")

    print("[1/2] mcping.exe -> mock 服务端")
    fails = check_mock()

    if args.real:
        print("[2/2] mcping.exe -> mc.hypixel.net（差分）")
        fails += check_real()
    else:
        print("[2/2] 真实服务器测试已跳过（加 --real 开启）")

    if fails:
        print("\nFAILED:")
        for f in fails:
            print(f"  - {f}")
        return 1
    print("\nALL PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
