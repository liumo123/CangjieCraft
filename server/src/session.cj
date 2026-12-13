package server

import std.net.*
import std.time.*
import mcproto.*

/*
 * 一条连接的完整生命周期。
 *
 * 状态与协议阶段一一对应：握手 →（Status 或 Login）→ Configuration → Play。
 * 每个阶段的包 ID 空间是独立的，所以状态机里必须先判阶段再判包 ID——
 * 同一个数字 0x03 在登录阶段是 Login Acknowledged，在配置阶段是 Finish Configuration。
 */

public class ServerConfig {
    public let motd: String
    public let maxPlayers: Int64
    public let viewDistance: Int64
    public let simulationDistance: Int64
    public let compressionThreshold: Int64

    public init(motd!: String = "CangjieCraft dev server", maxPlayers!: Int64 = 8,
                viewDistance!: Int64 = 4, simulationDistance!: Int64 = 4,
                compressionThreshold!: Int64 = 256) {
        this.motd = motd
        this.maxPlayers = maxPlayers
        this.viewDistance = viewDistance
        this.simulationDistance = simulationDistance
        this.compressionThreshold = compressionThreshold
    }
}

let STATE_HANDSHAKE: Int64 = 0
let STATE_STATUS: Int64 = 1
let STATE_LOGIN: Int64 = 2
let STATE_CONFIG: Int64 = 3
let STATE_PLAY: Int64 = 4

public class Session {
    let conn: Conn
    let world: FlatWorld
    let cfg: ServerConfig
    let peer: String
    var protocol: Int64
    var state: Int64
    var playerName: String
    var playerUuid: Array<UInt8>
    var entityId: Int64
    var posX: Float64
    var posY: Float64
    var posZ: Float64
    var yaw: Float32
    var pitch: Float32
    var clientViewDistance: Int64
    var teleportId: Int64
    var keepAliveId: Int64
    var lastKeepAliveAt: Int64
    var playTicks: Int64

    public init(sock: TcpSocket, peer: String, world: FlatWorld, cfg: ServerConfig) {
        this.conn = Conn(sock, peer: peer)
        this.peer = peer
        this.world = world
        this.cfg = cfg
        this.protocol = 0
        this.state = STATE_HANDSHAKE
        this.playerName = ""
        this.playerUuid = Array<UInt8>(16, repeat: 0)
        this.entityId = 1
        this.posX = world.spawnX()
        this.posY = Float64(world.standY)
        this.posZ = world.spawnZ()
        this.yaw = 0.0
        this.pitch = 0.0
        this.clientViewDistance = cfg.viewDistance
        this.teleportId = 1
        this.keepAliveId = 0
        this.lastKeepAliveAt = 0
        this.playTicks = 0
    }

    public func close(): Unit {
        this.conn.close()
    }

    /** 主循环：一直跑到对端断开或自己踢人为止。 */
    public func run(): Unit {
        try {
            if (!this.doHandshake()) {
                return
            }
            if (this.state == STATE_STATUS) {
                this.doStatus()
                return
            }
            if (this.doLogin()) {
                this.doConfiguration()
                this.doPlay()
            }
        } catch (e: Exception) {
            log("[${this.peer}] 连接异常: ${e.message}")
        }
    }

    /** 返回 false 表示这条连接不该继续。 */
    private func doHandshake(): Bool {
        let p = this.conn.readPacket()
        if (p.id != ID_HANDSHAKE) {
            log("[${this.peer}] 首个包不是 Handshake（0x${p.id}）")
            return false
        }
        let cur = p.cursor()
        this.protocol = cur.readVarInt()
        let host = cur.readString()
        let port = cur.readUShort()
        let nextState = cur.readVarInt()
        log("[${this.peer}] handshake protocol=${this.protocol} host=${host} port=${port} next=${nextState}")
        if (nextState == 1) {
            this.state = STATE_STATUS
        } else if (nextState == 2) {
            this.state = STATE_LOGIN
        } else {
            log("[${this.peer}] 未知的 next state: ${nextState}")
            return false
        }
        return true
    }

    private func statusJson(): String {
        return "{\"version\":{\"name\":\"1.21.1\",\"protocol\":767}," +
            "\"players\":{\"max\":${this.cfg.maxPlayers},\"online\":0,\"sample\":[]}," +
            "\"description\":{\"text\":\"${this.cfg.motd}\"}}"
    }

