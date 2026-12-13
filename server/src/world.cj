package server

import std.collection.*
import std.sync.*
import mcproto.*

/*
 * 平坦世界。
 *
 * M2 的验收是「站平地、能走动」，所以地形刻意做成最简单的一种：
 * 世界高度沿用主世界配置（min_y=-64、height=384、24 段），但只有最底下一段有方块，
 * y=-64..-61 是石头，y=-60 是草方块，玩家出生在 y=-59。
 *
 * 只在最低段放方块有一个副作用：客户端会觉得整个世界上方全是空气，
 * 于是天空光是满的、没有洞穴、没有地形起伏。这正是我们要的——先把渲染跑通。
 *
 * 方块状态用的是全局 ID 而不是名字。1.21.1 的 ID 顺序里 air=0、stone=1 已在
 * 真实服务端的区块调色板里核对过；草方块按 vanilla 注册顺序取 8，
 * 若踩错，表现是「草地显示成别的东西」而不是断线，所以可以安全地先跑起来再纠正。
 *
 * 地形不是只读的：玩家挖掉的方块记在 overrides 里，区块重发时按它还原。
 * 不存整块 4096 格，只存被动过的那些，因为默认地形是算出来的。
 */

public let AIR: Int64 = 0
public let STONE: Int64 = 1
/**
 * 草方块。
 *
 * 这个 9 是查 generated/reports/blocks.json 得到的：grass_block 有两个状态，
 * 8 是 snowy=true、9 是 snowy=false。填 8 不会断线，方块也还在，只是每块草
 * 都自带一层雪，远看像雪原。这个错只能靠眼睛发现，靠日志发现不了。
 */
public let GRASS_BLOCK: Int64 = 9
/**
 * 泥土与圆石。
 *
 * 同样是查 blocks.json 的全局方块状态 id：dirt 是 10、cobblestone 是 14。
 * 这两个只在「放置」时用得上——玩家挖草得到泥土，再把泥土放回去时，
 * 放的必须是泥土方块（10）而不是草方块（9），否则一块土放下去会长出草。
 */
public let DIRT: Int64 = 10
public let COBBLESTONE: Int64 = 14

/**
 * 手里的物品能放成哪一格方块。
 *
 * 这里是物品 id → 方块状态 id 的翻译，两套编号毫不相干：
 * 物品 dirt=28，而方块 dirt=10；物品 grass_block=27，方块 grass_block=9。
 * 直接把物品 id 当方块 id 填进去不会断线，只会放出一格毫不相干的方块，
 * 所以这张表必须对着 registries.json 和 blocks.json 各查一遍。
 *
 * 返回 0 表示这个东西不能当方块放（工具、食物之类）。
 */
public func placeStateForItem(itemId: Int64): Int64 {
    if (itemId == 1) {
        return STONE           // stone
    }
    if (itemId == 27) {
        return GRASS_BLOCK     // grass_block
    }
    if (itemId == 28) {
        return DIRT            // dirt
    }
    if (itemId == 35) {
        return COBBLESTONE     // cobblestone
    }
    return 0
}

/*
 * 方块被挖掉之后掉什么。
 *
 * 这里用的是「物品 id」不是「方块状态 id」，两套编号完全不一样：
 * 方块里 grass_block 是 9，物品里 grass_block 是 27、dirt 是 28、
 * cobblestone 是 35。编号取自 generated/reports/registries.json。
 *
 * 顺带一个原版规则：石头挖出来是圆石，草方块挖出来是泥土，都不是自己。
 * 不这么写玩家会看到「挖草得草方块」，比不掉落更怪。
 */
public func dropItemFor(blockState: Int64): Int64 {
    if (blockState == STONE) {
        return 35   // cobblestone
    }
    if (blockState == COBBLESTONE) {
        return 35   // 圆石放下去再挖回来，还是圆石
    }
    if (blockState == GRASS_BLOCK) {
        return 28   // dirt
    }
    if (blockState == DIRT) {
        return 28
    }
    return 0
}

