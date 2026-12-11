package chunkcheck

import std.fs.*
import mcproto.*

/*
 * chunkcheck —— 区块 section 解析验证器。
 *
 * 读一个二进制 fixture（Short 非空气计数 + 方块状态容器 + 生物群系容器），
 * 解析后打印调色板、解包结果的哈希与采样点。
 *
 * 为什么输出哈希而不是全量 4096 个数：
 *   Python 侧独立实现同样的解包逻辑，两边哈希相等才算通过。
 *   位打包错一位，哈希必然不同；而打印 4096 个数只会在失败时淹没差异。
 *
 * 用法:
 *   chunkcheck <fixture.bin>
 * 退出码: 0 成功 / 2 解析失败 / 1 参数错误
 */

/** FNV-1a 32 位，逐格把 ID 的低 16 位按小端喂进去。全程用 Int64 承载并掩到 32 位，不碰无符号转换。 */
func fnvOfIds(c: PalettedContainer): Int64 {
    var h: Int64 = 2166136261
    var i = 0
    while (i < c.size()) {
        let v = c.valueAt(i)
        h = (h ^ (v & 0xFF)) & 0xFFFFFFFF
        h = (h * 16777619) & 0xFFFFFFFF
        h = (h ^ ((v >> 8) & 0xFF)) & 0xFFFFFFFF
        h = (h * 16777619) & 0xFFFFFFFF
        i = i + 1
    }
    return h
}

func showPalette(p: Array<Int64>): String {
    if (p.size == 0) {
        return "-"
    }
    var s = "["
    var i = 0
    while (i < p.size) {
        if (i > 0) {
            s = s + ","
        }
        s = s + "${p[i]}"
        i = i + 1
        if (i >= 32 && i < p.size) {
            s = s + ",..."
            break
        }
    }
    return s + "]"
}

func showSample(c: PalettedContainer): String {
    var s = "["
    var i = 0
    while (i < 8) {
        if (i > 0) {
            s = s + ","
        }
        s = s + "${c.valueAt(i)}"
        i = i + 1
    }
    return s + "]"
}

main(args: Array<String>): Int64 {
    // 仓颉的 main 参数不含程序名，args[0] 就是第一个用户参数
    if (args.size < 1) {
        println("用法: chunkcheck <fixture.bin>")
        return 1
    }
    let path = args[0]
    var raw = Array<UInt8>(0, repeat: 0)
    try {
        raw = File.readFrom(path)
    } catch (e: Exception) {
        println("ERROR: 读取失败 ${path}: ${e.message}")
        return 1
    }

    let cur = ByteCursor(raw)
    var sec: ChunkSection
    try {
        sec = readChunkSection(cur)
    } catch (e: Exception) {
        // 截断走的是 ByteCursor 的 ProtocolError，语义错误走 ChunkError，两类都算解析失败
        println("ERROR: ${e.message}")
        return 2
    }

    println("nonair=${sec.blockCount}")
    println("block_bits=${sec.blockStates.bitsPerEntry}")
    println("block_palette=${showPalette(sec.blockStates.palette)}")
    println("block_size=${sec.blockStates.size()}")
    println("block_fnv=${fnvOfIds(sec.blockStates)}")
    println("block_sample=${showSample(sec.blockStates)}")
    println("biome_bits=${sec.biomes.bitsPerEntry}")
    println("biome_palette=${showPalette(sec.biomes.palette)}")
    println("biome_fnv=${fnvOfIds(sec.biomes)}")
    println("rest=${cur.remaining()}")
    return 0
}
