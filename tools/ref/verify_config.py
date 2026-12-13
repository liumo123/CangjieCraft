"""
独立校验：用 Python 标准库 zlib 严格解服务端发的每一个帧。

mcjoin 是仓颉写的，读端和写端共享同一套假设，写错也读得下去。
这里有三个独立的地方：Python 的 socket、Python 的 zlib、手写的 varint。
只要哪一步错位，帧边界就对不上，会立刻暴露在具体包号上。
"""

import socket
import struct
import sys
import zlib


class Cur:
    def __init__(self, data):
        self.d = data
        self.i = 0

    def varint(self):
        v = 0
        s = 0
        while True:
            b = self.d[self.i]
            self.i += 1
            v |= (b & 0x7F) << s
            if not b & 0x80:
                if v >= 0x80000000:
                    v -= 0x100000000
                return v
            s += 7

    def string(self):
        n = self.varint()
        s = self.d[self.i:self.i + n].decode("utf-8", "replace")
        self.i += n
        return s

    def rest(self):
        return self.d[self.i:]


def write_varint(v):
    v &= 0xFFFFFFFF
    out = bytearray()
    while True:
        b = v & 0x7F
        v >>= 7
        if v:
            out.append(b | 0x80)
        else:
            out.append(b)
            return bytes(out)


def write_string(s):
    raw = s.encode("utf-8")
    return write_varint(len(raw)) + raw


def client_information(threshold):
    """配置阶段要报的客户端信息。

    八个字段：locale、视距、聊天模式、聊天颜色、皮肤部件、主手、
    文本过滤、允许服务器列表。之前随手写的字节数与字段对不上，
    自己的服务端不解析所以没事，Paper 会直接 DecoderException 断开。
    """
    return (write_string("zh_cn")
            + bytes([8])                      # 视距
            + write_varint(0)                 # 聊天模式：全部
            + bytes([1])                      # 聊天颜色
            + bytes([0x7F])                   # 显示的皮肤部件
            + write_varint(1)                 # 主手：右手
            + bytes([0])                      # 文本过滤：关
            + bytes([1]))                     # 允许出现在服务器列表


def frame(packet_id, body, threshold, zlevel=6):
    """按当前压缩阈值把一个包封成帧。"""
    inner = write_varint(packet_id) + body
    if threshold < 0:
        return write_varint(len(inner)) + inner
    if len(inner) >= threshold:
        packed = zlib.compress(inner, zlevel)
        payload = write_varint(len(inner)) + packed
    else:
        payload = write_varint(0) + inner
    return write_varint(len(payload)) + payload


class Reader:
    def __init__(self, sock):
        self.sock = sock
        self.buf = b""
        self.threshold = -1

    def _fill(self, n):
        while len(self.buf) < n:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise EOFError("连接被关闭")
            self.buf += chunk

    def _take(self, n):
        self._fill(n)
        out = self.buf[:n]
        self.buf = self.buf[n:]
        return out

    def read_varint_stream(self):
        v = 0
        s = 0
        while True:
            b = self._take(1)[0]
            v |= (b & 0x7F) << s
            if not b & 0x80:
                if v >= 0x80000000:
                    v -= 0x100000000
                return v
            s += 7

    def packet(self):
        length = self.read_varint_stream()
        raw = self._take(length)
        if self.threshold < 0:
            inner = raw
        else:
            c = Cur(raw)
            alen = c.varint()
            if alen == 0:
                inner = raw[c.i:]
            else:
                inner = zlib.decompress(raw[c.i:])
                if len(inner) != alen:
                    raise ValueError(f"声明长度 {alen}，实际解出 {len(inner)}")
        c = Cur(inner)
        pid = c.varint()
        return pid, c.rest(), len(raw), length


def main():
    host = sys.argv[1] if len(sys.argv) > 1 else "127.0.0.1"
    port = int(sys.argv[2]) if len(sys.argv) > 2 else 25566
    name = sys.argv[3] if len(sys.argv) > 3 else "PyStrict"

    s = socket.create_connection((host, port), timeout=15)
    r = Reader(s)

    # 握手
    body = write_varint(767) + write_string(host) + struct.pack(">H", port) + write_varint(2)
    s.sendall(frame(0x00, body, -1))

    # Login Start：name + 16 字节 UUID
    s.sendall(frame(0x00, write_string(name) + bytes(16), -1))

    step = "login"
    while True:
        pid, body, raw_len, frame_len = r.packet()
        print(f"[{step}] id=0x{pid:02x} frame={frame_len} body={len(body)}")

        if step == "login":
            if pid == 0x03:  # Set Compression
                c = Cur(body)
                r.threshold = c.varint()
                print(f"    压缩阈值 = {r.threshold}")
            elif pid == 0x02:  # Login Success
                c = Cur(body)
                uid = c.d[c.i:c.i + 16].hex()
                c.i += 16
                got = c.string()
                props = c.varint()
                strict = body[c.i] if c.i < len(body) else None
                print(f"    uuid={uid} name={got} props={props} strict={strict}")
                s.sendall(frame(0x03, b"", r.threshold))
                step = "config"
                print("    -> 发送 Login Acknowledged，进入配置")
            elif pid == 0x00:
                raise SystemExit(f"登录被拒: {body!r}")

        elif step == "config":
            if pid == 0x01:  # custom_payload (brand)
                c = Cur(body)
                ch = c.string()
                print(f"    brand channel={ch} data={c.rest()!r}")
            elif pid == 0x07:  # registry_data
                c = Cur(body)
                reg = c.string()
                n = c.varint()
                print(f"    registry={reg} entries={n}")
            elif pid == 0x0c:
                print(f"    feature_flags {len(body)}B")
            elif pid == 0x0d:
                c = Cur(body)
                n = c.varint()
                print(f"    tags groups={n} {len(body)}B")
            elif pid == 0x0e:
                c = Cur(body)
                n = c.varint()
                print(f"    select_known_packs n={n}")
                # 客户端回报自己的信息。三件：设置、brand（0x02）、认识的包（空）。
                # brand 这一步不能省：真客户端会发，服务端如果把它认成 disconnect，
                # 客户端的表现是「unknown packet id 43」。
                s.sendall(frame(0x00, client_information(r.threshold), r.threshold))
                print("    -> 发送 Client Information")
                s.sendall(frame(0x02, write_string("minecraft:brand") + write_string("vanilla"), r.threshold))
                print("    -> 发送 Client brand")
                s.sendall(frame(0x07, write_varint(0), r.threshold))
                print("    -> 发送 Select Known Packs")
            elif pid == 0x03:  # finish_configuration
                print("    -> Finish Configuration，发 ack 进 Play")
                s.sendall(frame(0x03, b"", r.threshold))
                step = "play"
            elif pid == 0x02:
                raise SystemExit(f"配置阶段被断开: {body!r}")

        else:
            if pid == 0x2b:
                print("    收到 Join Game")
            if pid == 0x27:
                print("    收到区块")
            if len(body) == 0 and pid == 0x03:
                pass

        if step == "play" and r.buf:
            continue


if __name__ == "__main__":
    main()
