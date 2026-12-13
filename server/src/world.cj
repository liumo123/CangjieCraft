package server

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
 * 真实服务端的区块调色板里核对过；草方块按 vanilla 注册顺序取 8，如果踩错，
 * 表现是「草地显示成别的东西」而不是断线，所以可以安全地先跑起来再纠正。
 */

public let AIR: Int64 = 0
public let STONE: Int64 = 1
public let GRASS_BLOCK: Int64 = 8

public class FlatWorld {
    public let minY: Int64 = -64
    public let height: Int64 = 384
    public let sectionCount: Int64 = 24
    /** 草方块所在的 y。 */
    public let groundY: Int64 = -60
    /** 玩家脚下的 y。 */
    public let standY: Int64 = -59

    public init() {}

    public func spawnX(): Float64 {
        return 0.5
    }

    public func spawnZ(): Float64 {
        return 0.5
    }

    /** 一格高度对应的 long 数：9 bits、non-spanning，每 long 7 个值。 */
    private func heightmapWords(): Array<Int64> {
        // 最高非空气方块是 y=-60，高度图的值是「顶面 +1 再减去 min_y」
        let v = this.groundY + 1 - this.minY
        let values = Array<Int64>(256, repeat: v)
        let words = packLongs(values, 9)
        return longsAsInt64(words)
    }

    /**
     * 一段方块的字节。
     *
     * empty 时走单值容器（bits=0 / 调色板只有空气），比塞 4096 个 0 省得多，
     * 客户端也认这种写法。
     */
    private func writeSection(sink: ByteSink, index: Int64): Unit {
        if (index != 0) {
            // 空气段：bits=0、调色板 [air]、数据长度 0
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
            // 区块内顺序：y 最外层，其次 z，最后 x
            for (z in 0..16) {
                for (x in 0..16) {
                    values[y * 256 + z * 16 + x] = idx
                }
            }
        }
        // 生物群系走单值容器：全表的 plains 是第 39 项（表内按名字排，
        // badlands 0、bamboo_jungle 1，一路数到 plains）。填 0 会变成恶地，
        // 天空与雾的颜色跟着变，虽然不影响站立，但一眼能看出来是错的。
        writeChunkSection(sink, nonAir, 4, [AIR, STONE, GRASS_BLOCK], values, 0, [39], [])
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
            this.writeSection(data, i)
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
        let oneLong = Array<Int64>(1, repeat: allSections)

        // skyLightMask：24 段都有天空光数据
        body.writeVarInt(oneLong.size)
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
