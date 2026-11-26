import AppKit
import ApplicationServices

/// 辅助功能权限：启动引导 + 未授权时 2 秒轮询 + 打开系统设置面板。
/// 授权后停表（进程运行期间被撤销授权时 tap 会被系统禁用，AppDelegate 已有兜底；
/// 重新授权走重启 App，不再永久轮询）。
final class Permissions {
    static let shared = Permissions()
    private init() {}

    private(set) var isTrusted = false
    /// 权限状态变化回调（主线程）
    var onChange: ((Bool) -> Void)?
    private var timer: Timer?

    func start(prompt: Bool) {
        check(prompt: prompt)
        guard !isTrusted else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.check(prompt: false)
        }
    }

    private func check(prompt: Bool) {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        if trusted != isTrusted {
            isTrusted = trusted
            if trusted {
                timer?.invalidate()
                timer = nil
            }
            onChange?(trusted)
        }
    }

    /// 打开 系统设置 → 隐私与安全性 → 辅助功能
    func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}