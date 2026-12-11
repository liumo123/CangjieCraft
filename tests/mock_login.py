"""离线登录用的 mock 服务端。

它不是「模拟原版服务端」，只模拟**帧格式与状态切换**这一层：
握手收下、发 Set Compression、发 Login Success、等确认、发若干配置包、
发 Finish Configuration、等确认、发一个 Play 包。

意义在于：压缩开关是所有环节里最容易错、报错信息又最没用的一处。
真服务端在 Login Success 处直接断连，只给一句 "Internal server error"，
看不出是长度前缀算错还是阈值判断反了。这里能把两种情形分开跑。
"""

from __future__ import annotations

import socket
import zlib
import random

# 与 tools/mcjoin/src/main.cj 中的常量保持一致（版本锁定）
ID_LOGIN_START = 0x00
ID_LOGIN_SUCCESS = 0x02
ID_SET_COMPRESSION = 0x03
ID_LOGIN_ACK = 0x03
ID_FINISH_CONFIG = 0x03
ID_ACK_FINISH_CONFIG = 0x03
ID_PLAY_SAMPLE = 0x2B


def enc_varint(v: int) -> bytes:
    v &= 0xFFFFFFFF
    out = bytearray()
    while True:
        b = v & 0x7F
        v >>= 7
        if v == 0:
            out.append(b)
            return bytes(out)
        out.append(b | 0x80)


def enc_string(s: str) -> bytes:
    raw = s.encode("utf-8")
    return enc_varint(len(raw)) + raw


def dec_varint(data: bytes, pos: int) -> tuple[int, int]:
    value = 0
    shift = 0
    for _ in range(5):
        b = data[pos]
        pos += 1
        value |= (b & 0x7F) << shift
        if not b & 0x80:
            if value >= 0x80000000:
                value -= 0x100000000
            return value, pos
        shift += 7
    raise ValueError("varint too big")


def dec_string(data: bytes, pos: int) -> tuple[str, int]:
    n, pos = dec_varint(data, pos)
    return data[pos:pos + n].decode("utf-8", "replace"), pos + n


def recv_exact(conn: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = conn.recv(n - len(buf))
        if not chunk:
            raise ConnectionError(f"对端在 {len(buf)}/{n} 字节处关闭")
        buf += chunk
    return bytes(buf)


def recv_varint(conn: socket.socket) -> int:
    value = 0
    shift = 0
    for _ in range(5):
        b = recv_exact(conn, 1)[0]
        value |= (b & 0x7F) << shift
        if not b & 0x80:
            return value
        shift += 7
    raise ValueError("varint too big")


def recv_packet(conn: socket.socket, threshold: int | None) -> tuple[int, bytes]:
    length = recv_varint(conn)
    frame = recv_exact(conn, length)
    if threshold is None:
        payload = frame
    else:
        data_len, pos = dec_varint(frame, 0)
        if data_len == 0:
            payload = frame[pos:]
        else:
            payload = zlib.decompress(frame[pos:])
            if len(payload) != data_len:
                raise ValueError("mock 自己解压长度不符")
    pid, pos = dec_varint(payload, 0)
    return pid, payload[pos:]


def send_packet(conn: socket.socket, pid: int, body: bytes, threshold: int | None,
                corrupt_len: bool = False) -> None:
    inner = enc_varint(pid) + body
    if threshold is None:
        conn.sendall(enc_varint(len(inner)) + inner)
        return
    if len(inner) >= threshold:
        packed = zlib.compress(inner)
        claim = len(inner) + (1 if corrupt_len else 0)
        conn.sendall(enc_varint(len(enc_varint(claim)) + len(packed)) + enc_varint(claim) + packed)
    else:
        conn.sendall(enc_varint(len(enc_varint(0)) + len(inner)) + enc_varint(0) + inner)


def serve(sock: socket.socket, threshold: int, corrupt: bool, log: list[str]) -> None:
    conn, addr = sock.accept()
    with conn:
        conn.settimeout(10)

        # 1. Handshake
        pid, body = recv_packet(conn, None)
        if pid != 0x00:
            raise AssertionError(f"期望 handshake 0x00, 收到 0x{pid:02x}")
        protocol, pos = dec_varint(body, 0)
        host, pos = dec_string(body, pos)
        port = int.from_bytes(body[pos:pos + 2], "big")
        next_state, _ = dec_varint(body, pos + 2)
        if next_state != 2:
            raise AssertionError(f"nextState 应为 2（login），收到 {next_state}")
        log.append(f"MOCK handshake protocol={protocol} host={host} port={port}")

        # 2. Login Start
        pid, body = recv_packet(conn, None)
        if pid != ID_LOGIN_START:
            raise AssertionError(f"期望 login_start 0x00, 收到 0x{pid:02x}")
        name, pos = dec_string(body, 0)
        uuid = body[pos:pos + 16]
        if len(uuid) != 16:
            raise AssertionError(f"login_start 的 UUID 应为 16 字节，收到 {len(uuid)}")
        log.append(f"MOCK login_start name={name} uuid={uuid.hex()}")

        # 3. Set Compression（本包仍未压缩），此后一律按新格式
        send_packet(conn, ID_SET_COMPRESSION, enc_varint(threshold), None)
        log.append(f"MOCK set_compression threshold={threshold}")

        # 4. Login Success
        send_packet(conn, ID_LOGIN_SUCCESS, uuid + enc_string(name), threshold, corrupt)
        log.append("MOCK login_success")

        # 5. Login Acknowledged
        pid, _ = recv_packet(conn, threshold)
        if pid != ID_LOGIN_ACK:
            raise AssertionError(f"期望 login_acknowledged 0x03, 收到 0x{pid:02x}")
        log.append("MOCK ack_login")

        # 6. 若干配置包：故意做到 200 字节，小阈值下一律走压缩
        rnd = random.Random(20261211)
        for i, cid in enumerate((0x07, 0x0D, 0x0E)):
            send_packet(conn, cid, bytes(rnd.randrange(256) for _ in range(200)), threshold)
            log.append(f"MOCK config_packet 0x{cid:02x} len=200")

        # 7. Finish Configuration
        send_packet(conn, ID_FINISH_CONFIG, b"", threshold)
        log.append("MOCK finish_configuration")

        pid, _ = recv_packet(conn, threshold)
        if pid != ID_ACK_FINISH_CONFIG:
            raise AssertionError(f"期望 ack_finish_configuration 0x03, 收到 0x{pid:02x}")
        log.append("MOCK ack_config")

        # 8. 一个 Play 状态的样例包
        send_packet(conn, ID_PLAY_SAMPLE, b"\x00" * 64, threshold)
        log.append("MOCK play_packet")
        log.append("MOCK done")


if __name__ == "__main__":
    import sys

    port = int(sys.argv[1]) if len(sys.argv) > 1 else 25566
    th = int(sys.argv[2]) if len(sys.argv) > 2 else 256
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", port))
    srv.listen(1)
    print(f"mock 监听 127.0.0.1:{port} threshold={th}")
    logs: list[str] = []
    try:
        serve(srv, th, corrupt=False, log=logs)
    finally:
        srv.close()
    print("\n".join(logs))
