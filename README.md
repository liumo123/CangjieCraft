# CangjieCraft

用**仓颉（Cangjie）**语言实现 Minecraft Java 版协议栈，目标是一个原版客户端能直连的轻量服务端，
以及在它之上的鸿蒙原生轻客户端。

> **非官方项目。** 与 Mojang Studios / Microsoft 无关，未获其授权或认可。
> 仓库不含任何官方贴图、音效、语言文件或 `client.jar`，仅按公开协议文档独立实现协议。

> 当前阶段：**M1 已完成**。仓颉产物能连上真实 Paper 服务端，走完登录 → 配置 → Play，
> 解析出 Join Game 与一个完整区块（24 段、逐字节对齐）。
> 未解的是**鸿蒙（ohos）目标编译**——当前装的是纯 Windows 版 SDK。

---

## 这不是什么

**不是"用仓颉重写一个 Minecraft 客户端"。** 客户端要背上 3D 渲染、素材版权、协议版本矩阵三座山，
单人做不完，也讲不出技术结论。

Rust 生态里同类项目（Pumpkin、Valence、Feather）**全部是服务端**——这不是巧合：
服务端砍掉渲染、砍掉素材，只要协议对，Java 客户端就能连，**互通是免费的**。

完整论证见 [`docs/00-可行性分析.md`](docs/00-可行性分析.md)，范围与里程碑见 [`docs/01-立项书.md`](docs/01-立项书.md)。

---

## 现在能做什么

| 能力 | 状态 |
| --- | --- |
| `mcproto` 协议核心（VarInt / String / UShort / 帧 / 游标） | ✅ 编译通过，11 组编码表用例全过 |
| `mcping` 探活 CLI | ✅ 仓颉产物**真实运行**，连真实服务器返回 JSON |
| `mcproto` inflate（自研 zlib 解压） | ✅ 13 组差分用例全过（stored / 固定 / 动态 Huffman / 高熵 / adler32 校验） |
| `mcproto` NBT 读写 | ✅ 往返逐字节一致（12 种 tag / 极值 / 50 层嵌套 / 畸形数据拦截） |
| 仓颉 exe 在本机运行 | ✅ 升级 1.2.1 后修复（此前 1.0.5 启动即 `rc=139`） |
| `cjpm` 包管理 / 构建 | ✅ 1.2.1 已可用，`cjpm build` 通过 |
| cjpm 工程（含路径依赖） | ✅ `mcproto` 与六个工具工程（含路径依赖）均可 `cjpm build` |
| **ohos（鸿蒙）目标编译** | ❌ 装的是纯 Windows 包，缺 `modules\linux_ohos_aarch64_cjnative` |
| `mcproto` 调色板容器 / 区块 section | ✅ 6 组解包差分 + 9 组畸形数据拦截全过（single / bits4 / bits5 / bits8 / direct15 / 生物群系） |
| 连接层（帧切分 / 压缩开关） | ✅ 阈值 256 与 4 两种情形都跑通，谎报长度被拒 |
| deflate（stored 块，合规输出） | ✅ Python zlib 能解开，含 65535 分块边界 |
| 登录状态机（login → configuration → play） | ✅ 到 Play 状态，见 `tools/mcjoin` |
| 离线 UUID（UUIDv3 / MD5，自研摘要） | ✅ 与 hashlib 逐字节一致（RFC 向量 / 补位边界 / 中文昵称） |
| `Join Game` 解析 | ✅ **对真实 Paper 服务端**，字段表精确消费完（rest=0） |
| `Chunk Data` 解析 | ✅ **对真实 Paper 服务端**，24 段、非空 9 段、heightmaps 与光照掩码都读通 |
| 正版模式（RSA + AES 加密握手） | ⬜ 未做（因此连不上大部分公网服） |

剩余阻塞与修复路径见 [`docs/02-工具链现状与修复.md`](docs/02-工具链现状与修复.md)。

---

## 快速开始

### 构建

```bash
bash scripts/build.sh
```