/**
 * 这一格方块是不是「必须用镐才掉东西」。
 *
 * 原版规则里石头和它的变体属于这一类：徒手能把方块敲碎，但什么都不掉。
 * 之前四种方块全都照掉不误，表现是「徒手挖石头得圆石」，看着能玩，
 * 但把 M2 的「方块交互和原版一致」这条打穿了。
 *
 * 草方块和泥土不在此列——用手挖泥土本来就该掉泥土。
 */
public func needsPickaxe(blockState: Int64): Bool {
    return blockState == STONE || blockState == COBBLESTONE
}

/**
 * 手里这件东西算不算镐。
 *
 * 六种镐在物品注册表里是连号：木 820、石 825、金 830、铁 835、钻石 840、下界合金 845。
 * 连号不是巧合，是按材质顺序注册的，但依赖连号仍然不稳——所以这里逐个列出来，
 * 以后加新镐忘了改这里，表现是「新镐挖石头不掉东西」，一眼能看出来。
 */
public func isPickaxe(itemId: Int64): Bool {
    if (itemId == 820) { return true }   // wooden_pickaxe
    if (itemId == 825) { return true }   // stone_pickaxe
    if (itemId == 830) { return true }   // golden_pickaxe
    if (itemId == 835) { return true }   // iron_pickaxe
    if (itemId == 840) { return true }   // diamond_pickaxe
    if (itemId == 845) { return true }   // netherite_pickaxe
    return false
}

public class FlatWorld {
    public let minY: Int64 = -64
    public let height: Int64 = 384
    public let sectionCount: Int64 = 24
    /** 草方块所在的 y。 */
    public let groundY: Int64 = -60
    /** 玩家脚下的 y。 */
    public let standY: Int64 = -59

    /** 玩家改过的方块：key 是世界坐标打包，value 是方块状态 ID。 */
    private let lock = Mutex()
    private let overrides = HashMap<Int64, Int64>()
    /** 被动过的最高的那一格的 y。高度图从它开始往下扫，不用每次扫 384 格。 */
    private var topY: Int64

    public init() {
        this.topY = this.groundY
    }

    public func spawnX(): Float64 {
        return 0.5
    }

    public func spawnZ(): Float64 {
        return 0.5
    }

    /** 世界坐标打包成 key，和协议里的 Packed Position 同一套位序。 */
    private func key(x: Int64, y: Int64, z: Int64): Int64 {
        return packPosition(x, y, z)
    }

    /** 读一格方块。没有 override 时按默认地形算。 */
    public func blockAt(x: Int64, y: Int64, z: Int64): Int64 {
        var hit = false
        var v: Int64 = AIR
        let k = this.key(x, y, z)
        synchronized(this.lock) {
            if (this.overrides.contains(k)) {
                hit = true
                v = this.overrides[k]
            }
        }
        if (hit) {
            return v
        }
        if (y == this.groundY) {
            return GRASS_BLOCK
        }
        if (y < this.groundY && y >= this.minY) {
            return STONE
        }
        return AIR
    }

    /**
     * 某一列从 fromY 往下第一块实心方块的顶面 y，也就是「东西能落在这上面」。
     *
     * 物品重力要用：物品的碰撞箱是 0.25 高，中心到脚 0.125，
     * 所以静止位置是「顶面 + 0.125」。扫到世界底都没有就返回 minY。
     */
    public func groundTopAt(x: Int64, fromY: Int64, z: Int64): Int64 {
        var y = fromY
        while (y >= this.minY) {
            if (this.blockAt(x, y, z) != AIR) {
                return y + 1
            }
            y = y - 1
        }
        return this.minY
    }

    /** 改一格方块。返回改之前的 ID，方便调用方决定掉什么。 */
    public func setBlock(x: Int64, y: Int64, z: Int64, id: Int64): Int64 {
        let old = this.blockAt(x, y, z)
        let k = this.key(x, y, z)
        synchronized(this.lock) {
            this.overrides[k] = id
            if (id != AIR && y > this.topY) {
                this.topY = y
            }
        }
        return old
    }

