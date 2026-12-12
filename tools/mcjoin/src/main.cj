package mcjoin

import std.fs.*
import std.time.*
import mcproto.*

/*
 * mcjoin —— 离线模式登录流程探针。
 *
 * 做的是一条完整链路：
 *   Handshake(nextState=2) -> Login Start -> [Set Compression] -> Login Success
 *   -> Login Acknowledged -> Configuration -> Finish Configuration
 *   -> Acknowledge Finish Configuration -> Play(Join Game / Chunk Data)
 *
 * 每条收包都打一行 `EV <状态> <包ID> <包体长度>`，便于测试脚本按序断言，
 * 也便于以后接真实服务器时，把人家的实际包序和文档对一遍。
 *
 * 包 ID 取自 PrismarineJS/minecraft-data 的 1.21.1(protocol 767) protocol.json，
 * 不是凭记忆写的。那一份是机器可读的，比 wiki 页面好核对，也比反编译服务端省事。
 * 协议号变了，整张表都要重新生成，不能只改一个常量。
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

let ID_CONFIG_SETTINGS: Int64 = 0x00
let ID_CONFIG_FINISH: Int64 = 0x03
let ID_CONFIG_KEEP_ALIVE: Int64 = 0x04
let ID_CONFIG_DISCONNECT: Int64 = 0x02
let ID_CONFIG_REGISTRY: Int64 = 0x07
let ID_CONFIG_TAGS: Int64 = 0x0D
let ID_CONFIG_KNOWN_PACKS: Int64 = 0x0E
let ID_CONFIG_PLUGIN_MSG: Int64 = 0x01
let ID_CONFIG_ACK_FINISH: Int64 = 0x03
let ID_CONFIG_SELECT_KNOWN_PACKS: Int64 = 0x07

let ID_PLAY_LOGIN: Int64 = 0x2B
let ID_PLAY_MAP_CHUNK: Int64 = 0x27
let ID_PLAY_UPDATE_LIGHT: Int64 = 0x2A
let ID_PLAY_KEEP_ALIVE: Int64 = 0x26
let ID_PLAY_KEEP_ALIVE_ACK: Int64 = 0x18
let ID_PLAY_KICK: Int64 = 0x1D
let ID_PLAY_SET_POSITION: Int64 = 0x1A
let ID_PLAY_CHUNK_BATCH_START: Int64 = 0x0D
let ID_PLAY_CHUNK_BATCH_FINISHED: Int64 = 0x0C

let USAGE = "用法: mcjoin <host> <port> <username> [--protocol N] [--max-packets K] [--capture DIR] [--stay 秒]\n" +
            "  例: mcjoin 127.0.0.1 25565 Bot --protocol 767 --capture ../runtime/capture"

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

/** 大端读 32 位原样值。仓颉的数值转换带溢出检查，所以逐字节拼，不碰负数转无符号。 */
func readU32(cur: ByteCursor): Int64 {
    var v: Int64 = 0
    for (_ in 0..4) {
        v = (v << 8) | Int64(cur.readByte())
    }
    return v
}

/** 有符号 i32。区块坐标可以是负数，按无符号读会变成 4294967295 这种值。 */
func readI32(cur: ByteCursor): Int64 {
    let v = readU32(cur)
    if (v >= 0x80000000) {
        return v - 0x100000000
    }
    return v
}

func readI64(cur: ByteCursor): Int64 {
    // 高低 32 位分开取原样值，避免负数在移位时被符号位污染
    let hi = readU32(cur)
    let lo = readU32(cur)
    return (hi << 32) | lo
}

/** 有符号字节。prevGamemode 用 -1 表示「没有上一个模式」。 */
func readI8(cur: ByteCursor): Int64 {
    let b = Int64(cur.readByte())
    if (b >= 128) {
        return b - 256
    }
    return b
}

func readBool(cur: ByteCursor): Bool {
    return cur.readByte() != 0
}

func writeI64(sink: ByteSink, v: Int64): Unit {
    var i = 7
    while (i >= 0) {
        sink.writeByte(UInt8((v >> (i * 8)) & 0xFF))
        i = i - 1
    }
}

