# Cangje-MC

用**仓颉（Cangjie）**语言实现 Minecraft Java 版协议栈，目标是一个原版客户端能直连的轻量服务端，
以及在它之上的鸿蒙原生轻客户端。

> 当前阶段：**M0 地基**。协议核心编译通过，等价实现已连通真实服务器；仓颉产物的运行时仍受阻，见下方"现在能做什么"。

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
| `mcproto` 协议核心（VarInt / String / UShort / 帧 / 游标）编译 | ✅ 静态库通过 |
| `mcping` 探活 CLI 编译 | ✅ exe 4.3MB |
| VarInt 编码表 11 组用例（含负数、越界保护） | ✅ 全过 |
| Status 链路端到端（mock 服务端） | ✅ 全过 |
| 参照实现连通真实服务器 | ✅ `mc.hypixel.net` 466ms / 19086 在线 |
| **仓颉 exe 在本机运行** | ❌ 运行时初始化段错误 `rc=139` |
| ohos（鸿蒙）目标编译 | ❌ 缺 ohos SDK |
| zlib 压缩 | ❌ 标准库无 compress 包 |

阻塞项的处理路径写在 [`docs/02-工具链现状与修复.md`](docs/02-工具链现状与修复.md)。
**在没有解决运行时之前，不要开始 M1。**

---

## 快速开始

### 构建

```bash
bash scripts/build.sh
```

默认找 `E:/Cangjie`，可用 `CANGJIE_HOME` 覆盖。脚本用 `cjc` 直接编译（本机 `cjpm` 不可用）。

### 协议逻辑自检（不需要仓颉运行时）

```bash
python tests/run_m0_check.py
```

它会跑 VarInt 编码表 + 起一个 mock 服务端做 Status 端到端。**这是当前唯一能真跑的验证。**

### 手动联调

```bash
# 终端 1：起 mock 服务端
python tests/mock_server.py --port 25566

# 终端 2：连它（Python 参照实现，可直接跑）
python tools/ref/mcping_ref.py 127.0.0.1 25566

# 或连真实服务器
python tools/ref/mcping_ref.py mc.hypixel.net 25565
```

仓颉版（运行时修好后）：

```bash
tools/mcping/build/mcping.exe 127.0.0.1 25566
```

### 为什么有一个 Python 参照实现

`tools/ref/mcping_ref.py` 与 `mcproto/src/*.cj` 是逐行等价的实现。
它的作用是**差分测试**：仓颉运行时出问题时，用它证明"协议算法本身是对的"；
运行时恢复后，两边同参数输出必须一致。这类语言迁移项目，参照实现不是冗余，是安全网。

---

## 目录

```
mcproto/          协议核心（零平台依赖，PC 与鸿蒙共用）
  src/codec.cj      VarInt / String / UShort / 帧 / 游标
  src/status.cj     Server List Ping
server/           仓颉 MC 服务端                 [M2]
client/           鸿蒙轻客户端                    [M4/P2]
tools/mcping/     协议探活 CLI                    [已交付]
tools/ref/        Python 参照实现                 [已交付]
tests/            mock 服务端 + M0 自检
scripts/          build.sh
docs/             可行性分析 / 立项书 / 工具链 / 检索记录
```

---

## 路线图

| 阶段 | 目标 | 验收 |
| --- | --- | --- |
| M0 | 工具链 + 协议骨架 + Status | `mcping` 对真实服务器返回 JSON |
| M1 | 离线登录进服，解析 Join Game / Chunk | 拉真实服务器区块不崩 |
| M2 | 仓颉服务端最小闭环 | **原版客户端连上、站平地、能走动** |
| M3 | 方块交互 / 聊天 / 多玩家 | 两人同服互相可见 |
| M4 | 鸿蒙轻客户端 | 真机进服看到地形 |

---

## 注意

- 对外名称**不得含 `Minecraft` / `MC`**（商标）。`Cangje-MC` 仅为内部代号。
- 仓库不存放任何 Mojang 素材（贴图 / 音效 / 语言文件 / `client.jar`）。
- 不实现绕过 Mojang 正版校验的功能；离线模式仅用于自建服务器。
- 协议实现按 wiki.vg 文档独立编写，不复制 Cuberite（GPLv3）等实现。
