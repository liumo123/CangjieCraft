package server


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
public let ID_CONFIG_CUSTOM_PAYLOAD: Int64 = 0x01
public let ID_CONFIG_DISCONNECT: Int64 = 0x02
public let ID_CONFIG_FINISH: Int64 = 0x03
public let ID_CONFIG_KEEP_ALIVE: Int64 = 0x04
public let ID_CONFIG_REGISTRY: Int64 = 0x07
public let ID_CONFIG_FEATURE_FLAGS: Int64 = 0x0c
public let ID_CONFIG_TAGS: Int64 = 0x0d
public let ID_CONFIG_KNOWN_PACKS: Int64 = 0x0e
// —— 配置（C->S）——
// 注意这两个方向不是同一套 ID：S->C 的 0x01 custom_payload 对应 C->S 的 0x02。
// 真客户端会在配置阶段发自己的 brand，用错方向的常量会把它认成 disconnect，
// 于是服务端以为客户端要走，实际上客户端还在等注册表。
public let ID_CONFIG_SETTINGS: Int64 = 0x00
public let ID_CONFIG_CLIENT_CUSTOM_PAYLOAD: Int64 = 0x02
public let ID_CONFIG_ACK_FINISH: Int64 = 0x03
public let ID_CONFIG_ACK_KEEP_ALIVE: Int64 = 0x04
public let ID_CONFIG_SELECT_KNOWN_PACKS: Int64 = 0x07

// —— 游玩（S->C）——
public let ID_PLAY_LOGIN: Int64 = 0x2b
public let ID_PLAY_MAP_CHUNK: Int64 = 0x27
/**
 * 区块批次。
 *
 * 1.21 的区块是成批发的：batch_start → 若干 map_chunk → batch_finished(数量)。
 * 客户端靠它知道「还有多少区块在路上」，在此期间停在加载界面。
 * 不发这两个包，客户端会认为没有区块要收，立刻开始物理模拟，
 * 于是玩家在区块处理完之前就掉下去了。
 */
public let ID_PLAY_CHUNK_BATCH_START: Int64 = 0x0d
public let ID_PLAY_CHUNK_BATCH_FINISHED: Int64 = 0x0c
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
/**
 * Game Event：u8 事件号 + float 参数。
 *
 * 两个事件号在这里是硬需求：13 = 开始等区块（重生后不发给，客户端永远停在「加载地形」），
 * 11 = 重新允许死亡画面（死亡会把它关掉，不打开第二次死亡不弹界面）。
 */
public let ID_PLAY_GAME_EVENT: Int64 = 0x22
/**
 * 死亡画面。
 *
 * Paper 的 packets.json 里叫 minecraft:player_combat_kill，0x3c。
 * 内容是「实体 id + 死因文本」，没有「是否显示重生按钮」那个布尔了——
 * 1.20 之后那个字段挪到了 Join Game 的 enable respawn screen 里。
 */
public let ID_PLAY_COMBAT_DIE: Int64 = 0x3c
/**
 * 重生。
 *
 * 0x47。内容和 Join Game 的「世界状态」那一段几乎一样（SpawnInfo），
 * 末尾多一个字节说明要不要保留实体属性。客户端收到它会丢掉整个已加载的世界，
 * 所以后面必须跟着重新发区块，否则玩家重生在空世界里。
 */
public let ID_PLAY_RESPAWN: Int64 = 0x47
/** 单格方块变更。挖掉方块后必须发它，否则客户端只是「预演」，重进就复原。 */
public let ID_PLAY_BLOCK_CHANGE: Int64 = 0x09
/**
 * 挖掘确认。
 *
 * 客户端挖方块时先本地预演，同时把这次预演的序号放在 block_dig 里。
 * 服务端用同一个序号回一个 ack，客户端才把预演结果当真。
 * 不回的话方块看起来是挖掉了，但那只是本地幻觉，服务端从没承认过。
 */
public let ID_PLAY_ACK_DIGGING: Int64 = 0x05
/** 生成实体。掉落的物品就是用它发出来的。 */
public let ID_PLAY_SPAWN_ENTITY: Int64 = 0x01
/** 实体数据。物品实体靠它带上「我是什么物品」。 */
public let ID_PLAY_ENTITY_METADATA: Int64 = 0x58
/** 实体被移除。 */
public let ID_PLAY_ENTITY_DESTROY: Int64 = 0x42
/** 物品被捡起。 */
public let ID_PLAY_COLLECT: Int64 = 0x6f
/**
 * 实体相对移动（位置）。
 *
 * 掉落物要「掉下去」就得每 tick 发这个包。位移是 i16 定点数、单位 1/4096 格，
 * 客户端收到后会自己插值，所以看上去是滑下去的；用 teleport 是瞬移，一格一格地跳。
 */
