package mcproto

/*
 * Minecraft Java Edition 协议基础编解码。
 *
 * 帧格式（1.7 之后，未启用压缩）：
 *   VarInt(包长度) + VarInt(包ID) + payload
 * 启用压缩后（Login 之后的阈值包）：
 *   VarInt(帧长度) + VarInt(未压缩长度) + payload
 *   —— 未压缩长度为 0 表示该包本身未压缩。
 *
 * 本文件只做字节层面的读写与 VarInt 编解码，不含任何包 ID 语义，
 * 便于跨协议版本复用。
 */

let MAX_VARINT_BYTES: Int64 = 5

/** 可变长整数编码的上界检查，防止畸形报文导致死循环。 */
public class ProtocolError <: Exception {
    public init(msg: String) {
        super(msg)
    }
}

/** 只增不改的字节写入端，容量按 2 倍增长。 */
public class ByteSink {
    private var buf: Array<UInt8>
    private var len: Int64

    public init(capacity!: Int64 = 64) {
        this.buf = Array<UInt8>(capacity, repeat: 0)
        this.len = 0
    }

    public func size(): Int64 {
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

    public func writeByte(b: UInt8): Unit {
        this.ensure(1)
        this.buf[this.len] = b
        this.len = this.len + 1
    }

    public func writeRaw(data: Array<UInt8>): Unit {
        this.ensure(data.size)
        for (i in 0..data.size) {
            this.buf[this.len] = data[i]
            this.len = this.len + 1
        }
    }

    public func writeUShort(v: Int64): Unit {
        this.writeByte(UInt8((v >> 8) & 0xFF))
        this.writeByte(UInt8(v & 0xFF))
    }

    /**
     * 写入 VarInt。
     *
     * 协议语义是 Java 的 int（32 位有符号），这里先截到低 32 位再按无符号处理，
     * 保证 protocolVersion=-1 这类入参编码成 FF FF FF FF 0F，而不是死循环或多字节。
     */
    public func writeVarInt(value: Int64): Unit {
        var v = value & 0xFFFFFFFF
        while (true) {
            var b = UInt8(v & 0x7F)
            v = v >> 7
            if (v == 0) {
                this.writeByte(b)
                return
            }
            b = b | 0x80
            this.writeByte(b)
        }
    }

    public func writeString(s: String): Unit {
        let raw = s.toArray()
        if (raw.size > 32767 * 4) {
            throw ProtocolError("string too long: ${raw.size} bytes")
        }
        this.writeVarInt(raw.size)
        this.writeRaw(raw)
    }

    /** 大端 i32。协议里的整数一律大端，跟 VarInt 的 LEB128 不是一回事。 */
    public func writeInt(v: Int64): Unit {
        this.writeByte(UInt8((v >> 24) & 0xFF))
        this.writeByte(UInt8((v >> 16) & 0xFF))
        this.writeByte(UInt8((v >> 8) & 0xFF))
        this.writeByte(UInt8(v & 0xFF))
    }

    public func writeLong(v: Int64): Unit {
        var i = 7
        while (i >= 0) {
            this.writeByte(UInt8((v >> (i * 8)) & 0xFF))
            i = i - 1
        }
    }

    /** 直接写 4 个原始字节，用于 Float32 的位模式与调色板 long 之类。 */
    public func writeRawU32(v: UInt32): Unit {
        this.writeByte(UInt8((v >> 24) & 0xFF))
        this.writeByte(UInt8((v >> 16) & 0xFF))
        this.writeByte(UInt8((v >> 8) & 0xFF))
        this.writeByte(UInt8(v & 0xFF))
    }

    public func writeRawU64(v: UInt64): Unit {
        var i = 7
        while (i >= 0) {
            this.writeByte(UInt8((v >> (i * 8)) & 0xFF))
            i = i - 1
        }
    }

    public func writeFloat(f: Float32): Unit {
        this.writeRawU32(f.toBits())
    }

    public func writeDouble(d: Float64): Unit {
        this.writeRawU64(d.toBits())
    }

    public func writeBool(b: Bool): Unit {
        if (b) {
            this.writeByte(1u8)
        } else {
            this.writeByte(0u8)
        }
    }

    /** 拷贝出有效区间的字节。 */
    public func snapshot(): Array<UInt8> {
        let out = Array<UInt8>(this.len, repeat: 0)
        for (i in 0..this.len) {
            out[i] = this.buf[i]
        }
        return out
    }

    /** 在头部插入帧长度，生成可直接发送的完整帧。 */
    public func frame(): Array<UInt8> {
        let body = this.snapshot()
        let head = ByteSink(capacity: 8)
        head.writeVarInt(body.size)
        let headBytes = head.snapshot()
        let out = Array<UInt8>(headBytes.size + body.size, repeat: 0)
        for (i in 0..headBytes.size) {
            out[i] = headBytes[i]
        }
        for (i in 0..body.size) {
            out[headBytes.size + i] = body[i]
        }
        return out
    }
}

/** 只读字节游标，越界即抛 ProtocolError。 */
public class ByteCursor {
    private let data: Array<UInt8>
    private var pos: Int64

