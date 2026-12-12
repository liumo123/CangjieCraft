package zlibcheck

import std.fs.*
import mcproto.*

/*
 * zlibcheck —— 用仓颉实现的 zlib 验证器，两个方向：
 *
 *   zlibcheck <in.zlib> <out.bin>      解压：tests 里 Python 生成的样本，输出字节供比对
 *   zlibcheck --compress <in> <out>    压缩：仓颉产出的 zlib 流，由 Python zlib 解压校验
 *
 * 第二个方向不是凑数。压缩只有仓颉自己认，等于没验证过——服务端用的是标准 inflater，
 * 我们必须证明自己写出来的流，标准实现也能吃。
 *
 * 用法: zlibcheck <in.zlib> <out.bin>
 *      zlibcheck --compress <in.bin> <out.zlib>
 */

main(args: Array<String>): Int64 {
    if (args.size >= 1 && args[0] == "--compress") {
        if (args.size < 3) {
            eprintln("用法: zlibcheck --compress <in.bin> <out.zlib>")
            return 2
        }
        let raw = File.readFrom(args[1])
        let packed = zlibCompressStored(raw)
        File.writeTo(args[2], packed)
        println("ok: ${raw.size} -> ${packed.size} bytes")
        return 0
    }

    if (args.size < 2) {
        eprintln("用法: zlibcheck <in.zlib> <out.bin>")
        eprintln("      zlibcheck --compress <in.bin> <out.zlib>")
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
