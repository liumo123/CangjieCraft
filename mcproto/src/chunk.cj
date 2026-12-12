package mcproto

/*
 * 区块 section 与调色板容器（Paletted Container）解析。
 *
 * 位打包（1.16+，non-spanning）：
 *   每个 long 内放 floor(64 / bits) 个值，放不下就换下一个 long，而不是把值劈成两半。
 *   这条按规范实现是关键——错一位，整段方块数据整体移位，但格子总数没变，
 *   肉眼和长度校验都发现不了，只能靠逐格比对。
 *
 * 容器首字节 bitsPerEntry，三种情形：
 *   bits == 0      单值容器：调色板固定 1 项，后面没有数据数组
 *   bits <= 上限    小调色板：VarInt 长度 + 若干 VarInt 条目
 *   否则           直接容器（direct）：无调色板，值本身就是注册表 ID
 *
 * 索引顺序 index = (y * 16 + z) * 16 + x；方块 16×16×16 = 4096 格，生物群系 4×4×4 = 64 格。
 */

public class ChunkError <: Exception {
    public init(msg: String) {
        super(msg)
    }
}

let SECTION_BLOCK_COUNT: Int64 = 4096
let SECTION_BIOME_COUNT: Int64 = 64

/** 方块状态：调色板最小 4 位（协议硬规定），最大 8 位；超过 8 位即 direct，最高 15 位。 */
let BLOCK_MIN_PALETTE_BITS: Int64 = 4
let BLOCK_MAX_PALETTE_BITS: Int64 = 8
let BLOCK_MAX_BITS: Int64 = 15

/** 生物群系：调色板最小 1 位，最大 3 位；direct 最高 8 位。 */
let BIOME_MIN_PALETTE_BITS: Int64 = 1
let BIOME_MAX_PALETTE_BITS: Int64 = 3
let BIOME_MAX_BITS: Int64 = 8

/** 把每个 long 当作 64 个独立 bit 槽来读数，不跨槽取位。 */
public class PackedLongs {
    private let words: Array<UInt64>
    private let bits: Int64
    private let count: Int64

    public init(words: Array<UInt64>, bits: Int64, count: Int64) {
        if (bits <= 0 || bits > 32) {
            throw ChunkError("invalid bits per entry: ${bits}")
        }
        this.words = words
        this.bits = bits
        this.count = count
    }

    /** 该 bits 下一个 long 能放几个值。 */
    public static func perWord(bits: Int64): Int64 {
        return 64 / bits
    }

    /** 存 count 个值需要多少个 long。 */
    public static func lengthFor(count: Int64, bits: Int64): Int64 {
        let per = 64 / bits
        return (count + per - 1) / per
    }

    public func get(index: Int64): Int64 {
        if (index < 0 || index >= this.count) {
            throw ChunkError("packed index ${index} out of range [0, ${this.count})")
        }
        let per = 64 / this.bits
        let w = index / per
        let off = (index % per) * this.bits
        let mask = (1u64 << this.bits) - 1u64
        return Int64((this.words[w] >> off) & mask)
    }
}

public class PalettedContainer {
    public let bitsPerEntry: Int64
    public let palette: Array<Int64>
    private let indices: Array<Int64>
    private let direct: Bool
    private let count: Int64

    public init(bitsPerEntry: Int64, palette: Array<Int64>, indices: Array<Int64>,
                direct: Bool, count: Int64) {
        this.bitsPerEntry = bitsPerEntry
        this.palette = palette
        this.indices = indices
        this.direct = direct
        this.count = count
    }

    public func size(): Int64 {
        return this.count
    }

    public func isDirect(): Bool {
        return this.direct
    }

    /** 取第 i 格解析后的最终 ID（方块状态 ID 或生物群系 ID）。 */
    public func valueAt(i: Int64): Int64 {
        if (i < 0 || i >= this.count) {
            throw ChunkError("container index ${i} out of range [0, ${this.count})")
        }
        if (this.bitsPerEntry == 0 || this.direct) {
            if (this.bitsPerEntry == 0) {
                return this.palette[0]
            }
            return this.indices[i]
        }
        let pi = this.indices[i]
        if (pi < 0 || pi >= this.palette.size) {
            throw ChunkError("palette index ${pi} out of range (palette size ${this.palette.size})")
        }
        return this.palette[pi]
    }
}

private func readLongs(cur: ByteCursor, n: Int64): Array<UInt64> {
    if (n < 0) {
        throw ChunkError("negative long array length: ${n}")
    }
    // 4096 格 / 4 bits 也只要 1024 个 long，超过这个量级必然是畸形包
    if (n > 1_048_576) {
        throw ChunkError("long array too large: ${n}")
    }
    let out = Array<UInt64>(n, repeat: 0)
    var i = 0
    while (i < n) {
        out[i] = nbtReadU64(cur)
        i = i + 1
    }
    return out
}

