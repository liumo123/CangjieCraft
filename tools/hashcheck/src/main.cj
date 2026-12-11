package hashcheck

import std.fs.*
import mcproto.*

/*
 * hashcheck —— 摘要与离线 UUID 验证器。
 *
 * 两个用途：
 *   hashcheck <file>           打印文件内容的 MD5
 *   hashcheck --name <昵称>    打印该昵称的离线 UUID（UUIDv3）
 *
 * Python 侧用 hashlib 做同一件事，两边输出必须逐字节相同。
 * MD5 的实现细节（补位长度、字序、循环移位）错一处，摘要就完全变样，
 * 所以这条差分测试对实现是全覆盖的。
 */

let USAGE = "用法: hashcheck <file>\n      hashcheck --name <昵称>\n      hashcheck --name-hex <UTF-8 的十六进制>"

/** 十六进制串转字节，长度必须为偶数。 */
func hexToBytes(s: String): Array<UInt8> {
    let chars = s.toArray()
    if (chars.size % 2 != 0) {
        throw ProtocolError("十六进制串长度必须为偶数: ${chars.size}")
    }
    let out = Array<UInt8>(chars.size / 2, repeat: 0)
    var i = 0
    while (i < chars.size) {
        out[i / 2] = UInt8(nibble(chars[i]) * 16 + nibble(chars[i + 1]))
        i = i + 2
    }
    return out
}

func nibble(c: UInt8): Int64 {
    let v = Int64(c)
    if (v >= 48 && v <= 57) {
        return v - 48
    }
    if (v >= 97 && v <= 102) {
        return v - 87
    }
    if (v >= 65 && v <= 70) {
        return v - 55
    }
    throw ProtocolError("非法十六进制字符")
}

main(args: Array<String>): Int64 {
    if (args.size < 1) {
        println(USAGE)
        return 1
    }
    if (args[0] == "--name") {
        if (args.size < 2) {
            println(USAGE)
            return 1
        }
        let name = args[1]
        let uuid = offlineUuid(name)
        let joined = ("OfflinePlayer:" + name).toArray()
        println("name=${name}")
        println("uuid=${uuidToText(uuid)}")
        println("uuid_bytes=${toHex(uuid)}")
        println("md5_of_input=${md5Hex(joined)}")
        return 0
    }

    if (args[0] == "--name-hex") {
        if (args.size < 2) {
            println(USAGE)
            return 1
        }
        let bytes = hexToBytes(args[1])
        let uuid = offlineUuidBytes(bytes)
        println("name_hex=${args[1]}")
        println("uuid=${uuidToText(uuid)}")
        println("uuid_bytes=${toHex(uuid)}")
        var joined = "OfflinePlayer:".toArray()
        let all = Array<UInt8>(joined.size + bytes.size, repeat: 0)
        for (i in 0..joined.size) {
            all[i] = joined[i]
        }
        for (i in 0..bytes.size) {
            all[joined.size + i] = bytes[i]
        }
        println("md5_of_input=${md5Hex(all)}")
        return 0
    }

    var raw = Array<UInt8>(0, repeat: 0)
    try {
        raw = File.readFrom(args[0])
    } catch (e: Exception) {
        println("ERROR: 读取失败 ${args[0]}: ${e.message}")
        return 2
    }
    println("size=${raw.size}")
    println("md5=${md5Hex(raw)}")
    return 0
}
