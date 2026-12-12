package mcproto

/*
 * 区块写入端：把调色板容器与 section 编回字节。
 *
 * 读取端在 chunk.cj 里，这里刻意不复用它的内部函数——读是「按报文推」，写是「按数据造」，
 * 两边各写一遍，配合 tests/run_chunk_check.py 的往返比对，才能发现位打包的方向性错误。
 *
 * 位打包必须 non-spanning：每个 long 里塞 floor(64/bits) 个值，最后一个 long 的剩余位补 0。
 * 跨槽打包（值可以横跨 long 边界）在 1.16 之后已经不合法，写错的表现是地形错乱而不是报错。
 */

/** 每个 long 能放几个值。bits=0 时调用方不该走这条路。 */
public func valuesPerLong(bits: Int64): Int64 {
    return 64 / bits
}

/** 4096 个方块值 / 64 个生物群系值需要多少个 long。 */
public func longCount(count: Int64, bits: Int64): Int64 {
    let per = valuesPerLong(bits)
    return (count + per - 1) / per
}

public func packLongs(values: Array<Int64>, bits: Int64): Array<UInt64> {
    if (bits < 1 || bits > 32) {
        throw ProtocolError("打包位宽越界: ${bits}")
    }
    let per = valuesPerLong(bits)
    let n = longCount(values.size, bits)
    let out = Array<UInt64>(n, repeat: 0)
    let mask: UInt64 = (1u64 << UInt64(bits)) - 1u64
    for (i in 0..values.size) {
        let w = i / per
        let shift = UInt64(i % per) * UInt64(bits)
        let v = UInt64(values[i]) & mask
        out[w] = out[w] | (v << shift)
    }
    return out
}

/**
 * 写一个调色板容器。
 *
 * 三路径与读取端对应：
 *   bits == 0     单值容器（仍要写一个长度 0 的 VarInt，这一字节最容易漏）
 *   bits <= 8     小调色板，先写调色板再写 long 数组
 *   bits > 8      直接容器，无调色板，值的本身就是全局 ID
 */
public func writePalettedContainer(sink: ByteSink, bits: Int64, palette: Array<Int64>,
                                   values: Array<Int64>): Unit {
    sink.writeByte(UInt8(bits))
    if (bits == 0) {
        if (palette.size == 0 && values.size == 0) {
            throw ProtocolError("单值容器既没有调色板也没有值")
        }
        var single: Int64 = 0
        if (palette.size > 0) {
            single = palette[0]
        } else {
            single = values[0]
        }
        sink.writeVarInt(single)
        sink.writeVarInt(0)
        return
    }
    if (bits <= 8) {
        if (palette.size == 0) {
            throw ProtocolError("小调色板容器的调色板为空")
        }
        sink.writeVarInt(palette.size)
        for (p in palette) {
            sink.writeVarInt(p)
        }
    }
    let words = packLongs(values, bits)
    sink.writeVarInt(words.size)
    for (w in words) {
        sink.writeRawU64(w)
    }
}

/**
 * 写一个 section。
 *
 * blockCount 是「非空气方块数」，客户端用它做渲染剔除，填 0 会让整段不被渲染。
 * 顺序固定为：blockCount(i16) + 方块容器 + 生物群系容器。
 */
public func writeChunkSection(sink: ByteSink, blockCount: Int64, blockBits: Int64,
                              blockPalette: Array<Int64>, blockValues: Array<Int64>,
                              biomeBits: Int64, biomePalette: Array<Int64>,
                              biomeValues: Array<Int64>): Unit {
    sink.writeUShort(blockCount)
    writePalettedContainer(sink, blockBits, blockPalette, blockValues)
    writePalettedContainer(sink, biomeBits, biomePalette, biomeValues)
}

/**
 * 高度图：256 项、每项 bits 位、non-spanning。
 *
 * 值语义是「该列最高的非空气方块 y 再 +1，相对世界最低点」。
 * 客户端拿它做区块内光照与遮挡判断，填错不会断线，但会让平地上出现莫名的阴影。
 */
public func heightmapLongs(bits: Int64, values: Array<Int64>): Array<UInt64> {
    if (values.size != 256) {
        throw ProtocolError("高度图必须是 256 项，实际 ${values.size}")
    }
    return packLongs(values, bits)
}
