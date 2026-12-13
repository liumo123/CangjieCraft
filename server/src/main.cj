package server

import std.net.*
import std.convert.*

/*
 * CangjieCraft 服务端入口。
 *
 * M2 的目标是「原版客户端能连上、站平地、能走动」，所以这里只做一件事：
 * 监听端口，每条连接交给一个 Session，出错不影响别人。
 *
 * 默认端口用 25566 而不是 25565，是为了能和本机的 Paper 开发服同时开着，
 * 方便对着真实服务端抓包比对。
 */

func parsePort(s: String): Int64 {
    let v = Int64.parse(s)
    return v
}

func usage(): Unit {
    log("用法: server [--port 25566] [--motd 文本] [--view 4] [--gamemode survival|creative] [--item-life 秒]")
}

main(args: Array<String>): Int64 {
    var port: Int64 = 25566
    var motd = "CangjieCraft dev server"
    var view: Int64 = 4
    var gamemode: Int64 = 0
    var itemLifeMs: Int64 = 300000
    var i = 0
    while (i < args.size) {
        if (args[i] == "--port" && i + 1 < args.size) {
            port = parsePort(args[i + 1])
            i = i + 1
        } else if (args[i] == "--motd" && i + 1 < args.size) {
            motd = args[i + 1]
            i = i + 1
        } else if (args[i] == "--view" && i + 1 < args.size) {
            view = parsePort(args[i + 1])
            i = i + 1
        } else if (args[i] == "--gamemode" && i + 1 < args.size) {
            if (args[i + 1] == "creative") {
                gamemode = 1
            } else {
                gamemode = 0
            }
            i = i + 1
        } else if (args[i] == "--item-life" && i + 1 < args.size) {
            itemLifeMs = parsePort(args[i + 1]) * 1000
            i = i + 1
        } else if (args[i] == "--help" || args[i] == "-h") {
            usage()
            return 0
        }
        i = i + 1
    }

    let world = FlatWorld()
    let cfg = ServerConfig(motd: motd, viewDistance: view, simulationDistance: view,
                           gamemode: gamemode, itemLifeMs: itemLifeMs)
    let srv = TcpServerSocket(bindAt: UInt16(port))
    srv.bind()
    log("CangjieCraft 服务端已启动，监听 0.0.0.0:${port}")
    log("  版本 1.21.1 / 协议 767，离线模式，压缩阈值 ${cfg.compressionThreshold}，模式 ${if (gamemode == 1) { "创造" } else { "生存" }}")
    log("  世界：平坦，地表 y=${world.groundY}，出生 (${world.spawnX()}, ${world.standY}, ${world.spawnZ()})")
    log("  掉落物寿命 ${itemLifeMs} 毫秒")

    var connSeq: Int64 = 0
    while (true) {
        let client = srv.accept()
        connSeq = connSeq + 1
        let peer = "C${connSeq}"
        spawn {
            let s = Session(client, peer, world, cfg)
            s.run()
            s.close()
        }
    }
    return 0
}
