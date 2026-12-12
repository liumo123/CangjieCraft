package server

import std.collection.*
import mcproto.*

/*
 * Configuration 阶段的 Registry Data。
 *
 * 客户端进服前必须知道「维度类型长什么样」「生物群系有哪些」。这两张表在 1.20.2 之后
 * 不再编在客户端里，改由服务端在 Configuration 阶段下发，缺一条客户端就会在
 * Finish Configuration 时断开，报的错还很含糊。
 *
 * 这里只发 M2 真正用到的三张：
 *   minecraft:dimension_type     —— 决定了世界高度、有没有天空光、下界传送门怎么算
 *   minecraft:worldgen/biome     —— 区块里的生物群系调色板靠它索引
 *   minecraft:chat_type          —— 玩家列表和聊天要用
 *
 * 字段值照 1.21.1 真实服务端下发的内容抄，结构本身按 wiki.vg 的说明写。
 * 少发的表（damage_type、trim、enchantment 等）在 M2 用不到，等真客户端报错再补。
 */

func dimTypeOverworld(): Nbt {
    let spawnLight = NbtCompound([
        ("type", NbtString("minecraft:uniform")),
        ("max_inclusive", NbtInt(7)),
        ("min_inclusive", NbtInt(0))
    ])
    return NbtCompound([
        ("piglin_safe", NbtByte(0)),
        ("natural", NbtByte(1)),
        ("ambient_light", NbtFloat(0.0)),
        ("infiniburn", NbtString("#minecraft:infiniburn_overworld")),
        ("respawn_anchor_works", NbtByte(1)),
        ("has_skylight", NbtByte(1)),
        ("bed_works", NbtByte(1)),
        ("effects", NbtString("minecraft:overworld")),
        ("has_raids", NbtByte(1)),
        ("min_y", NbtInt(-64)),
        ("height", NbtInt(384)),
        ("logical_height", NbtInt(384)),
        ("coordinate_scale", NbtDouble(1.0)),
        ("ultrawarm", NbtByte(0)),
        ("has_ceiling", NbtByte(0)),
        ("monster_spawn_light_level", spawnLight),
        ("monster_spawn_block_light_limit", NbtInt(0))
    ])
}

func biomePlains(): Nbt {
    let mood = NbtCompound([
        ("offset", NbtDouble(2.0)),
        ("sound", NbtString("minecraft:ambient.cave")),
        ("block_search_extent", NbtInt(8)),
        ("tick_delay", NbtInt(6000))
    ])
    let effects = NbtCompound([
        ("water_fog_color", NbtInt(329011)),
        ("water_color", NbtInt(4159204)),
        ("fog_color", NbtInt(12638463)),
        ("mood_sound", mood),
        ("sky_color", NbtInt(7907327))
    ])
    return NbtCompound([
        ("temperature", NbtFloat(0.8)),
        ("downfall", NbtFloat(0.4)),
        ("effects", effects),
        ("has_precipitation", NbtByte(1))
    ])
}

func chatTypeChat(): Nbt {
    let params = NbtList(8, [NbtString("sender"), NbtString("content")])
    let chat = NbtCompound([
        ("translation_key", NbtString("chat.type.text")),
        ("parameters", params)
    ])
    let narrate = NbtCompound([
        ("translation_key", NbtString("chat.type.text.narrate")),
        ("parameters", params)
    ])
    return NbtCompound([("chat", chat), ("narration", narrate)])
}

/** 一条注册表条目：标识符 + 可选数据。 */
class RegistryEntry {
    let id: String
    let data: Option<Nbt>

    init(id: String, data: Option<Nbt>) {
        this.id = id
        this.data = data
    }
}

/**
 * 写一个 Registry Data 包体。
 *
 * 结构：Identifier(注册表名) + VarInt 条目数 + 每条 (Identifier + Boolean + NBT)。
 * 那个 Boolean 是「有没有数据」的 opt-in 标志，跳过它会让后面所有 NBT 错位。
 */
func writeRegistryData(sink: ByteSink, registry: String, entries: Array<RegistryEntry>): Unit {
    sink.writeString(registry)
    sink.writeVarInt(entries.size)
    for (e in entries) {
        sink.writeString(e.id)
        match (e.data) {
            case Some(v) =>
                sink.writeBool(true)
                nbtWriteNetwork(sink, v)
            case None =>
                sink.writeBool(false)
        }
    }
}

/** M2 全量注册表：三张表，三个条目。 */
public func registryPackets(): Array<(String, Array<UInt8>)> {
    let out = ArrayList<(String, Array<UInt8>)>()

    let dims = ArrayList<RegistryEntry>()
    dims.add(RegistryEntry("minecraft:overworld", Some(dimTypeOverworld())))
    let s1 = ByteSink(capacity: 1024)
    writeRegistryData(s1, "minecraft:dimension_type", dims.toArray())
    out.add(("dimension_type", s1.snapshot()))

    let biomes = ArrayList<RegistryEntry>()
    biomes.add(RegistryEntry("minecraft:plains", Some(biomePlains())))
    let s2 = ByteSink(capacity: 1024)
    writeRegistryData(s2, "minecraft:worldgen/biome", biomes.toArray())
    out.add(("worldgen/biome", s2.snapshot()))

    let chats = ArrayList<RegistryEntry>()
    chats.add(RegistryEntry("minecraft:chat", Some(chatTypeChat())))
    let s3 = ByteSink(capacity: 512)
    writeRegistryData(s3, "minecraft:chat_type", chats.toArray())
    out.add(("chat_type", s3.snapshot()))

    return out.toArray()
}
