package mcproto

/*
 * RFC 1950 / RFC 1951 —— zlib 解压侧实现。
 *
 * 为什么自己写而不用库：仓颉标准库到 1.2.1 仍没有 compress 包（实测 modules 目录），
 * 而 Minecraft 协议在 Login 之后按阈值强制压缩，解压是进服的硬门槛。
 * 自己实现的好处是零外部依赖——Windows 与鸿蒙都不需要带 .so/.dll。
 *
 * 只做 inflate（解压）。压缩方向本项目走「服务端把阈值设为 -1 不压缩」，
 * 这样原版客户端也不会压缩回包，deflate 可以后置。
 */

public class ZlibError <: Exception {
    public init(msg: String) {
        super(msg)
    }
}

let MAX_BITS: Int64 = 15

// RFC 1951 §3.2.5 的长度/距离基表
let LENGTH_BASE: Array<Int64> = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
let LENGTH_EXTRA: Array<Int64> = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
let DIST_BASE: Array<Int64> = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577]
let DIST_EXTRA: Array<Int64> = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13]
// 动态块里编码「码长」的那套码，其码长按此顺序写入
let CLCL_ORDER: Array<Int64> = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]

/** 低位在前（LSB-first）的比特读取器。 */
class ZBitReader {
    private let data: Array<UInt8>
    private var pos: Int64
    private var bitBuf: Int64
    private var bitCnt: Int64

    init(data: Array<UInt8>) {
        this.data = data
        this.pos = 0
        this.bitBuf = 0
        this.bitCnt = 0
    }

    func bits(need: Int64): Int64 {
        while (this.bitCnt < need) {
            if (this.pos >= this.data.size) {
                throw ZlibError("deflate 流提前结束（已读 ${this.pos}/${this.data.size} 字节）")
            }
            this.bitBuf = this.bitBuf | (Int64(this.data[this.pos]) << this.bitCnt)
            this.pos = this.pos + 1
            this.bitCnt = this.bitCnt + 8
        }
        let v = this.bitBuf & ((1 << need) - 1)
        this.bitBuf = this.bitBuf >> need
        this.bitCnt = this.bitCnt - need
        return v
    }

    func alignToByte(): Unit {
        let drop = this.bitCnt % 8
        this.bitBuf = this.bitBuf >> drop
        this.bitCnt = this.bitCnt - drop
    }

    /** 按字节读，先把位缓冲里攒下的整字节吐完。 */
    func readAligned(n: Int64): Array<UInt8> {
        this.alignToByte()
        let out = Array<UInt8>(n, repeat: 0)
        var i: Int64 = 0
        while (i < n && this.bitCnt >= 8) {
            out[i] = UInt8(this.bitBuf & 0xFF)
            this.bitBuf = this.bitBuf >> 8
            this.bitCnt = this.bitCnt - 8
            i = i + 1
        }
        while (i < n) {
            if (this.pos >= this.data.size) {
                throw ZlibError("stored 块数据不足：需要 ${n} 字节")
            }
            out[i] = this.data[this.pos]
            this.pos = this.pos + 1
            i = i + 1
        }
        return out
    }
}

/** 规范 Huffman 表：按码长计数 + 按(码长,符号值)排序的符号表。 */
class ZHuffman {
    let counts: Array<Int64>
    let symbols: Array<Int64>
    let n: Int64

    init(n: Int64) {
        this.n = n
        this.counts = Array<Int64>(MAX_BITS + 1, repeat: 0)
        this.symbols = Array<Int64>(n, repeat: 0)
    }

