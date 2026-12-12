package regdump

import std.fs.*
import std.collection.*
import mcproto.*

/*
 * 把抓包里的 Configuration/Registry Data 包体解析成可读文本。
 *
 * 用途：M2 要自己发 Registry Data，字段和枚举值必须跟真实服务端一致。
 * 与其照文档猜，不如把 Paper 发的字节解出来照抄结构。
 *
 * 用法: regdump <3-12-7.bin> [条目过滤子串]
 */

func pad(depth: Int64): String {
    var s = ""
    var i: Int64 = 0
    while (i < depth) {
        s = s + "  "
        i = i + 1
    }
    return s
}

func dump(v: Nbt, depth: Int64): Unit {
    match (v) {
        case NbtEnd => println("${pad(depth)}<end>")
        case NbtByte(b) => println("${pad(depth)}byte ${b}")
        case NbtShort(s) => println("${pad(depth)}short ${s}")
        case NbtInt(i) => println("${pad(depth)}int ${i}")
        case NbtLong(l) => println("${pad(depth)}long ${l}")
        case NbtFloat(f) => println("${pad(depth)}float ${f}")
        case NbtDouble(d) => println("${pad(depth)}double ${d}")
        case NbtString(s) => println("${pad(depth)}str \"${s}\"")
        case NbtByteArray(a) =>
            println("${pad(depth)}byte[] len=${a.size}")
        case NbtIntArray(a) =>
            println("${pad(depth)}int[] len=${a.size}")
        case NbtLongArray(a) =>
            println("${pad(depth)}long[] len=${a.size}")
        case NbtList(_, items) =>
            println("${pad(depth)}list[${items.size}]")
            for (it in items) {
                dump(it, depth + 1)
            }
        case NbtCompound(fields) =>
            println("${pad(depth)}{")
            for ((k, val) in fields) {
                print("${pad(depth + 1)}${k}: ")
                dumpInline(val, depth + 1)
            }
            println("${pad(depth)}}")
        case _ => println("${pad(depth)}?")
    }
}

/** 复合字段名后面直接跟值，所以值不打换行前缀。 */
func dumpInline(v: Nbt, depth: Int64): Unit {
    match (v) {
        case NbtEnd => println("<end>")
        case NbtByte(b) => println("byte ${b}")
        case NbtShort(s) => println("short ${s}")
        case NbtInt(i) => println("int ${i}")
        case NbtLong(l) => println("long ${l}")
        case NbtFloat(f) => println("float ${f}")
        case NbtDouble(d) => println("double ${d}")
        case NbtString(s) => println("\"${s}\"")
        case NbtByteArray(a) => println("byte[${a.size}]")
        case NbtIntArray(a) => println("int[${a.size}]")
        case NbtLongArray(a) => println("long[${a.size}]")
        case NbtList(_, items) =>
            println("list[${items.size}]")
            for (it in items) {
                dump(it, depth + 1)
            }
        case NbtCompound(fields) =>
            println("{")
            for ((k, val) in fields) {
                print("${pad(depth + 1)}${k}: ")
                dumpInline(val, depth + 1)
            }
            println("${pad(depth)}}")
        case _ => println("?")
    }
}

main(args: Array<String>): Int64 {
    if (args.size < 1) {
        println("用法: regdump <registry data 包体文件> [条目过滤子串]")
        return 1
    }
    let path = args[0]
    var filter = ""
    if (args.size >= 2) {
        filter = args[1]
    }
    let bytes = File.readFrom(path)
    let cur = ByteCursor(bytes)
    let registry = cur.readString()
    let count = cur.readVarInt()
    println("registry=${registry} entries=${count} bytes=${bytes.size}")
    var i: Int64 = 0
    while (i < count) {
        let name = cur.readString()
        let present = cur.readBool()
        if (filter.size == 0 || name.contains(filter)) {
            println("\n--- ${name} ---")
            if (present) {
                let nbt = nbtReadNetwork(cur)
                dump(nbt, 1)
            } else {
                println("  <无数据>")
            }
        } else if (present) {
            let nbt = nbtReadNetwork(cur)
            let _ = nbt
        }
        i = i + 1
    }
    println("\n剩余字节: ${cur.remaining()}")
    return 0
}
