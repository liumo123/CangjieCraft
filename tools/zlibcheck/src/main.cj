package zlibcheck

import std.fs.*
import mcproto.*

/*
 * zlibcheck —— 用仓颉实现的 zlib 解压验证器。
 *
 * 用途：把 tests 里 Python 生成的 .zlib 样本喂进来，输出解压后字节，
 * 由 Python 侧做逐字节比对。这样 inflate 的每种块类型都能被固定样本覆盖。
 *
 * 用法: zlibcheck <in.zlib> <out.bin>
 */

main(args: Array<String>): Int64 {
    if (args.size < 2) {
        eprintln("用法: zlibcheck <in.zlib> <out.bin>")
        return 2
    }
    let src = File.readFrom(args[0])
    try {
        let out = zlibDecompress(src)
        File.writeTo(args[1], out)
        println("ok: ${src.size} -> ${out.size} bytes")
        return 0
    } catch (e: ZlibError) {
        eprintln("[zlib 错误] ${e.message}")
        return 1
    }
}
