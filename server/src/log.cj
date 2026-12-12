package server

import std.env.*

/*
 * 日志。
 *
 * 直接 println 到重定向的 stdout 会走 C 运行时的全缓冲，服务端是常驻进程，
 * 缓冲区不满 4KB 就一个字节都不会落到文件里——排查问题时看起来像「启动就没反应」。
 * 所以每条都显式 flush 一次。
 */

public func log(msg: String): Unit {
    println(msg)
    getStdOut().flush()
}