    /** Server List Ping：服务器列表里的那一行。 */
    private func doStatus(): Unit {
        let req = this.conn.readPacket()
        if (req.id != ID_STATUS_REQUEST) {
            log("[${this.peer}] status 阶段收到 0x${req.id}")
            return
        }
        let s = ByteSink(capacity: 256)
        s.writeString(this.statusJson())
        this.conn.writePacket(ID_STATUS_RESPONSE, s)

        // 客户端随后会发 Ping(long)，原样回一个 Pong 才能显示延迟
        let ping = this.conn.readPacket()
        if (ping.id == ID_PING) {
            let payload = ping.cursor().readLong()
            let pong = ByteSink(capacity: 8)
            pong.writeLong(payload)
            this.conn.writePacket(ID_PONG, pong)
        }
    }

    private func doLogin(): Bool {
        let p = this.conn.readPacket()
        if (p.id != ID_LOGIN_START) {
            log("[${this.peer}] 期望 Login Start，收到 0x${p.id}")
            return false
        }
        let cur = p.cursor()
        this.playerName = cur.readString()
        if (cur.remaining() >= 16) {
            this.playerUuid = cur.readBytes(16)
        } else {
            this.playerUuid = offlineUuid(this.playerName)
        }
        log("[${this.peer}] login start name=${this.playerName} uuid=${uuidToText(this.playerUuid)}")

        // 压缩阈值：之后的每条包都按压缩格式走，这个包本身还没压缩
        let sc = ByteSink(capacity: 8)
        sc.writeVarInt(this.cfg.compressionThreshold)
        this.conn.writePacket(ID_SET_COMPRESSION, sc)
        this.conn.enableCompression(this.cfg.compressionThreshold)

        // Login Success：UUID + 昵称 + 属性表（离线模式没有属性）+ 严格错误处理
        let ok = ByteSink(capacity: 64)
        ok.writeRaw(this.playerUuid)
        ok.writeString(this.playerName)
        ok.writeVarInt(0)
        ok.writeBool(false)
        this.conn.writePacket(ID_LOGIN_SUCCESS, ok)

        let ack = this.conn.readPacket()
        if (ack.id != ID_LOGIN_ACK) {
            log("[${this.peer}] 期望 Login Acknowledged，收到 0x${ack.id}")
            return false
        }
        this.state = STATE_CONFIG
        return true
    }

    /**
     * Configuration 阶段。
     *
     * 客户端先报自己的设置，再回一个 Select Known Packs。服务端在这之后把注册表
     * 全发一遍，然后发 Finish Configuration。没收到客户端的 Finish 就不能进 Play。
     */
    private func doConfiguration(): Unit {
        // 先问客户端认识哪些数据包（离线自建服不需要它认识任何包）
        let kn = ByteSink(capacity: 8)
        kn.writeVarInt(0)
        this.conn.writePacket(ID_CONFIG_KNOWN_PACKS, kn)

        var sentRegistries = false
        while (true) {
            let p = this.conn.readPacket()
            if (p.id == ID_CONFIG_SETTINGS) {
                let cur = p.cursor()
                let locale = cur.readString()
                let view = cur.readByte()
                this.clientViewDistance = Int64(view)
                log("[${this.peer}] client locale=${locale} view=${view}")
            } else if (p.id == ID_CONFIG_SELECT_KNOWN_PACKS) {
                if (!sentRegistries) {
                    this.sendRegistries()
                    sentRegistries = true
                }
            } else if (p.id == ID_CONFIG_ACK_KEEP_ALIVE) {
                let _ = p.cursor().readLong()
            } else if (p.id == ID_CONFIG_ACK_FINISH) {
                this.state = STATE_PLAY
                log("[${this.peer}] 配置完成，进入 Play")
                return
            } else if (p.id == ID_CONFIG_DISCONNECT) {
                log("[${this.peer}] 客户端在配置阶段断开")
                return
            } else {
                log("[${this.peer}] 配置阶段忽略包 0x${p.id} (${p.body.size} 字节)")
            }
        }
    }

    /**
     * 把配置阶段的数据一次性发完。
     *
     * 内容来自 Paper 的抓包（见 config_data.cj）：封包 brand、feature flags、
     * 12 张注册表、Update Tags。真客户端缺注册表不一定会当场断线，但会在后面
     * 用到时才炸（开背包、受伤、看附魔），所以宁可一次发全。
     */
    private func sendRegistries(): Unit {
        let packs = configPackets()
        var totalBytes: Int64 = 0
        for ((id, body) in packs) {
            let s = ByteSink(capacity: body.size + 8)
            s.writeRaw(body)
            this.conn.writePacket(id, s)
            totalBytes = totalBytes + Int64(body.size)
        }
        log("[${this.peer}] 配置包 ${packs.size} 个，共 ${totalBytes} 字节")
        this.conn.writeEmpty(ID_CONFIG_FINISH)
    }