    public init(data: Array<UInt8>) {
        this.data = data
        this.pos = 0
    }

    public func remaining(): Int64 {
        return this.data.size - this.pos
    }

    public func readByte(): UInt8 {
        if (this.pos >= this.data.size) {
            throw ProtocolError("unexpected end of packet at offset ${this.pos}")
        }
        let b = this.data[this.pos]
        this.pos = this.pos + 1
        return b
    }

    public func readVarInt(): Int64 {
        var value: Int64 = 0
        var shift: Int64 = 0
        var i = 0
        while (i < MAX_VARINT_BYTES) {
            let b = this.readByte()
            value = value | (Int64(Int64(b) & 0x7F) << shift)
            if ((Int64(b) & 0x80) == 0) {
                // 与 Java int 对齐：最高位置位时解释为负数
                if (value >= 0x80000000) {
                    return value - 0x100000000
                }
                return value
            }
            shift = shift + 7
            i = i + 1
        }
        throw ProtocolError("varint too big (more than ${MAX_VARINT_BYTES} bytes)")
    }

    public func readBytes(n: Int64): Array<UInt8> {
        if (n < 0 || n > this.remaining()) {
            throw ProtocolError("read ${n} bytes but only ${this.remaining()} available")
        }
        let out = Array<UInt8>(n, repeat: 0)
        for (i in 0..n) {
            out[i] = this.data[this.pos + i]
        }
        this.pos = this.pos + n
        return out
    }

    public func readString(): String {
        let n = this.readVarInt()
        let raw = this.readBytes(n)
        return String.fromUtf8(raw)
    }

    /** 无符号 u16。字符串长度以外的 u16 字段（端口、NBT 键长）都走这里。 */
    public func readUShort(): Int64 {
        return (Int64(this.readByte()) << 8) | Int64(this.readByte())
    }

    public func readUByte(): Int64 {
        return Int64(this.readByte())
    }

    /** 大端 i32，按 Java int 解释符号。 */
    public func readInt(): Int64 {
        var v: Int64 = 0
        for (_ in 0..4) {
            v = (v << 8) | Int64(this.readByte())
        }
        if (v >= 0x80000000) {
            return v - 0x100000000
        }
        return v
    }

    public func readLong(): Int64 {
        // 高低 32 位分开取，避免负数移位时被符号位污染
        let hi = Int64(this.readByte()) << 56
        let b6 = Int64(this.readByte()) << 48
        let b5 = Int64(this.readByte()) << 40
        let b4 = Int64(this.readByte()) << 32
        let b3 = Int64(this.readByte()) << 24
        let b2 = Int64(this.readByte()) << 16
        let b1 = Int64(this.readByte()) << 8
        let b0 = Int64(this.readByte())
        return hi | b6 | b5 | b4 | b3 | b2 | b1 | b0
    }

    public func readFloat(): Float32 {
        var v: UInt32 = 0
        for (_ in 0..4) {
            v = (v << 8) | UInt32(this.readByte())
        }
        return Float32.fromBits(v)
    }

    public func readDouble(): Float64 {
        var v: UInt64 = 0
        for (_ in 0..8) {
            v = (v << 8) | UInt64(this.readByte())
        }
        return Float64.fromBits(v)
    }

    public func readBool(): Bool {
        return this.readByte() != 0u8
    }
}