    /** 有没有被动过。全是默认地形时可以走快路径。 */
    private func isPristine(): Bool {
        var n = 0
        synchronized(this.lock) {
            n = this.overrides.size
        }
        return n == 0
    }

    /**
     * 高度图的一列：最高非空气方块的 y 加一，再减去 min_y。
     *
     * 起点不是世界顶端而是 topY——被玩家改动过的最高一层。
     * 默认地形最高就到 groundY，从 384 格顶往下扫等于白扫 300 多次；
     * 但也不能固定从 groundY 开始，否则玩家在头顶垫的方块不会进高度图，
     * 客户端那边会把它当成「不该有东西的地方」，光照和碰撞都会怪。
     */
    private func heightAt(wx: Int64, wz: Int64): Int64 {
        var start = this.groundY
        synchronized(this.lock) {
            if (this.topY > start) {
                start = this.topY
            }
        }
        var y = start
        while (y >= this.minY) {
            if (this.blockAt(wx, y, wz) != AIR) {
                return y + 1 - this.minY
            }
            y = y - 1
        }
        return 0
    }

    /** 一格高度对应的 long 数：9 bits、non-spanning，每 long 7 个值。 */
    private func heightmapWords(): Array<Int64> {
        let values = Array<Int64>(256, repeat: 0)
        if (this.isPristine()) {
            // 平地：每一列都一样，直接填同一个值
            let v = this.groundY + 1 - this.minY
            for (i in 0..256) {
                values[i] = v
            }
        } else {
            for (z in 0..16) {
                for (x in 0..16) {
                    values[z * 16 + x] = this.heightAt(x, z)
                }
            }
        }
        let words = packLongs(values, 9)
        return longsAsInt64(words)
    }

    /**
     * 一段方块的字节。
     *
     * 平地且没人动过时走固定写法：单值空气段，或者 4 bit 的 [air, stone, grass]。
     * 有人改过方块就按实际内容重算调色板，挖掉的格子才能真的消失。
     */
    private func writeSection(sink: ByteSink, cx: Int64, cz: Int64, index: Int64): Unit {
        if (this.isPristine()) {
            if (index != 0) {
                writeChunkSection(sink, 0, 0, [AIR], [], 0, [39], [])
                return
            }
            // 底下 4 层石头，第 5 层草，其余空气。
            // 注意存的是「调色板下标」而不是方块全局 ID：调色板是 [air, stone, grass]，
            // 所以草的索引是 2，写成 8 会让客户端在调色板外取到垃圾值。
            let values = Array<Int64>(4096, repeat: 0)
            var nonAir: Int64 = 0
            for (y in 0..16) {
                let worldY = this.minY + index * 16 + y
                var idx: Int64 = 0
                if (worldY < this.groundY) {
                    idx = 1
                } else if (worldY == this.groundY) {
                    idx = 2
                }
                if (idx != 0) {
                    nonAir = nonAir + 256
                }
                for (z in 0..16) {
                    for (x in 0..16) {
                        values[y * 256 + z * 16 + x] = idx
                    }
                }
            }
            writeChunkSection(sink, nonAir, 4, [AIR, STONE, GRASS_BLOCK], values, 0, [39], [])
            return
        }

        this.writeSectionFromState(sink, cx, cz, index)
    }

    /** 按 blockAt 的实际内容写一段。调色板最多 16 项，所以固定 4 bit。 */
    private func writeSectionFromState(sink: ByteSink, cx: Int64, cz: Int64, index: Int64): Unit {
        let ids = Array<Int64>(4096, repeat: AIR)
        let palette = Array<Int64>(16, repeat: AIR)
        var paletteSize: Int64 = 0
        var nonAir: Int64 = 0

        for (y in 0..16) {
            let wy = this.minY + index * 16 + y
            for (z in 0..16) {
                for (x in 0..16) {
                    let id = this.blockAt(cx * 16 + x, wy, cz * 16 + z)
                    ids[y * 256 + z * 16 + x] = id
                    if (id != AIR) {
                        nonAir = nonAir + 1
                    }
                    var found = false
                    for (k in 0..paletteSize) {
                        if (palette[k] == id) {
                            found = true
                            break
                        }
                    }
                    if (!found && paletteSize < 16) {
                        palette[paletteSize] = id
                        paletteSize = paletteSize + 1
                    }
                }
            }
        }

        if (paletteSize == 1) {
            writeChunkSection(sink, nonAir, 0, [palette[0]], [], 0, [39], [])
            return
        }

        let values = Array<Int64>(4096, repeat: 0)
        for (i in 0..4096) {
            let id = ids[i]
            for (k in 0..paletteSize) {
                if (palette[k] == id) {
                    values[i] = k
                    break
                }
            }
        }
        let pal = Array<Int64>(paletteSize, repeat: AIR)
        for (k in 0..paletteSize) {
            pal[k] = palette[k]
        }
        writeChunkSection(sink, nonAir, 4, pal, values, 0, [39], [])
    }

