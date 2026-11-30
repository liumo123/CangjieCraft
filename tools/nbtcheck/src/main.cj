package nbtcheck

import std.collection.*
import std.fs.*
import mcproto.*

/*
 * nbtcheck —— NBT 往返验证器。
 *
 * 读一个 NBT 文件，解析成内存树，再重新序列化写出去。
 * 只要实现正确，输出必须与输入**逐字节相同**——这是比「结构看起来对」强得多的判据。
 * Python 侧用独立实现生成样本，构成差分测试。
 *
 * 用法:
 *   nbtcheck <in.nbt> <out.nbt>            网络格式（tag + payload，无根名）
 *   nbtcheck --named <in.nbt> <out.nbt>    传统格式（tag + 根名 + payload）
 */

main(args: Array<String>): Int64 {
    var named = false
    let files = ArrayList<String>()
    for (a in args) {
        if (a == "--named") {
            named = true
        } else if (a.startsWith("-")) {
            eprintln("未知参数: ${a}")
            return 2
        } else {
            files.add(a)
        }
    }
    if (files.size < 2) {
        eprintln("用法: nbtcheck [--named] <in.nbt> <out.nbt>")
        return 2
    }

    let raw = File.readFrom(files[0])
    let cur = ByteCursor(raw)
    let sink = ByteSink(capacity: raw.size + 64)
    try {
        if (named) {
            let root = nbtReadNamed(cur)
            nbtWriteNamed(sink, root[0], root[1])
        } else {
            nbtWriteNetwork(sink, nbtReadNetwork(cur))
        }
    } catch (e: NbtError) {
        eprintln("[nbt 错误] ${e.message}")
        return 1
    } catch (e: ProtocolError) {
        eprintln("[数据截断] ${e.message}")
        return 1
    }

    if (cur.remaining() != 0) {
        eprintln("[警告] 解析后还剩 ${cur.remaining()} 字节未消费")
    }
    let out = sink.snapshot()
    File.writeTo(files[1], out)
    println("ok: ${raw.size} -> ${out.size} bytes")
    return 0
}
