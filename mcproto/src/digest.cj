package mcproto

/*
 * MD5（RFC 1321）。
 *
 * 写它的唯一原因是离线 UUID：原版算法是 UUIDv3，摘要函数是 MD5，
 * 输入固定为 "OfflinePlayer:<昵称>"。少了这一步，同一个昵称在服务端眼里
 * 会变成另一个玩家，离线模式的功能（背包、位置）就串不起来。
 *
 * 仓颉标准库里没有摘要算法，这里手写一份。所有中间量都按 32 位语义做掩码，
 * 因为 MD5 的加法本来就该溢出回绕，语言若是带溢出检查就会在这里炸。
 */

let MD5_K: Array<Int64> = [
    0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee, 0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
    0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be, 0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
    0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa, 0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
    0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed, 0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
    0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c, 0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
    0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05, 0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
    0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039, 0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
    0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1, 0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391
]

let MD5_S: Array<Int64> = [
    7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
    5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
    4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
    6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21
]

let M32: Int64 = 0xFFFFFFFF

/** 32 位左循环移位。先左移再右移拼回，全程掩到 32 位，避免碰到溢出检查。 */
func rotl32(x: Int64, s: Int64): Int64 {
    return ((x << s) | (x >> (32 - s))) & M32
}

func md5Pad(data: Array<UInt8>): Array<UInt8> {
    let total = data.size
    // 0x80 + 补零到 56 mod 64 + 8 字节位长度
    var padLen = 64 - ((total + 9) % 64)
    if (padLen == 64) {
        padLen = 0
    }
    let out = Array<UInt8>(total + 9 + padLen, repeat: 0)
    for (i in 0..total) {
        out[i] = data[i]
    }
    out[total] = 0x80
    let bits = Int64(total) * 8
    let start = out.size - 8
    for (i in 0..8) {
        out[start + i] = UInt8((bits >> (8 * i)) & 0xFF)
    }
    return out
}

/** 返回 16 字节摘要。 */
public func md5(data: Array<UInt8>): Array<UInt8> {
    let msg = md5Pad(data)
    var a0: Int64 = 0x67452301
    var b0: Int64 = 0xefcdab89
    var c0: Int64 = 0x98badcfe
    var d0: Int64 = 0x10325476

    var offset = 0
    while (offset < msg.size) {
        // 每块 16 个 32 位字，小端
        let m = Array<Int64>(16, repeat: 0)
        for (i in 0..16) {
            let p = offset + i * 4
            m[i] = Int64(msg[p]) | (Int64(msg[p + 1]) << 8) | (Int64(msg[p + 2]) << 16) |
                   (Int64(msg[p + 3]) << 24)
        }

        var a = a0
        var b = b0
        var c = c0
        var d = d0

        var i = 0
        while (i < 64) {
            var f: Int64 = 0
            var g: Int64 = 0
            if (i < 16) {
                f = (b & c) | ((b ^ M32) & d)
                g = i
            } else if (i < 32) {
                f = (d & b) | ((d ^ M32) & c)
                g = (5 * i + 1) % 16
            } else if (i < 48) {
                f = b ^ c ^ d
                g = (3 * i + 5) % 16
            } else {
                f = c ^ (b | (d ^ M32))
                g = (7 * i) % 16
            }
            let sum = (a + f + MD5_K[i] + m[g]) & M32
            let rotated = rotl32(sum, MD5_S[i])
            let next = (b + rotated) & M32
            a = d
            d = c
            c = b
            b = next
            i = i + 1
        }

        a0 = (a0 + a) & M32
        b0 = (b0 + b) & M32
        c0 = (c0 + c) & M32
        d0 = (d0 + d) & M32
        offset = offset + 64
    }

    let out = Array<UInt8>(16, repeat: 0)
    let words = [a0, b0, c0, d0]
    for (w in 0..4) {
        for (i in 0..4) {
            out[w * 4 + i] = UInt8((words[w] >> (8 * i)) & 0xFF)
        }
    }
    return out
}

func hexCharOf(v: Int64): UInt8 {
    if (v < 10) {
        return UInt8(48 + v)
    }
    return UInt8(87 + v)
}

public func toHex(data: Array<UInt8>): String {
    let out = Array<UInt8>(data.size * 2, repeat: 0)
    for (i in 0..data.size) {
        let v = Int64(data[i])
        out[i * 2] = hexCharOf(v / 16)
        out[i * 2 + 1] = hexCharOf(v % 16)
    }
    return String.fromUtf8(out)
}

public func md5Hex(data: Array<UInt8>): String {
    return toHex(md5(data))
}

/**
 * 离线 UUID：UUIDv3("OfflinePlayer:" + 昵称)，即 MD5 后覆写版本位与变体位。
 *
 * 版本位取 3（名字派生），变体位取 RFC 4122 的 10xx，
 * 与原版服务端生成的值逐字节相同，这样同一个昵称在哪都能对上同一份存档。
 */
public func offlineUuidBytes(name: Array<UInt8>): Array<UInt8> {
    let prefix = "OfflinePlayer:".toArray()
    let raw = name
    let joined = Array<UInt8>(prefix.size + raw.size, repeat: 0)
    for (i in 0..prefix.size) {
        joined[i] = prefix[i]
    }
    for (i in 0..raw.size) {
        joined[prefix.size + i] = raw[i]
    }
    let digest = md5(joined)
    digest[6] = UInt8(Int64(digest[6]) & 0x0F) | 0x30
    digest[8] = UInt8(Int64(digest[8]) & 0x3F) | 0x80
    return digest
}

public func offlineUuid(name: String): Array<UInt8> {
    return offlineUuidBytes(name.toArray())
}

/** 8-4-4-4-12 文本形式，共 36 字符。 */
public func uuidToText(u: Array<UInt8>): String {
    if (u.size != 16) {
        throw ProtocolError("UUID 应为 16 字节，实际 ${u.size}")
    }
    let out = Array<UInt8>(36, repeat: 0)
    var w = 0
    for (i in 0..16) {
        if (i == 4 || i == 6 || i == 8 || i == 10) {
            out[w] = 45u8
            w = w + 1
        }
        let v = Int64(u[i])
        out[w] = hexCharOf(v / 16)
        out[w + 1] = hexCharOf(v % 16)
        w = w + 2
    }
    return String.fromUtf8(out)
}
