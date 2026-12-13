package server

import std.net.*
import std.time.*
import std.collection.*
import std.math.*
import mcproto.*

/*
 * 一条连接的完整生命周期。
 *
 * 状态与协议阶段一一对应：握手 →（Status 或 Login）→ Configuration → Play。
 * 每个阶段的包 ID 空间是独立的，所以状态机里必须先判阶段再判包 ID——
 * 同一个数字 0x03 在登录阶段是 Login Acknowledged，在配置阶段是 Finish Configuration。
 */

/** 掉在地上还没被捡走的物品。 */
public class Drop {
    public let eid: Int64
    /** 位置会变（重力、被吸过去），所以不能是 let。 */
    public var x: Float64
    public var y: Float64
    public var z: Float64
    public let itemId: Int64
    /** 合并时会变大，所以是可变的。 */
    public var count: Int64
    public let spawnedAt: Int64
    /** 速度，单位「方块 / tick」。向下为负。 */
    public var vx: Float64
    public var vy: Float64
    public var vz: Float64
    /** 已经踩到地面。落地后不再算重力，只等被捡或被吸。 */
    public var landed: Bool
    /** 正在飞向的同类实体 id，-1 表示没有。合并靠它做动画，不是瞬间改数量。 */
    public var attractTo: Int64

    public init(eid: Int64, x: Float64, y: Float64, z: Float64,
                itemId: Int64, count: Int64, spawnedAt: Int64,
                vx!: Float64 = 0.0, vy!: Float64 = 0.0, vz!: Float64 = 0.0,
                landed!: Bool = false, attractTo!: Int64 = -1) {
        this.eid = eid
        this.x = x
        this.y = y
        this.z = z
        this.itemId = itemId
        this.count = count
        this.spawnedAt = spawnedAt
        this.vx = vx
        this.vy = vy
        this.vz = vz
        this.landed = landed
        this.attractTo = attractTo
    }
}

public class ServerConfig {
    public let motd: String
    public let maxPlayers: Int64
    public let viewDistance: Int64
    public let simulationDistance: Int64
    public let compressionThreshold: Int64
    /** 0 生存、1 创造，与协议里的 gamemode 取值一致。 */
    public let gamemode: Int64
    /** 掉落物在地上活多久（毫秒）。原版是 6000 tick = 5 分钟，测试时调小才等得起。 */
    public let itemLifeMs: Int64

