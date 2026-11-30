import AppKit
import ApplicationServices

/// 菜单栏应用主体：NSStatusItem + NSMenu、权限联动。
/// 按键热键走 Carbon 系统级注册（HotKeys.swift）；
/// 双击 ⌥ 存槽需要 tap 监听 flagsChanged；等槽号窗口内拦截裸数字（可拦截 tap）。
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var eventTap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var pruneTimer: Timer?

    // 双击 ⌥ 检测：两次「纯 ⌥ 按下」间隔 < 0.4s 且期间无其他按键
    private var lastOptionDown: CFAbsoluteTime = 0
    private var optionClean = true

    private let managedAppsItem = NSMenuItem(title: "管理的应用", action: nil, keyEquivalent: "")
    private let managedAppsMenu = NSMenu(title: "管理的应用")
    private let slotsItem = NSMenuItem(title: "剪切板槽位", action: nil, keyEquivalent: "")
    private let slotsMenu = NSMenu(title: "剪切板槽位")
    private let agentStatusItem = NSMenuItem(title: "agent 状态监测", action: #selector(toggleAgentStatus), keyEquivalent: "")
    private let permissionItem = NSMenuItem(title: "", action: #selector(openAccessibilitySettings), keyEquivalent: "")
    private var hintTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupMenu()

        Permissions.shared.onChange = { [weak self] trusted in
            guard let self else { return }
            if trusted {
                HotKeys.shared.tileAction = { [weak self] in self?.tileGrid() }
                HotKeys.shared.frontAction = { [weak self] in self?.bringGroupFront() }
                HotKeys.shared.showHint = { [weak self] in self?.showHint($0) }
                HotKeys.shared.start()
                ClipboardSlots.shared.showHint = { [weak self] in self?.showHint($0) }
                self.startEventTap()
                // agent 状态监测：菜单栏状态点（常驻）+ Touch Bar（前台时）
                if AppState.shared.agentStatusEnabled {
                    AgentStatusDisplay.shared.redrawStatusItem = { [weak self] in
                        self?.redrawStatusIcon()
                    }
                    AgentStatusDisplay.shared.start()
                }
            } else {
                HotKeys.shared.stop()
                self.stopEventTap()
                AgentStatusDisplay.shared.stop()
            }
            self.refreshMenuState()
        }
        Permissions.shared.start(prompt: true)
        // 全局 AX 消息超时 0.5s：个别 App 忙死时单次 AX 调用默认要阻塞 ~1.5s，
        // 会拖住主线程（tap 回调也在主线程）。设短超时兜底，正常 App 毫秒级响应不受影响。
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)

        // 应用退出清理格子占用；应用启动/退出时刷新「管理的应用」列表
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceCenter.addObserver(
            self, selector: #selector(appTerminated(_:)),
            name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        workspaceCenter.addObserver(
            self, selector: #selector(appLaunchedOrTerminated(_:)),
            name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        workspaceCenter.addObserver(
            self, selector: #selector(appLaunched(_:)),
            name: NSWorkspace.didLaunchApplicationNotification, object: nil)

        // 定期弱校验，清掉已关闭窗口的格子占用
        pruneTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { _ in
            AppState.shared.prune()
        }
    }

    // MARK: - 菜单

    /// 品牌菜单栏图标：2x2 圆角格子（左上实心 = 1 号位），右侧可跟 agent 状态点。
    /// 无状态点时走 template 自动适配深浅色；带状态点时彩色绘制（黄/绿/灰）。
    private static func makeStatusIcon(states: [AgentActivity.State] = []) -> NSImage {
        let iconSide: CGFloat = 18
        let dotSize: CGFloat = 5
        let dotSpacing: CGFloat = 3
        let dotsWidth = states.isEmpty ? 0
            : 4 + CGFloat(states.count) * dotSize + CGFloat(states.count - 1) * dotSpacing
        let size = NSSize(width: iconSide + dotsWidth, height: iconSide)
        let image = NSImage(size: size, flipped: false) { _ in
            let cell: CGFloat = 7
            let gap: CGFloat = 2
            let inset: CGFloat = 1
            let ink: NSColor = states.isEmpty ? .black : .labelColor
            for row in 0..<2 {
                for col in 0..<2 {
                    let rect = NSRect(x: inset + CGFloat(col) * (cell + gap),
                                      y: inset + CGFloat(1 - row) * (cell + gap),
                                      width: cell, height: cell)
                    let path = NSBezierPath(roundedRect: rect, xRadius: 1.8, yRadius: 1.8)
                    if row == 0 && col == 0 {
                        ink.setFill()
                        path.fill()
                    } else {
                        ink.setStroke()
                        path.lineWidth = 1.3
                        path.stroke()
                    }
                }
            }
            var x = iconSide + 4
            let y = (iconSide - dotSize) / 2
            for state in states {
                AgentDotsView.color(for: state).setFill()
                NSBezierPath(ovalIn: NSRect(x: x, y: y, width: dotSize, height: dotSize)).fill()
                x += dotSize + dotSpacing
            }
            return true
        }
        image.isTemplate = states.isEmpty
        return image
    }

    /// 重画菜单栏图标（状态采样变化时调用）
    private func redrawStatusIcon() {
        let states = AgentStatusDisplay.shared.isActive
            ? AgentStatusDisplay.shared.orderedStates() : []
        statusItem.button?.image = Self.makeStatusIcon(states: states)
    }

    private func setupMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = Self.makeStatusIcon()
            button.toolTip = "OverDeck"
        }
        let menu = NSMenu()
        menu.delegate = self

        // 品牌头
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let brandItem = NSMenuItem(title: "OverDeck \(version)", action: nil, keyEquivalent: "")
        brandItem.isEnabled = false
        menu.addItem(brandItem)
        let sloganItem = NSMenuItem(title: "⌃G 排列 · ⌃1~9 放大 · ⌃` 前置 · ⌥⌥+N 存槽", action: nil, keyEquivalent: "")
        sloganItem.isEnabled = false
        menu.addItem(sloganItem)
        menu.addItem(.separator())

        // 主操作
        let tileItem = NSMenuItem(title: "一键网格排列　⌃G", action: #selector(tileGrid), keyEquivalent: "")
        tileItem.target = self
        tileItem.image = Self.menuSymbol("rectangle.3.group")
        menu.addItem(tileItem)

        let frontItem = NSMenuItem(title: "全部前置　⌃`", action: #selector(bringGroupFront), keyEquivalent: "")
        frontItem.target = self
        frontItem.toolTip = "⌃`：格子里所有窗口一起抬到最前（被聊天等其他窗口盖住时一键拉回），不改布局"
        frontItem.image = Self.menuSymbol("square.3.layers.3d.top.filled")
        menu.addItem(frontItem)
        menu.addItem(.separator())

        // 配置
        managedAppsItem.submenu = managedAppsMenu
        managedAppsItem.image = Self.menuSymbol("checklist")
        menu.addItem(managedAppsItem)
        refreshManagedAppsMenu()

        slotsItem.submenu = slotsMenu
        slotsItem.image = Self.menuSymbol("doc.on.clipboard")
        slotsItem.toolTip = "选中内容后双击 ⌥ + 槽号存入；⌃⌥1~9,0 粘贴对应槽"
        menu.addItem(slotsItem)

        agentStatusItem.target = self
        agentStatusItem.toolTip = "菜单栏图标右侧 + Touch Bar（OverDeck 前台时）显示各 agent 状态点：黄=正在跑、绿=空闲等你、灰=已退出。CPU 启发式判定"
        menu.addItem(agentStatusItem)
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
        if menu === slotsMenu {
            refreshSlotsMenu()
            return
        }
        if menu === managedAppsMenu {
            refreshManagedAppsMenu()
        }
        refreshMenuState()
    }

    private func refreshMenuState() {
        agentStatusItem.state = AppState.shared.agentStatusEnabled ? .on : .off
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

    // MARK: - 剪切板槽位子菜单

    private func refreshSlotsMenu() {
        slotsMenu.removeAllItems()
        let slots = ClipboardSlots.shared.slots
        for (index, text) in slots.enumerated() {
            let number = index + 1
            let key = number == 10 ? "0" : "\(number)"
            let title: String
            if let text {
                let flat = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
                let preview = flat.count > 40 ? String(flat.prefix(40)) + "…" : flat
                title = "\(number). \(preview)"
            } else {
                title = "\(number). （空）"
            }
            let item = NSMenuItem(title: title, action: text == nil ? nil : #selector(pasteSlot(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = number
            item.toolTip = "双击⌥+\(key) 存入 · ⌃⌥\(key) 粘贴"
            slotsMenu.addItem(item)
        }
        if slots.contains(where: { $0 != nil }) {
            slotsMenu.addItem(.separator())
            let clearItem = NSMenuItem(title: "清空全部槽位", action: #selector(clearSlots), keyEquivalent: "")
            clearItem.target = self
            slotsMenu.addItem(clearItem)
        }
    }

    @objc private func pasteSlot(_ sender: NSMenuItem) {
        guard let number = sender.representedObject as? Int else { return }
        // 菜单点击会抢焦点：延迟一拍让菜单关闭、焦点回到原 App 再贴
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            ClipboardSlots.shared.paste(slot: number)
        }
    }

    @objc private func clearSlots() {
        ClipboardSlots.shared.clear()
    }

    // MARK: - 菜单动作

    @objc private func toggleManagedApp(_ sender: NSMenuItem) {
        guard let bundleID = sender.representedObject as? String else { return }
        ManagedApps.shared.toggle(bundleID)
        sender.state = ManagedApps.shared.isSelected(bundleID) ? .on : .off
    }

    @objc private func refreshAppList() {
        refreshManagedAppsMenu()
    }

    @objc private func toggleAgentStatus() {
        AppState.shared.agentStatusEnabled.toggle()
        if AppState.shared.agentStatusEnabled {
            AgentStatusDisplay.shared.redrawStatusItem = { [weak self] in
                self?.redrawStatusIcon()
            }
            AgentStatusDisplay.shared.start()
        } else {
            AgentStatusDisplay.shared.stop()
        }
        redrawStatusIcon()
        refreshMenuState()
    }

    @objc private func tileGrid() {
        if GridTiler.tile() == 0 {
            showHint("先在菜单里勾选应用")
        }
    }

    @objc private func bringGroupFront() {
        if !GridTiler.bringGroupToFront() {
            showHint("先按 ⌃G 排列格子")
        }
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
            self.statusItem.length = NSStatusItem.variableLength
            self.redrawStatusIcon()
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
              AppState.shared.gridCellCount > 0 else { return }
        autoTileWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.autoTileWork = nil
            guard AppState.shared.gridCellCount > 0,
                  GridTiler.mainWindow(of: app) != nil else { return }
            GridTiler.tile()
        }
        autoTileWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    /// launch/terminate 通知风暴时合并刷新（0.2s debounce）
    private var appListRefreshWork: DispatchWorkItem?
    private func scheduleAppListRefresh() {
        appListRefreshWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.appListRefreshWork = nil
            self?.refreshManagedAppsMenu()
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

    /// 系统设置的隐私扩展可能发 quit AppleEvent 要求 App 重启生效。
    /// 默认行为是退出不再拉起 → 这里自动重启自己，权限即刻生效。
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
        AppState.shared.removeOccupants(forPID: pid)
        ZoomManager.shared.cleanup(pid: pid)
    }

    // MARK: - CGEvent tap（双击 ⌥ 检测 + 等槽号窗口内拦截数字）

    /// 主键盘区数字 keyCode → 槽号（0 键 = 10 号槽）
    private static let slotKeyCodes: [Int64: Int] = [
        18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 22: 6, 26: 7, 28: 8, 25: 9, 29: 10,
    ]

    private func startEventTap() {
        guard eventTap == nil else { return }
        let mask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.keyDown.rawValue)
        // defaultTap（可拦截）：等槽号窗口内吞掉数字键，不让它进前台输入框；
        // 其余时刻全部原样放行，行为与 listenOnly 无异
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                          place: .headInsertEventTap,
                                          options: .defaultTap,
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
        if let source = tapSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            tapSource = nil
        }
        eventTap = nil
    }

    /// 返回 false = 吞掉该事件（仅等槽号窗口内的裸数字）
    fileprivate func handleTapEvent(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return true
        }
        switch type {
        case .flagsChanged:
            let flags = event.flags
            let others: CGEventFlags = [.maskCommand, .maskControl, .maskShift]
            // 只认「纯 ⌥ 按下」：带其他修饰键的组合（如 ⌃⌥数字取槽）不算
            if flags.contains(.maskAlternate), flags.intersection(others).isEmpty {
                let now = CFAbsoluteTimeGetCurrent()
                if optionClean, lastOptionDown > 0, now - lastOptionDown < 0.4 {
                    lastOptionDown = 0
                    ClipboardSlots.shared.beginSlotSelection()
                } else {
                    lastOptionDown = now
                    optionClean = true
                }
            }
        case .keyDown:
            let flags = event.flags
            let modifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
            // 等槽号窗口内的裸数字 → 作为槽号吞掉（含我们合成 ⌘C 之外的所有裸数字）
            if ClipboardSlots.shared.isAwaitingSlot {
                let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
                if flags.intersection(modifiers).isEmpty, let slot = Self.slotKeyCodes[keyCode] {
                    ClipboardSlots.shared.capture(toSlot: slot)
                    return false
                }
                // 窗口内按了别的键 → 取消本次存槽，事件放行
                ClipboardSlots.shared.cancelSlotSelection()
            }
            // 任何按键打断双击判定（⌥ 按住时打字产生特殊字符也会走这里）
            optionClean = false
        default:
            break
        }
        return true
    }
}

/// C 函数指针回调：不能捕获上下文，走 delegate；返回 nil 吞掉事件
private func eventTapCallback(proxy: CGEventTapProxy,
                              type: CGEventType,
                              event: CGEvent,
                              refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if let delegate = NSApp.delegate as? AppDelegate {
        if !delegate.handleTapEvent(type: type, event: event) {
            return nil
        }
    }
    return Unmanaged.passUnretained(event)
}
