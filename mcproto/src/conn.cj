package mcproto

import std.net.*

/*
 * 连接层：缓冲读取 + 帧解析 + 压缩开关。
 *
 * 这一层刻意不含任何状态语义（登录、配置、游玩都不认），只做三件事：
 *   1. 从 TCP 流里精确切出「帧长度 + 帧体」，逐字节读 socket 太贵，所以自己带缓冲；
 *   2. 按压缩阈值决定帧体是裸 payload 还是 zlib 压缩块；
 *   3. 把帧拆成「包 ID + 包体」交出去。
 *
 * 压缩的切换点是 Login 阶段收到 Set Compression 之后：这条包本身未压缩，
 * 它之后的每一条都要按新格式走，包括那些小于阈值的包（用「未压缩长度 = 0」标记）。
 * 这条规则错一次，握手就会在 Login Success 处断掉，且报错信息毫无指向性。
 */

public class ConnError <: Exception {
    public init(msg: String) {
        super(msg)
    }
}

let MAX_FRAME_BYTES: Int64 = 8 * 1024 * 1024

/** VarInt 编码后的字节数，用来预算法帧长度。 */
func varIntLen(v: Int64): Int64 {
    var n: Int64 = 1
    var x = v
    while (x >= 0x80) {
        x = x >> 7
        n = n + 1
    }
    return n
}

/** 缓冲 socket 读端。只提供「要多少字节就给多少字节」。 */
public class SocketIn {
    private let sock: TcpSocket
    private var buf: Array<UInt8>
    private var pos: Int64
    private var len: Int64
    private var closed: Bool

    public init(sock: TcpSocket, capacity!: Int64 = 8192) {
        this.sock = sock
        this.buf = Array<UInt8>(capacity, repeat: 0)
        this.pos = 0
        this.len = 0
        this.closed = false
    }

    /** 缓冲区空了才真正读 socket，读到的字节全塞进缓冲。 */
    private func refill(): Unit {
        if (this.closed) {
            throw ConnError("连接已关闭")
        }
        let n = this.sock.read(this.buf)
        if (n <= 0) {
            this.closed = true
            throw ConnError("对端关闭了连接")
        }
        this.pos = 0
        this.len = n
    }

    public func readByte(): UInt8 {
        if (this.pos >= this.len) {
            this.refill()
        }
        let b = this.buf[this.pos]
        this.pos = this.pos + 1
        return b
    }

    public func readExact(n: Int64): Array<UInt8> {
        if (n < 0) {
            throw ConnError("请求读取 ${n} 字节")
        }
        let out = Array<UInt8>(n, repeat: 0)
        var got: Int64 = 0
        while (got < n) {
            if (this.pos >= this.len) {
                this.refill()
            }
            var avail = this.len - this.pos
            let need = n - got
            if (avail > need) {
                avail = need
            }
            for (i in 0..avail) {
                out[got + i] = this.buf[this.pos + i]
            }
            this.pos = this.pos + avail
            got = got + avail
        }
        return out
    }

    public func readVarInt(): Int64 {
        var value: Int64 = 0
        var shift: Int64 = 0
        var i = 0
        while (i < MAX_VARINT_BYTES) {
            let b = Int64(this.readByte())
            value = value | ((b & 0x7F) << shift)
            if ((b & 0x80) == 0) {
                if (value >= 0x80000000) {
                    return value - 0x100000000
                }
                return value
            }
            shift = shift + 7
            i = i + 1
        }
        throw ConnError("帧长度 VarInt 超过 ${MAX_VARINT_BYTES} 字节")
    }
}

/** 一条拆好的包：ID 与包体（不含 ID 本身）。 */
public class PacketIn {
    public let id: Int64
    public let body: Array<UInt8>

    public init(id: Int64, body: Array<UInt8>) {
        this.id = id
        this.body = body
    }

    public func cursor(): ByteCursor {
        return ByteCursor(this.body)
    }
}

public class Conn {
    private let host: String
    private let port: Int64
    private var sock: TcpSocket
    private var input: SocketIn
    private var threshold: Int64
    public var packetsRead: Int64 = 0
    public var compressedFrames: Int64 = 0
    public var plainFrames: Int64 = 0

    public init(host: String, port: Int64) {
        if (port < 1 || port > 65535) {
            throw ConnError("端口越界: ${port}")
        }
        this.host = host
        this.port = port
        this.sock = TcpSocket(host, UInt16(port))
        this.input = SocketIn(this.sock)
        this.threshold = -1
    }