    /**
     * 生成一整块区块的包体（不含包 ID）。
     *
     * 顺序按 1.21.1 的 Chunk Data and Update Light：
     *   chunkX(i32) + chunkZ(i32) + heightmaps(NBT) + VarInt 数据长度 + 段数据 + 方块实体
     *   + 天空光/方块光的掩码与数据
     * 坐标是定长 i32，不是 VarInt——这里踩过一次，VarInt 读法会把 z 读成 0。
     */
    public func chunkPayload(cx: Int64, cz: Int64): Array<UInt8> {
        let body = ByteSink(capacity: 65536)
        body.writeInt(cx)
        body.writeInt(cz)

        let hm = NbtCompound([
            ("MOTION_BLOCKING", NbtLongArray(this.heightmapWords())),
            ("WORLD_SURFACE", NbtLongArray(this.heightmapWords()))
        ])
        nbtWriteNetwork(body, hm)

        let data = ByteSink(capacity: 4096)
        var i: Int64 = 0
        while (i < this.sectionCount) {
            this.writeSection(data, cx, cz, i)
            i = i + 1
        }
        let raw = data.snapshot()
        body.writeVarInt(raw.size)
        body.writeRaw(raw)
        body.writeVarInt(0) // 方块实体数

        this.writeLight(body)
        return body.snapshot()
    }

    /**
     * 光照。
     *
     * 天空光给满（每 nibble 都是 15）能让平地看起来是白天；方块光声明为「空」，
     * 省掉 24 段 × 2048 字节的零。
     *
     * 掩码是 BitSet 的编码形式：VarInt(long 个数) + 若干大端 i64。
     * 24 段只需要一个 long，就算全置位也只有 8 字节。
     */
    private func writeLight(body: ByteSink): Unit {
        let allSections: Int64 = (1 << this.sectionCount) - 1

        // skyLightMask：24 段都有天空光数据
        body.writeVarInt(1)
        body.writeLong(allSections)

        // blockLightMask：一段都没有
        body.writeVarInt(0)

        // emptySkyLightMask：没有「空天空光」的段
        body.writeVarInt(0)

        // emptyBlockLightMask：24 段全部视为无方块光
        body.writeVarInt(1)
        body.writeLong(allSections)

        // skyLight：每段 2048 字节，nibble 全 15
        body.writeVarInt(this.sectionCount)
        let full = Array<UInt8>(2048, repeat: 0xFF)
        var s: Int64 = 0
        while (s < this.sectionCount) {
            body.writeVarInt(full.size)
            body.writeRaw(full)
            s = s + 1
        }

        // blockLight：空数组
        body.writeVarInt(0)
    }
}

/**
 * UInt64 的位模式转成 Int64 给 NBT 用。
 *
 * 高度图的值都很小，最高位不会置位，所以直接按掩码截断是安全的。
 * 真要处理任意 long 时应该走位转换而不是算术转换，这里不需要。
 */
func longsAsInt64(words: Array<UInt64>): Array<Int64> {
    let out = Array<Int64>(words.size, repeat: 0)
    for (i in 0..words.size) {
        out[i] = Int64(words[i] & 0x7FFF_FFFF_FFFF_FFFF)
    }
    return out
}
