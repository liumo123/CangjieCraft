"""
对着真实的 Paper 服务端跑一遍完整登录链路。

这是唯一一条「不用 mock」的验证：前面几套测试证明的是「我的解析器和我的编码器彼此一致」，
这一套证明的是「我的解析器和服务端真实字节一致」。两者缺一不可。

服务端要自己起（见 docs/04-本地服务端.md）。脚本只检测端口，不负责拉进程：
自动拉起一个 49MB 的 JVM 会让这套测试变得又慢又脆，不适合放进常规回归。

用法:
    python tests/run_paper_live.py            # 连 127.0.0.1:25565
    python tests/run_paper_live.py --port 25566
"""

from __future__ import annotations

import argparse
import socket
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MCJOIN = ROOT / "tools" / "mcjoin" / "build" / "mcjoin.exe"
PROTOCOL = 767  # 1.21.1


def port_open(host: str, port: int, timeout: float = 0.5) -> bool:
    try:
        with socket.create_connection((host, port), timeout=timeout):
            return True
    except OSError:
        return False


def field(line: str, key: str) -> str:
    """从 `KEY a=1 b=2` 这种行里取某个字段。"""
    for part in line.split():
        if part.startswith(key + "="):
            return part[len(key) + 1 :]
    return ""


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=25565)
    ap.add_argument("--name", default="CjProbe")
    ap.add_argument("--timeout", type=int, default=120)
    args = ap.parse_args()

    if not MCJOIN.exists():
        print(f"[跳过] 找不到 {MCJOIN}，先跑 scripts/build.sh")
        return 0

    if not port_open(args.host, args.port):
        print(f"[跳过] {args.host}:{args.port} 没有服务端在跑")
        print("       起法见 docs/04-本地服务端.md（java -jar paper-1.21.1-*.jar --nogui）")
        return 0

    print(f"[1] 连接 {args.host}:{args.port}，昵称 {args.name}")
    try:
        proc = subprocess.run(
            [str(MCJOIN), args.host, str(args.port), args.name,
             "--protocol", str(PROTOCOL), "--max-packets", "500"],
            capture_output=True, text=True, timeout=args.timeout, encoding="utf-8",
            errors="replace",
        )
    except subprocess.TimeoutExpired:
        return _fail([f"mcjoin 超过 {args.timeout}s 未结束（可能卡在等包）"])

    out = proc.stdout or ""
    lines = out.splitlines()
    fails: list[str] = []

    def find(prefix: str) -> str:
        for ln in lines:
            if ln.startswith(prefix):
                return ln
        return ""

    if proc.returncode != 0:
        fails.append(f"mcjoin 退出码 {proc.returncode}（期望 0）")

    # 服务端是否真的开了压缩：Paper 默认 256，这一条能确认压缩路径被走到
    comp = find("COMPRESSION ")
    if comp:
        print(f"    ok 压缩阈值 {comp.split()[-1]}")

    join = find("JOIN_GAME ")
    if not join:
        fails.append("没有收到 Join Game（0x2B）")
    else:
        print(f"    ok Join Game")

    # 字段表对不对，只看这一条：包体是否被精确消费完
    rest = find("JOIN_REST ")
    if not rest:
        fails.append("Join Game 没有打印剩余字节数")
    elif field(rest, "rest") != "0":
        fails.append(f"Join Game 字段表不匹配：{rest}（rest 必须为 0）")
    else:
        print(f"    ok 字段表对齐 rest=0")

    world = find("JOIN_WORLD ")
    if world:
        dim = field(world, "dim")
        if not dim.startswith("minecraft:"):
            fails.append(f"维度名异常：{dim!r}")
        else:
            print(f"    ok 维度 {dim}，种子 {field(world, 'seed')}")
    else:
        fails.append("没有打印维度信息")

    chunk = find("CHUNK ")
    if not chunk:
        fails.append("没有收到 Chunk Data（0x27）")
    else:
        sections = field(chunk, "sections")
        # 1.21.1 主世界 -64..320，共 24 段
        if sections != "24":
            fails.append(f"section 数 {sections}（1.21.1 主世界应为 24）")
        else:
            print(f"    ok chunk {field(chunk, 'x')},{field(chunk, 'z')} 共 24 段，"
                  f"非空 {field(chunk, 'non_empty')} 段")

    # 解析完 chunkData 后剩余长度必须为 0，否则说明有段被多读或少读
    if find("CHUNK_PARSE_ERROR"):
        fails.append(find("CHUNK_PARSE_ERROR"))

    if find("RESULT ok") == "":
        fails.append(f"没有 RESULT ok，末尾：{lines[-1] if lines else '(无输出)'}")

    tail = find("STAT ")
    if tail:
        print(f"    ok {tail}")

    if fails:
        return _fail(fails)
    print("\nALL PASS（真实服务端往返）")
    return 0


def _fail(items: list[str]) -> int:
    print()
    for it in items:
        print(f"  FAIL {it}")
    return 1


if __name__ == "__main__":
    sys.exit(main())
