import AppKit
import ApplicationServices

/// 前置时序工具：activate + 等窗口 frame 就绪再执行动作，
/// 等窗口从 Dock 恢复、activate 落地后再设置 frame，避免撞上恢复动画。
enum Frontmost {

    /// activate 落地等待：轮询窗口 frame 就绪（20ms 间隔，最多 300ms），
    /// 就绪即执行 action；超时也执行（与原固定 0.2s 延迟的兜底行为一致）。
    /// frame 就绪 = position/size 可读且非零（从 Dock 恢复中的窗口拿不到有效 frame）。
    static func afterActivate(framesOf elements: [AXUIElement], _ action: @escaping () -> Void) {
        let deadline = CFAbsoluteTimeGetCurrent() + 0.3
        func poll() {
            let ready = elements.allSatisfy { element in
                guard let frame = WindowAX.frame(of: element) else { return false }
                return frame.width > 1 && frame.height > 1
            }
            if ready || CFAbsoluteTimeGetCurrent() >= deadline {
                action()
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: poll)
            }
        }
        DispatchQueue.main.async(execute: poll)
    }

    /// 取消最小化并前置（macOS 14+ 用 activate(from:)，13.x 回退旧 API）
    static func activate(_ app: NSRunningApplication) {
        if #available(macOS 14.0, *) {
            app.activate(from: NSRunningApplication.current, options: [.activateAllWindows])
        } else {
            app.activate(options: [.activateAllWindows])
        }
    }
}