默认找 `E:/Cangjie`，可用 `CANGJIE_HOME` 覆盖。脚本用 `cjc` 直接编译；
也可以用 `cd mcproto && cjpm build`（1.2.1 起 `cjpm` 可用）。

### 八套测试

```bash
python tests/run_m0_check.py        # 协议逻辑（纯 Python 等价实现，不依赖仓颉）
python tests/run_cangjie_e2e.py     # 仓颉产物端到端（跑真的 mcping.exe）；加 --real 连真实服务器
python tests/run_zlib_check.py      # inflate 差分（Python 压缩 → 仓颉解压 → 逐字节比对）
python tests/run_nbt_check.py       # NBT 差分（Python 编码 → 仓颉解析并重写 → 逐字节比对）
python tests/run_chunk_check.py     # 区块容器差分（Python 造 fixture → 仓颉解包 → 哈希比对）
python tests/run_login_check.py     # 登录链路（mock 服务端 + mcjoin，含压缩与谎报长度）
python tests/run_md5_check.py       # MD5 与离线 UUID（Python hashlib 出答案，逐字节比对）
python tests/run_paper_live.py      # 对真实 Paper 服务端跑完整链路（服务端没起时自动跳过）
```

`run_cangjie_e2e.py` 是 M0 的验收依据：它跑的是**仓颉编译出来的二进制**，
不是 Python 模拟；`--real` 会连 `mc.hypixel.net` 并与参照实现做字段级差分。

### 手动联调

```bash
# 终端 1：起 mock 服务端
python tests/mock_server.py --port 25566

# 终端 2：仓颉版探活
tools/mcping/build/mcping.exe 127.0.0.1 25566

# 或连真实服务器
tools/mcping/build/mcping.exe mc.hypixel.net 25565

# 登录链路（对着 mock 走完 login → configuration → play，含 Join Game 与区块）
python tests/mock_login.py 25566 256
tools/mcjoin/build/mcjoin.exe 127.0.0.1 25566 Bot --protocol 767

# 对着真实 Paper 服务端（先按 docs/04-本地服务端.md 起服务端）
tools/mcjoin/build/mcjoin.exe 127.0.0.1 25565 CjBot --protocol 767 --capture runtime/capture
```

### 为什么有一个 Python 参照实现

`tools/ref/mcping_ref.py` 与 `mcproto/src/*.cj` 是逐行等价的实现。
它的作用是**差分测试**：一边出错时，另一边能立刻判定"是协议理解错了还是实现写错了"。
这类语言迁移项目，参照实现不是冗余，是安全网。

---

## 目录

```
mcproto/          协议核心（零平台依赖，PC 与鸿蒙共用）
  src/codec.cj      VarInt / String / UShort / 帧 / 游标
  src/status.cj     Server List Ping
  src/zlib.cj       inflate（RFC 1950/1951，自研，无外部依赖）
  src/nbt.cj        NBT 读写（网络格式与传统格式）
  src/chunk.cj      调色板容器读取 / 区块 section 解析（non-spanning 位打包）
  src/chunk_write.cj 调色板容器写入 / section 与高度图编码
  src/conn.cj       连接层：缓冲读取 / 帧切分 / 压缩开关 / 读超时
  src/zlib.cj       inflate（解压）+ 合规的 stored deflate（发压包）
  src/digest.cj     MD5 / 离线 UUID（UUIDv3）
server/           仓颉 MC 服务端（M2）            [进行中]
  src/main.cj       监听与连接分发
  src/session.cj    状态机：握手 / 登录 / 配置 / 游玩
  src/config_data.cj 要发的包（抓包回放，生成文件）
  src/world.cj      平坦地形区块 + 光照
  src/packets.cj    1.21.1 包 ID 表
client/           鸿蒙轻客户端                    [M4/P2]
tools/mcping/     协议探活 CLI                    [已交付]
tools/zlibcheck/  inflate 验证器                  [已交付]
tools/nbtcheck/   NBT 往返验证器                  [已交付]
tools/chunkcheck/ 区块容器验证器                  [已交付]
tools/mcjoin/     登录流程探针（到 Play + 区块）    [已交付]
tools/hashcheck/  摘要与离线 UUID 验证器          [已交付]
tools/regdump/    注册表数据解码器                [已交付]
tools/genconfig/  抓包 → 仓颉源码的生成器          [已交付]
tools/ref/        Python 参照实现                 [已交付]
tests/            mock 服务端 + 九套测试
scripts/          build.sh
docs/             可行性分析 / 立项书 / 工具链 / 检索记录 / 本地服务端
```

