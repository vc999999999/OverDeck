import AppKit
import ApplicationServices

/// 菜单栏应用主体：NSStatusItem + NSMenu、CGEvent tap、全局快捷键、权限联动
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var eventTap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var hotkeyMonitor: Any?
    private var pruneTimer: Timer?

    private let dragSnapItem = NSMenuItem(title: "启用拖拽贴靠", action: #selector(toggleDragSnap), keyEquivalent: "")
    private let lockAfterTileItem = NSMenuItem(title: "排列后整体锁定", action: #selector(toggleLockAfterTile), keyEquivalent: "")
    private let collapseGroupItem = NSMenuItem(title: "整体收起", action: #selector(toggleGroupCollapsed), keyEquivalent: "h")
    private let managedAppsItem = NSMenuItem(title: "管理的应用", action: nil, keyEquivalent: "")
    private let managedAppsMenu = NSMenu(title: "管理的应用")
    private let layoutItem = NSMenuItem(title: "布局", action: nil, keyEquivalent: "")
    private let layoutMenu = NSMenu(title: "布局")
    private let assignmentItem = NSMenuItem(title: "格子分配", action: nil, keyEquivalent: "")
    private let assignmentMenu = NSMenu(title: "格子分配")
    private let permissionItem = NSMenuItem(title: "", action: #selector(openAccessibilitySettings), keyEquivalent: "")
    private var hintTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupMenu()

        Permissions.shared.onChange = { [weak self] trusted in
            guard let self else { return }
            if trusted {
                self.startEventTap()
                self.startHotkeys()
                CmdNumberHotKeys.shared.showHint = { [weak self] in self?.showHint($0) }
                CmdNumberHotKeys.shared.start()
            } else {
                self.stopEventTap()
                CmdNumberHotKeys.shared.stop()
            }
            self.refreshMenuState()
        }
        Permissions.shared.start(prompt: true)
        // 全局 AX 消息超时 0.5s：个别 App 忙死时单次 AX 调用默认要阻塞 ~1.5s，
        // 会拖住主线程（tap 回调也在主线程）。设短超时兜底，正常 App 毫秒级响应不受影响。
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)

        // 进程退出清理贴靠/锁定/放大记录；应用启动/退出时刷新「管理的应用」列表
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceCenter.addObserver(
            self,
            selector: #selector(appTerminated(_:)),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil)
        workspaceCenter.addObserver(
            self,
            selector: #selector(appLaunchedOrTerminated(_:)),
            name: NSWorkspace.didLaunchApplicationNotification,
            object: nil)
        workspaceCenter.addObserver(
            self,
            selector: #selector(appLaunched(_:)),
            name: NSWorkspace.didLaunchApplicationNotification,
            object: nil)

        // 定期弱校验，清掉已关闭窗口的记录
        pruneTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { _ in
            AppState.shared.prune()
        }
    }

    // MARK: - 菜单

    /// 品牌菜单栏图标：2x2 圆角格子，左上格实心（= 1 号位/放大中的焦点格），
    /// 其余描边（= 待命格子）。template 渲染自动适配深浅色菜单栏。
    private static func makeStatusIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            let cell: CGFloat = 7
            let gap: CGFloat = 2
            let inset: CGFloat = 1
            for row in 0..<2 {
                for col in 0..<2 {
                    let rect = NSRect(x: inset + CGFloat(col) * (cell + gap),
                                      y: inset + CGFloat(1 - row) * (cell + gap),
                                      width: cell, height: cell)
                    let path = NSBezierPath(roundedRect: rect, xRadius: 1.8, yRadius: 1.8)
                    if row == 0 && col == 0 {
                        NSColor.black.setFill()
                        path.fill()
                    } else {
                        NSColor.black.setStroke()
                        path.lineWidth = 1.3
                        path.stroke()
                    }
                }
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    private func setupMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            let image = Self.makeStatusIcon()
            button.image = image
            button.toolTip = "OverDeck"
        }
        let menu = NSMenu()
        menu.delegate = self

        // 品牌头：名称 + 版本 + 一句话定位（禁用态，仅展示）
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let brandItem = NSMenuItem(title: "OverDeck \(version)", action: nil, keyEquivalent: "")
        brandItem.isEnabled = false
        menu.addItem(brandItem)
        let sloganItem = NSMenuItem(title: "一屏监工多个 Agent · ⌃1~9 直达放大", action: nil, keyEquivalent: "")
        sloganItem.isEnabled = false
        menu.addItem(sloganItem)
        menu.addItem(.separator())

        // 主操作区：排列 / 收起 / 还原
        let tileItem = NSMenuItem(title: "一键网格排列", action: #selector(tileGrid), keyEquivalent: "g")
        tileItem.keyEquivalentModifierMask = [.control, .option]
        tileItem.target = self
        tileItem.image = Self.menuSymbol("rectangle.3.group")
        menu.addItem(tileItem)

        collapseGroupItem.keyEquivalentModifierMask = [.control, .option]
        collapseGroupItem.target = self
        collapseGroupItem.toolTip = "像最小化一个窗口一样收起/展开整个格子组"
        menu.addItem(collapseGroupItem)

        let restoreAllItem = NSMenuItem(title: "还原全部", action: #selector(restoreAllFrames), keyEquivalent: "r")
        restoreAllItem.keyEquivalentModifierMask = [.control, .option, .shift]
        restoreAllItem.target = self
        restoreAllItem.image = Self.menuSymbol("arrow.counterclockwise")
        restoreAllItem.toolTip = "所有排列/贴靠过的窗口回到原始位置，解除锁定"
        menu.addItem(restoreAllItem)
        menu.addItem(.separator())

        // 配置子菜单
        managedAppsItem.submenu = managedAppsMenu
        managedAppsItem.image = Self.menuSymbol("checklist")
        menu.addItem(managedAppsItem)
        refreshManagedAppsMenu()

        layoutItem.submenu = layoutMenu
        layoutItem.image = Self.menuSymbol("rectangle.split.3x1")
        menu.addItem(layoutItem)
        buildLayoutMenu()

        assignmentItem.submenu = assignmentMenu
        assignmentItem.image = Self.menuSymbol("number")
        menu.addItem(assignmentItem)
        refreshAssignmentMenu()
        menu.addItem(.separator())

        // 当前窗口操作（快捷键提示放 tooltip，⌃1~9 直达不占菜单项）
        let lockItem = NSMenuItem(title: "锁定/解锁当前窗口", action: #selector(toggleSizeLock), keyEquivalent: "l")
        lockItem.keyEquivalentModifierMask = [.control, .option]
        lockItem.target = self
        lockItem.toolTip = "⌃⌥L：锁定当前位置+尺寸，被挪走/改大小自动回贴；⌥ 拖动可豁免脱离"
        lockItem.image = Self.menuSymbol("lock")
        menu.addItem(lockItem)

        let restoreItem = NSMenuItem(title: "还原当前窗口", action: #selector(restoreOriginalFrame), keyEquivalent: "r")
        restoreItem.keyEquivalentModifierMask = [.control, .option]
        restoreItem.target = self
        restoreItem.toolTip = "⌃⌥R：回到第一次贴靠/排列前的原始位置和尺寸"
        restoreItem.image = Self.menuSymbol("arrow.uturn.backward")
        menu.addItem(restoreItem)

        let unlockAllItem = NSMenuItem(title: "解锁全部窗口", action: #selector(unlockAllSizes), keyEquivalent: "")
        unlockAllItem.target = self
        unlockAllItem.image = Self.menuSymbol("lock.open")
        menu.addItem(unlockAllItem)
        menu.addItem(.separator())

        // 功能开关
        dragSnapItem.target = self
        menu.addItem(dragSnapItem)
        lockAfterTileItem.target = self
        lockAfterTileItem.toolTip = "排列后锁定每格的位置+尺寸：被拖走/改大小自动回贴；拖拽时按住 ⌥ 可豁免脱离"
        menu.addItem(lockAfterTileItem)
        menu.addItem(.separator())

        // 权限状态
        permissionItem.target = self
        menu.addItem(permissionItem)
        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 OverDeck", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        refreshMenuState()
    }

    /// 菜单项 SF Symbol 图标（template 自动适配深浅色）
    private static func menuSymbol(_ name: String) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        image?.isTemplate = true
        return image
    }

    func menuWillOpen(_ menu: NSMenu) {
        if menu === assignmentMenu {
            refreshAssignmentMenu()
            return
        }
        if menu === layoutMenu {
            buildLayoutMenu()
        }
        if menu === managedAppsMenu {
            refreshManagedAppsMenu()
        }
        refreshMenuState()
    }

    private func refreshMenuState() {
        dragSnapItem.state = AppState.shared.dragSnapEnabled ? .on : .off
        lockAfterTileItem.state = AppState.shared.lockAfterTileEnabled ? .on : .off
        collapseGroupItem.title = AppState.shared.groupCollapsed ? "整体展开" : "整体收起"
        collapseGroupItem.image = Self.menuSymbol(AppState.shared.groupCollapsed ? "arrow.up.forward.square" : "minus.square")
        let trusted = Permissions.shared.isTrusted
        permissionItem.title = trusted ? "辅助功能权限已授权" : "⚠️ 需要辅助功能权限（点击去授权）"
        permissionItem.image = Self.menuSymbol(trusted ? "checkmark.shield" : "exclamationmark.shield")
        permissionItem.action = trusted ? nil : #selector(openAccessibilitySettings)
    }

    // MARK: - 管理的应用子菜单

    private func refreshManagedAppsMenu() {
        managedAppsMenu.removeAllItems()
        let apps = ManagedApps.shared.runningRegularApps()
        if apps.isEmpty {
            let empty = NSMenuItem(title: "（没有运行中的应用）", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            managedAppsMenu.addItem(empty)
        }
        for app in apps {
            guard let bundleID = app.bundleIdentifier else { continue }
            let title = app.localizedName ?? bundleID
            let item = NSMenuItem(title: title, action: #selector(toggleManagedApp(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = bundleID
            item.state = ManagedApps.shared.isSelected(bundleID) ? .on : .off
            managedAppsMenu.addItem(item)
        }
        managedAppsMenu.addItem(.separator())
        let refreshItem = NSMenuItem(title: "刷新列表", action: #selector(refreshAppList), keyEquivalent: "")
        refreshItem.target = self
        managedAppsMenu.addItem(refreshItem)
    }

    // MARK: - 布局预设子菜单

    private func buildLayoutMenu() {
        layoutMenu.removeAllItems()
        for preset in AppState.LayoutPreset.allCases {
            let item = NSMenuItem(title: preset.title, action: #selector(selectLayout(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = preset.rawValue
            item.state = AppState.shared.layoutPreset == preset ? .on : .off
            if preset.isSeamless {
                item.toolTip = "gap=0、边距=0，格子精确切分屏幕，相邻窗口边框像素级贴合（拼接大屏）"
            }
            layoutMenu.addItem(item)
        }
        // 无缝布局读回偏差：个别 App 最小尺寸限制导致贴不齐 → 逐条说明是哪个 App
        let misfits = AppState.shared.tileMisfits
        if !misfits.isEmpty {
            layoutMenu.addItem(.separator())
            let header = NSMenuItem(title: "⚠️ 以下应用有窗口尺寸限制，无法完全贴合：", action: nil, keyEquivalent: "")
            header.isEnabled = false
            layoutMenu.addItem(header)
            for misfit in misfits {
                let item = NSMenuItem(title: misfit.summary, action: nil, keyEquivalent: "")
                item.isEnabled = false
                layoutMenu.addItem(item)
            }
        }
    }

    @objc private func selectLayout(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let preset = AppState.LayoutPreset(rawValue: raw) else { return }
        AppState.shared.layoutPreset = preset
        buildLayoutMenu()
        // 已有排列 → 立即按新布局重排（不抢焦点）
        if AppState.shared.gridCellCount > 0 {
            GridTiler.tile()
        }
    }

    // MARK: - 格子分配子菜单

    private func refreshAssignmentMenu() {
        assignmentMenu.removeAllItems()
        let assignment = AppState.shared.gridAssignment
        // 已分配的应用（去重，按格子序号），供各号位子菜单列出
        let assignedIDs = assignment.sorted { $0.key < $1.key }.map { $0.value }
        var seenAssigned = Set<String>()
        let assignedUnique = assignedIDs.filter { seenAssigned.insert($0).inserted }
        // 已勾选应用（勾选顺序），未分配的排后面
        let selectedOrder = ManagedApps.shared.selectedOrder
        let candidates = assignedUnique + selectedOrder.filter { !seenAssigned.contains($0) }

        for cellIndex in 0..<4 {
            let number = cellIndex + 1
            let assignedID = assignment[cellIndex]
            let title: String
            if let assignedID {
                title = "\(number)号位: \(ManagedApps.shared.displayName(for: assignedID))"
            } else {
                title = "\(number)号位: （按勾选顺序）"
            }
            let cellItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: title)
            let emptyItem = NSMenuItem(title: "空（按勾选顺序填充）", action: #selector(assignCell(_:)), keyEquivalent: "")
            emptyItem.target = self
            emptyItem.representedObject = ["cell": cellIndex] as NSDictionary
            emptyItem.state = assignedID == nil ? .on : .off
            submenu.addItem(emptyItem)
            if !candidates.isEmpty {
                submenu.addItem(.separator())
            }
            for bundleID in candidates {
                let item = NSMenuItem(title: ManagedApps.shared.displayName(for: bundleID),
                                      action: #selector(assignCell(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = ["cell": cellIndex, "bundleID": bundleID] as NSDictionary
                item.state = assignedID == bundleID ? .on : .off
                submenu.addItem(item)
            }
            cellItem.submenu = submenu
            assignmentMenu.addItem(cellItem)
        }
        assignmentMenu.addItem(.separator())
        let clearItem = NSMenuItem(title: "清除全部分配", action: #selector(clearAllAssignments), keyEquivalent: "")
        clearItem.target = self
        assignmentMenu.addItem(clearItem)
        let hint = NSMenuItem(title: "改完按 ⌃⌥G 重新排列生效", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        assignmentMenu.addItem(hint)
    }

    @objc private func assignCell(_ sender: NSMenuItem) {
        guard let info = sender.representedObject as? NSDictionary,
              let cellIndex = info["cell"] as? Int else { return }
        let bundleID = info["bundleID"] as? String
        AppState.shared.assignCell(cellIndex, bundleID: bundleID)
        refreshAssignmentMenu()
    }

    @objc private func clearAllAssignments() {
        for cellIndex in AppState.shared.gridAssignment.keys {
            AppState.shared.assignCell(cellIndex, bundleID: nil)
        }
        refreshAssignmentMenu()
    }

    // MARK: - 菜单动作

    @objc private func toggleDragSnap() {
        AppState.shared.dragSnapEnabled.toggle()
        if !AppState.shared.dragSnapEnabled {
            DragSnapController.shared.cancel()
        }
        refreshMenuState()
    }

    @objc private func toggleSizeLock() {
        SizeLockManager.shared.toggleLockForFocusedWindow()
    }

    @objc private func restoreOriginalFrame() {
        guard let window = WindowAX.focusedWindow(),
              let record = AppState.shared.snapRecord(for: window) else { return }
        ZoomManager.shared.forget(forKey: WindowAX.key(for: window))
        WindowAX.setFrame(record.originalFrame, of: window)
        SizeLockManager.shared.retargetIfLocked(element: window, frame: record.originalFrame)
        AppState.shared.removeSnap(forKey: WindowAX.key(for: window))
    }

    @objc private func unlockAllSizes() {
        SizeLockManager.shared.unlockAll()
    }

    @objc private func toggleManagedApp(_ sender: NSMenuItem) {
        guard let bundleID = sender.representedObject as? String else { return }
        ManagedApps.shared.toggle(bundleID)
        sender.state = ManagedApps.shared.isSelected(bundleID) ? .on : .off
        refreshAssignmentMenu()
    }

    @objc private func refreshAppList() {
        refreshManagedAppsMenu()
    }

    @objc private func toggleLockAfterTile() {
        AppState.shared.lockAfterTileEnabled.toggle()
        refreshMenuState()
    }

    @objc private func tileGrid() {
        let count = GridTiler.tile()
        if count == 0 {
            showHint("先在菜单里勾选应用")
            return
        }
        let misfits = AppState.shared.tileMisfits
        if !misfits.isEmpty {
            showHint("⚠️ \(misfits.map { $0.name }.joined(separator: "、")) 有尺寸限制贴不齐，详见「布局」菜单")
        }
    }

    @objc private func toggleGroupCollapsed() {
        if GridTiler.toggleGroupCollapsed() == nil {
            showHint("先按 ⌃⌥G 排列格子")
        }
        refreshMenuState()
    }

    @objc private func restoreAllFrames() {
        GridTiler.restoreAll()
    }

    /// 状态栏图标旁短暂显示提示文字，2 秒后恢复
    private func showHint(_ text: String) {
        guard let button = statusItem.button else { return }
        hintTimer?.invalidate()
        statusItem.length = NSStatusItem.variableLength
        button.title = " " + text
        hintTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.statusItem.button?.title = ""
            self.statusItem.length = NSStatusItem.squareLength
            self.hintTimer = nil
        }
    }

    @objc private func appLaunchedOrTerminated(_ note: Notification) {
        scheduleAppListRefresh()
    }

    // MARK: - 自动补位：已勾选应用新启动 → 自动排进现有格子布局

    /// 1s debounce 等窗口出现（多个应用连环启动时合并成一次 tile）
    private var autoTileWork: DispatchWorkItem?

    @objc private func appLaunched(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bundleID = app.bundleIdentifier,
              ManagedApps.shared.isSelected(bundleID),
              AppState.shared.gridCellCount > 0,
              // 整体收起中不打扰（展开时 tile 自然会把它补进来）
              !AppState.shared.groupCollapsed else { return }
        autoTileWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.autoTileWork = nil
            guard AppState.shared.gridCellCount > 0, !AppState.shared.groupCollapsed else { return }
            // mainWindow 会顺带取消最小化：收起态下不能碰（上面已挡，这里兜 debounce 期间的状态变化）
            guard !AppState.shared.groupCollapsed,
                  GridTiler.mainWindow(of: app) != nil else { return }
            GridTiler.tile()
            }
        autoTileWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    /// launch/terminate 通知风暴时合并刷新（0.2s debounce），避免连环全量重建菜单与卡片
    private var appListRefreshWork: DispatchWorkItem?
    private func scheduleAppListRefresh() {
        appListRefreshWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.appListRefreshWork = nil
            self?.refreshManagedAppsMenu()
            self?.refreshAssignmentMenu()
            }
        appListRefreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    @objc private func openAccessibilitySettings() {
        Permissions.shared.openSettings()
    }

    @objc private func quit() {
        userInitiatedQuit = true
        NSApp.terminate(nil)
    }

    /// 系统设置的隐私扩展在授予屏幕录制权限后会发 quit AppleEvent 要求 App 重启生效。
    /// 默认行为是退出不再拉起 → 这里自动重启自己（open bundle 后 exit），权限即刻生效。
    /// 用户从菜单主动退出时不重启。
    private var userInitiatedQuit = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if userInitiatedQuit { return .terminateNow }
        relaunchSelf()
        return .terminateNow
    }

    /// 自动重启自己。用 shell 延迟 open：立即 open 会被 LaunchServices 去重到
    /// 正在退出的实例上（新进程根本不启动），等旧进程完全退出后再拉起。
    private func relaunchSelf() {
        let path = Bundle.main.bundlePath.replacingOccurrences(of: "'", with: "'\\''")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "sleep 1; /usr/bin/open '\(path)'"]
        try? process.run()
    }

    @objc private func appTerminated(_ note: Notification) {
        scheduleAppListRefresh()
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        let pid = app.processIdentifier
        AppState.shared.removeSnaps(forPID: pid)
        SizeLockManager.shared.cleanup(pid: pid)
        ZoomManager.shared.cleanup(pid: pid)
    }

    // MARK: - 全局快捷键 ⌃⌥L / ⌃⌥R / ⌃⌥G / ⌃⌥H / ⌃⌥⇧R / ⌃⌥⇧方向键（⌃1~9 见 HotKeys.swift）

    private func startHotkeys() {
        guard hotkeyMonitor == nil else { return }
        hotkeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let key = event.charactersIgnoringModifiers?.lowercased()
            if flags == [.control, .option, .shift] {
                if key == "r" {
                    GridTiler.restoreAll()
                    return
                }
                // ⌃⌥⇧←→↑↓ 交换相邻格子（方向键与字母 R 不冲突）
                let direction: GridTiler.SwapDirection?
                switch event.keyCode {
                case 123: direction = .left
                case 124: direction = .right
                case 125: direction = .down
                case 126: direction = .up
                default: direction = nil
                }
                if let direction {
                    if !GridTiler.swapFocusedCell(direction) {
                        self.showHint("没有可交换的相邻格子")
                    }
                }
                return
            }
            guard flags == [.control, .option] else { return }
            switch key {
            case "l":
                SizeLockManager.shared.toggleLockForFocusedWindow()
            case "r":
                self.restoreOriginalFrame()
            case "g":
                self.tileGrid()
            case "h":
                // ⌃⌥H 整体收起/展开（与系统 ⌘H 不冲突）
                self.toggleGroupCollapsed()
            default:
                break
            }
        }
    }

    // MARK: - CGEvent tap（listenOnly，鼠标事件分发）

    private func startEventTap() {
        guard eventTap == nil else { return }
        let mask: CGEventMask =
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.leftMouseDragged.rawValue) |
            (1 << CGEventType.leftMouseUp.rawValue)
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                          place: .headInsertEventTap,
                                          options: .listenOnly,
                                          eventsOfInterest: mask,
                                          callback: eventTapCallback,
                                          userInfo: nil) else {
            NSLog("OverDeck: 创建事件 tap 失败（检查辅助功能权限）")
            return
        }
        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        tapSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func stopEventTap() {
        guard let tap = eventTap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        // 必须移除创建时注册的那个 source：新建 source 再 remove 是空操作，
        // 旧 source 会一直挂在 runloop 上，重新授权后叠加重复 tap
        if let source = tapSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            tapSource = nil
        }
        eventTap = nil
        DragSnapController.shared.cancel()
    }

    fileprivate func handleTapEvent(type: CGEventType, event: CGEvent) {
        // tap 被系统禁用（超时/用户输入干扰）时重新启用
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            DragSnapController.shared.cancel()
            return
        }
        let p = event.location // CG 全局坐标，左上原点
        switch type {
        case .leftMouseDown:
            DragSnapController.shared.handleMouseDown(at: p)
        case .leftMouseDragged:
            DragSnapController.shared.handleMouseDragged(at: p)
        case .leftMouseUp:
            DragSnapController.shared.handleMouseUp(at: p)
        default:
            break
        }
    }
}

/// C 函数指针回调：不能捕获上下文，listenOnly 直接走单例链路
private func eventTapCallback(proxy: CGEventTapProxy,
                              type: CGEventType,
                              event: CGEvent,
                              refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if let delegate = NSApp.delegate as? AppDelegate {
        delegate.handleTapEvent(type: type, event: event)
    }
    return Unmanaged.passUnretained(event)
}