#!/usr/bin/env bash
# 用 cjc 直接构建（cjpm 在 1.2.1 上已可用，但直编更适合本机快速验证与交叉编译）
#
# 用法:  bash scripts/build.sh
# 前置:  仓颉 SDK 1.2.1+，默认 E:/Cangjie，可用 CANGJIE_HOME 覆盖

set -e

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CJ_HOME="${CANGJIE_HOME:-E:/Cangjie}"
STEPS=9

if [ ! -x "$CJ_HOME/bin/cjc.exe" ] && [ ! -x "$CJ_HOME/bin/cjc" ]; then
    echo "[x] 找不到仓颉编译器: $CJ_HOME/bin/cjc" >&2
    echo "    请设置 CANGJIE_HOME 指向 SDK 根目录" >&2
    exit 1
fi

export CANGJIE_HOME="$CJ_HOME"
export PATH="$CJ_HOME/runtime/lib/windows_x86_64_cjnative:$CJ_HOME/bin:$CJ_HOME/tools/bin:$PATH"

echo "[1/$STEPS] mcproto -> staticlib"
mkdir -p "$ROOT/mcproto/build"
cjc --output-type=staticlib \
    -o "$ROOT/mcproto/build/libmcproto.a" \
    "$ROOT/mcproto/src/codec.cj" \
    "$ROOT/mcproto/src/status.cj" \
    "$ROOT/mcproto/src/zlib.cj" \
    "$ROOT/mcproto/src/nbt.cj" \
    "$ROOT/mcproto/src/chunk.cj" \
    "$ROOT/mcproto/src/chunk_write.cj" \
    "$ROOT/mcproto/src/conn.cj" \
    "$ROOT/mcproto/src/digest.cj"
echo "      ok: mcproto/build/libmcproto.a"

build_tool() {
    local name="$1"
    local step="$2"
    echo "[$step/$STEPS] $name -> exe"
    mkdir -p "$ROOT/tools/$name/build"
    cjc --import-path "$ROOT/mcproto/build" \
        -L "$ROOT/mcproto/build" -l mcproto \
        --output-type=exe \
        -o "$ROOT/tools/$name/build/$name.exe" \
        "$ROOT/tools/$name/src/main.cj"
    echo "      ok: tools/$name/build/$name.exe"
}

build_tool mcping 2
build_tool zlibcheck 3
build_tool nbtcheck 4
build_tool chunkcheck 5
build_tool mcjoin 6
build_tool hashcheck 7
build_tool regdump 8

echo "[9/$STEPS] server -> exe"
mkdir -p "$ROOT/server/build"
cjc --import-path "$ROOT/mcproto/build" \
    -L "$ROOT/mcproto/build" -l mcproto \
    --output-type=exe \
    -o "$ROOT/server/build/server.exe" \
    "$ROOT/server/src/main.cj" \
    "$ROOT/server/src/log.cj" \
    "$ROOT/server/src/packets.cj" \
    "$ROOT/server/src/config_data.cj" \
    "$ROOT/server/src/session.cj" \
    "$ROOT/server/src/world.cj"
echo "      ok: server/build/server.exe"

echo
echo "构建完成。"
echo "  协议逻辑自检: python tests/run_m0_check.py"
echo "  产物端到端:   python tests/run_cangjie_e2e.py --real"
echo "  inflate 差分: python tests/run_zlib_check.py"
echo "  NBT 往返差分: python tests/run_nbt_check.py"
echo "  区块容器差分: python tests/run_chunk_check.py"
echo "  登录链路:     python tests/run_login_check.py"
echo "  摘要/UUID:    python tests/run_md5_check.py"
echo "  挖方块链路:   python tests/run_dig_check.py"
echo "  放方块链路:   python tests/run_place_check.py"
echo "  行为规则:     python tests/run_actions_check.py"
echo "  死亡与重生:   python tests/run_death_check.py"
echo "  掉落物物理:   python tests/run_items_check.py"
echo "  真实服务端:   python tests/run_paper_live.py"
echo "  自建服务端:   python tests/run_server_check.py"
