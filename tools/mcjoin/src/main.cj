package mcjoin

import mcproto.*

/*
 * mcjoin —— 离线模式登录流程探针。
 *
 * 做的是一条完整链路：
 *   Handshake(nextState=2) -> Login Start -> [Set Compression] -> Login Success
 *   -> Login Acknowledged -> Configuration ... -> Finish Configuration
 *   -> Acknowledge Finish Configuration -> Play
 *
 * 每条收包都打一行 `EV <状态> <包ID> <包体长度>`，便于测试脚本按序断言，
 * 也便于以后接真实服务器时，把人家的实际包序和文档对一遍。
 *
 * 包 ID 是版本锁定的。下面这组取值属于 1.20.2 之后的状态划分，已对照协议 777 的
 * 包表核对过（Set Compression=0x03 / Login Success=0x02 / Login Acknowledged=0x03 /
 * Finish Configuration 双向都是 0x03）。协议号变了要重新核。
 */

let STATE_LOGIN: Int64 = 2
let STATE_CONFIG: Int64 = 3
let STATE_PLAY: Int64 = 4

let ID_HANDSHAKE: Int64 = 0x00
let ID_LOGIN_START: Int64 = 0x00
let ID_LOGIN_SUCCESS: Int64 = 0x02
let ID_SET_COMPRESSION: Int64 = 0x03
let ID_LOGIN_ACK: Int64 = 0x03
let ID_DISCONNECT_LOGIN: Int64 = 0x00
let ID_FINISH_CONFIG: Int64 = 0x03
let ID_ACK_FINISH_CONFIG: Int64 = 0x03

let USAGE = "用法: mcjoin <host> <port> <username> [--protocol N] [--max-packets K]\n" +
            "  例: mcjoin 127.0.0.1 25566 Bot --protocol 767"

/**
 * 离线 UUID。
 *
 * 原版算法是 UUIDv3，输入 "OfflinePlayer:<name>"，摘要用 MD5，本实现还没写 MD5，
 * 先用 FNV 派生 16 字节占位。自建服若开着离线模式且不校验 UUID，能连；
 * 正式接服前要换成真算法，否则同一昵称在不同客户端会被当成两个玩家。
 */
func offlineUuid(name: String): Array<UInt8> {
    let raw = name.toArray()
    var h1: Int64 = 2166136261
    var h2: Int64 = 3735928559
    for (i in 0..raw.size) {
        h1 = (h1 ^ Int64(raw[i])) & 0xFFFFFFFF
        h1 = (h1 * 16777619) & 0xFFFFFFFF
        h2 = (h2 ^ (Int64(raw[i]) + i)) & 0xFFFFFFFF
        h2 = (h2 * 16777619) & 0xFFFFFFFF
    }
    let out = Array<UInt8>(16, repeat: 0)
    for (i in 0..4) {
        out[i] = UInt8((h1 >> ((3 - i) * 8)) & 0xFF)
        out[4 + i] = UInt8((h2 >> ((3 - i) * 8)) & 0xFF)
        out[8 + i] = UInt8((h1 >> (i * 8)) & 0xFF)
        out[12 + i] = UInt8((h2 >> (i * 8)) & 0xFF)
    }
    // 版本位标成 3（名字派生），与原版一致，方便服务端日志看得懂
    out[6] = UInt8(Int64(out[6]) & 0x0F) | 0x30
    out[8] = UInt8(Int64(out[8]) & 0x3F) | 0x80
    return out
}

func hexChar(v: Int64): UInt8 {
    if (v < 10) {
        return UInt8(48 + v)
    }
    return UInt8(87 + v)
}

/** 16 字节 UUID 转 8-4-4-4-12 文本，共 36 字符，先按定长数组占位再一次性转字符串。 */
func uuidToText(u: Array<UInt8>): String {
    let out = Array<UInt8>(36, repeat: 0)
    var w = 0
    for (i in 0..u.size) {
        if (i == 4 || i == 6 || i == 8 || i == 10) {
            out[w] = 45u8
            w = w + 1
        }
        let v = Int64(u[i])
        out[w] = hexChar(v / 16)
        out[w + 1] = hexChar(v % 16)
        w = w + 2
    }
    return String.fromUtf8(out)
}

