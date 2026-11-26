import AppKit
import ApplicationServices

/// 放大/缩回状态管理（⌃1~9 直达链路的落点）：
/// zoom 记住放大前 frame，restoreCurrent 缩回；锁定中的窗口同步 retarget。
/// 旧版「点击放大」链路已移除，放大/缩回只走键盘。
final class ZoomManager {
    static let shared = ZoomManager()
    private init() {}

    private struct Zoomed {
        let element: AXUIElement
        let key: String
        /// 放大前的 frame（AX 坐标）
        let preZoomFrame: CGRect
    }
    private var zoomed: Zoomed?

    /// 当前放大中的窗口 key（⌃N toggle / ⌃⌥⇧方向键定位当前格子用）
    var zoomedKey: String? { zoomed?.key }

    private func restoreZoomed() {
        guard let current = zoomed else { return }
        zoomed = nil
        WindowAX.setFrame(current.preZoomFrame, of: current.element)
        SizeLockManager.shared.retargetIfLocked(element: current.element, frame: current.preZoomFrame)
    }

    /// 前置并放大指定窗口到目标 frame（GridTiler.jumpToCell / Frontmost.bringToFront 共用）。
    /// 注册 Zoomed 状态（记住 preZoomFrame）→ 再按同键/切换格子时能缩回。
    func zoom(element: AXUIElement, to targetFrame: CGRect) {
        restoreZoomed()
        guard WindowAX.isSizeSettable(element),
              let frame = WindowAX.frame(of: element) else { return }
        // 已占满目标（如无缝整屏格子）：只注册放大状态，再按同键能缩回
        guard !frame.equalTo(targetFrame) else {
            zoomed = Zoomed(element: element, key: WindowAX.key(for: element),
                            preZoomFrame: AppState.shared.snapRecord(for: element)?.snappedFrame ?? frame)
            return
        }
        zoomed = Zoomed(element: element, key: WindowAX.key(for: element), preZoomFrame: frame)
        WindowAX.setFrame(targetFrame, of: element)
        SizeLockManager.shared.retargetIfLocked(element: element, frame: targetFrame)
    }

    func restoreCurrent() {
        restoreZoomed()
    }

    func forget(forKey key: String) {
        if zoomed?.key == key { zoomed = nil }
    }

    func cleanup(pid: pid_t) {
        if let current = zoomed, WindowAX.pid(of: current.element) == pid {
            zoomed = nil
        }
    }
}