    /**
     * 进入 Play 的第一批包。
     *
     * 顺序照 Paper 抄。五个包必须自己造（进服、位置、聊天、玩家列表、区块），
     * 其余从抓包回放。最容易出事的是 Game Event 里那条「关卡加载完成」：
     * 客户端收不到它就一直卡在「加载地形中」，不管区块发了多少。
     */
    private func doPlay(): Unit {
        let packs = playPackets()

        this.sendJoinGame()
        this.replay(packs, 0, 26)   // difficulty / abilities / held item / recipes / entity event
        this.sendPosition()
        this.replay(packs, 26, 28)  // server data
        this.sendPlayerInfo()
        this.replay(packs, 29, 35)  // view / sim / center chunk / world border / time
        this.sendSpawnPosition()
        this.replay(packs, 36, 48)  // game event / 背包 / 命令 / 属性 / 血量 / 音效
        this.sendChunks()

        log("[${this.peer}] 已进入世界，等待客户端走动")
        this.playLoop()
    }

    /** 把抓包里 [from, until) 区间的包按序发出去。 */
    private func replay(packs: Array<(Int64, Int64, Array<UInt8>)>, from: Int64, until: Int64): Unit {
        for ((seq, id, body) in packs) {
            if (seq >= from && seq < until) {
                let s = ByteSink(capacity: body.size + 8)
                s.writeRaw(body)
                this.conn.writePacket(id, s)
            }
        }
    }

    private func sendJoinGame(): Unit {
        let s = ByteSink(capacity: 256)
        s.writeInt(this.entityId)
        s.writeBool(false) // hardcore
        s.writeVarInt(3)
        s.writeString("minecraft:overworld")
        s.writeString("minecraft:the_nether")
        s.writeString("minecraft:the_end")
        s.writeVarInt(this.cfg.maxPlayers)
        s.writeVarInt(this.cfg.viewDistance)
        s.writeVarInt(this.cfg.simulationDistance)
        s.writeBool(false) // reduced debug info
        s.writeBool(true)  // enable respawn screen
        s.writeBool(false) // do limited crafting
        // 维度类型是 dimension_type 注册表的下标，不是名字。1.21 起改成 VarInt，
        // 我们的注册表里只有一项 overworld，所以固定发 0。
        s.writeVarInt(0)
        s.writeString("minecraft:overworld") // dimension name
        s.writeLong(0)     // hashed seed
        s.writeByte(0u8)   // gamemode：生存
        s.writeByte(0xFFu8) // previous gamemode：没有
        s.writeBool(false) // is debug
        s.writeBool(true)  // is flat：地形是平的
        s.writeBool(false) // has death location
        s.writeVarInt(0)   // portal cooldown
        s.writeVarInt(63)  // sea level
        this.conn.writePacket(ID_PLAY_LOGIN, s)
    }

    private func sendPlayerInfo(): Unit {
        let s = ByteSink(capacity: 64)
        s.writeByte(0x3Fu8) // 六种 action 全带上
        s.writeVarInt(1)
        s.writeRaw(this.playerUuid)
        s.writeString(this.playerName)
        s.writeVarInt(0)   // properties
        s.writeByte(0u8)   // initialize chat：没有
        s.writeVarInt(0)   // gamemode
        s.writeBool(true)  // listed
        s.writeVarInt(0)   // latency
        s.writeByte(0u8)   // display name：沿用昵称
        this.conn.writePacket(ID_PLAY_PLAYER_INFO, s)

        // 让客户端把自己当成「有权限的玩家」，否则玩家列表里显示为普通玩家
        let es = ByteSink(capacity: 8)
        es.writeInt(this.entityId)
        es.writeByte(24u8)
        this.conn.writePacket(ID_PLAY_ENTITY_STATUS, es)
    }