---

## 路线图

| 阶段 | 目标 | 验收 | 状态 |
| --- | --- | --- | --- |
| M0 | 工具链 + 协议骨架 + Status | `mcping` 对真实服务器返回 JSON | ✅ 完成 |
| M1 | zlib / NBT / Paletted Container / 离线登录 | 拉真实服务器区块不崩 | ✅ 完成（2026-12-12） |
| M2 | 仓颉服务端最小闭环 | **原版客户端连上、站平地、能走动** | 🚧 进行中 |
| M3 | 方块交互 / 聊天 / 多玩家 | 两人同服互相可见 | ⬜ |
| M4 | 鸿蒙轻客户端 | 真机进服看到地形 | ⬜ |

---

## M2 当前状态

服务端在 `server/`，构建后直接跑：

```bash
bash scripts/build.sh
./server/build/server.exe --port 25566   # 默认 25566，让开本机的 Paper 开发服
```

已经能做的事：

- 服务器列表：MOTD、协议号、延迟（Pong）
- 离线登录 + 压缩（阈值 256）
- Configuration：11 张注册表 + Feature Flags + Update Tags，全量照 Paper 回放
- Play：Join Game、玩家列表、9×9 区块（平坦地形，石头 4 层 + 草 1 层）、
  天空光给满、初始位置、Game Event 关卡加载完成、5 秒一次心跳
- 挖方块：回挖掘确认、方块真的消失、掉出物品实体（石头掉圆石，草方块掉泥土）、
  走过去能捡进背包（同类堆到 64）、重登后挖过的地方还是空的
- 放方块：右键某一面往上放，服务端承认并扣掉手里那一格，重登后还在；
  会和玩家碰撞箱重叠的放置直接拒绝
- 掉落：物品有重力会落地、同类堆会「飞过去」合并、捡起来堆到 64、
  按 Q 丢出去会变成实体并落在身前、地上 5 分钟后消失
- 生存规则：石类方块必须用镐才掉东西、四格以上落地扣血
- 死亡与重生：血掉到 0 弹死亡画面并倒出背包，点重生回到出生点、满血、世界重新铺一遍

自测不用开游戏：

```bash
python tests/run_server_check.py        # 起服务端 + mcjoin 探针跑一遍完整链路
python tests/run_dig_check.py           # 挖 → 掉落 → 拾取 → 重登仍在
python tests/run_place_check.py         # 挖 → 捡 → 右键放回去 → 重登仍在
python tests/run_actions_check.py       # 工具规则 / 放置碰撞 / Q 丢弃 / 摔落伤害 / 合堆
python tests/run_death_check.py         # 摔死 → 死亡画面 → 背包落地 → 重生
python tests/run_items_check.py         # 掉落物重力 / 落地 / 合堆动画 / 寿命 / 虚空节流
```

还没做：

- 正版登录的 RSA/AES 握手，所以公网上的服务器连不进来
- 物品与方块的碰撞、挖掘速度校验、多玩家同步、聊天（M3）
- 方块光、地形起伏、实体
- **真客户端渲染验证**：仓库里没有客户端，这一步只能人开游戏看

---

## 注意

- 项目名 `CangjieCraft` 不含 `Minecraft` / `MC` 商标主体词；仍为非官方项目，见顶部声明。
- 仓库不存放任何 Mojang 素材（贴图 / 音效 / 语言文件 / `client.jar`）。
- 不实现绕过 Mojang 正版校验的功能；离线模式仅用于自建服务器。
- 协议实现按 wiki.vg 文档独立编写，不复制 Cuberite（GPLv3）等实现。
