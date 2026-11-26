import Foundation
import os

/// 轻量性能打点：默认完全关闭（一次静态 bool 读取），零日志开销。
/// 开启方式：环境变量 OVERDECK_TRACE=1 启动 App。
/// 用法：let t = Trace.begin(); ...; Trace.end("click.process", t)
enum Trace {
    static let enabled: Bool = ProcessInfo.processInfo.environment["OVERDECK_TRACE"] == "1"
    private static let log = OSLog(subsystem: "com.local.overdeck", category: "perf")

    @inline(__always)
    static func begin() -> CFAbsoluteTime {
        enabled ? CFAbsoluteTimeGetCurrent() : 0
    }

    @inline(__always)
    static func end(_ label: StaticString, _ start: CFAbsoluteTime) {
        guard enabled else { return }
        let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000
        os_log("%{public}s %.2fms", log: log, type: .info, "\(label)", ms)
    }
}