    func build(lengths: Array<Int64>): Unit {
        for (i in 0..=MAX_BITS) {
            this.counts[i] = 0
        }
        for (i in 0..this.n) {
            this.counts[lengths[i]] = this.counts[lengths[i]] + 1
        }
        if (this.counts[0] == this.n) {
            return // 全零码：解码时必然走到错误分支
        }
        var left: Int64 = 1
        for (len in 1..=MAX_BITS) {
            left = left << 1
            left = left - this.counts[len]
            if (left < 0) {
                throw ZlibError("Huffman 码过度订阅（码长非法）")
            }
        }
        let offs = Array<Int64>(MAX_BITS + 2, repeat: 0)
        for (len in 1..=MAX_BITS) {
            offs[len + 1] = offs[len] + this.counts[len]
        }
        for (sym in 0..this.n) {
            let l = lengths[sym]
            if (l != 0) {
                this.symbols[offs[l]] = sym
                offs[l] = offs[l] + 1
            }
        }
    }

    func decode(br: ZBitReader): Int64 {
        var code: Int64 = 0
        var first: Int64 = 0
        var index: Int64 = 0
        for (len in 1..=MAX_BITS) {
            code = code | br.bits(1)
            let count = this.counts[len]
            if (code < first + count) {
                return this.symbols[index + (code - first)]
            }
            index = index + count
            first = (first + count) << 1
            code = code << 1
        }
        throw ZlibError("非法的 Huffman 编码")
    }
}

/** 只增不改、支持按下标回看的输出缓冲（LZ77 需要回退拷贝）。 */
class ZOut {
    private var buf: Array<UInt8>
    private var len: Int64

    init() {
        this.buf = Array<UInt8>(1024, repeat: 0)
        this.len = 0
    }

    func size(): Int64 {
        return this.len
    }

    private func ensure(extra: Int64): Unit {
        let need = this.len + extra
        if (need <= this.buf.size) {
            return
        }
        var cap = this.buf.size
        while (cap < need) {
            cap = cap * 2
        }
        let grown = Array<UInt8>(cap, repeat: 0)
        for (i in 0..this.len) {
            grown[i] = this.buf[i]
        }
        this.buf = grown
    }

    func writeByte(b: UInt8): Unit {
        this.ensure(1)
        this.buf[this.len] = b
        this.len = this.len + 1
    }

    func writeRaw(data: Array<UInt8>): Unit {
        this.ensure(data.size)
        for (i in 0..data.size) {
            this.buf[this.len] = data[i]
            this.len = this.len + 1
        }
    }

    /** 从 distance 处往回拷 count 字节，允许区间重叠（逐字节推进）。 */
    func copyBack(distance: Int64, count: Int64): Unit {
        if (distance <= 0 || distance > this.size()) {
            throw ZlibError("回溯距离 ${distance} 超出已解压长度 ${this.len}")
        }
        this.ensure(count)
        var left = count
        while (left > 0) {
            this.buf[this.len] = this.buf[this.len - distance]
            this.len = this.len + 1
            left = left - 1
        }
    }

    func snapshot(): Array<UInt8> {
        let out = Array<UInt8>(this.len, repeat: 0)
        for (i in 0..this.len) {
            out[i] = this.buf[i]
        }
        return out
    }
}

/** 00 型块：不压缩，直接搬。 */
func storedBlock(br: ZBitReader, out: ZOut): Unit {
    br.alignToByte()
    let hdr = br.readAligned(4)
    let len = Int64(hdr[0]) | (Int64(hdr[1]) << 8)
    let nlen = Int64(hdr[2]) | (Int64(hdr[3]) << 8)
    if ((len ^ 0xFFFF) != nlen) {
        throw ZlibError("stored 块 LEN/NLEN 校验失败：${len}/${nlen}")
    }
    out.writeRaw(br.readAligned(len))
}