/** Client Information。字段顺序按 1.21.1 的 settings 包，多发一个字节服务端就会断。 */
func sendClientSettings(conn: Conn): Unit {
    let s = ByteSink(capacity: 64)
    s.writeString("en_us")
    s.writeByte(8u8)      // view distance（区块）
    s.writeVarInt(0)      // chat mode: full
    s.writeByte(1u8)      // chat colors
    s.writeByte(0x7Fu8)   // displayed skin parts：全开
    s.writeVarInt(1)      // main hand: right
    s.writeByte(0u8)      // enable text filtering
    s.writeByte(1u8)      // allow server listings
    conn.writePacket(ID_CONFIG_SETTINGS, s)
}

/** 回空列表。服务端收不到匹配的 pack，就会退回发完整 registry_data。 */
func sendKnownPacks(conn: Conn): Unit {
    let s = ByteSink(capacity: 4)
    s.writeVarInt(0)
    conn.writePacket(ID_CONFIG_SELECT_KNOWN_PACKS, s)
}

/** Join Game（协议里叫 login）。字段顺序按 1.21.1，少一个都对不上后面的位移。 */
func describeLogin(p: PacketIn): Unit {
    let cur = p.cursor()
    if (cur.remaining() < 24) {
        println("LOGIN_SHORT len=${p.body.size}")
        return
    }
    let entityId = readI32(cur)
    let hardcore = readBool(cur)
    let nWorlds = cur.readVarInt()
    var worlds = ""
    var w = 0
    while (w < nWorlds) {
        if (w > 0) {
            worlds = worlds + ","
        }
        worlds = worlds + cur.readString()
        w = w + 1
    }
    let maxPlayers = cur.readVarInt()
    let viewDist = cur.readVarInt()
    let simDist = cur.readVarInt()
    let reducedDebug = readBool(cur)
    let respawnScreen = readBool(cur)
    let limitedCrafting = readBool(cur)
    let dimType = cur.readVarInt()
    let dimName = cur.readString()
    let seed = readI64(cur)
    let gamemode = readI8(cur)
    let prevGamemode = readI8(cur)
    let isDebug = readBool(cur)
    let isFlat = readBool(cur)
    let hasDeath = readBool(cur)
    var deathWhere = ""
    if (hasDeath) {
        deathWhere = cur.readString()
        readI64(cur) // 死亡坐标是 position 编码，这里不展开
    }
    let portalCooldown = cur.readVarInt()
    let secureChat = readBool(cur)

    println("JOIN_GAME entity=${entityId} hardcore=${hardcore} gamemode=${gamemode} prev=${prevGamemode}")
    println("JOIN_WORLD dim_type=${dimType} dim=${dimName} seed=${seed} worlds=${worlds}")
    println("JOIN_LIMITS max_players=${maxPlayers} view=${viewDist} sim=${simDist} " +
            "reduced_debug=${reducedDebug} respawn_screen=${respawnScreen} limited_crafting=${limitedCrafting}")
    println("JOIN_FLAGS debug=${isDebug} flat=${isFlat} secure_chat=${secureChat} " +
            "portal_cd=${portalCooldown} death=${hasDeath}${deathWhere}")
    println("JOIN_REST rest=${cur.remaining()}")
}

/**
 * Chunk Data and Update Light。
 *
 * chunkData 是一段自带长度的字节块，里面按 section 顺序排：
 *   (short 非空气计数, 方块调色板容器, 生物群系调色板容器) × section 数
 * section 数不写在包里，由世界高度决定（主世界 1.21 是 24 段）。所以这里不猜，
 * 一直读到这段字节用完为止，读过头会抛错。
 */
/**
 * 进服后停留一段时间，每 100ms 报一次位置，顺便回应服务端心跳。
 *
 * 这段是为了验证「站得住」：服务端要持续发 Keep Alive，客户端要能回，
 * 中间不能自己断线。读是阻塞的，所以每个循环最多等一个心跳周期（5 秒）。
 */