/**
 * 读一个调色板容器。
 *
 * count 由调用方给定（方块 4096 / 生物群系 64），不接受报文里的长度——
 * 后者可以让恶意服务端申请任意大的数组。
 */
public func readPalettedContainer(cur: ByteCursor, count: Int64, minPaletteBits: Int64,
                                  maxPaletteBits: Int64, maxBits: Int64): PalettedContainer {
    let bits = Int64(cur.readByte())
    if (bits < 0 || bits > 64) {
        throw ChunkError("invalid bits per entry: ${bits}")
    }

    // 单值容器：调色板只有一项。数据数组长度字段仍然存在，值为 0。
    // 这一条最初漏了，导致整段位移。真数据里 24 个 section 恰好用尽 chunkData，
    // 少读这 1 字节时剩余 180 字节无处安放，才被发现。
    if (bits == 0) {
        let v = cur.readVarInt()
        let zeroLen = cur.readVarInt()
        if (zeroLen != 0) {
            throw ChunkError("单值容器的数据数组长度应为 0，实际 ${zeroLen}")
        }
        let palette = Array<Int64>(1, repeat: v)
        let indices = Array<Int64>(count, repeat: 0)
        return PalettedContainer(bits, palette, indices, false, count)
    }

    if (bits < minPaletteBits) {
        throw ChunkError("bits per entry ${bits} below minimum ${minPaletteBits}")
    }
    if (bits > maxBits) {
        throw ChunkError("bits per entry ${bits} above maximum ${maxBits}")
    }

    let expected = PackedLongs.lengthFor(count, bits)

    // 直接容器：没有调色板，值即注册表 ID
    if (bits > maxPaletteBits) {
        let n = cur.readVarInt()
        if (n != expected) {
            throw ChunkError("direct array length ${n}, expected ${expected} (bits=${bits}, count=${count})")
        }
        let words = readLongs(cur, n)
        let packed = PackedLongs(words, bits, count)
        let indices = Array<Int64>(count, repeat: 0)
        var i = 0
        while (i < count) {
            indices[i] = packed.get(i)
            i = i + 1
        }
        let empty = Array<Int64>(0, repeat: 0)
        return PalettedContainer(bits, empty, indices, true, count)
    }

    // 调色板容器
    let paletteLen = cur.readVarInt()
    let cap = (1 << bits)
    if (paletteLen < 1 || paletteLen > cap) {
        throw ChunkError("palette length ${paletteLen} out of range [1, ${cap}] (bits=${bits})")
    }
    let palette = Array<Int64>(paletteLen, repeat: 0)
    var p = 0
    while (p < paletteLen) {
        palette[p] = cur.readVarInt()
        p = p + 1
    }

    let n = cur.readVarInt()
    if (n != expected) {
        throw ChunkError("palette array length ${n}, expected ${expected} (bits=${bits}, count=${count})")
    }
    let words = readLongs(cur, n)
    let packed = PackedLongs(words, bits, count)
    let indices = Array<Int64>(count, repeat: 0)
    var i = 0
    while (i < count) {
        let idx = packed.get(i)
        if (idx >= paletteLen) {
            throw ChunkError("palette index ${idx} out of range (palette size ${paletteLen})")
        }
        indices[i] = idx
        i = i + 1
    }
    return PalettedContainer(bits, palette, indices, false, count)
}

/** 一个 16×16×16 的 section：非空气方块计数 + 方块状态容器 + 生物群系容器。 */
public class ChunkSection {
    public let blockCount: Int64
    public let blockStates: PalettedContainer
    public let biomes: PalettedContainer

    public init(blockCount: Int64, blockStates: PalettedContainer, biomes: PalettedContainer) {
        this.blockCount = blockCount
        this.blockStates = blockStates
        this.biomes = biomes
    }
}

public func readChunkSection(cur: ByteCursor): ChunkSection {
    let nonAir = Int64(nbtReadI16(cur))
    if (nonAir < 0 || nonAir > SECTION_BLOCK_COUNT) {
        throw ChunkError("block count ${nonAir} out of range [0, ${SECTION_BLOCK_COUNT}]")
    }
    let states = readPalettedContainer(cur, SECTION_BLOCK_COUNT,
        BLOCK_MIN_PALETTE_BITS, BLOCK_MAX_PALETTE_BITS, BLOCK_MAX_BITS)
    let biomes = readPalettedContainer(cur, SECTION_BIOME_COUNT,
        BIOME_MIN_PALETTE_BITS, BIOME_MAX_PALETTE_BITS, BIOME_MAX_BITS)
    return ChunkSection(nonAir, states, biomes)
}
