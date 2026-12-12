#!/usr/bin/env python3
"""登录链路测试：mock 服务端 + 真实仓颉产物 mcjoin.exe。

三种情形分开跑，因为它们坏掉时的样子完全不同：
  A 阈值 256：所有收包都小于阈值，走「未压缩长度 = 0」分支
  B 阈值 4：Login Success 与配置包都被压缩，走 inflate 分支
  C 阈值 4 + 谎报解压后长度：客户端必须拒绝，而不是拿着被截断的数据继续跑

判据是 mcjoin 的逐包输出与 mock 的旁证日志两边对得上，而不是只看退出码。

跑法: python tests/run_login_check.py
"""

from __future__ import annotations

import socket
import subprocess
import sys
import threading
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tests"))

import mock_login  # noqa: E402

MCJOIN = ROOT / "tools" / "mcjoin" / "build" / ("mcjoin.exe" if sys.platform == "win32" else "mcjoin")


def run_case(threshold: int, corrupt: bool) -> tuple[subprocess.CompletedProcess, list[str], list[str]]:
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    srv.listen(1)
    port = srv.getsockname()[1]

    log: list[str] = []
    errors: list[str] = []

    def worker() -> None:
        try:
            mock_login.serve(srv, threshold, corrupt, log)
        except Exception as exc:  # noqa: BLE001
            errors.append(f"{type(exc).__name__}: {exc}")
        finally:
            srv.close()

    t = threading.Thread(target=worker, daemon=True)
    t.start()
    proc = subprocess.run([str(MCJOIN), "127.0.0.1", str(port), "Bot", "--protocol", "767"],
                          capture_output=True, encoding="utf-8", errors="replace", timeout=60)
    t.join(timeout=15)
    return proc, log, errors


def stat_of(out: str, key: str) -> int:
    for line in out.splitlines():
        if line.startswith("STAT "):
            for part in line.split()[1:]:
                k, _, v = part.partition("=")
                if k == key:
                    return int(v)
    return -1


def check_normal(name: str, threshold: int, want_compressed_min: int) -> list[str]:
    proc, log, errors = run_case(threshold, corrupt=False)
    fails = []
    if proc.returncode != 0:
        fails.append(f"{name}: rc={proc.returncode} {proc.stdout.strip()[:300]}")
        return fails
    out = proc.stdout
    for needle in ("SENT login_start", "LOGIN_OK name=Bot", "ACK login_acknowledged",
                   "SENT client_settings", "SENT known_packs",
                   "ACK finish_configuration", "CONFIG_DONE", "PLAY_REACHED",
                   "JOIN_REST rest=0", "CHUNK x=0 z=0"):
        if needle not in out:
            fails.append(f"{name}: 输出缺少「{needle}」")
    if f"COMPRESSION {threshold}" not in out:
        fails.append(f"{name}: 未打印 COMPRESSION {threshold}")
    if errors:
        fails.append(f"{name}: mock 侧异常 {errors[0]}")
    # log 里是整行文本（如 "MOCK client_settings locale=en_us"），所以按前缀匹配而不是全等
    for needle in ("MOCK ack_login", "MOCK client_settings", "MOCK client_known_packs",
                   "MOCK ack_config", "MOCK play_join_game", "MOCK play_chunk_data"):
        if not any(ln.startswith(needle) for ln in log):
            fails.append(f"{name}: mock 未记录「{needle}」")

    comp = stat_of(out, "compressed")
    plain = stat_of(out, "plain")
    if comp < want_compressed_min:
        fails.append(f"{name}: 压缩帧数 {comp}，期望 >= {want_compressed_min}")
    if plain < 2:
        fails.append(f"{name}: 未压缩帧数 {plain}，期望 >= 2")
    if not fails:
        print(f"    ok {name:26s} compressed={comp} plain={plain}")
    return fails


def check_corrupt() -> list[str]:
    proc, _log, _errors = run_case(threshold=4, corrupt=True)
    out = proc.stdout
    if proc.returncode == 0:
        return ["谎报长度: 客户端竟以 rc=0 结束"]
    if "解压长度不符" not in out:
        return [f"谎报长度: 未给出长度校验错误，实际输出 {out.strip()[:200]}"]
    print(f"    ok 拒绝 谎报解压长度            rc={proc.returncode}")
    return []


def main() -> int:
    if not MCJOIN.exists():
        print(f"[x] 找不到 {MCJOIN}，先跑 bash scripts/build.sh", file=sys.stderr)
        return 1

    fails: list[str] = []
    # A：阈值 256，收包全在阈值以下
    fails += check_normal("threshold-256", 256, want_compressed_min=0)
    # B：阈值 4，Login Success 与配置包必须解压
    fails += check_normal("threshold-4", 4, want_compressed_min=4)
    # C：谎报解压后长度
    fails += check_corrupt()

    if fails:
        print("\nFAILED:")
        for f in fails:
            print(f"  - {f}")
        return 1
    print("\nALL PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