/** 用给定码表解到块结束符（256）。 */
func decodeCodes(br: ZBitReader, out: ZOut, lit: ZHuffman, dist: ZHuffman): Unit {
    while (true) {
        let sym = lit.decode(br)
        if (sym < 256) {
            out.writeByte(UInt8(sym))
        } else if (sym == 256) {
            return
        } else {
            let li = sym - 257
            if (li >= LENGTH_BASE.size) {
                throw ZlibError("非法长度符号 ${sym}")
            }
            let length = LENGTH_BASE[li] + br.bits(LENGTH_EXTRA[li])
            let di = dist.decode(br)
            if (di >= DIST_BASE.size) {
                throw ZlibError("非法距离符号 ${di}")
            }
            let distance = DIST_BASE[di] + br.bits(DIST_EXTRA[di])
            out.copyBack(distance, length)
        }
    }
}

/** 01 型块：固定 Huffman。 */
func fixedBlock(br: ZBitReader, out: ZOut): Unit {
    let litLengths = Array<Int64>(288, repeat: 0)
    for (i in 0..144) {
        litLengths[i] = 8
    }
    for (i in 144..256) {
        litLengths[i] = 9
    }
    for (i in 256..280) {
        litLengths[i] = 7
    }
    for (i in 280..288) {
        litLengths[i] = 8
    }
    let lit = ZHuffman(288)
    lit.build(litLengths)
    let distLengths = Array<Int64>(32, repeat: 5)
    let dist = ZHuffman(32)
    dist.build(distLengths)
    decodeCodes(br, out, lit, dist)
}

/** 10 型块：动态 Huffman，码表随块下发。 */
func dynamicBlock(br: ZBitReader, out: ZOut): Unit {
    let hlit = br.bits(5) + 257
    let hdist = br.bits(5) + 1
    let hclen = br.bits(4) + 4
    if (hlit > 286 || hdist > 30) {
        throw ZlibError("动态块码表规模非法：${hlit}/${hdist}")
    }

    let clLengths = Array<Int64>(19, repeat: 0)
    for (i in 0..hclen) {
        clLengths[CLCL_ORDER[i]] = br.bits(3)
    }
    let clCode = ZHuffman(19)
    clCode.build(clLengths)

    let total = hlit + hdist
    let lengths = Array<Int64>(total, repeat: 0)
    var i: Int64 = 0
    while (i < total) {
        let sym = clCode.decode(br)
        if (sym < 16) {
            lengths[i] = sym
            i = i + 1
        } else if (sym == 16) {
            if (i == 0) {
                throw ZlibError("码长重复码 16 出现在首位")
            }
            let prev = lengths[i - 1]
            let rep = 3 + br.bits(2)
            if (i + rep > total) {
                throw ZlibError("码长重复越界：${i}+${rep} > ${total}")
            }
            for (j in 0..rep) {
                lengths[i + j] = prev
            }
            i = i + rep
        } else if (sym == 17) {
            let rep = 3 + br.bits(3)
            if (i + rep > total) {
                throw ZlibError("零重复越界（17）")
            }
            i = i + rep
        } else {
            let rep = 11 + br.bits(7)
            if (i + rep > total) {
                throw ZlibError("零重复越界（18）")
            }
            i = i + rep
        }
    }

    let lit = ZHuffman(hlit)
    lit.build(lengths[0..hlit])
    let dist = ZHuffman(hdist)
    dist.build(lengths[hlit..total])
    decodeCodes(br, out, lit, dist)
}

/** 解析裸 deflate 流（无 zlib 头尾）。 */
public func inflateRaw(input: Array<UInt8>): Array<UInt8> {
    let br = ZBitReader(input)
    let out = ZOut()
    var last: Int64 = 0
    while (last == 0) {
        last = br.bits(1)
        let btype = br.bits(2)
        if (btype == 0) {
            storedBlock(br, out)
        } else if (btype == 1) {
            fixedBlock(br, out)
        } else if (btype == 2) {
            dynamicBlock(br, out)
        } else {
            throw ZlibError("非法块类型 3")
        }
    }
    return out.snapshot()
}

