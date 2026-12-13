"""把 Paper 1.21.1 抓包里的包体转成仓颉源文件。

用法：python tools/genconfig/gen.py [抓包目录] [输出文件]

抓包目录下的文件名是 <阶段>-<序号>-<包ID>.bin，是 tools/mcjoin --capture 落盘的产物。
脚本按序号取文件，不按文件名硬编码，这样重抓一次顺序变了也不会静默取错。

为什么原样回放：注册表条目里塞的是成套的 NBT 复合结构（生物群系的整套 worldgen
配置、附魔的等级曲线），手写等于把 vanilla 的数据生成再实现一遍。抓包里的字节是
1.21.1 协议 767 的真实值，逐字节还原比照文档猜可靠。
"""

import sys
from pathlib import Path

# Configuration 阶段（阶段号 3）：(序号, 包 ID, 常量名, 说明)
CONFIG_SEQ = [
    (3,  0x01, "PACKET_BRAND",            "Custom Payload / minecraft:brand"),
    (4,  0x0C, "PACKET_FEATURE_FLAGS",    "Feature Flags"),
    (6,  0x07, "PACKET_REG_BIOME",        "registry minecraft:worldgen/biome"),
    (7,  0x07, "PACKET_REG_CHAT_TYPE",    "registry minecraft:chat_type"),
    (8,  0x07, "PACKET_REG_TRIM_PATTERN", "registry minecraft:trim_pattern"),
    (9,  0x07, "PACKET_REG_TRIM_MATERIAL", "registry minecraft:trim_material"),
    (10, 0x07, "PACKET_REG_WOLF_VARIANT", "registry minecraft:wolf_variant"),
    (11, 0x07, "PACKET_REG_PAINTING_VARIANT", "registry minecraft:painting_variant"),
    (12, 0x07, "PACKET_REG_DIMENSION_TYPE", "registry minecraft:dimension_type"),
    (13, 0x07, "PACKET_REG_DAMAGE_TYPE",  "registry minecraft:damage_type"),
    (14, 0x07, "PACKET_REG_BANNER_PATTERN", "registry minecraft:banner_pattern"),
    (15, 0x07, "PACKET_REG_ENCHANTMENT",  "registry minecraft:enchantment"),
    (16, 0x07, "PACKET_REG_JUKEBOX_SONG", "registry minecraft:jukebox_song"),
    (17, 0x0D, "PACKET_TAGS",             "Update Tags"),
]

# Play 阶段（阶段号 4）回放的包。
# 跳过这几个：19(login) / 26(position) / 28(system_chat) / 29(player_info) /
# 35(spawn_position) / 48(map_chunk)。它们都跟我们的世界与玩家绑定，回放会串味：
# spawn_position 里是 Paper 的 (0,67,64)，照抄过去玩家死后重生就落进虚空。
PLAY_SEQ = [
    (20, 0x0B, "PLAY_DIFFICULTY",     "Set Difficulty"),
    (21, 0x38, "PLAY_ABILITIES",      "Player Abilities"),
    (22, 0x53, "PLAY_HELD_ITEM",      "Set Held Item"),
    (23, 0x77, "PLAY_DECLARE_RECIPES", "Declare Recipes"),
    (24, 0x1F, "PLAY_ENTITY_STATUS",  "Entity Event"),
    (25, 0x41, "PLAY_UNLOCK_RECIPES", "Unlock Recipes"),
    (27, 0x4B, "PLAY_SERVER_DATA",    "Server Data"),
    (30, 0x55, "PLAY_VIEW_DISTANCE",  "Update View Distance"),
    (31, 0x62, "PLAY_SIM_DISTANCE",   "Simulation Distance"),
    (32, 0x54, "PLAY_VIEW_POSITION",  "Set Center Chunk"),
    (33, 0x25, "PLAY_WORLD_BORDER",   "Initialize World Border"),
    (34, 0x64, "PLAY_UPDATE_TIME",    "Update Time"),
    (36, 0x22, "PLAY_GAME_STATE",     "Game Event"),
    (37, 0x71, "PLAY_TICKING_STATE",  "Set Ticking State"),
    (38, 0x72, "PLAY_STEP_TICK",      "Step Tick"),
    (39, 0x13, "PLAY_WINDOW_ITEMS",   "Set Container Content"),
    (40, 0x15, "PLAY_SET_SLOT",       "Set Container Slot"),
    (41, 0x11, "PLAY_COMMANDS",       "Declare Commands"),
    (42, 0x58, "PLAY_ENTITY_META",    "Set Entity Metadata"),
    (43, 0x75, "PLAY_ATTRIBUTES",     "Update Attributes"),
    (44, 0x74, "PLAY_ADVANCEMENTS",   "Update Advancements"),
    (45, 0x5D, "PLAY_UPDATE_HEALTH",  "Set Health"),
    (46, 0x5C, "PLAY_EXPERIENCE",     "Set Experience"),
    (47, 0x68, "PLAY_SOUND",          "Sound Effect"),
]