/** 手写解析，避免依赖 Int64.parse 的具体签名。非法输入返回哨兵值。 */
func parseIntArg(s: String): Int64 {
    if (s.size == 0) {
        return -99999
    }
    var v: Int64 = 0
    let chars = s.toArray()
    for (c in chars) {
        let d = Int64(c) - 48
        if (d < 0 || d > 9) {
            return -99999
        }
        v = v * 10 + d
        if (v > 1000000) {
            return -99999
        }
    }
    return v
}

main(args: Array<String>): Int64 {
    if (args.size < 3) {
        println(USAGE)
        return 1
    }
    let host = args[0]
    let port = parseIntArg(args[1])
    let name = args[2]
    var protocol: Int64 = 767
    var maxPackets: Int64 = 64

    var i = 3
    while (i < args.size) {
        if (args[i] == "--protocol" && i + 1 < args.size) {
            protocol = parseIntArg(args[i + 1])
            i = i + 2
        } else if (args[i] == "--max-packets" && i + 1 < args.size) {
            maxPackets = parseIntArg(args[i + 1])
            i = i + 2
        } else {
            println("未知参数: ${args[i]}")
            println(USAGE)
            return 1
        }
    }

    let conn = Conn(host, port)
    try {
        conn.connect()
    } catch (e: Exception) {
        println("ERROR: 连接 ${host}:${port} 失败: ${e.message}")
        return 2
    }

    try {
        // 1. Handshake，nextState = 2 表示要登录
        let hs = ByteSink(capacity: 320)
        hs.writeVarInt(protocol)
        hs.writeString(host)
        hs.writeUShort(port)
        hs.writeVarInt(STATE_LOGIN)
        conn.writePacket(ID_HANDSHAKE, hs)

        // 2. Login Start：昵称 + 16 字节 UUID
        let ls = ByteSink(capacity: 64)
        ls.writeString(name)
        ls.writeRaw(offlineUuid(name))
        conn.writePacket(ID_LOGIN_START, ls)
        println("SENT login_start name=${name} protocol=${protocol}")

        var state = STATE_LOGIN
        var count: Int64 = 0
        while (count < maxPackets) {
            let p = conn.readPacket()
            count = count + 1
            println("EV ${state} ${p.id} ${p.body.size}")

            if (state == STATE_LOGIN) {
                if (p.id == ID_SET_COMPRESSION) {
                    let t = p.cursor().readVarInt()
                    conn.enableCompression(t)
                    println("COMPRESSION ${t}")
                } else if (p.id == ID_LOGIN_SUCCESS) {
                    // 宽容解析：UUID 16 字节在前，随后是昵称字符串
                    let cur = p.cursor()
                    var uuid = ""
                    var who = ""
                    if (cur.remaining() >= 16) {
                        uuid = uuidToText(cur.readBytes(16))
                        if (cur.remaining() > 0) {
                            who = cur.readString()
                        }
                    }
                    println("LOGIN_OK name=${who} uuid=${uuid}")
                    conn.writeEmpty(ID_LOGIN_ACK)
                    println("ACK login_acknowledged")
                    state = STATE_CONFIG
                } else if (p.id == ID_DISCONNECT_LOGIN) {
                    let cur = p.cursor()
                    var reason = ""
                    if (cur.remaining() > 0) {
                        reason = cur.readString()
                    }
                    println("DISCONNECT ${reason}")
                    return 4
                }
            } else if (state == STATE_CONFIG) {
                if (p.id == ID_FINISH_CONFIG) {
                    conn.writeEmpty(ID_ACK_FINISH_CONFIG)
                    println("ACK finish_configuration")
                    state = STATE_PLAY
                    println("CONFIG_DONE")
                }
            } else {
                println("PLAY_REACHED id=${p.id} len=${p.body.size}")
                break
            }
        }

        println("STAT packets=${conn.packetsRead} plain=${conn.plainFrames} compressed=${conn.compressedFrames}")
        return 0
    } catch (e: Exception) {
        println("ERROR: ${e.message}")
        return 3
    } finally {
        conn.close()
    }
}
