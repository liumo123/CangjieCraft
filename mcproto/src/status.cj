package mcproto

import std.net.*
import std.time.*

/*
 * Server List Ping（握手 + Status 请求）。
 *
 * 这条链路不需要登录、不需要加密、不依赖压缩，是验证「仓颉 ↔ Java 版服务端
 * 能说上话」成本最低的一环，也是 M0 的验收点。
 *
 * 报文序列：
 *   C->S  Handshake  : id=0x00, protocolVersion(VarInt), host(String), port(UShort), nextState=1(VarInt)
 *   C->S  Status Req : id=0x00
 *   S->C  Status Res : id=0x00, json(String)
 *   C->S  Ping       : id=0x01, payload(Long)   —— 本实现暂不发，延迟用请求起点自行计时
 */

public class PingResult {
    public let latencyMs: Int64
    public let json: String

    public init(latencyMs: Int64, json: String) {
        this.latencyMs = latencyMs
        this.json = json
    }
}

func readFully(sock: TcpSocket, n: Int64): Array<UInt8> {
    let out = Array<UInt8>(n, repeat: 0)
    var got: Int64 = 0
    while (got < n) {
        let chunk = Array<UInt8>(n - got, repeat: 0)
        let r = sock.read(chunk)
        if (r <= 0) {
            throw ProtocolError("connection closed at ${got}/${n} bytes")
        }
        for (i in 0..r) {
            out[got + i] = chunk[i]
        }
        got = got + r
    }
    return out
}

/** 从流里读一个 VarInt。帧长度只能逐字节读，因为事先不知道宽度。 */
func readVarIntFromSocket(sock: TcpSocket): Int64 {
    var value: Int64 = 0
    var shift: Int64 = 0
    let one = Array<UInt8>(1, repeat: 0)
    var i = 0
    while (i < MAX_VARINT_BYTES) {
        let r = sock.read(one)
        if (r <= 0) {
            throw ProtocolError("connection closed while reading frame length")
        }
        let b = Int64(one[0])
        value = value | ((b & 0x7F) << shift)
        if ((b & 0x80) == 0) {
            return value
        }
        shift = shift + 7
        i = i + 1
    }
    throw ProtocolError("frame length varint exceeds ${MAX_VARINT_BYTES} bytes")
}

/**
 * 对一个 Java 版服务器做 Server List Ping。
 *
 * protocolVersion 传 0 表示「不声明具体版本」：原版服务端在 Status 阶段不做版本校验，
 * 会照常返回它自己的版本信息。后续接 Play 阶段时需要填真实协议号。
 */
public func serverListPing(host: String, port!: Int64 = 25565, protocolVersion!: Int64 = 0): PingResult {
    if (port < 1 || port > 65535) {
        throw ProtocolError("port out of range: ${port}")
    }
    let sock = TcpSocket(host, UInt16(port))
    try {
        sock.connect()

        // 1. Handshake
        let hs = ByteSink(capacity: 64)
        hs.writeVarInt(0x00)
        hs.writeVarInt(protocolVersion)
        hs.writeString(host)
        hs.writeUShort(port)
        hs.writeVarInt(1) // nextState = status
        sock.write(hs.frame())

        // 2. Status Request，同时开始计时
        let t0 = DateTime.now()
        let req = ByteSink(capacity: 8)
        req.writeVarInt(0x00)
        sock.write(req.frame())

        // 3. Status Response
        let frameLen = readVarIntFromSocket(sock)
        if (frameLen <= 0 || frameLen > 32767 * 4) {
            throw ProtocolError("suspicious status frame length: ${frameLen}")
        }
        let payload = readFully(sock, frameLen)
        let t1 = DateTime.now()

        let cur = ByteCursor(payload)
        let packetId = cur.readVarInt()
        if (packetId != 0x00) {
            throw ProtocolError("expected status response 0x00, got 0x${packetId}")
        }
        let json = cur.readString()
        let latency = (t1 - t0).toMilliseconds()
        return PingResult(latency, json)
    } finally {
        sock.close()
    }
}