HEADER = """package server

import std.collection.*

/*
 * 服务端要发出去的数据包，从 Paper 1.21.1 build 133 的抓包原样带回。
 *
 * 本文件由 tools/genconfig/gen.py 生成，不要手改。要改数据请重新抓包再跑生成器。
 *
 * 为什么不手写：注册表条目里是成套的 NBT（生物群系的整套 worldgen 配置、附魔的
 * 等级曲线），手写等于把 vanilla 的数据生成重新实现一遍。这里存的是 1.21.1
 * 协议 767 的真实字节，逐字节还原比照文档猜可靠。
 *
 * 每个常量对应抓包里 <阶段>-<序号>-<包ID>.bin 的原始包体（不含 VarInt 包长与包 ID）。
 */

"""

CONFIG_FN = """
/** Configuration 阶段要发的包：(包 ID, 包体)。顺序照 Paper 抄。 */
public func configPackets(): Array<(Int64, Array<UInt8>)> {
    let out = ArrayList<(Int64, Array<UInt8>)>()
"""

PLAY_FN = """
/**
 * Play 阶段要回放的包：(抓包序号, 包 ID, 包体)。
 *
 * 序号一起返回，是因为进游戏这一串包的先后顺序会影响客户端行为：
 * Game Event 里有一条「关卡加载完成」，发早了客户端还在等区块，发晚了加载界面不动。
 */
public func playPackets(): Array<(Int64, Int64, Array<UInt8>)> {
    let out = ArrayList<(Int64, Int64, Array<UInt8>)>()
"""

TAIL = """    return out.toArray()
}

/** 十六进制串转字节。仓颉没有内置 hex 解码，两行循环比引 std 更省事。 */
func hexBytes(s: String): Array<UInt8> {
    let raw = s.toArray()
    let n = raw.size / 2
    let out = Array<UInt8>(n, repeat: 0)
    var i = 0
    while (i < n) {
        let hi = hexDigit(raw[i * 2])
        let lo = hexDigit(raw[i * 2 + 1])
        out[i] = UInt8(hi * 16 + lo)
        i = i + 1
    }
    return out
}

func hexDigit(c: UInt8): Int64 {
    if (c >= 0x30u8 && c <= 0x39u8) {
        return Int64(c - 0x30u8)
    }
    if (c >= 0x61u8 && c <= 0x66u8) {
        return Int64(c - 0x61u8) + 10
    }
    if (c >= 0x41u8 && c <= 0x46u8) {
        return Int64(c - 0x41u8) + 10
    }
    return 0
}
"""


def load(cap: Path, stage: int, seq: int):
    hits = list(cap.glob(f"{stage}-{seq}-*.bin"))
    if len(hits) != 1:
        raise SystemExit(f"阶段 {stage} 序号 {seq} 匹配到 {len(hits)} 个文件，应恰好 1 个：{hits}")
    return hits[0], hits[0].read_bytes()


def main():
    cap = Path(sys.argv[1] if len(sys.argv) > 1 else "runtime/capture")
    out = Path(sys.argv[2] if len(sys.argv) > 2 else "server/src/config_data.cj")

    parts = [HEADER]
    total = 0
    for stage, table in ((3, CONFIG_SEQ), (4, PLAY_SEQ)):
        for seq, pid, const, desc in table:
            f, data = load(cap, stage, seq)
            total += len(data)
            parts.append(f"/** {desc}（{len(data)} 字节，包 ID 0x{pid:02x}，来自 {f.name}） */\n")
            parts.append(f'let {const} = "{data.hex()}"\n\n')

    parts.append(CONFIG_FN)
    for seq, pid, const, desc in CONFIG_SEQ:
        parts.append(f"    out.add((0x{pid:02x}, hexBytes({const})))\n")
    parts.append("    return out.toArray()\n}\n")

    parts.append(PLAY_FN)
    for seq, pid, const, desc in PLAY_SEQ:
        parts.append(f"    out.add(({seq}, 0x{pid:02x}, hexBytes({const})))\n")
    parts.append(TAIL)

    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text("".join(parts), encoding="utf-8")
    n = len(CONFIG_SEQ) + len(PLAY_SEQ)
    print(f"生成 {out}：{n} 个包（config {len(CONFIG_SEQ)} + play {len(PLAY_SEQ)}），"
          f"原始数据 {total} 字节，源码 {out.stat().st_size} 字节")


if __name__ == "__main__":
    main()
