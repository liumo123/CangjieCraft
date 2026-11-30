package mcproto

import std.collection.*

/*
 * NBT（Named Binary Tag）读写。
 *
 * 为什么 M1 绕不开：1.20.2 之后 Join Game 包里带 registry codec（整份注册表），
 * 区块包里的 Heightmaps 也是 NBT。不解析 NBT 就进不了世界。
 *
 * 两种根格式：
 *   - 传统（文件/磁盘）：tag 字节 + 根名(String) + payload
 *   - 网络（1.20.2+ Network NBT）：tag 字节 + payload，无根名
 *
 * 实现约束：
 *   - 大端字节序
 *   - 解析带深度与长度上限，畸形数据抛 NbtError 而不是把内存吃光
 *   - 复合类型用有序数组存键值对（不用 HashMap），保证「解析后重写」能逐字节还原
 */

public class NbtError <: Exception {
    public init(msg: String) {
        super(msg)
    }
}

public enum Nbt {
    | NbtEnd
    | NbtByte(Int8)
    | NbtShort(Int16)
    | NbtInt(Int32)
    | NbtLong(Int64)
    | NbtFloat(Float32)
    | NbtDouble(Float64)
    | NbtByteArray(Array<UInt8>)
    | NbtString(String)
    | NbtList(Int8, Array<Nbt>)
    | NbtCompound(Array<(String, Nbt)>)
    | NbtIntArray(Array<Int32>)
    | NbtLongArray(Array<Int64>)
}

let NBT_MAX_DEPTH: Int64 = 512
let NBT_MAX_ARRAY: Int64 = 16_777_216
let NBT_MAX_STRING: Int64 = 32767

// ---------- 大端基础读取 ----------

func nbtReadI8(cur: ByteCursor): Int8 {
    let raw = Int64(cur.readByte())
    if (raw >= 128) {
        return Int8(raw - 256)
    }
    return Int8(raw)
}

func nbtReadI16(cur: ByteCursor): Int16 {
    var v: Int64 = 0
    var i = 0
    while (i < 2) {
        v = (v << 8) | Int64(cur.readByte())
        i = i + 1
    }
    if (v >= 32768) {
        v = v - 65536
    }
    return Int16(v)
}

func nbtReadI32(cur: ByteCursor): Int32 {
    var v: Int64 = 0
    var i = 0
    while (i < 4) {
        v = (v << 8) | Int64(cur.readByte())
        i = i + 1
    }
    if (v >= 2147483648) {
        v = v - 4294967296
    }
    return Int32(v)
}

/** Int64 用「高 32 位 + 低 32 位」拼，避免 8 次左移触发溢出检查。 */
func nbtReadI64(cur: ByteCursor): Int64 {
    let hi = Int64(nbtReadI32(cur))
    let lo = Int64(nbtReadI32(cur)) & 0xFFFFFFFF
    return (hi << 32) | lo
}

/** 浮点位模式需要无符号读，和有符号路径分开，避免负数转换被拦。 */
func nbtReadU32(cur: ByteCursor): UInt32 {
    var v: UInt32 = 0
    var i = 0
    while (i < 4) {
        v = (v << 8) | UInt32(cur.readByte())
        i = i + 1
    }
    return v
}

func nbtReadU64(cur: ByteCursor): UInt64 {
    var v: UInt64 = 0
    var i = 0
    while (i < 8) {
        v = (v << 8) | UInt64(cur.readByte())
        i = i + 1
    }
    return v
}

func nbtReadString(cur: ByteCursor): String {
    let n = Int64(nbtReadI16(cur))
    if (n < 0) {
        // 以无符号解读：长度字段本身是 unsigned short
        let fixed = n + 65536
        if (fixed > NBT_MAX_STRING) {
            throw NbtError("NBT 字符串过长：${fixed}")
        }
        return String.fromUtf8(cur.readBytes(fixed))
    }
    if (n > NBT_MAX_STRING) {
        throw NbtError("NBT 字符串过长：${n}")
    }
    return String.fromUtf8(cur.readBytes(n))
}

// ---------- 大端基础写入 ----------

func nbtWriteI8(sink: ByteSink, v: Int8): Unit {
    sink.writeByte(UInt8(Int64(v) & 0xFF))
}

func nbtWriteI16(sink: ByteSink, v: Int16): Unit {
    let x = Int64(v) & 0xFFFF
    sink.writeByte(UInt8((x >> 8) & 0xFF))
    sink.writeByte(UInt8(x & 0xFF))
}