/** Adler-32 校验（RFC 1950 §9）。 */
public func adler32(data: Array<UInt8>): Int64 {
    var a: Int64 = 1
    var b: Int64 = 0
    for (i in 0..data.size) {
        a = (a + Int64(data[i])) % 65521
        b = (b + a) % 65521
    }
    return (((b << 16) | a)) & 0xFFFFFFFF
}

/** 解一整段 zlib 流（含 2 字节头 + 4 字节 adler32）。 */
public func zlibDecompress(input: Array<UInt8>): Array<UInt8> {
    if (input.size < 6) {
        throw ZlibError("zlib 流过短：${input.size} 字节")
    }
    let cmf = Int64(input[0])
    let flg = Int64(input[1])
    if ((cmf & 0x0F) != 8) {
        throw ZlibError("不支持的压缩方法：CM=${cmf & 0x0F}")
    }
    if (((cmf * 256 + flg) % 31) != 0) {
        throw ZlibError("zlib 头校验失败（FCHECK）")
    }
    if ((flg & 0x20) != 0) {
        throw ZlibError("不支持预置字典（FDICT）")
    }
    let body = input[2..input.size - 4]
    let data = inflateRaw(body)
    let tail = input.size - 4
    let expected = (Int64(input[tail]) << 24) | (Int64(input[tail + 1]) << 16) | (Int64(input[tail + 2]) << 8) | Int64(input[tail + 3])
    let actual = adler32(data)
    if (expected != actual) {
        throw ZlibError("adler32 不匹配：期望 ${expected}，实际 ${actual}")
    }
    return data
}

/**
 * 生成一段合规的 zlib 流，全部用 stored block（不压缩）。
 *
 * 需要它的原因很具体：服务端发过 Set Compression 之后，达到阈值的包**必须**压缩，
 * 否则可以直接踢人。而服务端把阈值设成 0（全压缩）完全合规，客户端不能假设阈值一定够大。
 * 之前这里是直接抛错，等于「遇到合法的服务端配置就断线」。
 *
 * stored block 是 RFC 1951 里定义的第三种块类型，不是绕过校验的土办法：
 * 解出来逐字节等于原文，任何标准 inflater 都认，包括 MC 服务端。
 * 代价是体积不降反增（每 65535 字节多 5 字节头），对小包无所谓。
 * 真做 LZ77 + Huffman 是后续优化，不是正确性前提。
 */
public func zlibCompressStored(data: Array<UInt8>): Array<UInt8> {
    let out = ByteSink(capacity: data.size + data.size / 65535 * 5 + 16)
    // CMF=0x78（CM=8, CINFO=7），FLG=0x01：FCHECK 使 0x7801 % 31 == 0，无 FDICT
    out.writeByte(0x78u8)
    out.writeByte(0x01u8)
    var off: Int64 = 0
    if (data.size == 0) {
        // 空输入也要有一个 BFINAL 的空 stored block
        out.writeByte(0x01u8)
        out.writeByte(0x00u8)
        out.writeByte(0x00u8)
        out.writeByte(0xFFu8)
        out.writeByte(0xFFu8)
    }
    while (off < data.size) {
        var n = data.size - off
        if (n > 65535) {
            n = 65535
        }
        let isLast = (off + n) >= data.size
        var head: UInt8 = 0x00
        if (isLast) {
            head = 0x01
        }
        out.writeByte(head)
        out.writeByte(UInt8(n & 0xFF))
        out.writeByte(UInt8((n >> 8) & 0xFF))
        let nlen = n ^ 0xFFFF
        out.writeByte(UInt8(nlen & 0xFF))
        out.writeByte(UInt8((nlen >> 8) & 0xFF))
        out.writeRaw(data[off..off + n])
        off = off + n
    }
    let sum = adler32(data)
    out.writeByte(UInt8((sum >> 24) & 0xFF))
    out.writeByte(UInt8((sum >> 16) & 0xFF))
    out.writeByte(UInt8((sum >> 8) & 0xFF))
    out.writeByte(UInt8(sum & 0xFF))
    return out.snapshot()
}