func stayAround(conn: Conn, seconds: Int64): Unit {
    let t0 = DateTime.now()
    var moves: Int64 = 0
    var keepAlives: Int64 = 0
    var kicked = false
    println("STAY start ${seconds}s")
    // 读设上限：没包可读时就当「这一轮没消息」，不然心跳节奏会把客户端锁死
    conn.setReadTimeout(300)
    while (true) {
        let elapsed = (DateTime.now() - t0).toMilliseconds()
        if (elapsed >= seconds * 1000) {
            break
        }

        // 模拟客户端每 tick 上报一次位置
        let s = ByteSink(capacity: 40)
        s.writeDouble(0.5)
        s.writeDouble(-59.0)
        s.writeDouble(0.5)
        s.writeByte(0u8)
        conn.writePacket(ID_PLAY_SET_POSITION, s)
        moves = moves + 1

        // 读不到东西是常态：服务端 5 秒才发一次心跳
        try {
            let p = conn.readPacket()
            if (p.id == ID_PLAY_KEEP_ALIVE) {
                let id = p.cursor().readLong()
                let ack = ByteSink(capacity: 8)
                ack.writeLong(id)
                conn.writePacket(ID_PLAY_KEEP_ALIVE_ACK, ack)
                keepAlives = keepAlives + 1
                println("STAY keep_alive id=${id} at ${elapsed}ms")
            } else if (p.id == ID_PLAY_KICK) {
                let cur = p.cursor()
                var reason = ""
                if (cur.remaining() > 0) {
                    reason = cur.readString()
                }
                println("STAY KICKED ${reason}")
                kicked = true
            }
        } catch (e: Exception) {
            let msg = e.message
            if (!msg.contains("timeout") && !msg.contains("timed")) {
                println("STAY broken: ${msg}")
                println("STAY done moves=${moves} keep_alives=${keepAlives} broken=true")
                return
            }
        }
        if (kicked) {
            break
        }
        sleep(Duration.millisecond * 50)
    }
    println("STAY done moves=${moves} keep_alives=${keepAlives}")
}

func describeChunk(p: PacketIn): Unit {
    let cur = p.cursor()
    let x = readI32(cur)
    let z = readI32(cur)
    let heightmaps = nbtReadNetwork(cur)
    let hmKeys = nbtSummary(heightmaps)
    let dataLen = cur.readVarInt()
    if (dataLen < 0 || dataLen > cur.remaining()) {
        println("CHUNK_BAD len=${dataLen} rest=${cur.remaining()}")
        return
    }
    let data = cur.readBytes(dataLen)
    let dc = ByteCursor(data)
    var sections: Int64 = 0
    var nonEmpty: Int64 = 0
    var firstBits: Int64 = -1
    var firstPalette: Int64 = 0
    var parsedError = ""
    try {
        while (dc.remaining() > 0) {
            let sec = readChunkSection(dc)
            if (sections == 0) {
                firstBits = sec.blockStates.bitsPerEntry
                firstPalette = sec.blockStates.palette.size
            }
            if (sec.blockCount > 0) {
                nonEmpty = nonEmpty + 1
            }
            sections = sections + 1
        }
    } catch (e: Exception) {
        parsedError = e.message
    }

    let beCount = cur.readVarInt()
    var i: Int64 = 0
    while (i < beCount) {
        // 只跳过：packed xz + short y + varint type + nbt
        readI64(cur)
        cur.readByte()
        cur.readByte()
        cur.readVarInt()
        nbtReadNetwork(cur)
        i = i + 1
    }
    let skyMask = cur.readVarInt()
    let blockMask = cur.readVarInt()
    let emptySky = cur.readVarInt()
    let emptyBlock = cur.readVarInt()

    println("CHUNK x=${x} z=${z} heightmaps=${hmKeys} data_bytes=${dataLen} sections=${sections} " +
            "non_empty=${nonEmpty} first_bits=${firstBits} first_palette=${firstPalette}")
    println("CHUNK_LIGHT sky_mask_longs=${skyMask} block_mask_longs=${blockMask} " +
            "empty_sky=${emptySky} empty_block=${emptyBlock} block_entities=${beCount}")
    if (parsedError.size > 0) {
        println("CHUNK_PARSE_ERROR ${parsedError}")
    }
}

func nbtSummary(v: Nbt): String {
    match (v) {
        case NbtCompound(pairs) =>
            var keys = ""
            var i = 0
            while (i < pairs.size) {
                if (i > 0) {
                    keys = keys + ","
                }
                keys = keys + pairs[i][0]
                i = i + 1
            }
            "${pairs.size}keys(${keys})"
        case _ => "非复合"
    }
}