    public init(motd!: String = "CangjieCraft dev server", maxPlayers!: Int64 = 8,
                viewDistance!: Int64 = 4, simulationDistance!: Int64 = 4,
                compressionThreshold!: Int64 = 256, gamemode!: Int64 = 0,
                itemLifeMs!: Int64 = 300000) {
        this.motd = motd
        this.maxPlayers = maxPlayers
        this.viewDistance = viewDistance
        this.simulationDistance = simulationDistance
        this.compressionThreshold = compressionThreshold
        this.gamemode = gamemode
        this.itemLifeMs = itemLifeMs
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
    /** 地上的掉落物，只在服务端记着，捡到才发给客户端。 */
    var drops: Array<Drop>
    /** 掉落物实体 id 的序号，从 100000 起，避开玩家和原版实体的 id。 */
    var itemSeq: Int64
    /** 上一次跑物品物理的时间。按真实时间节拍走，不按包数走。 */
    var lastItemTickAt: Int64
    /** 上一次虚空扣血的时间。原版每 10 tick 扣一次，不能每个包都扣。 */
    var lastVoidHitAt: Int64
    /** 背包 36 格：0..8 是快捷栏，9..35 是主背包。0 表示空。 */
    var inv: Array<Int64>
    /** 每格的堆叠数量，与 inv 一一对应。放方块要扣数量，所以必须单独记。 */
    var invCount: Array<Int64>
    /** 快捷栏选中的格子（0..8）。放方块放的就是这一格里的东西。 */
    var heldSlot: Int64
    /** 上一次位置包里的 y，用来算这一 tick 掉了多少。 */
    var lastY: Float64
    /** 这一轮落地之前累计掉了多少格。落地才结算，起跳会清零。 */
    var fallDistance: Float64
    /** 客户端报的「我踩在地上」。摔落伤害只能靠它判断什么时候落地。 */
    var onGround: Bool
    /** 血量。原版上限 20（10 颗心），摔一次掉的是整数点。 */
    var health: Float32
    /** 已经发了死亡画面、在等客户端点「重生」。这期间一切伤害都不结算。 */
    var dead: Bool
    /** 背包容器的 state id，客户端用它判断同步是否过期。 */
    var containerState: Int64
    /** 进服时解出来的那批回放包，重生时还要按序号挑几条重发，所以留一份。 */
    var packs: Array<(Int64, Int64, Array<UInt8>)>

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
        this.drops = Array<Drop>()
        this.itemSeq = 0
        this.lastItemTickAt = 0
        this.lastVoidHitAt = 0
        this.inv = Array<Int64>(36, repeat: 0)
        this.invCount = Array<Int64>(36, repeat: 0)
        this.heldSlot = 0
        this.lastY = Float64(world.standY)
        this.fallDistance = 0.0
        this.onGround = false
        this.health = 20.0
        this.dead = false
        this.containerState = 1
        this.packs = Array<(Int64, Int64, Array<UInt8>)>()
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
                if (!this.doConfiguration()) {
                    return
                }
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
     *
     * 返回值必须看：只有客户端回了 Finish Configuration 才算配置完成。
     * 提前 return 而没有拦住 doPlay，会让 Join Game 在客户端还处于配置阶段时到达，
     * 客户端那边报的是「Received unknown packet id 43」，看起来像包 ID 写错，
     * 实际是阶段没对齐。
     */
    private func doConfiguration(): Bool {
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
            } else if (p.id == ID_CONFIG_CLIENT_CUSTOM_PAYLOAD) {
                // 客户端也会发 brand。这不是断开，忽略即可。
                let cur = p.cursor()
                var channel = ""
                if (cur.remaining() > 0) {
                    channel = cur.readString()
                }
                log("[${this.peer}] 客户端 payload ${channel} ${cur.remaining()} 字节")
            } else if (p.id == ID_CONFIG_ACK_KEEP_ALIVE) {
                let _ = p.cursor().readLong()
            } else if (p.id == ID_CONFIG_ACK_FINISH) {
                this.state = STATE_PLAY
                log("[${this.peer}] 配置完成，进入 Play")
                return true
            } else {
                log("[${this.peer}] 配置阶段忽略包 0x${p.id} (${p.body.size} 字节)")
            }
        }
        return false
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
     * 顺序照 Paper 抄，只有一处不同：位置包挪到区块之后。
     *
     * 位置包一旦到达，客户端就开始物理模拟。如果那时区块还没处理完，
     * 玩家会在空气里自由落体，等区块到了人已经在世界下方了，于是一直往下掉。
     * 放在区块之后，玩家一出现就站在地面上。
     */
    private func doPlay(): Unit {
        let packs = playPackets()
        this.packs = packs

        this.sendJoinGame()
        this.replay(packs, 0, 26)   // difficulty / abilities / held item / recipes / entity event
        this.replay(packs, 26, 28)  // server data
        this.sendPlayerInfo()
        this.sendInventory()
        this.replay(packs, 29, 35)  // view / sim / center chunk / world border / time
        this.sendSpawnPosition()
        this.replay(packs, 36, 48)  // game event / 背包 / 命令 / 属性 / 血量 / 音效
        this.sendChunks()
        this.sendPosition()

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
        s.writeByte(UInt8(this.cfg.gamemode)) // gamemode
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
        s.writeVarInt(this.cfg.gamemode) // gamemode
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


    /**
     * 玩家所在区块及其周围一圈圈发出去。
     *
     * 用 chunk batch 包起来：start 之后客户端进入「等区块」状态，
     * finished 里带上数量，客户端据此知道批次结束、可以退出加载界面。
     * 没有这对包，客户端不等区块就开始 tick，玩家会直接掉进虚空。
     */
    private func sendChunks(): Unit {
        let cx = Int64(this.posX) / 16
        let cz = Int64(this.posZ) / 16
        let center = ByteSink(capacity: 8)
        center.writeVarInt(cx)
        center.writeVarInt(cz)
        this.conn.writePacket(ID_PLAY_VIEW_POSITION, center)

        this.conn.writeEmpty(ID_PLAY_CHUNK_BATCH_START)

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

        let fin = ByteSink(capacity: 8)
        fin.writeVarInt(sent)
        this.conn.writePacket(ID_PLAY_CHUNK_BATCH_FINISHED, fin)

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
        // 传送不是坠落。客户端接下来报的坐标是「传送后」的位置，
        // 和传送前的 lastY 一比就是一段假的巨大落差，必须在这里清掉。
        this.fallDistance = 0.0
        this.lastY = this.posY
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

    /**
     * 挖掘 / 取消 / 丢弃 / 换手，都从 block_dig 进来，靠 status 区分。
     *
     * 三件事必须做全：
     *   1. 每个 dig 包都回 ack（带客户端给的 sequence），否则客户端一直等确认，
     *      方块看起来挖掉了，但那只是本地预演，服务端从没承认过。
     *   2. 真挖掉了要发 block_change，让客户端把这一格改成空气。
     *   3. 世界里的方块要改掉，区块重发时才不会复原。
     *
     * status 取值：0 开始挖、1 取消、2 挖完、3 丢弃整堆、4 丢弃一个、5 吃完、6 换手。
     * 创造模式没有挖掘进度，客户端直接发 0，所以那种模式下 0 就是「挖掉了」。
     */
    private func handleDig(p: PacketIn): Unit {
        let cur = p.cursor()
        let status = cur.readVarInt()
        let packed = cur.readLong()
        let face = cur.readByte()
        let seq = cur.readVarInt()
        let _ = face

        let ackBody = ByteSink(capacity: 8)
        ackBody.writeVarInt(seq)
        this.conn.writePacket(ID_PLAY_ACK_DIGGING, ackBody)

        let x = unpackPosX(packed)
        let y = unpackPosY(packed)
        let z = unpackPosZ(packed)

        // status 3/4 是「丢东西」，和挖掘共用一个包，但位置字段没有意义。
        // 不在这里分出来，物品就会被当成一次挖掘处理：既没生成实体，也没扣背包。
        if (status == 3) {
            this.dropHeldItem(true)
            return
        }
        if (status == 4) {
            this.dropHeldItem(false)
            return
        }

        let instant = this.cfg.gamemode == 1
        if (status != 2 && !(status == 0 && instant)) {
            return
        }

        let old = this.world.setBlock(x, y, z, AIR)
        let b = ByteSink(capacity: 16)
        b.writeLong(packPosition(x, y, z))
        b.writeVarInt(AIR)
        this.conn.writePacket(ID_PLAY_BLOCK_CHANGE, b)
        if (old != AIR) {
            log("[${this.peer}] 挖掉 (${x},${y},${z}) 方块 ${old}")
            this.dropBlock(x, y, z, old)
        }
    }

    /**
     * 这一格方块会不会和玩家的碰撞箱重叠。
     *
     * 玩家宽 0.6、高 1.8、脚底在 posY（Send Player Position 报的就是脚底）。
     * 方块占 [x, x+1]×[y, y+1]×[z, z+1]，两个盒子有交集就算重叠。
     * 严格来说原版还要看方块形状（台阶只占下半格），我们只有整方块，按整格算就对了。
     */
    private func intersectsPlayer(x: Int64, y: Int64, z: Int64): Bool {
        let minX = this.posX - 0.3
        let maxX = this.posX + 0.3
        let minZ = this.posZ - 0.3
        let maxZ = this.posZ + 0.3
        let minY = this.posY
        let maxY = this.posY + 1.8
        if (Float64(x + 1) <= minX || Float64(x) >= maxX) {
            return false
        }
        if (Float64(z + 1) <= minZ || Float64(z) >= maxZ) {
            return false
        }
        if (Float64(y + 1) <= minY || Float64(y) >= maxY) {
            return false
        }
        return true
    }

    /**
     * 右键方块：把手里那一格的方块放到目标位置。
     *
     * 客户端会先本地预演一次放置，所以服务端要做的不是「执行」而是「承认」：
     *   1. 回 ack（带客户端给的 sequence），否则客户端一直等确认；
     *   2. 目标位置确实能放，就改世界 + 发 block_change，把预演钉成事实；
     *   3. 手里那一格减一个，用 set_slot 同步回去。
     *
     * 少第 2 步，客户端会把方块收回去（或者自己骗自己，重进就没了）；
     * 少第 3 步，方块可以无限复制。
     *
     * face 是「点中的是方块的哪一面」，目标格 = 点击格 + 那一面的法线：
     * 0 下(-y)、1 上(+y)、2 北(-z)、3 南(+z)、4 西(-x)、5 东(+x)。
     * 方向搞反的表现很直观——点地面，方块却掉到脚底下去了。
     */
    private func handlePlace(p: PacketIn): Unit {
        let cur = p.cursor()
        let hand = cur.readVarInt()
        let _ = hand
        let packed = cur.readLong()
        let face = cur.readVarInt()
        let _ = cur.readFloat()   // cursorX：点在这一面上的相对位置，放置判定用不到
        let _ = cur.readFloat()   // cursorY
        let _ = cur.readFloat()   // cursorZ
        let _ = cur.readByte()    // insideBlock：光标是否在方块内部
        let seq = cur.readVarInt()

        let ackBody = ByteSink(capacity: 8)
        ackBody.writeVarInt(seq)
        this.conn.writePacket(ID_PLAY_ACK_DIGGING, ackBody)

        let slot = this.heldSlot
        if (this.invCount[slot] <= 0) {
            return
        }
        let state = placeStateForItem(this.inv[slot])
        if (state == 0) {
            return
        }

        var x = unpackPosX(packed)
        var y = unpackPosY(packed)
        var z = unpackPosZ(packed)
        if (face == 0) {
            y = y - 1
        } else if (face == 1) {
            y = y + 1
        } else if (face == 2) {
            z = z - 1
        } else if (face == 3) {
            z = z + 1
        } else if (face == 4) {
            x = x - 1
        } else if (face == 5) {
            x = x + 1
        } else {
            return
        }

        // 越界直接拒绝：y 超出世界高度时客户端会崩，不是断线那种崩
        if (y < this.world.minY || y >= this.world.minY + this.world.height) {
            return
        }
        // 目标格必须是空气，不然就是把两块方块摞在同一格里
        if (this.world.blockAt(x, y, z) != AIR) {
            return
        }
        // 不能把方块放进自己身体里。
        // 玩家碰撞箱是按脚底算的 0.6×1.8×0.6，方块是 1×1×1，
        // 两者有交集就拒绝——原版贴墙放、往脚下放都要靠这个判定挡住，
        // 否则玩家能把自己封进方块里，然后卡住。
        if (this.intersectsPlayer(x, y, z)) {
            log("[${this.peer}] 拒绝放置 (${x},${y},${z})：会和玩家碰撞箱重叠")
            return
        }

        this.world.setBlock(x, y, z, state)
        let b = ByteSink(capacity: 16)
        b.writeLong(packPosition(x, y, z))
        b.writeVarInt(state)
        this.conn.writePacket(ID_PLAY_BLOCK_CHANGE, b)

        this.invCount[slot] = this.invCount[slot] - 1
        if (this.invCount[slot] <= 0) {
            this.inv[slot] = 0
        }
        this.sendSlot(slot)
        log("[${this.peer}] 放下方块 ${state} 于 (${x},${y},${z})，第 ${slot} 格还剩 ${this.invCount[slot]} 个")
    }


    /**
     * 挖掉方块之后掉东西。
     *
     * 「掉什么」和「能不能挖到」是两条规则，这里都要走一遍：
     *   1. 方块状态 → 物品 id（dropItemFor，两套编号不同源）
     *   2. 这格方块需不需要镐，手里拿的是不是镐（needsPickaxe / isPickaxe）
     * 第二条不做，表现是徒手挖石头得圆石——能玩，但和原版不一致。
     */
    private func dropBlock(x: Int64, y: Int64, z: Int64, blockState: Int64): Unit {
        let itemId = dropItemFor(blockState)
        if (itemId == 0) {
            return
        }
        if (needsPickaxe(blockState) && !isPickaxe(this.heldItem())) {
            log("[${this.peer}] (${x},${y},${z}) 需要镐，手里没有，什么都不掉")
            return
        }
        this.spawnItem(Float64(x) + 0.5, Float64(y) + 0.25, Float64(z) + 0.5,
                       itemId, 1, 0.0, 0.0, 0.0)
    }

    /** 手里（快捷栏选中那一格）的物品 id，空手是 0。 */
    private func heldItem(): Int64 {        if (this.invCount[this.heldSlot] <= 0) {
            return 0
        }
        return this.inv[this.heldSlot]
    }

    /**
     * 生成一个掉落物实体。
     *
     * 附近有同类堆就不直接改它的数量，而是给新实体一个朝它飞的速度、记下 attractTo，
     * 由 tickItems 走到跟前再合。原版的合堆看起来是「吸过去」，一生成就把数量跳到 64
     * 是硬的——数字对了，动作没有。
     *
     * spawn_entity 里的速度单位是 1/8000 方块每 tick（i16 定点数），
     * 这里传的是「方块 / tick」，由 velocityShort 换算。
     */
    private func spawnItem(x: Float64, y: Float64, z: Float64,
                           itemId: Int64, count: Int64,
                           vx: Float64, vy: Float64, vz: Float64): Unit {
        var attract: Int64 = -1
        for (d in this.drops) {
            if (d.itemId != itemId || d.count + count > 64) {
                continue
            }
            let dx = d.x - x
            let dy = d.y - y
            let dz = d.z - z
            if (dx * dx + dy * dy + dz * dz < 4.0) {
                attract = d.eid
                break
            }
        }

        this.itemSeq = this.itemSeq + 1
        let eid = 100000 + this.itemSeq

        let s = ByteSink(capacity: 64)
        s.writeVarInt(eid)
        s.writeRaw(offlineUuid("item:${eid}"))
        s.writeVarInt(ENTITY_TYPE_ITEM)
        s.writeDouble(x)
        s.writeDouble(y)
        s.writeDouble(z)
        s.writeByte(0u8)      // pitch
        s.writeByte(0u8)      // yaw
        s.writeByte(0u8)      // head yaw
        s.writeVarInt(0)      // data
        s.writeUShort(velocityShort(vx))  // 速度 x
        s.writeUShort(velocityShort(vy))  // 速度 y
        s.writeUShort(velocityShort(vz))  // 速度 z
        this.conn.writePacket(ID_PLAY_SPAWN_ENTITY, s)

        this.sendItemMetadata(eid, itemId, count)

        let aged = ArrayList<Drop>()
        for (d in this.drops) {
            aged.add(d)
        }
        aged.add(Drop(eid, x, y, z, itemId, count, this.elapsedMs(),
                      vx: vx, vy: vy, vz: vz, attractTo: attract))
        this.drops = aged.toArray()
    }

    /** 把一个已经在的掉落物加数量，并通知客户端。 */
    private func mergeDrop(target: Drop, add: Int64): Unit {
        target.count = target.count + add
        this.sendItemMetadata(target.eid, target.itemId, target.count)
    }

    private func findDrop(eid: Int64): ?Drop {
        for (d in this.drops) {
            if (d.eid == eid) {
                return d
            }
        }
        return None
    }

    private func destroyEntity(eid: Int64): Unit {
        let de = ByteSink(capacity: 8)
        de.writeVarInt(1)
        de.writeVarInt(eid)
        this.conn.writePacket(ID_PLAY_ENTITY_DESTROY, de)
    }

    /**
     * 挪一格并告诉客户端。
     *
     * 用 move_entity_pos（相对位移）而不是 teleport：客户端会对相对位移做插值，
     * 看起来是滑下去、飘过去；teleport 是瞬移，一格一格跳。
     */
    private func moveDrop(d: Drop, dx: Float64, dy: Float64, dz: Float64): Unit {
        d.x = d.x + dx
        d.y = d.y + dy
        d.z = d.z + dz
        let s = ByteSink(capacity: 16)
        s.writeVarInt(d.eid)
        s.writeUShort(deltaShort(dx))
        s.writeUShort(deltaShort(dy))
        s.writeUShort(deltaShort(dz))
        s.writeBool(d.landed)
        this.conn.writePacket(ID_PLAY_MOVE_ENTITY_POS, s)
    }

    /**
     * 物品物理的节拍器：按真实时间每 50ms 跑一步，最多补 4 步。
     *
     * 不能按「收到一个包跑一步」——客户端每个 tick 会发位置包 + 视角包，
     * 一 tick 跑两步物理就整体加速一倍（虚空扣血也是这么变成秒杀的）。
     */
    private func tickItems(): Unit {
        let now = this.elapsedMs()
        if (this.drops.size == 0) {
            this.lastItemTickAt = now
            return
        }
        var steps = (now - this.lastItemTickAt) / 50
        if (steps <= 0) {
            return
        }
        if (steps > 4) {
            steps = 4
        }
        this.lastItemTickAt = now
        var i = 0
        while (i < steps) {
            this.stepItems(now)
            i = i + 1
        }
    }

    /**
     * 一步物品物理。
     *
     * 三件事：寿命到了就消失、被吸的往目标飞（到了就合）、没落地的受重力下落。
     * 重力 -0.04 格/tick、空气阻力 0.98 照原版；物品碰撞箱 0.25 高，
     * 所以静止位置是「地面方块顶面 + 0.125」。
     */
    private func stepItems(now: Int64): Unit {
        let keep = ArrayList<Drop>()
        for (d in this.drops) {
            // 5 分钟 = 6000 tick，原版的 despawn 时间
            if (now - d.spawnedAt > this.cfg.itemLifeMs) {
                log("[${this.peer}] 掉落物 ${d.eid}（物品 ${d.itemId}）到寿命，消失")
                this.destroyEntity(d.eid)
                continue
            }

            if (d.attractTo >= 0) {
                match (this.findDrop(d.attractTo)) {
                    case Some(target) =>
                        let tx = target.x - d.x
                        let ty = target.y - d.y
                        let tz = target.z - d.z
                        let dist2 = tx * tx + ty * ty + tz * tz
                        if (dist2 < 0.36) {
                            this.mergeDrop(target, d.count)
                            this.destroyEntity(d.eid)
                            continue
                        }
                        let dist = sqrt(dist2)
                        let k = 0.25 / dist
                        this.moveDrop(d, tx * k, ty * k, tz * k)
                        keep.add(d)
                        continue
                    case None =>
                        d.attractTo = -1
                }
            }

            if (d.landed) {
                // 脚下的方块被挖掉了就该重新掉：只查它自己那一列
                let bx = Int64(floor(d.x))
                let bz = Int64(floor(d.z))
                let top = this.world.groundTopAt(bx, Int64(floor(d.y)), bz)
                if (d.y - (Float64(top) + 0.125) > 0.02) {
                    d.landed = false
                }
                keep.add(d)
                continue
            }

            d.vy = (d.vy - 0.04) * 0.98
            d.vx = d.vx * 0.98
            d.vz = d.vz * 0.98
            let bx = Int64(floor(d.x + d.vx))
            let bz = Int64(floor(d.z + d.vz))
            var ny = d.y + d.vy
            let top = this.world.groundTopAt(bx, Int64(floor(d.y)), bz)
            let rest = Float64(top) + 0.125
            if (ny <= rest) {
                ny = rest
                d.vy = 0.0
                d.vx = 0.0
                d.vz = 0.0
                d.landed = true
            }
            this.moveDrop(d, d.vx, ny - d.y, d.vz)
            keep.add(d)
        }
        this.drops = keep.toArray()
    }

    /**
     * 说明某个实体「是一堆什么物品」。
     *
     * 物品那一项的编码是「下标 8、类型 7（Slot）、数量、物品 id、两个组件计数」，
     * 取自一次真实 Paper 掉落抓包，见 docs/06-掉落与背包.md。
     * 只发 spawn_entity 不说明物品，客户端直接不显示这个实体。
     */
    private func sendItemMetadata(eid: Int64, itemId: Int64, count: Int64): Unit {
        let m = ByteSink(capacity: 16)
        m.writeVarInt(eid)
        m.writeByte(UInt8(ITEM_METADATA_INDEX))
        m.writeVarInt(METADATA_TYPE_SLOT)
        m.writeVarInt(count)
        m.writeVarInt(itemId)
        m.writeVarInt(0)          // 增加的组件数
        m.writeVarInt(0)          // 移除的组件数
        m.writeByte(0xFFu8)       // 条目结束
        this.conn.writePacket(ID_PLAY_ENTITY_METADATA, m)
    }

    /**
     * 按 Q 丢东西。
     *
     * 走的是 block_dig：status 3 丢整堆、4 丢一个。位置字段是随便填的（客户端填 0），
     * 真正要读的是 status——之前这段只在 status 0/2 时做事，3/4 直接 return，
     * 于是丢出去的物品既没生成实体、也没从背包里扣，客户端那边就看到「东西没了」。
     *
     * 方向按视角算：yaw 0 朝 +z（南），pitch 负数是抬头。丢出的初速度比走路快一点，
     * 让它落在身前一两格，不然后续拾取判定都够不着。
     */
    private func dropHeldItem(wholeStack: Bool): Unit {
        let slot = this.heldSlot
        if (this.invCount[slot] <= 0) {
            return
        }
        let itemId = this.inv[slot]
        var n = 1
        if (wholeStack) {
            n = this.invCount[slot]
        }

        let yawRad = Float64(this.yaw) * 3.14159265358979323846 / 180.0
        let pitchRad = Float64(this.pitch) * 3.14159265358979323846 / 180.0
        // 速度单位是「方块 / tick」，不是每帧位移。6.0 是 120 格/秒，纯属乱飞；
        // 原版丢出去大约落在身前两三格，0.3 配 0.98 的阻力正好。
        let cp = cos(pitchRad)
        let dirX = -sin(yawRad) * cp
        let dirZ = cos(yawRad) * cp
        let vx = dirX * 0.3
        let vz = dirZ * 0.3
        let vy = -sin(pitchRad) * 0.3 + 0.1

        this.spawnItem(this.posX + dirX * 0.3, this.posY + 1.3, this.posZ + dirZ * 0.3,
                       itemId, n, vx, vy, vz)

        this.invCount[slot] = this.invCount[slot] - n
        if (this.invCount[slot] <= 0) {
            this.inv[slot] = 0
        }
        this.sendSlot(slot)
        log("[${this.peer}] 丢出 ${n} 个物品 ${itemId}，第 ${slot} 格还剩 ${this.invCount[slot]} 个")
    }

    /**
     * 背包初始化。
     *
     * 玩家背包这个容器有 46 格：0 合成结果、1..4 合成格、5..8 盔甲、
     * 9..35 主背包、36..44 快捷栏、45 副手。先整份发一遍，客户端才知道
     * 自己的 state id 是几；之后单格更新才不会被当成过期消息丢掉。
     */
    private func sendInventory(): Unit {
        let s = ByteSink(capacity: 96)
        s.writeByte(0u8)              // windowId 0 = 玩家背包
        s.writeVarInt(this.containerState)
        s.writeVarInt(46)             // 槽数量
        var i = 0
        while (i < 46) {
            // 0..35 是背包内容，36..45 是合成格/盔甲/副手，我们不实现，一律空
            if (i < 36 && this.invCount[i] > 0 && this.inv[i] != 0) {
                s.writeVarInt(this.invCount[i])
                s.writeVarInt(this.inv[i])
                s.writeVarInt(0)      // 增加的组件数
                s.writeVarInt(0)      // 移除的组件数
            } else {
                s.writeVarInt(0)      // 空槽：数量 0 就够，后面不用再写
            }
            i = i + 1
        }
        s.writeVarInt(0)              // 光标上的物品
        this.conn.writePacket(ID_PLAY_WINDOW_ITEMS, s)
    }

    /** 背包第 i 格（0..8 快捷栏）在协议里的槽号。 */
    private func menuSlot(i: Int64): Int64 {
        if (i < 9) {
            return 36 + i
        }
        return i
    }

    /**
     * 把背包第 i 格的当前内容发给客户端。
     *
     * 数量写 0 就等于「清空这一格」，此时后面的物品 id 与组件计数一个字节都不用写。
     * 多写会怎样？不会当场断线，但客户端会把后面的字节当成下一格的开始，
     * 整个背包从此错位。
     */
    private func sendSlot(i: Int64): Unit {
        let ss = ByteSink(capacity: 32)
        ss.writeByte(0u8)                  // windowId 0 = 玩家背包
        ss.writeVarInt(this.containerState)
        ss.writeUShort(this.menuSlot(i))
        let n = this.invCount[i]
        if (n <= 0) {
            ss.writeVarInt(0)
        } else {
            ss.writeVarInt(n)
            ss.writeVarInt(this.inv[i])
            ss.writeVarInt(0)              // 增加的组件数
            ss.writeVarInt(0)              // 移除的组件数
        }
        this.conn.writePacket(ID_PLAY_SET_SLOT, ss)
    }

    /**
     * 捡东西。
     *
     * 客户端不会自己捡：物品是服务端持有的实体，靠近判定也在服务端。
     * 这里每收到一个客户端包就跑一次，够用了——真客户端每 tick 都会发包。
     */
    private func pickupItems(): Unit {
        // 死人不能捡东西：死亡时倒出来的那堆正好落在脚下，
        // 不挡住会在同一 tick 被自己捡回去，等于白掉。
        if (this.dead || this.drops.size == 0) {
            return
        }
        let now = this.elapsedMs()
        let keep = ArrayList<Drop>()
        for (d in this.drops) {
            let dx = d.x - this.posX
            let dy = d.y - (this.posY + 0.5)
            let dz = d.z - this.posZ
            let near = dx * dx + dy * dy + dz * dz < 4.0
            if (!near || now - d.spawnedAt < 300) {
                keep.add(d)
                continue
            }
            let c = ByteSink(capacity: 16)
            c.writeVarInt(d.eid)
            c.writeVarInt(this.entityId)
            c.writeVarInt(d.count)
            this.conn.writePacket(ID_PLAY_COLLECT, c)
            this.destroyEntity(d.eid)

            // 先往已有的同类堆里塞，塞不下再找空格。
            // 不做这一步也能玩，只是挖一片草地会看到快捷栏被一格一格啃干净。
            var slot: Int64 = -1
            var newCount = d.count
            for (i in 0..36) {
                if (this.inv[i] == d.itemId && this.invCount[i] > 0 && this.invCount[i] < 64) {
                    slot = i
                    newCount = this.invCount[i] + d.count
                    if (newCount > 64) {
                        newCount = 64
                    }
                    break
                }
            }
            if (slot < 0) {
                for (i in 0..36) {
                    if (this.invCount[i] <= 0) {
                        slot = i
                        break
                    }
                }
            }
            if (slot >= 0) {
                this.inv[slot] = d.itemId
                this.invCount[slot] = newCount
                this.sendSlot(slot)
                log("[${this.peer}] 捡起物品 ${d.itemId}，第 ${slot} 格变成 ${newCount} 个")
            } else {
                log("[${this.peer}] 背包满了，物品 ${d.itemId} 没地方放")
            }
        }
        this.drops = keep.toArray()
    }

    /**
     * 摔落伤害。
     *
     * 判定靠客户端每 tick 报的坐标和落地标记：
     *   - 在空中且这一 tick 往下掉了：把落差累加
     *   - 报落地：落差超过 3 格才扣血，扣 ceil(落差-3)，然后把落差清零
     *
     * 3 格阈值和「扣几点」都照原版：跳下来不疼，四格掉 1 点。
     * 阈值用严格大于，是因为客户端站在台阶边缘时坐标会有零点几的抖动，
     * 否则平地走两步就开始掉血。
     */
    private func updateFallDamage(): Unit {
        // 虚空：世界底下没有方块，落地标记永远是 false，
        // 靠「落地才结算」的模型会让人一直往下掉，掉到客户端都算不出坐标。
        // 原版是每 10 tick 扣 4 点，这里每个位置包扣 4 点——单人服死得快一点无所谓，
        // 但绝不能不死。
        if (this.posY < Float64(this.world.minY)) {
            this.lastY = this.posY
            // 原版是每 10 tick（0.5 秒）扣 4 点。按包扣就成了秒杀：
            // 客户端一个 tick 会发位置包和视角包，20 点血五个包就没了。
            let now = this.elapsedMs()
            if (now - this.lastVoidHitAt >= 500) {
                this.lastVoidHitAt = now
                this.damage(4.0, "掉进虚空")
            }
            return
        }
        // 一次报里掉超过 8 格不可能是真的坠落：客户端每 tick 都报坐标，
        // 自由落体的极限也就 4 格/ticks。这只能是「被服务端传送了」——
        // 进服时客户端先按自己的默认高度（y=65）报一次，再报我们给的 -59，
        // 落差 124 格，不挡住就是一进服直接摔死。
        if (!this.onGround && this.lastY - this.posY > 8.0) {
            this.fallDistance = 0.0
            this.lastY = this.posY
            return
        }
        if (!this.onGround) {
            if (this.posY < this.lastY) {
                this.fallDistance = this.fallDistance + (this.lastY - this.posY)
            }
        } else {
            if (this.fallDistance > 3.0) {
                let dmg = Float32(ceil(this.fallDistance - 3.0))
                this.damage(dmg, "摔落，落差 ${Int64(this.fallDistance)} 格")
            }
            this.fallDistance = 0.0
        }
        this.lastY = this.posY
    }

    /**
     * 扣血。
     *
     * 两个包都要发：update_health 让血条变短，entity_event(status=2) 让客户端播受伤音效
     * 和红色抖动。只发前者会变成「血掉了但一点动静都没有」，看着像漏了东西。
     *
     * 食物和饱和度写死满值——没有饥饿系统，写 0 客户端会立刻开始饿到掉血，
     * 那是另一个坑。
     */
    private func damage(amount: Float32, reason: String): Unit {
        if (this.dead || this.health <= 0.0) {
            return
        }
        this.health = this.health - amount
        if (this.health < 0.0) {
            this.health = 0.0
        }
        this.sendHealth()

        let e = ByteSink(capacity: 8)
        e.writeInt(this.entityId)
        e.writeByte(2u8)      // 2 = 受伤
        this.conn.writePacket(ID_PLAY_ENTITY_STATUS, e)
        log("[${this.peer}] ${reason}，受伤 ${amount}，剩 ${this.health}")
        if (this.health <= 0.0) {
            this.die(reason)
        }
    }

    /**
     * 血量与饥饿条。
     *
     * 食物和饱和度写死满值——没有饥饿系统，写 0 客户端会立刻开始饿到掉血，
     * 那是另一个坑。
     */
    private func sendHealth(): Unit {
        let h = ByteSink(capacity: 16)
        h.writeFloat(this.health)
        h.writeVarInt(20)     // 食物
        h.writeFloat(5.0)     // 饱和度
        this.conn.writePacket(ID_PLAY_UPDATE_HEALTH, h)
    }

    /**
     * 死亡。
     *
     * 只发 combat_die 就够让客户端弹出死亡画面，它自己会显示「你死了！」和重生按钮。
     * 但玩家点按钮时客户端会发 client_command(0)，服务端不回 respawn，
     * 界面就会一直卡在那儿——所以真正把玩家送回出生点的是 respawn()，不是这里。
     *
     * 死因文本是一个 NBT 文本组件。这里用最朴素的 {"text": ...}，
     * 原版用的是 translatable（death.attack.fall 之类），要带本地化键和参数，
     * 单人服没必要。
     */
    private func die(reason: String): Unit {
        this.dead = true
        this.dropInventoryOnDeath()

        let s = ByteSink(capacity: 64)
        s.writeVarInt(this.entityId)
        nbtWriteNetwork(s, NbtCompound([("text", NbtString("你死于${reason}"))]))
        this.conn.writePacket(ID_PLAY_COMBAT_DIE, s)
        log("[${this.peer}] 死亡（${reason}），等客户端请求重生")
    }

    /**
     * 死亡时把背包倒在地上。
     *
     * 生存模式才掉：创造模式掉一地东西是错的。倒完之后背包清空，
     * 不然重生后东西还在，等于死亡没有任何代价。
     */
    private func dropInventoryOnDeath(): Unit {
        if (this.cfg.gamemode == 1) {
            return
        }
        let x = this.posX
        let y = this.posY + 1.0
        let z = this.posZ
        for (i in 0..36) {
            if (this.invCount[i] <= 0 || this.inv[i] == 0) {
                continue
            }
            this.spawnItem(x, y, z, this.inv[i], this.invCount[i], 0.0, 3.0, 0.0)
            log("[${this.peer}] 死亡掉落 ${this.invCount[i]} 个物品 ${this.inv[i]}（第 ${i} 格）")
            this.inv[i] = 0
            this.invCount[i] = 0
            this.sendSlot(i)
        }
    }

    /**
     * 重生：把玩家送回出生点，并且真的把世界重新铺一遍。
     *
     * 顺序照 Paper 的实测抓包（`tools/ref/capture_respawn.py`），不是照文档猜的：
     *
     *   respawn → 视距 → 模拟视距 → 出生点 → game_event(13) → ticking/step
     *           → 中心区块 → 背包 → 血量 → 区块批次 → 位置 → game_event(11)
     *
     * 最关键的是 `game_event(13)`（开始等区块）：客户端收到 respawn 会建一个
     * 「正在加载地形」的界面，但它只在这个事件之后才进入「等区块」状态，
     * 批次结束也才会退出界面。少这一个包，区块发得再全也停在加载界面——
     * 这就是「重生后卡在加载世界中」的真正原因。
     *
     * `game_event(11)`（重新允许死亡画面）放最后：死亡时客户端把这个开关关掉了，
     * 不打开的话第二次死亡不会弹界面，直接掉进虚空。
     */
    private func respawn(): Unit {
        if (!this.dead) {
            return
        }
        this.dead = false
        this.health = 20.0
        this.fallDistance = 0.0
        this.onGround = false
        this.posX = this.world.spawnX()
        this.posY = Float64(this.world.standY)
        this.posZ = this.world.spawnZ()
        this.lastY = this.posY
        this.yaw = 0.0
        this.pitch = 0.0
        this.heldSlot = 0

        let s = ByteSink(capacity: 64)
        s.writeVarInt(0)                      // dimension type 下标（注册表只有一项）
        s.writeString("minecraft:overworld")  // dimension name
        s.writeLong(0)                        // hashed seed
        s.writeByte(UInt8(this.cfg.gamemode))
        s.writeByte(0xFFu8)                   // previous gamemode：没有
        s.writeBool(false)                    // is debug
        s.writeBool(true)                     // is flat
        s.writeBool(false)                    // 死点坐标：不发，重生后不显示「上次死亡位置」
        s.writeVarInt(0)                      // portal cooldown
        s.writeByte(0u8)                      // 不保留旧实体属性：血量回到默认满值
        this.conn.writePacket(ID_PLAY_RESPAWN, s)

        this.replay(this.packs, 30, 32)       // 视距 / 模拟视距
        this.sendSpawnPosition()
        this.replay(this.packs, 36, 37)       // game_event 13：开始等区块
        this.replay(this.packs, 37, 39)       // ticking state / step tick
        this.replay(this.packs, 32, 33)       // 中心区块
        this.sendInventory()
        this.sendHealth()
        this.sendChunks()
        this.sendPosition()
        this.sendGameEvent(11u8)              // 重新允许死亡画面
        log("[${this.peer}] 已重生到 (${this.posX},${this.posY},${this.posZ})，血量 ${this.health}")
    }

    /** Game Event：reason 用 u8，后面跟一个 float（多数事件用 0）。 */
    private func sendGameEvent(reason: UInt8): Unit {
        let s = ByteSink(capacity: 8)
        s.writeByte(reason)
        s.writeFloat(0.0)
        this.conn.writePacket(ID_PLAY_GAME_EVENT, s)
    }

    private func sendKeepAlive(): Unit {        this.keepAliveId = this.keepAliveId + 1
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
                // flags 的最低位才是「踩在地上」，其余几位是撞墙/潜行之类的提示，
                // 整个字节当布尔用会在贴墙时误判成落地。
                this.onGround = (cur.readByte() & 1u8) != 0u8
                this.updateFallDamage()
            } else if (p.id == ID_PLAY_SET_POSITION_LOOK) {
                let cur = p.cursor()
                this.posX = cur.readDouble()
                this.posY = cur.readDouble()
                this.posZ = cur.readDouble()
                this.yaw = cur.readFloat()
                this.pitch = cur.readFloat()
                this.onGround = (cur.readByte() & 1u8) != 0u8
                this.updateFallDamage()
            } else if (p.id == ID_PLAY_SET_LOOK) {
                let cur = p.cursor()
                this.yaw = cur.readFloat()
                this.pitch = cur.readFloat()
                // 这个包里也有落地标记，但坐标没变，落差不用重算
                if (cur.remaining() > 0) {
                    this.onGround = (cur.readByte() & 1u8) != 0u8
                }
            } else if (p.id == ID_PLAY_SET_FLYING) {
                // 客户端报告自己在飞/不飞，M2 不处理，但必须消费掉
            } else if (p.id == ID_PLAY_CLIENT_COMMAND) {
                let cur = p.cursor()
                let action = cur.readVarInt()
                // 0 = perform_respawn（点死亡画面上的按钮），1 = request_stats（F3 那个）
                if (action == 0) {
                    this.respawn()
                }
            } else if (p.id == ID_PLAY_SETTINGS) {
                let cur = p.cursor()
                let locale = cur.readString()
                let _ = locale
            } else if (p.id == ID_PLAY_BLOCK_DIG) {
                if (!this.dead) {
                    this.handleDig(p)
                }
            } else if (p.id == ID_PLAY_USE_ITEM_ON) {
                if (!this.dead) {
                    this.handlePlace(p)
                }
            } else if (p.id == ID_PLAY_HELD_ITEM_SLOT) {
                // 滚轮 / 数字键换快捷栏。协议里是 i16，副手是 -1，按无符号读会变成 65535，
                // 所以下面用之前必须挡住越界，不能直接拿去索引背包。
                let cur = p.cursor()
                let raw = cur.readUShort()
                if (raw < 9) {
                    this.heldSlot = Int64(raw)
                }
            } else if (p.id == ID_PLAY_SWING || p.id == ID_PLAY_USE_ITEM) {
                // 挥手和「对着空气右键」都不改变世界，认了就够
            } else {
                // 未知包一律忽略：M2 只要求「站得住、能走动」
            }

            if (now - this.lastKeepAliveAt > 5000) {
                this.sendKeepAlive()
            }
            this.pickupItems()
            this.tickItems()
        }
    }
}
