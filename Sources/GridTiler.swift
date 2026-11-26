import AppKit
import ApplicationServices

/// 一键网格排列（⌃⌥G）+ 还原全部（⌃⌥⇧R）+ 数字键直达（⌃1~9）+ 相邻交换（⌃⌥⇧方向键）。
/// tile 只设置窗口 frame，不 activate 任何应用，不改变当前焦点。
/// 排列过的窗口注册进 AppState 贴靠记录 → ⌃1~9 直达放大/缩回链路自动生效；
/// 格子序号映射（含空格子）存进 AppState.gridCells，供直达/交换使用。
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
    /// 均匀网格：cols x rows 含空格；无缝整体：gap/margin 强制 0 纯切分。
    static func cellFrames(forCount n: Int, canvas: CGRect,
                           preset: AppState.LayoutPreset,
                           gap: CGFloat = gap, margin: CGFloat = margin) -> [CGRect] {
        guard n > 0 else { return [] }
        // 无缝整体：gap/margin 强制 0，纯切分画布；相邻格子共用同一条边坐标 → 像素级贴合
        if preset.isSeamless {
            let (cols, rows) = gridSpec(forCount: n)
            func xEdge(_ i: Int) -> CGFloat {
                (canvas.minX + (canvas.width * CGFloat(i) / CGFloat(cols)).rounded()).rounded()
            }
            func yEdge(_ j: Int) -> CGFloat {
                (canvas.minY + (canvas.height * CGFloat(j) / CGFloat(rows)).rounded()).rounded()
            }
            var frames: [CGRect] = []
            for index in 0..<(cols * rows) {
                let col = index % cols
                let row = index / cols
                frames.append(CGRect(x: xEdge(col), y: yEdge(row),
                                     width: xEdge(col + 1) - xEdge(col),
                                     height: yEdge(row + 1) - yEdge(row)))
            }
            return frames
        }
        let inner = CGRect(x: canvas.minX + margin, y: canvas.minY + margin,
                           width: canvas.width - 2 * margin, height: canvas.height - 2 * margin)

        // 均匀网格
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

    /// 按格子分配把 items 放进格子：先按分配表（格子下标 → bundleID）就位，
    /// 未分配的按传入顺序（勾选顺序）填剩余空位。返回长度 cellCount 的数组（nil = 空格）。
    /// 纯函数，便于单测。
    static func assignToCells<T>(items: [T], cellCount: Int,
                                 bundleID: (T) -> String?,
                                 assignment: [Int: String]) -> [T?] {
        var slots = [T?](repeating: nil, count: max(0, cellCount))
        var placed = [Bool](repeating: false, count: items.count)
        for cellIndex in slots.indices {
            guard let target = assignment[cellIndex] else { continue }
            if let itemIndex = items.indices.first(where: { !placed[$0] && bundleID(items[$0]) == target }) {
                slots[cellIndex] = items[itemIndex]
                placed[itemIndex] = true
            }
        }
        var next = 0
        for cellIndex in slots.indices where slots[cellIndex] == nil {
            while next < items.count && placed[next] { next += 1 }
            guard next < items.count else { break }
            slots[cellIndex] = items[next]
            placed[next] = true
            next += 1
        }
        return slots
    }

    /// 排列已勾选应用的主窗口，返回实际排列的窗口数（0 = 没有可排列的窗口，提示由调用方给出）
    @discardableResult
    static func tile() -> Int {
        // selectedRunningApps 按勾选顺序 → 未分配格子的应用按勾选顺序填空位
        var items: [(bundleID: String?, window: AXUIElement)] = []
        for app in ManagedApps.shared.selectedRunningApps() {
            if let window = mainWindow(of: app) {
                items.append((app.bundleIdentifier, window))
            }
        }
        guard !items.isEmpty else {
            AppState.shared.clearGrid()
            return 0
        }

        // 画布：鼠标当前所在屏幕的 visibleFrame（AX 左上原点坐标）
        let mouseNS = NSEvent.mouseLocation
        let mouseCG = CGPoint(x: mouseNS.x, y: WindowAX.primaryHeight - mouseNS.y)
        guard let screen = WindowAX.screen(atCG: mouseCG) else { return 0 }
        let canvas = WindowAX.axRect(fromNS: screen.visibleFrame)

        let n = items.count
        let frames = cellFrames(forCount: n, canvas: canvas, preset: AppState.shared.layoutPreset)
        // 格子分配优先，未分配按勾选顺序填空位
        let slots = assignToCells(items: items, cellCount: frames.count,
                                  bundleID: { $0.bundleID },
                                  assignment: AppState.shared.gridAssignment)

        // 完整格子几何（含空格），下标 = 序号 - 1
        var cells = frames.map { AppState.GridCell(frame: $0, key: nil) }
        var misfits: [AppState.TileMisfit] = []
        // 批量放行：tile 期间旧锁定的 move/resize 通知不回贴旧目标（新锁定 lock() 会重建）
        SizeLockManager.shared.beginToolOperation(forKeys: slots.compactMap { $0.map { WindowAX.key(for: $0.window) } })
        for (index, item) in slots.enumerated() {
            guard let item else { continue }
            let window = item.window
            let cell = cells[index].frame
            guard let current = WindowAX.frame(of: window) else { continue }
            let key = WindowAX.key(for: window)
            // 若该窗口正处于直达放大状态，先清掉，避免旧 preZoomFrame 之后覆盖格子位置
            ZoomManager.shared.forget(forKey: key)
            // 保留最早的 originalFrame（AppState 已有记录则沿用）
            let original = AppState.shared.snapRecord(for: window)?.originalFrame ?? current
            WindowAX.setFrame(cell, of: window)
            // 读回校验：个别 App 有最小尺寸限制导致贴不齐 → 记录偏差（布局菜单展示），
            // 锁定目标用实际落地 frame，防止锁定回贴与 App 限制互相打架死循环。
            var lockFrame = cell
            if let applied = WindowAX.frame(of: window), !frameMatches(applied, cell) {
                lockFrame = applied
                let name = item.bundleID.map { ManagedApps.shared.displayName(for: $0) } ?? "未知应用"
                misfits.append(AppState.TileMisfit(name: name, target: cell, actual: applied))
            }
            AppState.shared.noteSnap(element: window, currentFrame: original, snappedFrame: lockFrame)
            if AppState.shared.lockAfterTileEnabled, let pid = WindowAX.pid(of: window) {
                SizeLockManager.shared.lock(element: window, pid: pid, frame: lockFrame)
            }
            cells[index].key = key
        }
        AppState.shared.setTileMisfits(misfits)
        SizeLockManager.shared.endToolOperation()
        // 排列即展开：tile 会把最小化的窗口恢复，收起状态随之失效
        AppState.shared.groupCollapsed = false
        // 格子序号 → 窗口映射整体重建（跳过的窗口留空格）
        AppState.shared.rebuildGrid(cells: cells)
        return n
    }

    /// frame 读回是否达标（容 2px：AX 浮点/取整误差）
    static func frameMatches(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 2) -> Bool {
        abs(a.minX - b.minX) <= tolerance && abs(a.minY - b.minY) <= tolerance
            && abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
    }

    /// 还原全部：所有有 originalFrame 记录的窗口回到原始 frame，解锁整体，清除放大状态与格子映射
    static func restoreAll() {
        for (key, record) in AppState.shared.snaps {
            ZoomManager.shared.forget(forKey: key)
            SizeLockManager.shared.unlock(forKey: key)
            WindowAX.setFrame(record.originalFrame, of: record.element)
            AppState.shared.removeSnap(forKey: key)
        }
        AppState.shared.clearGrid()
        AppState.shared.groupCollapsed = false
        AppState.shared.setTileMisfits([])
    }

    // MARK: - 整体收起 / 展开（⌃⌥H）

    /// 像最小化一个窗口一样收起/展开整个格子组。返回操作后的收起状态（nil = 没有格子可操作）。
    /// 收起：格子里所有窗口 AX 最小化；展开：全部恢复 + 前置 + 按当前屏幕重新 tile
    /// （布局/屏幕变了也能贴合；tile 自带最小化恢复兜底）。
    @discardableResult
    static func toggleGroupCollapsed() -> Bool? {
        let elements = AppState.shared.gridCells.compactMap { $0.element }
        guard !elements.isEmpty else { return nil }
        if AppState.shared.groupCollapsed {
            expandGroup(elements: elements)
            return false
        }
        ZoomManager.shared.restoreCurrent()
        SizeLockManager.shared.beginToolOperation(forKeys: elements.map { WindowAX.key(for: $0) })
        for element in elements {
            AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
        }
        SizeLockManager.shared.endToolOperation()
        AppState.shared.groupCollapsed = true
        return true
    }

    private static func expandGroup(elements: [AXUIElement]) {
        ZoomManager.shared.restoreCurrent()
        var seenPIDs = Set<pid_t>()
        var apps: [NSRunningApplication] = []
        for element in elements {
            guard let pid = WindowAX.pid(of: element), !seenPIDs.contains(pid),
                  let app = NSRunningApplication(processIdentifier: pid) else { continue }
            seenPIDs.insert(pid)
            apps.append(app)
        }
        for app in apps {
            unminimizeWindows(of: app)
            Frontmost.activate(app)
        }
        // activate/恢复动画落地后按当前屏幕重新 tile（含读回校验与重新锁定）
        Frontmost.afterActivate(framesOf: elements) {
            tile()
        }
        AppState.shared.groupCollapsed = false
    }

    // MARK: - 数字键直达 ⌃1~9

    enum JumpOutcome {
        case jumped, shrunk, invalid
    }

    /// 直达第 n 格（1 起，tile 排列顺序）：
    /// 正是放大中的窗口 → 缩回（toggle，等价 herdr prefix+z）；
    /// 否则缩回当前放大的 → activate + 取消最小化 → 延迟一拍放大到所在屏 visibleFrame
    /// （复用 Frontmost.bringToFront 同一套时序与 ZoomManager.zoom 链路）。
    @discardableResult
    static func jumpToCell(_ n: Int) -> JumpOutcome {
        guard let cell = AppState.shared.gridCell(number: n),
              let key = cell.key,
              let record = AppState.shared.snaps[key],
              WindowAX.position(of: record.element) != nil else { return .invalid }

        if ZoomManager.shared.zoomedKey == key {
            ZoomManager.shared.restoreCurrent()
            return .shrunk
        }

        ZoomManager.shared.restoreCurrent()
        let element = record.element
        let pid = record.pid
        if let app = NSRunningApplication(processIdentifier: pid) {
            unminimizeWindows(of: app)
            Frontmost.activate(app)
        }
        // activate 落地后再设 frame，避免撞上取消最小化的恢复动画（与 bringToFront 相同时序）
        Frontmost.afterActivate(framesOf: [element]) {
            // 延迟期间格子可能被重建/还原：窗口还在格子里且有效才放大
            guard AppState.shared.gridIndex(forKey: key) != nil,
                  let frame = WindowAX.frame(of: element),
                  let screen = WindowAX.screen(atCG: CGPoint(x: frame.midX, y: frame.midY)) else { return }
            let visibleAX = WindowAX.axRect(fromNS: screen.visibleFrame)
            ZoomManager.shared.zoom(element: element, to: visibleAX)
        }
        return .jumped
    }

    // MARK: - 相邻交换 ⌃⌥⇧←→↑↓

    enum SwapDirection {
        case left, right, up, down
    }

    /// 找 from 格在 direction 上的相邻格（返回下标，0 起）：
    /// 左右取「垂直投影有重叠」（同一行/跨行大格都算）里方向正确且中心 x 最近的；
    /// 上下取「水平投影有重叠」里方向正确且中心 y 最近的。
    /// 主轴距离相同时取垂直方向中心偏移最小的。
    /// 用投影重叠判定同一横/纵向带，对含空格子的均匀网格正确。
    /// 空格子同样参与（frame 几何齐全），支持把窗口挪进空格。纯几何函数，便于单测。
    static func adjacentCellIndex(from: Int, direction: SwapDirection, frames: [CGRect]) -> Int? {
        guard frames.indices.contains(from) else { return nil }
        let origin = frames[from]
        let ox = origin.midX, oy = origin.midY
        var best: Int?
        var bestDistance = CGFloat.greatestFiniteMagnitude
        var bestCross = CGFloat.greatestFiniteMagnitude
        for (index, frame) in frames.enumerated() where index != from {
            let dx = frame.midX - ox
            let dy = frame.midY - oy
            let distance: CGFloat
            let cross: CGFloat
            switch direction {
            case .left, .right:
                // 垂直投影重叠才算同一横向带（容 1px 舍入）
                let overlap = min(origin.maxY, frame.maxY) - max(origin.minY, frame.minY)
                guard overlap > -1 else { continue }
                if direction == .left {
                    guard dx < 0 else { continue }
                    distance = -dx
                } else {
                    guard dx > 0 else { continue }
                    distance = dx
                }
                cross = abs(dy)
            case .up, .down:
                // 水平投影重叠才算同一纵向带（容 1px 舍入）
                let overlap = min(origin.maxX, frame.maxX) - max(origin.minX, frame.minX)
                guard overlap > -1 else { continue }
                if direction == .up {
                    guard dy < 0 else { continue }
                    distance = -dy
                } else {
                    guard dy > 0 else { continue }
                    distance = dy
                }
                cross = abs(dx)
            }
            if distance < bestDistance || (distance == bestDistance && cross < bestCross) {
                bestDistance = distance
                bestCross = cross
                best = index
            }
        }
        return best
    }

    /// 交换当前格子与方向上的相邻格。返回 false = 无当前格子 / 无相邻格（调用方可提示）。
    /// 当前格子：放大中的窗口所在格子优先；没有放大时用聚焦窗口所在格子。
    /// 手动拖拽贴靠的窗口不在格子映射里 → 无操作。
    @discardableResult
    static func swapFocusedCell(_ direction: SwapDirection) -> Bool {
        var currentKey = ZoomManager.shared.zoomedKey
        if currentKey == nil, let focused = WindowAX.focusedWindow() {
            currentKey = WindowAX.key(for: focused)
        }
        guard let key = currentKey,
              let fromIndex = AppState.shared.gridIndex(forKey: key) else { return false }
        let frames = AppState.shared.gridCells.map { $0.frame }
        guard let toIndex = adjacentCellIndex(from: fromIndex, direction: direction, frames: frames) else {
            return false
        }

        // 有放大中的先缩回，交换后保持缩回状态
        ZoomManager.shared.restoreCurrent()

        let cells = AppState.shared.gridCells
        let fromFrame = cells[fromIndex].frame
        let toFrame = cells[toIndex].frame
        // 先解锁双方再设 frame，防 AXObserver 把窗口弹回旧尺寸；设完按新尺寸重新锁定
        let fromElement = cells[fromIndex].element
        let toElement = cells[toIndex].element
        if let element = fromElement { SizeLockManager.shared.unlock(forKey: WindowAX.key(for: element)) }
        if let element = toElement { SizeLockManager.shared.unlock(forKey: WindowAX.key(for: element)) }
        if let element = fromElement {
            WindowAX.setFrame(toFrame, of: element)
            if AppState.shared.lockAfterTileEnabled, let pid = WindowAX.pid(of: element) {
                SizeLockManager.shared.lock(element: element, pid: pid, frame: toFrame)
            }
        }
        if let element = toElement {
            WindowAX.setFrame(fromFrame, of: element)
            if AppState.shared.lockAfterTileEnabled, let pid = WindowAX.pid(of: element) {
                SizeLockManager.shared.lock(element: element, pid: pid, frame: fromFrame)
            }
        }
        // 互换格子占用 + 同步贴靠记录 snappedFrame
        AppState.shared.swapGridOccupants(fromIndex, toIndex)
        return true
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