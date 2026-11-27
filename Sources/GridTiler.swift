import AppKit
import ApplicationServices

/// 一键网格排列（⌃G）+ 全部前置（⌃`）+ 数字键直达（⌃1~9）。
/// tile 只设置窗口 frame，不 activate 任何应用，不改变当前焦点。
/// 格子序号映射（含空格子）存进 AppState.gridCells，供直达使用。
enum GridTiler {
    static let gap: CGFloat = 8      // 格间距
    static let margin: CGFloat = 8   // 画布外边距

    /// 网格规格（列 x 行）：1→1x1；2→2x1；3-4→2x2；5-6→3x2；7-9→3x3；10-12→4x3；更多→4x⌈n/4⌉
    static func gridSpec(forCount n: Int) -> (cols: Int, rows: Int) {
        switch n {
        case ...1: return (1, 1)
        case 2: return (2, 1)
        case 3...4: return (2, 2)
        case 5...6: return (3, 2)
        case 7...9: return (3, 3)
        case 10...12: return (4, 3)
        default: return (4, (n + 3) / 4)
        }
    }

    /// 格子几何（左上原点坐标，第 0 行在顶部）。纯几何函数，便于单测。
    static func cellFrames(forCount n: Int, canvas: CGRect,
                           gap: CGFloat = gap, margin: CGFloat = margin) -> [CGRect] {
        guard n > 0 else { return [] }
        let inner = CGRect(x: canvas.minX + margin, y: canvas.minY + margin,
                           width: canvas.width - 2 * margin, height: canvas.height - 2 * margin)
        let (cols, rows) = gridSpec(forCount: n)
        let cellW = ((inner.width - CGFloat(cols - 1) * gap) / CGFloat(cols)).rounded(.down)
        let cellH = ((inner.height - CGFloat(rows - 1) * gap) / CGFloat(rows)).rounded(.down)
        var frames: [CGRect] = []
        for index in 0..<(cols * rows) {
            let col = index % cols
            let row = index / cols
            frames.append(CGRect(x: inner.minX + CGFloat(col) * (cellW + gap),
                                 y: inner.minY + CGFloat(row) * (cellH + gap),
                                 width: cellW, height: cellH))
        }
        return frames
    }

    /// 排列已勾选应用的主窗口，返回实际排列的窗口数（0 = 没有可排列的窗口，提示由调用方给出）
    @discardableResult
    static func tile() -> Int {
        // selectedRunningApps 按勾选顺序 = 格子顺序
        var windows: [AXUIElement] = []
        for app in ManagedApps.shared.selectedRunningApps() {
            if let window = mainWindow(of: app) {
                windows.append(window)
            }
        }
        guard !windows.isEmpty else {
            AppState.shared.clearGrid()
            return 0
        }

        // 画布：鼠标当前所在屏幕的 visibleFrame（AX 左上原点坐标）
        let mouseNS = NSEvent.mouseLocation
        let mouseCG = CGPoint(x: mouseNS.x, y: WindowAX.primaryHeight - mouseNS.y)
        guard let screen = WindowAX.screen(atCG: mouseCG) else { return 0 }
        let canvas = WindowAX.axRect(fromNS: screen.visibleFrame)

        let frames = cellFrames(forCount: windows.count, canvas: canvas)
        var cells = frames.map { AppState.GridCell(frame: $0, element: nil) }
        for (index, window) in windows.enumerated() where frames.indices.contains(index) {
            // 若该窗口正处于直达放大状态，先清掉，避免旧 preZoomFrame 之后覆盖格子位置
            ZoomManager.shared.forget(element: window)
            WindowAX.setFrame(frames[index], of: window)
            cells[index].element = window
        }
        AppState.shared.rebuildGrid(cells: cells)
        return windows.count
    }

    // MARK: - 全部前置（⌃`）

