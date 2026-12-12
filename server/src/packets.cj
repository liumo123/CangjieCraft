package server

import mcproto.*

/*
 * 1.21.1（协议 767）的包 ID 与常用包构造。
 *
 * 所有 ID 取自 runtime/mcdata/protocol.json 里各阶段的 packet mapper，
 * 不是凭记忆写的；M2 阶段每加一条包都应该先在 mapper 里查到再写在这里。
 */

// —— 握手 ——
public let ID_HANDSHAKE: Int64 = 0x00
public let ID_STATUS_REQUEST: Int64 = 0x00
public let ID_STATUS_RESPONSE: Int64 = 0x00
public let ID_PING: Int64 = 0x01
public let ID_PONG: Int64 = 0x01

// —— 登录（S->C）——
public let ID_LOGIN_DISCONNECT: Int64 = 0x00
public let ID_LOGIN_SUCCESS: Int64 = 0x02
public let ID_SET_COMPRESSION: Int64 = 0x03
// —— 登录（C->S）——
public let ID_LOGIN_START: Int64 = 0x00
public let ID_LOGIN_ACK: Int64 = 0x03

// —— 配置（S->C）——
public let ID_CONFIG_DISCONNECT: Int64 = 0x02
public let ID_CONFIG_FINISH: Int64 = 0x03
public let ID_CONFIG_KEEP_ALIVE: Int64 = 0x04
public let ID_CONFIG_REGISTRY: Int64 = 0x07
public let ID_CONFIG_TAGS: Int64 = 0x0d
public let ID_CONFIG_KNOWN_PACKS: Int64 = 0x0e
// —— 配置（C->S）——
public let ID_CONFIG_SETTINGS: Int64 = 0x00
public let ID_CONFIG_ACK_FINISH: Int64 = 0x03
public let ID_CONFIG_ACK_KEEP_ALIVE: Int64 = 0x04
public let ID_CONFIG_SELECT_KNOWN_PACKS: Int64 = 0x07

// —— 游玩（S->C）——
public let ID_PLAY_LOGIN: Int64 = 0x2b
public let ID_PLAY_MAP_CHUNK: Int64 = 0x27
public let ID_PLAY_POSITION: Int64 = 0x40
public let ID_PLAY_VIEW_POSITION: Int64 = 0x54
public let ID_PLAY_VIEW_DISTANCE: Int64 = 0x55
public let ID_PLAY_SPAWN_POSITION: Int64 = 0x56
public let ID_PLAY_KEEP_ALIVE: Int64 = 0x26
public let ID_PLAY_UPDATE_HEALTH: Int64 = 0x5d
public let ID_PLAY_PLAYER_INFO: Int64 = 0x3e
public let ID_PLAY_ENTITY_STATUS: Int64 = 0x1f
public let ID_PLAY_UPDATE_TIME: Int64 = 0x64
public let ID_PLAY_HELD_ITEM: Int64 = 0x53
public let ID_PLAY_ABILITIES: Int64 = 0x38
public let ID_PLAY_SIMULATION_DISTANCE: Int64 = 0x62
public let ID_PLAY_SYSTEM_CHAT: Int64 = 0x6c

// —— 游玩（C->S）——
public let ID_PLAY_ACK_KEEP_ALIVE: Int64 = 0x18
public let ID_PLAY_SET_POSITION: Int64 = 0x1a
public let ID_PLAY_SET_POSITION_LOOK: Int64 = 0x1b
public let ID_PLAY_SET_LOOK: Int64 = 0x1c
public let ID_PLAY_SET_FLYING: Int64 = 0x1d
public let ID_PLAY_CLIENT_COMMAND: Int64 = 0x09
public let ID_PLAY_SETTINGS: Int64 = 0x0a

/** Packed Position：x 占高 26 位，z 占中间 26 位，y 占低 12 位。 */
public func packPosition(x: Int64, y: Int64, z: Int64): Int64 {
    return ((x & 0x3FFFFFF) << 38) | ((z & 0x3FFFFFF) << 12) | (y & 0xFFF)
}

/**
 * 断开连接的提示文本。
 *
 * 1.20.3 之后聊天组件在网络上是 NBT 而不是 JSON 字符串，
 * 这里直接发一个 NbtString，客户端会当成纯文本显示。
 */
public func writeChatText(sink: ByteSink, text: String): Unit {
    sink.writeByte(8u8)
    sink.writeUShort(text.toArray().size)
    sink.writeRaw(text.toArray())
}

public func disconnectBody(reason: String): Array<UInt8> {
    let s = ByteSink(capacity: 128)
    writeChatText(s, reason)
    return s.snapshot()
}