func nbtWriteI32(sink: ByteSink, v: Int32): Unit {
    let x = Int64(v) & 0xFFFFFFFF
    sink.writeByte(UInt8((x >> 24) & 0xFF))
    sink.writeByte(UInt8((x >> 16) & 0xFF))
    sink.writeByte(UInt8((x >> 8) & 0xFF))
    sink.writeByte(UInt8(x & 0xFF))
}

func nbtWriteI64(sink: ByteSink, v: Int64): Unit {
    var i = 7
    while (i >= 0) {
        sink.writeByte(UInt8((v >> (i * 8)) & 0xFF))
        i = i - 1
    }
}

func nbtWriteU32(sink: ByteSink, v: UInt32): Unit {
    var i = 3
    while (i >= 0) {
        sink.writeByte(UInt8((v >> (i * 8)) & 0xFFu32))
        i = i - 1
    }
}

func nbtWriteU64(sink: ByteSink, v: UInt64): Unit {
    var i = 7
    while (i >= 0) {
        sink.writeByte(UInt8((v >> (i * 8)) & 0xFFu64))
        i = i - 1
    }
}

func nbtWriteString(sink: ByteSink, s: String): Unit {
    let raw = s.toArray()
    if (raw.size > NBT_MAX_STRING) {
        throw NbtError("NBT 字符串过长：${raw.size}")
    }
    nbtWriteI16(sink, Int16(raw.size))
    sink.writeRaw(raw)
}

// ---------- 解析 ----------

func nbtReadPayload(cur: ByteCursor, tag: Int64, depth: Int64): Nbt {
    if (depth > NBT_MAX_DEPTH) {
        throw NbtError("NBT 嵌套过深（>${NBT_MAX_DEPTH}）")
    }
    if (tag == 1) {
        return NbtByte(nbtReadI8(cur))
    }
    if (tag == 2) {
        return NbtShort(nbtReadI16(cur))
    }
    if (tag == 3) {
        return NbtInt(nbtReadI32(cur))
    }
    if (tag == 4) {
        return NbtLong(nbtReadI64(cur))
    }
    if (tag == 5) {
        return NbtFloat(Float32.fromBits(nbtReadU32(cur)))
    }
    if (tag == 6) {
        return NbtDouble(Float64.fromBits(nbtReadU64(cur)))
    }
    if (tag == 7) {
        let n = Int64(nbtReadI32(cur))
        if (n < 0 || n > NBT_MAX_ARRAY) {
            throw NbtError("ByteArray 长度非法：${n}")
        }
        return NbtByteArray(cur.readBytes(n))
    }
    if (tag == 8) {
        return NbtString(nbtReadString(cur))
    }
    if (tag == 9) {
        let elemTag = nbtReadI8(cur)
        let n = Int64(nbtReadI32(cur))
        if (n < 0 || n > NBT_MAX_ARRAY) {
            throw NbtError("List 长度非法：${n}")
        }
        if (n > 0 && Int64(elemTag) == 0) {
            throw NbtError("非空 List 的元素类型不能是 TAG_End")
        }
        let items = Array<Nbt>(n, repeat: NbtEnd)
        var i: Int64 = 0
        while (i < n) {
            items[i] = nbtReadPayload(cur, Int64(elemTag), depth + 1)
            i = i + 1
        }
        return NbtList(elemTag, items)
    }
    if (tag == 10) {
        let pairs = ArrayList<(String, Nbt)>()
        while (true) {
            let t = Int64(nbtReadI8(cur))
            if (t == 0) {
                break
            }
            let name = nbtReadString(cur)
            let v = nbtReadPayload(cur, t, depth + 1)
            pairs.add((name, v))
        }
        return NbtCompound(pairs.toArray())
    }
    if (tag == 11) {
        let n = Int64(nbtReadI32(cur))
        if (n < 0 || n > NBT_MAX_ARRAY) {
            throw NbtError("IntArray 长度非法：${n}")
        }
        let out = Array<Int32>(n, repeat: 0)
        var i: Int64 = 0
        while (i < n) {
            out[i] = nbtReadI32(cur)
            i = i + 1
        }
        return NbtIntArray(out)
    }
    if (tag == 12) {
        let n = Int64(nbtReadI32(cur))
        if (n < 0 || n > NBT_MAX_ARRAY) {
            throw NbtError("LongArray 长度非法：${n}")
        }
        let out = Array<Int64>(n, repeat: 0)
        var i: Int64 = 0
        while (i < n) {
            out[i] = nbtReadI64(cur)
            i = i + 1
        }
        return NbtLongArray(out)
    }
    throw NbtError("未知 NBT 标签类型：${tag}")
}