    /// 把格子里所有窗口一起抬到最前面（被聊天等其他窗口盖住时一键拉回），不改格子布局。
    /// 放大中的先缩回格子；最小化的先恢复。返回 false = 没有格子可操作。
    /// 逐个 activate（最后一个在最前）+ 对每个窗口 AXRaise：activate 只保证该 App
    /// 自己的窗口抬升，逐个 raise 才能把多个 App 的窗口都压到其他 App 之上。
    @discardableResult
    static func bringGroupToFront() -> Bool {
        let elements = AppState.shared.gridCells.compactMap { $0.element }
        guard !elements.isEmpty else { return false }
        ZoomManager.shared.restoreCurrent()
        var seenPIDs = Set<pid_t>()
        for element in elements {
            guard let pid = WindowAX.pid(of: element), !seenPIDs.contains(pid),
                  let app = NSRunningApplication(processIdentifier: pid) else { continue }
            seenPIDs.insert(pid)
            unminimizeWindows(of: app)
            Frontmost.activate(app)
        }
        // activate/恢复动画落地后再 raise，确保恢复出来的窗口也在最前
        Frontmost.afterActivate(framesOf: elements) {
            for element in elements {
                AXUIElementPerformAction(element, kAXRaiseAction as CFString)
            }
        }
        return true
    }

    // MARK: - 数字键直达 ⌃1~9

    enum JumpOutcome {
        case jumped, shrunk, invalid
    }

    /// 直达第 n 格（1 起，tile 排列顺序）：
    /// 正是放大中的窗口 → 缩回（toggle）；
    /// 否则缩回当前放大的 → activate + 取消最小化 → 延迟一拍放大到所在屏 visibleFrame。
    @discardableResult
    static func jumpToCell(_ n: Int) -> JumpOutcome {
        guard let cell = AppState.shared.gridCell(number: n),
              let element = cell.element,
              WindowAX.position(of: element) != nil else { return .invalid }

        if ZoomManager.shared.isZoomed(element) {
            ZoomManager.shared.restoreCurrent()
            return .shrunk
        }

        ZoomManager.shared.restoreCurrent()
        if let pid = WindowAX.pid(of: element),
           let app = NSRunningApplication(processIdentifier: pid) {
            unminimizeWindows(of: app)
            Frontmost.activate(app)
        }
        // activate 落地后再设 frame，避免撞上取消最小化的恢复动画
        Frontmost.afterActivate(framesOf: [element]) {
            // 延迟期间格子可能被重建：窗口还在格子里且有效才放大
            guard AppState.shared.gridCells.contains(where: {
                $0.element.map { WindowAX.key(for: $0) == WindowAX.key(for: element) } == true
            }),
                  let frame = WindowAX.frame(of: element),
                  let screen = WindowAX.screen(atCG: CGPoint(x: frame.midX, y: frame.midY)) else { return }
            let visibleAX = WindowAX.axRect(fromNS: screen.visibleFrame)
            ZoomManager.shared.zoom(element: element, to: visibleAX, returnTo: cell.frame)
        }
        return .jumped
    }

    /// 取消该应用所有窗口的最小化
    static func unminimizeWindows(of app: NSRunningApplication) {
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        guard let value = WindowAX.copyAttribute(appElement, kAXWindowsAttribute),
              let windows = value as? [AXUIElement] else { return }
        for window in windows {
            if let minimized = WindowAX.copyAttribute(window, kAXMinimizedAttribute) as? Bool, minimized {
                AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
        }
    }

    /// 应用的主窗口：kAXWindowsAttribute 里第一个 role==window 且 position/size 可写的；
    /// 最小化的先取消最小化。
    static func mainWindow(of app: NSRunningApplication) -> AXUIElement? {
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        guard let value = WindowAX.copyAttribute(appElement, kAXWindowsAttribute),
              let windows = value as? [AXUIElement] else { return nil }
        for window in windows {
            guard WindowAX.role(of: window) == (kAXWindowRole as String),
                  WindowAX.isPositionSettable(window),
                  WindowAX.isSizeSettable(window) else { continue }
            if let minimized = WindowAX.copyAttribute(window, kAXMinimizedAttribute) as? Bool, minimized {
                AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
            return window
        }
        return nil
    }
}