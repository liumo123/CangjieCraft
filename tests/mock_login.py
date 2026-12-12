"""离线登录用的 mock 服务端。

它不是「模拟原版服务端」，只模拟**帧格式与状态切换**这一层：
握手收下、发 Set Compression、发 Login Success、等确认、收客户端设置、
发配置包、收 known_packs、发 Finish Configuration、等确认、
发 Join Game 与 Chunk Data。

意义在于：压缩开关是所有环节里最容易错、报错信息又最没用的一处。
真服务端在 Login Success 处直接断连，只给一句 "Internal server error"，
看不出是长度前缀算错还是阈值判断反了。这里能把两种情形分开跑。

另一个好处是离线：Java 服务端起一次要几十秒、49MB 内存镜像，不适合放进常规回归。
这里用纯 Python 造包，Play 阶段的字段表照样能被覆盖。
"""

from __future__ import annotations

import socket
import struct
import sys
import zlib
import random
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "tools" / "ref"))
import chunk_ref as cr  # noqa: E402

# 与 tools/mcjoin/src/main.cj 中的常量保持一致（版本锁定）
ID_LOGIN_START = 0x00
ID_LOGIN_SUCCESS = 0x02
ID_SET_COMPRESSION = 0x03
ID_LOGIN_ACK = 0x03
ID_FINISH_CONFIG = 0x03
ID_ACK_FINISH_CONFIG = 0x03
ID_CONFIG_SETTINGS = 0x00
ID_CONFIG_REGISTRY = 0x07
ID_CONFIG_TAGS = 0x0D
ID_CONFIG_KNOWN_PACKS = 0x0E
ID_CONFIG_PLUGIN_MSG = 0x01
ID_CONFIG_FEATURE_FLAGS = 0x0C
ID_SELECT_KNOWN_PACKS = 0x07
ID_PLAY_LOGIN = 0x2B
ID_PLAY_MAP_CHUNK = 0x27
ID_PLAY_UPDATE_LIGHT = 0x2A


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


def build_join_game(entity_id: int = 1) -> bytes:
    """1.21.1 的 Join Game。字段顺序照 minecraft-data 的 packet_login。"""
    out = bytearray()
    out += struct.pack(">i", entity_id)     # entity id
    out += b"\x00"                           # is hardcore
    out += enc_varint(1) + enc_string("minecraft:overworld")  # world names
    out += enc_varint(8)                     # max players
    out += enc_varint(4)                     # view distance
    out += enc_varint(4)                     # simulation distance
    out += b"\x00"                           # reduced debug info
    out += b"\x01"                           # enable respawn screen
    out += b"\x00"                           # do limited crafting
    # SpawnInfo
    out += enc_varint(0)                     # dimension type
    out += enc_string("minecraft:overworld")  # dimension name
    out += struct.pack(">q", 0x5EED_1234)    # hashed seed
    out += b"\x00"                           # gamemode
    out += b"\xff"                           # previous gamemode = -1
    out += b"\x00"                           # is debug
    out += b"\x00"                           # is flat
    out += b"\x00"                           # has death location
    out += enc_varint(0)                     # portal cooldown
    out += b"\x00"                           # enforces secure chat
    return bytes(out)


def build_chunk_data(cx: int = 0, cz: int = 0, sections: int = 24) -> bytes:
    """24 个 section：最底下一段实心石头，其余空气。够验解析，不必像真地形。"""
    air = cr.build_container(0, [0] * cr.BLOCK_COUNT, [0], cr.BLOCK_COUNT)
    plains = cr.build_container(0, [0] * cr.BIOME_COUNT, [0], cr.BIOME_COUNT)
    empty = cr.build_section(0, air, plains)
    stone = cr.build_container(4, [1] * cr.BLOCK_COUNT, [0, 1], cr.BLOCK_COUNT)
    filled = cr.build_section(cr.BLOCK_COUNT, stone, plains)
    data = filled + empty * (sections - 1)

    out = bytearray()
    out += struct.pack(">ii", cx, cz)
    out += b"\x0a\x00"                      # heightmaps：空 compound
    out += enc_varint(len(data)) + data
    out += enc_varint(0)                     # block entities
    out += enc_varint(0) + enc_varint(0)     # sky / block light masks
    out += enc_varint(0) + enc_varint(0)     # empty sky / block light masks
    out += enc_varint(0) + enc_varint(0)     # sky light / block light arrays
    return bytes(out)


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

        # 6. 客户端进 configuration 后先报自己的设置（原版行为）
        pid, body = recv_packet(conn, threshold)
        if pid != ID_CONFIG_SETTINGS:
            raise AssertionError(f"期望 client_settings 0x00, 收到 0x{pid:02x}")
        locale, pos = dec_string(body, 0)
        log.append(f"MOCK client_settings locale={locale} len={len(body)}")

        # 7. 配置阶段的几类包：brand、feature flags、known packs
        send_packet(conn, ID_CONFIG_PLUGIN_MSG, enc_string("minecraft:brand") + enc_string("vanilla"), threshold)
        log.append("MOCK config_plugin_msg")
        send_packet(conn, ID_CONFIG_FEATURE_FLAGS, enc_varint(1) + enc_string("minecraft:vanilla"), threshold)
        log.append("MOCK config_feature_flags")
        # select_known_packs：一个 core pack，客户端回空列表也合法
        send_packet(conn, ID_CONFIG_KNOWN_PACKS,
                    enc_varint(1) + enc_string("minecraft") + enc_string("core") + enc_string("1.21.1"),
                    threshold)
        log.append("MOCK config_select_known_packs")

        pid, body = recv_packet(conn, threshold)
        if pid != ID_SELECT_KNOWN_PACKS:
            raise AssertionError(f"期望 select_known_packs 0x07, 收到 0x{pid:02x}")
        count, _ = dec_varint(body, 0)
        log.append(f"MOCK client_known_packs count={count}")

        # 8. registry / tags：故意做到 200 字节，小阈值下一律走压缩
        rnd = random.Random(20261211)
        send_packet(conn, ID_CONFIG_REGISTRY, bytes(rnd.randrange(256) for _ in range(200)), threshold)
        log.append("MOCK config_registry len=200")
        send_packet(conn, ID_CONFIG_TAGS, bytes(rnd.randrange(256) for _ in range(200)), threshold)
        log.append("MOCK config_tags len=200")

        # 9. Finish Configuration
        send_packet(conn, ID_FINISH_CONFIG, b"", threshold)
        log.append("MOCK finish_configuration")

        pid, _ = recv_packet(conn, threshold)
        if pid != ID_ACK_FINISH_CONFIG:
            raise AssertionError(f"期望 ack_finish_configuration 0x03, 收到 0x{pid:02x}")
        log.append("MOCK ack_config")

        # 10. Play：Join Game + Chunk Data
        send_packet(conn, ID_PLAY_LOGIN, build_join_game(), threshold)
        log.append("MOCK play_join_game")
        send_packet(conn, ID_PLAY_MAP_CHUNK, build_chunk_data(0, 0), threshold)
        log.append("MOCK play_chunk_data")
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