    /**
     * 服务端方向：socket 由 accept 得到，连接已经建立，不需要 connect。
     *
     * 收发逻辑与客户端完全一致，只是 host/port 没有意义（留给日志用）。
     */
    public init(sock: TcpSocket, peer!: String = "") {
        this.host = peer
        this.port = 0
        this.sock = sock
        this.input = SocketIn(sock)
        this.threshold = -1
    }

    public func connect(): Unit {
        this.sock.connect()
    }

    public func close(): Unit {
        this.sock.close()
    }

    /** 收到 Set Compression 后调用。阈值 0 表示之后每条包都要压缩。 */
    public func enableCompression(threshold: Int64): Unit {
        if (threshold < 0) {
            throw ConnError("压缩阈值不能为负: ${threshold}")
        }
        this.threshold = threshold
    }

    public func compressionThreshold(): Int64 {
        return this.threshold
    }

    /**
     * 设置读超时。
     *
     * 服务端在 Play 阶段的心跳是定时发的，客户端如果一直阻塞读就会被心跳节奏牵着走，
     * 想「一边走动一边收包」就必须给读设个上限，超时当「暂时没包」处理。
     * 拿不到 TcpSocket 的超时能力时直接抛错，避免调用方以为设成功了。
     */
    public func setReadTimeout(ms: Int64): Unit {
        if (ms <= 0) {
            throw ConnError("读超时必须为正: ${ms}")
        }
        this.sock.readTimeout = Some(Duration.millisecond * ms)
    }

    public func readPacket(): PacketIn {
        let frameLen = this.input.readVarInt()
        if (frameLen <= 0 || frameLen > MAX_FRAME_BYTES) {
            throw ConnError("帧长度异常: ${frameLen}")
        }
        let frame = this.input.readExact(frameLen)
        let cur = ByteCursor(frame)

        var payload: Array<UInt8>
        if (this.threshold >= 0) {
            let dataLen = cur.readVarInt()
            if (dataLen == 0) {
                // 未达阈值：帧体就是裸 payload
                payload = cur.readBytes(cur.remaining())
                this.plainFrames = this.plainFrames + 1
            } else {
                if (dataLen < 0 || dataLen > MAX_FRAME_BYTES) {
                    throw ConnError("解压后长度异常: ${dataLen}")
                }
                let packed = cur.readBytes(cur.remaining())
                let out = zlibDecompress(packed)
                if (out.size != dataLen) {
                    throw ConnError("解压长度不符: 声明 ${dataLen}, 实际 ${out.size}")
                }
                payload = out
                this.compressedFrames = this.compressedFrames + 1
            }
        } else {
            // 未启用压缩：整个帧体都是 payload（此时不可能有「未压缩长度」前缀）
            payload = cur.readBytes(cur.remaining())
            this.plainFrames = this.plainFrames + 1
        }

        if (payload.size == 0) {
            throw ConnError("空包体")
        }
        let pc = ByteCursor(payload)
        let id = pc.readVarInt()
        this.packetsRead = this.packetsRead + 1
        return PacketIn(id, pc.readBytes(pc.remaining()))
    }

    /**
     * 发一条包。body 里**不要**包含包 ID，ID 由本函数写在最前面。
     *
     * 压缩一旦启用，规范要求「达到阈值的包必须压缩」，否则服务端可以直接踢人。
     * 服务端把阈值设成 0（全压缩）是合法的，所以这里不能假设阈值一定够大。
     * 超阈值时改用 stored block 的 zlib 流：合规、可被任何 inflater 解开，
     * 只是不省空间。真做 Huffman 压缩属于优化，不是正确性前提。
     */
    public func writePacket(id: Int64, body: ByteSink): Unit {
        let plain = ByteSink(capacity: body.size() + 8)
        plain.writeVarInt(id)
        plain.writeRaw(body.snapshot())
        let inner = plain.snapshot()

        let framed = ByteSink(capacity: inner.size + 16)
        if (this.threshold < 0) {
            framed.writeVarInt(inner.size)
            framed.writeRaw(inner)
        } else if (inner.size >= this.threshold) {
            let packed = zlibCompressStored(inner)
            // 帧体 = 未压缩长度 VarInt 前缀 + 压缩后的字节，帧长要按两者之和算
            framed.writeVarInt(varIntLen(inner.size) + packed.size)
            framed.writeVarInt(inner.size)
            framed.writeRaw(packed)
            this.compressedFrames = this.compressedFrames + 1
        } else {
            // 未压缩长度写 0，随后是裸 payload
            framed.writeVarInt(inner.size + 1)
            framed.writeVarInt(0)
            framed.writeRaw(inner)
        }
        this.sock.write(framed.snapshot())
    }

    public func writeEmpty(id: Int64): Unit {
        this.writePacket(id, ByteSink(capacity: 4))
    }
}
