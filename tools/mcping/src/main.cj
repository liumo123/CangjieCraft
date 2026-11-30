package mcping

import mcproto.*

/*
 * mcping —— 仓颉版 Minecraft Java 版服务器探活工具。
 *
 * 用途有两个：
 *   1. M0 验收：证明仓颉写的协议栈能和原版/第三方 Java 服务端完成握手；
 *   2. 长期：当作协议调试器，改协议层时先用它确认没把帧格式改坏。
 *
 * 用法：
 *   mcping <host> [port] [--protocol N]
 */

let USAGE = "用法: mcping <host> [port] [--protocol N]\n  例: mcping mc.hypixel.net 25565 --protocol 0"

main(args: Array<String>): Int64 {
    var host = ""
    var port: Int64 = 25565
    var proto: Int64 = 0
    var i = 0
    while (i < args.size) {
        let a = args[i]
        if (a == "--protocol" || a == "-P") {
            i = i + 1
            if (i >= args.size) {
                eprintln("--protocol 需要一个数字参数")
                return 2
            }
            proto = parseIntArg(args[i])
            if (proto == -99999) {
                eprintln("--protocol 参数不是合法整数: ${args[i]}")
                return 2
            }
        } else if (a.startsWith("-")) {
            eprintln("未知参数: ${a}")
            eprintln(USAGE)
            return 2
        } else if (host == "") {
            host = a
        } else {
            port = parseIntArg(a)
            if (port == -99999) {
                eprintln("端口不是合法整数: ${a}")
                return 2
            }
        }
        i = i + 1
    }

    if (host == "") {
        eprintln(USAGE)
        return 2
    }

    println("-> ${host}:${port} (protocol=${proto})")
    try {
        let r = serverListPing(host, port: port, protocolVersion: proto)
        println("<- ${r.latencyMs} ms")
        println(r.json)
        return 0
    } catch (e: ProtocolError) {
        eprintln("[协议错误] ${e.message}")
        return 1
    } catch (e: Exception) {
        eprintln("[连接失败] ${e.message}")
        return 1
    }
}

/** 手写解析，避免依赖 Int64.parse 的具体签名。非法输入返回哨兵值。 */
func parseIntArg(s: String): Int64 {
    if (s.size == 0) {
        return -99999
    }
    var v: Int64 = 0
    let chars = s.toArray()
    for (c in chars) {
        let d = Int64(c) - 48
        if (d < 0 || d > 9) {
            return -99999
        }
        v = v * 10 + d
        if (v > 1000000) {
            return -99999
        }
    }
    return v
}