public let ID_PLAY_MOVE_ENTITY_POS: Int64 = 0x2e
/** 单个背包格更新。 */
public let ID_PLAY_SET_SLOT: Int64 = 0x15
/** 整个背包。进服时发一次，把背包的 state id 和服务端对齐。 */
public let ID_PLAY_WINDOW_ITEMS: Int64 = 0x13

/**
 * 物品实体的类型 id 与「物品」这一项数据的下标，取自 vanilla 的
 * generated/reports/registries.json 和一次真实掉落抓包，不是猜的。
 */
public let ENTITY_TYPE_ITEM: Int64 = 58
public let ITEM_METADATA_INDEX: Int64 = 8
public let METADATA_TYPE_SLOT: Int64 = 7

// —— 游玩（C->S）——
public let ID_PLAY_ACK_KEEP_ALIVE: Int64 = 0x18
public let ID_PLAY_SET_POSITION: Int64 = 0x1a
public let ID_PLAY_SET_POSITION_LOOK: Int64 = 0x1b
public let ID_PLAY_SET_LOOK: Int64 = 0x1c
public let ID_PLAY_SET_FLYING: Int64 = 0x1d
public let ID_PLAY_CLIENT_COMMAND: Int64 = 0x09
public let ID_PLAY_SETTINGS: Int64 = 0x0a
/** 挖掘 / 丢弃 / 换手都走这个包，靠 status 字段区分。 */
public let ID_PLAY_BLOCK_DIG: Int64 = 0x24
/**
 * 右键方块（放置）。官方名 use_item_on。
 *
 * 字段顺序：hand(VarInt) + location(Packed Position) + direction(VarInt)
 *   + cursorX/Y/Z(f32) + insideBlock(bool) + sequence(VarInt)。
 * 最后那个 sequence 和挖掘共用一套确认机制，回 ack 必须带上它。
 *
 * 这个 ID 有两处独立真值交叉核对过：runtime/mcdata/protocol.json 的
 * play.toServer mapper 里是 block_place=0x38，Paper 的 generated/reports/packets.json
 * 里 minecraft:use_item_on 也是 0x38。
 */
public let ID_PLAY_USE_ITEM_ON: Int64 = 0x38
/** 右键空气。放置不成功时会落到这个包里，认了但不做事。 */
public let ID_PLAY_USE_ITEM: Int64 = 0x39
/** 快捷栏选中的格子变了，后面放方块要知道手里是哪一格。 */
public let ID_PLAY_HELD_ITEM_SLOT: Int64 = 0x2f
/** 挥手动画。客户端本地已经播过，服务端不需要广播给自己。 */
public let ID_PLAY_SWING: Int64 = 0x36

/** Packed Position：x 占高 26 位，z 占中间 26 位，y 占低 12 位（有符号）。 */
public func packPosition(x: Int64, y: Int64, z: Int64): Int64 {
    return ((x & 0x3FFFFFF) << 38) | ((z & 0x3FFFFFF) << 12) | (y & 0xFFF)
}

/** 从 Packed Position 里取回坐标。右移是符号位的算术移位，所以要先对齐再右移。 */public func unpackPosX(packed: Int64): Int64 {
    return packed >> 38
}

public func unpackPosZ(packed: Int64): Int64 {
    return (packed << 26) >> 38
}

public func unpackPosY(packed: Int64): Int64 {
    return (packed << 52) >> 52
}

/**
 * 速度的编码：spawn_entity 里三个速度字段是 i16，单位是 1/8000 方块每 tick。
 *
 * 直接写 i16 的浮点值会溢出成一团噪声——比如 6.0 会被当成 6 而不是 48000，
 * 丢出去的东西就只是原地掉一下。所以必须乘 8000 再夹到 i16 范围内，
 * 负数按补码低 16 位塞进 writeUShort。
 */
public func velocityShort(v: Float64): Int64 {
    var scaled = v * 8000.0
    if (scaled > 32767.0) {
        scaled = 32767.0
    }
    if (scaled < -32768.0) {
        scaled = -32768.0
    }
    return Int64(scaled) & 0xFFFF
}

/**
 * 相对位移的编码：move_entity_pos 里三个位移字段是 i16，单位 1/4096 格。
 *
 * 和速度一样是定点数，不乘 4096 的话「掉一格」会被当成 1/4096 格，
 * 客户端几乎看不出动静。i16 的上限只够 8 格，超过就夹住——
 * 一次跨 8 格以上本来也不该用相对移动，那属于传送。
 */
public func deltaShort(v: Float64): Int64 {
    var scaled = v * 4096.0
    if (scaled > 32767.0) {
        scaled = 32767.0
    }
    if (scaled < -32768.0) {
        scaled = -32768.0
    }
    return Int64(scaled) & 0xFFFF
}
