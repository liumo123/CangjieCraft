#!/usr/bin/env bash
# 用 cjc 直接构建（cjpm 当前在本机不可用，见 docs/02-工具链现状与修复.md）
#
# 用法:  bash scripts/build.sh
# 前置:  仓颉 SDK，默认 E:/Cangjie，可用 CANGJIE_HOME 覆盖

set -e

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CJ_HOME="${CANGJIE_HOME:-E:/Cangjie}"

if [ ! -x "$CJ_HOME/bin/cjc.exe" ] && [ ! -x "$CJ_HOME/bin/cjc" ]; then
    echo "[x] 找不到仓颉编译器: $CJ_HOME/bin/cjc" >&2
    echo "    请设置 CANGJIE_HOME 指向 SDK 根目录" >&2
    exit 1
fi

export CANGJIE_HOME="$CJ_HOME"
export PATH="$CJ_HOME/runtime/lib/windows_x86_64_cjnative:$CJ_HOME/bin:$CJ_HOME/tools/bin:$PATH"

echo "[1/2] mcproto -> staticlib"
mkdir -p "$ROOT/mcproto/build"
cjc --output-type=staticlib \
    -o "$ROOT/mcproto/build/libmcproto.a" \
    "$ROOT/mcproto/src/codec.cj" \
    "$ROOT/mcproto/src/status.cj"
echo "      ok: mcproto/build/libmcproto.a"

echo "[2/2] mcping -> exe"
mkdir -p "$ROOT/tools/mcping/build"
cjc --import-path "$ROOT/mcproto/build" \
    -L "$ROOT/mcproto/build" -l mcproto \
    --output-type=exe \
    -o "$ROOT/tools/mcping/build/mcping.exe" \
    "$ROOT/tools/mcping/src/main.cj"
echo "      ok: tools/mcping/build/mcping.exe"

echo
echo "构建完成。协议逻辑自检: python tests/run_m0_check.py"