    /** 玩家所在区块及其周围一圈圈发出去。 */
    private func sendChunks(): Unit {
        let cx = Int64(this.posX) / 16
        let cz = Int64(this.posZ) / 16
        let center = ByteSink(capacity: 8)
        center.writeVarInt(cx)
        center.writeVarInt(cz)
        this.conn.writePacket(ID_PLAY_VIEW_POSITION, center)

        let r = this.cfg.viewDistance
        var sent: Int64 = 0
        var dx = -r
        while (dx <= r) {
            var dz = -r
            while (dz <= r) {
                let body = this.world.chunkPayload(cx + dx, cz + dz)
                let s = ByteSink(capacity: body.size + 8)
                s.writeRaw(body)
                this.conn.writePacket(ID_PLAY_MAP_CHUNK, s)
                sent = sent + 1
                dz = dz + 1
            }
            dx = dx + 1
        }
        log("[${this.peer}] 已发送 ${sent} 个区块（中心 ${cx},${cz}）")
    }

    private func sendPosition(): Unit {
        let s = ByteSink(capacity: 40)
        s.writeDouble(this.posX)
        s.writeDouble(this.posY)
        s.writeDouble(this.posZ)
        s.writeFloat(this.yaw)
        s.writeFloat(this.pitch)
        s.writeByte(0u8) // flags：全部是绝对值
        s.writeVarInt(this.teleportId)
        this.conn.writePacket(ID_PLAY_POSITION, s)
        this.teleportId = this.teleportId + 1
    }



    /**
     * 默认重生点。
     *
     * 这个包不能用 Paper 的：那边是 (0,67,64)，我们的地面在 y=-60。
     * 照抄不会当场出事（它不传送玩家），但玩家死一次就会重生在虚空里。
     */
    private func sendSpawnPosition(): Unit {
        let s = ByteSink(capacity: 16)
        s.writeLong(packPosition(0, this.world.groundY + 1, 0))
        s.writeFloat(this.yaw)
        this.conn.writePacket(ID_PLAY_SPAWN_POSITION, s)
    }

    private func sendKeepAlive(): Unit {
        this.keepAliveId = this.keepAliveId + 1
        let s = ByteSink(capacity: 8)
        s.writeLong(this.keepAliveId)
        this.conn.writePacket(ID_PLAY_KEEP_ALIVE, s)
        this.lastKeepAliveAt = this.elapsedMs()
    }

    private var startedAt: ?DateTime = None

    private func elapsedMs(): Int64 {
        match (this.startedAt) {
            case Some(t0) => return (DateTime.now() - t0).toMilliseconds()
            case None => return 0
        }
    }

    /**
     * Play 阶段的主循环。
     *
     * 单线程阻塞读：客户端每 tick 都会发 Player Position（哪怕没动），
     * 所以循环不会长时间卡住，心跳可以挂在每轮开头检查。
     */
    private func playLoop(): Unit {
        this.startedAt = Some(DateTime.now())
        this.sendKeepAlive()
        while (true) {
            let p = this.conn.readPacket()
            this.playTicks = this.playTicks + 1
            let now = this.elapsedMs()

            if (p.id == ID_PLAY_ACK_KEEP_ALIVE) {
                let id = p.cursor().readLong()
                let _ = id
            } else if (p.id == ID_PLAY_SET_POSITION) {
                let cur = p.cursor()
                this.posX = cur.readDouble()
                this.posY = cur.readDouble()
                this.posZ = cur.readDouble()
                cur.readByte()
            } else if (p.id == ID_PLAY_SET_POSITION_LOOK) {
                let cur = p.cursor()
                this.posX = cur.readDouble()
                this.posY = cur.readDouble()
                this.posZ = cur.readDouble()
                this.yaw = cur.readFloat()
                this.pitch = cur.readFloat()
                cur.readByte()
            } else if (p.id == ID_PLAY_SET_LOOK) {
                let cur = p.cursor()
                this.yaw = cur.readFloat()
                this.pitch = cur.readFloat()
            } else if (p.id == ID_PLAY_SET_FLYING) {
                // 客户端报告自己在飞/不飞，M2 不处理，但必须消费掉
            } else if (p.id == ID_PLAY_CLIENT_COMMAND) {
                let cur = p.cursor()
                let action = cur.readVarInt()
                if (action == 0) {
                    log("[${this.peer}] 客户端请求重生")
                }
            } else if (p.id == ID_PLAY_SETTINGS) {
                let cur = p.cursor()
                let locale = cur.readString()
                let _ = locale
            } else {
                // 未知包一律忽略：M2 只要求「站得住、能走动」
            }

            if (now - this.lastKeepAliveAt > 5000) {
                this.sendKeepAlive()
            }
        }
    }
}