/** 网络格式：tag 字节 + payload，无根名（1.20.2+ 的 Join Game 用这个）。 */
public func nbtReadNetwork(cur: ByteCursor): Nbt {
    let tag = Int64(nbtReadI8(cur))
    if (tag == 0) {
        throw NbtError("网络 NBT 根标签不能是 TAG_End")
    }
    return nbtReadPayload(cur, tag, 1)
}

/** 传统格式：tag 字节 + 根名 + payload。返回值第一项是根名。 */
public func nbtReadNamed(cur: ByteCursor): (String, Nbt) {
    let tag = Int64(nbtReadI8(cur))
    if (tag == 0) {
        throw NbtError("NBT 根标签不能是 TAG_End")
    }
    let name = nbtReadString(cur)
    return (name, nbtReadPayload(cur, tag, 1))
}

// ---------- 序列化 ----------

func nbtTagOf(v: Nbt): Int64 {
    match (v) {
        case NbtEnd => 0
        case NbtByte(_) => 1
        case NbtShort(_) => 2
        case NbtInt(_) => 3
        case NbtLong(_) => 4
        case NbtFloat(_) => 5
        case NbtDouble(_) => 6
        case NbtByteArray(_) => 7
        case NbtString(_) => 8
        case NbtList(_, _) => 9
        case NbtCompound(_) => 10
        case NbtIntArray(_) => 11
        case NbtLongArray(_) => 12
    }
}

func nbtWritePayload(sink: ByteSink, v: Nbt, depth: Int64): Unit {
    if (depth > NBT_MAX_DEPTH) {
        throw NbtError("NBT 嵌套过深（>${NBT_MAX_DEPTH}）")
    }
    match (v) {
        case NbtByte(b) => nbtWriteI8(sink, b)
        case NbtShort(s) => nbtWriteI16(sink, s)
        case NbtInt(i) => nbtWriteI32(sink, i)
        case NbtLong(l) => nbtWriteI64(sink, l)
        case NbtFloat(f) => nbtWriteU32(sink, f.toBits())
        case NbtDouble(d) => nbtWriteU64(sink, d.toBits())
        case NbtByteArray(arr) =>
            nbtWriteI32(sink, Int32(arr.size))
            sink.writeRaw(arr)
        case NbtString(s) => nbtWriteString(sink, s)
        case NbtList(elemTag, items) =>
            nbtWriteI8(sink, elemTag)
            nbtWriteI32(sink, Int32(items.size))
            var i: Int64 = 0
            while (i < items.size) {
                nbtWritePayload(sink, items[i], depth + 1)
                i = i + 1
            }
        case NbtCompound(pairs) =>
            var i: Int64 = 0
            while (i < pairs.size) {
                let name = pairs[i][0]
                let child = pairs[i][1]
                nbtWriteI8(sink, Int8(nbtTagOf(child)))
                nbtWriteString(sink, name)
                nbtWritePayload(sink, child, depth + 1)
                i = i + 1
            }
            sink.writeByte(0) // TAG_End
        case NbtIntArray(arr) =>
            nbtWriteI32(sink, Int32(arr.size))
            var i: Int64 = 0
            while (i < arr.size) {
                nbtWriteI32(sink, arr[i])
                i = i + 1
            }
        case NbtLongArray(arr) =>
            nbtWriteI32(sink, Int32(arr.size))
            var i: Int64 = 0
            while (i < arr.size) {
                nbtWriteI64(sink, arr[i])
                i = i + 1
            }
        case NbtEnd => throw NbtError("TAG_End 不应作为根或列表元素出现")
    }
}

/** 网络格式序列化：tag 字节 + payload。 */
public func nbtWriteNetwork(sink: ByteSink, v: Nbt): Unit {
    let tag = nbtTagOf(v)
    if (tag == 0) {
        throw NbtError("网络 NBT 根标签不能是 TAG_End")
    }
    nbtWriteI8(sink, Int8(tag))
    nbtWritePayload(sink, v, 1)
}

/** 传统格式序列化：tag 字节 + 根名 + payload。 */
public func nbtWriteNamed(sink: ByteSink, name: String, v: Nbt): Unit {
    let tag = nbtTagOf(v)
    if (tag == 0) {
        throw NbtError("NBT 根标签不能是 TAG_End")
    }
    nbtWriteI8(sink, Int8(tag))
    nbtWriteString(sink, name)
    nbtWritePayload(sink, v, 1)
}