func capture(dir: String, seq: Int64, id: Int64, state: Int64, body: Array<UInt8>): Unit {
    if (dir.size == 0) {
        return
    }
    let path = "${dir}/${state}-${seq}-${id}.bin"
    try {
        File.writeTo(path, body)
    } catch (e: Exception) {
        println("CAPTURE_FAIL ${path}: ${e.message}")
    }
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
    var maxPackets: Int64 = 200
    var captureDir = ""
    var staySeconds: Int64 = 0

    var i = 3
    while (i < args.size) {
        if (args[i] == "--protocol" && i + 1 < args.size) {
            protocol = parseIntArg(args[i + 1])
            i = i + 2
        } else if (args[i] == "--max-packets" && i + 1 < args.size) {
            maxPackets = parseIntArg(args[i + 1])
            i = i + 2
        } else if (args[i] == "--capture" && i + 1 < args.size) {
            captureDir = args[i + 1]
            i = i + 2
        } else if (args[i] == "--stay" && i + 1 < args.size) {
            staySeconds = parseIntArg(args[i + 1])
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

    var sawJoinGame = false
    var sawChunk = false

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
                    // 原版客户端进 configuration 第一件事就是报自己的设置
                    sendClientSettings(conn)
                    println("SENT client_settings")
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
                capture(captureDir, count, p.id, state, p.body)
                if (p.id == ID_CONFIG_KNOWN_PACKS) {
                    sendKnownPacks(conn)
                    println("SENT known_packs count=0（让服务端发完整 registry）")
                } else if (p.id == ID_CONFIG_KEEP_ALIVE) {
                    let age = readI64(p.cursor())
                    let s = ByteSink(capacity: 12)
                    writeI64(s, age)
                    conn.writePacket(ID_CONFIG_KEEP_ALIVE, s)
                    println("ACK config_keep_alive ${age}")
                } else if (p.id == ID_CONFIG_REGISTRY) {
                    println("CONFIG registry_data bytes=${p.body.size}")
                } else if (p.id == ID_CONFIG_TAGS) {
                    println("CONFIG tags bytes=${p.body.size}")
                } else if (p.id == ID_CONFIG_DISCONNECT) {
                    let cur = p.cursor()
                    var reason = ""
                    if (cur.remaining() > 0) {
                        reason = cur.readString()
                    }
                    println("DISCONNECT ${reason}")
                    return 4
                } else if (p.id == ID_CONFIG_FINISH) {
                    conn.writeEmpty(ID_CONFIG_ACK_FINISH)
                    println("ACK finish_configuration")
                    state = STATE_PLAY
                    println("CONFIG_DONE")
                }
            } else {
                capture(captureDir, count, p.id, state, p.body)
                if (p.id == ID_PLAY_LOGIN) {
                    describeLogin(p)
                    sawJoinGame = true
                    println("PLAY_REACHED id=${p.id} len=${p.body.size}")
                } else if (p.id == ID_PLAY_MAP_CHUNK) {
                    describeChunk(p)
                    sawChunk = true
                } else if (p.id == ID_PLAY_KEEP_ALIVE) {
                    let idAge = p.cursor().readVarInt()
                    let s = ByteSink(capacity: 8)
                    s.writeVarInt(idAge)
                    conn.writePacket(ID_PLAY_KEEP_ALIVE_ACK, s)
                } else if (p.id == ID_PLAY_KICK) {
                    let cur = p.cursor()
                    var reason = ""
                    if (cur.remaining() > 0) {
                        reason = cur.readString()
                    }
                    println("PLAY_KICK ${reason}")
                    break
                } else if (p.id == ID_PLAY_CHUNK_BATCH_START) {
                    println("CHUNK_BATCH_START size=${p.body.size}")
                } else if (p.id == ID_PLAY_CHUNK_BATCH_FINISHED) {
                    println("CHUNK_BATCH_FINISHED")
                }

                if (sawJoinGame && sawChunk) {
                    println("MILESTONE join_game + chunk_data 都拿到了")
                    if (staySeconds > 0) {
                        stayAround(conn, staySeconds)
                    }
                    break
                }
            }
        }

        println("STAT packets=${conn.packetsRead} plain=${conn.plainFrames} compressed=${conn.compressedFrames}")
        if (!sawJoinGame) {
            println("RESULT no_join_game")
            return 5
        }
        if (!sawChunk) {
            println("RESULT no_chunk")
            return 6
        }
        println("RESULT ok")
        return 0
    } catch (e: Exception) {
        println("ERROR: ${e.message}")
        return 3
    } finally {
        conn.close()
    }
}
