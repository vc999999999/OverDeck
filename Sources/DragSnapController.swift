import AppKit
import ApplicationServices

/// 拖拽贴靠控制器：
/// leftMouseDown 记录候选 → dragged 超 8px 确认拖动 → 分区检测 + 预览 → up 真正贴靠
final class DragSnapController {
    static let shared = DragSnapController()
    private init() {}

    private let overlay = OverlayPanel()

    private enum Phase {
        case idle
        case candidate(window: AXUIElement, downPoint: CGPoint)
        case dragging(window: AXUIElement)
    }
    private var phase: Phase = .idle
    private var currentZone: SnapZone?
    private var targetFrame: CGRect = .zero
    private var dragStartFrame: CGRect = .zero

    private let dragConfirmDistance: CGFloat = 8
    private let titleBarHeight: CGFloat = 40

    // MARK: - Tap 事件入口（回调里只做轻量判断）

    func handleMouseDown(at p: CGPoint) {
        reset()
        guard AppState.shared.dragSnapEnabled else { return }
        // AX 查询挪到 main queue 下一拍，tap 回调保持轻量
        let t = Trace.begin()
        DispatchQueue.main.async { [weak self] in
            self?.prepareCandidate(at: p)
            Trace.end("drag.prepareCandidate", t)
        }
    }

    private func prepareCandidate(at p: CGPoint) {
        guard let window = WindowAX.focusedWindow() else { return }
        if let pid = WindowAX.pid(of: window), pid == getpid() { return }
        guard WindowAX.isSizeSettable(window) else { return }
        guard let frame = WindowAX.frame(of: window) else { return }
        // 按下点是否在标题栏区域（frame 顶部 40px，AX 左上原点）
        let titleBar = CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: titleBarHeight)
        guard titleBar.contains(p) else { return }
        // 拖动前的 frame 在候选阶段就记下：originalFrame 应是拖动前位置，
        // 而非松手时窗口已被拖到的位置
        dragStartFrame = frame
        phase = .candidate(window: window, downPoint: p)
    }

    func handleMouseDragged(at p: CGPoint) {
        switch phase {
        case .idle:
            return
        case .candidate(let window, let downPoint):
            let dx = p.x - downPoint.x
            let dy = p.y - downPoint.y
            guard (dx * dx + dy * dy).squareRoot() > dragConfirmDistance else { return }
            phase = .dragging(window: window)
            updateZone(at: p, window: window)
        case .dragging(let window):
            updateZone(at: p, window: window)
        }
    }

    func handleMouseUp(at p: CGPoint) {
        defer { reset() }
        guard case .dragging(let window) = phase,
              let zone = currentZone else { return }
        // 松手才真正移动/缩放。originalFrame 取拖动前（按下时）的 frame，⌃⌥R 才能回到拖动前位置
        let target = zone.frame(in: targetFrame)
        WindowAX.setFrame(target, of: window)
        AppState.shared.noteSnap(element: window,
                                 currentFrame: AppState.shared.snapRecord(for: window)?.originalFrame ?? dragStartFrame,
                                 snappedFrame: target)
        SizeLockManager.shared.retargetIfLocked(element: window, frame: target)
    }

    private func updateZone(at p: CGPoint, window: AXUIElement) {
        // 以光标所在屏幕为准，用 visibleFrame（避开菜单栏和 Dock）
        guard let screen = WindowAX.screen(atCG: p) else {
            clearZone()
            return
        }
        let screenAX = WindowAX.axRect(fromNS: screen.frame)
        let visibleAX = WindowAX.axRect(fromNS: screen.visibleFrame)
        if let zone = SnapZone.detect(at: p, screenFrame: screenAX, visibleFrame: visibleAX) {
            // dragged 每秒几十上百次：同分区 + 同画布直接跳过，不重复换算/触发 overlay 动画
            if zone == currentZone, visibleAX.equalTo(targetFrame) { return }
            currentZone = zone
            targetFrame = visibleAX
            overlay.show(axFrame: zone.frame(in: visibleAX))
        } else {
            clearZone()
        }
    }

    private func clearZone() {
        guard currentZone != nil else { return }
        currentZone = nil
        overlay.hide()
    }

    private func reset() {
        phase = .idle
        currentZone = nil
        overlay.hide()
    }

    func cancel() {
        reset()
    }
}