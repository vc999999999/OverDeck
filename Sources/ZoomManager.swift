import AppKit
import ApplicationServices

/// 放大/缩回状态管理（⌃1~9 直达链路的落点）：
/// zoom 记住缩回目标 frame（格子原位），restoreCurrent 缩回。
final class ZoomManager {
    static let shared = ZoomManager()
    private init() {}

    private struct Zoomed {
        let element: AXUIElement
        let key: String
        /// 缩回目标 frame（AX 坐标）= 格子原位
        let returnFrame: CGRect
    }
    private var zoomed: Zoomed?

    func isZoomed(_ element: AXUIElement) -> Bool {
        zoomed?.key == WindowAX.key(for: element)
    }

    /// 放大指定窗口到目标 frame，记住缩回目标（格子原位）。
    /// 已占满目标（如单格全屏）：只注册放大状态，再按同键能缩回。
    func zoom(element: AXUIElement, to targetFrame: CGRect, returnTo returnFrame: CGRect) {
        restoreCurrent()
        guard WindowAX.isSizeSettable(element),
              let frame = WindowAX.frame(of: element) else { return }
        zoomed = Zoomed(element: element, key: WindowAX.key(for: element), returnFrame: returnFrame)
        guard !frame.equalTo(targetFrame) else { return }
        WindowAX.setFrame(targetFrame, of: element)
    }

    func restoreCurrent() {
        guard let current = zoomed else { return }
        zoomed = nil
        WindowAX.setFrame(current.returnFrame, of: current.element)
    }

    func forget(element: AXUIElement) {
        if zoomed?.key == WindowAX.key(for: element) { zoomed = nil }
    }

    func cleanup(pid: pid_t) {
        if let current = zoomed, WindowAX.pid(of: current.element) == pid {
            zoomed = nil
        }
    }
}