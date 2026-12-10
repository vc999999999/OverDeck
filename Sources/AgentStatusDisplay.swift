import AppKit

/// Touch Bar agent 状态卡片：每个 agent 一格（序号 + 图标 + 名称 + 状态文字）。
/// 私有类方法 presentSystemModalTouchBar:systemTrayItemIdentifier: 系统模态呈现，
/// 常驻显示不受「App 必须前台」限制（Pock/MTMR 同款路径）。
/// 无 Touch Bar 的机器该 selector 不响应，静默跳过。
/// 状态来源：默认 CPU 启发式（暗色单字：跑/闲/退出）；OpenCode 可选原生信号
/// （彩色词：跑/闲/等授权/完成/失败/未知/无服务，OpenCodeStatus.swift）。
///
/// 试错记录：DFRFoundation 的 Control Strip 注入在 macOS 26 上无效果（且签名是
/// (NSString*, BOOL)，传 C 字符串会 SIGSEGV）；常规 NSApp.touchBar 只在前台显示。
final class AgentStatusDisplay: NSObject, NSTouchBarDelegate {
    static let shared = AgentStatusDisplay()

    private static let itemIdentifier = NSTouchBarItem.Identifier("com.local.overdeck.agentstatus")
    private let cardsView = AgentCardsView()
    private var item: NSCustomTouchBarItem?
    private var bar: NSTouchBar?
    private var running = false
    /// 「完成/失败」闪现到期刷新
    private var flashTimer: Timer?

    // 私有类方法：系统模态呈现/撤销（常驻 Touch Bar，不要求 App 前台）
    private static let presentSel = NSSelectorFromString("presentSystemModalTouchBar:systemTrayItemIdentifier:")
    private static let dismissSel = NSSelectorFromString("dismissSystemModalTouchBar:")

    private override init() {
        super.init()
    }

    func start() {
        guard !running else { return }
        running = true
        let item = NSCustomTouchBarItem(identifier: Self.itemIdentifier)
        item.view = cardsView
        self.item = item
        let bar = NSTouchBar()
        bar.delegate = self
        bar.defaultItemIdentifiers = [Self.itemIdentifier]
        self.bar = bar
        NSApp.touchBar = bar
        presentModalTouchBar()

        AgentActivity.shared.onChange = { [weak self] in
            self?.refresh()
        }
        AgentActivity.shared.start()
        refresh()
    }

    func stop() {
        guard running else { return }
        running = false
        flashTimer?.invalidate()
        flashTimer = nil
        AgentActivity.shared.stop()
        AgentActivity.shared.onChange = nil
        dismissModalTouchBar()
        NSApp.touchBar = nil
        bar = nil
        item = nil
    }

    /// 系统模态呈现：Touch Bar 常驻显示，切到任何 App 都在
    private func presentModalTouchBar() {
        guard let bar, NSTouchBar.self.responds(to: Self.presentSel),
              let imp = class_getMethodImplementation(object_getClass(NSTouchBar.self), Self.presentSel)
        else { return }
        typealias Fn = @convention(c) (AnyObject, Selector, NSTouchBar, NSString) -> Void
        unsafeBitCast(imp, to: Fn.self)(NSTouchBar.self, Self.presentSel, bar,
                                        Self.itemIdentifier.rawValue as NSString)
    }

    private func dismissModalTouchBar() {
        guard let bar, NSTouchBar.self.responds(to: Self.dismissSel),
              let imp = class_getMethodImplementation(object_getClass(NSTouchBar.self), Self.dismissSel)
        else { return }
        typealias Fn = @convention(c) (AnyObject, Selector, NSTouchBar) -> Void
        unsafeBitCast(imp, to: Fn.self)(NSTouchBar.self, Self.dismissSel, bar)
    }

    private func refresh() {
        cardsView.agents = orderedAgents()
        scheduleFlashExpiry()
    }

    /// 闪现窗口（5s）结束后再刷一次，让「完成/失败」落回快照状态
    private func scheduleFlashExpiry() {
        flashTimer?.invalidate()
        flashTimer = nil
        guard let outcome = OpenCodeStatus.shared.lastOutcome else { return }
        let remaining = 5 - (CFAbsoluteTimeGetCurrent() - outcome.at)
        guard remaining > 0 else { return }
        flashTimer = Timer.scheduledTimer(withTimeInterval: remaining, repeats: false) { [weak self] _ in
            self?.flashTimer = nil
            self?.refresh()
        }
    }

    /// 按勾选顺序的 agent 卡片数据（名称/图标/状态）。
    /// OpenCode 且开启原生信号 → 服务事件判态；其余一律 CPU 估算。
    func orderedAgents() -> [AgentCard] {
        ManagedApps.shared.selectedOrder.map { bundleID in
            let app = NSWorkspace.shared.runningApplications
                .first { $0.bundleIdentifier == bundleID }
            let name = app?.localizedName
                ?? bundleID.components(separatedBy: ".").last ?? bundleID
            var icon = app?.icon
            if icon == nil, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                icon = NSWorkspace.shared.icon(forFile: url.path)
            }
            let native = AppState.shared.openCodeSignalEnabled && bundleID == "ai.opencode.desktop"
            let state: CardState
            if native {
                if app == nil {
                    state = .gone
                } else if let outcome = OpenCodeStatus.shared.lastOutcome,
                          CFAbsoluteTimeGetCurrent() - outcome.at < 5,
                          OpenCodeStatus.shared.state == .idle {
                    state = outcome.failed ? .failed : .done
                } else {
                    state = CardState(native: OpenCodeStatus.shared.state)
                }
            } else {
                state = CardState(cpu: AgentActivity.shared.states[bundleID] ?? .gone)
            }
            return AgentCard(name: name, icon: icon, state: state, native: native)
        }
    }

    var isActive: Bool { running }

    func touchBar(_ touchBar: NSTouchBar, makeItemForIdentifier identifier: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        identifier == Self.itemIdentifier ? item : nil
    }
}

/// 卡片状态：CPU 三态 + OpenCode 原生五态的统一呈现。
/// 原生「完成/失败」事件按验收只闪现 5s，随后回到快照判定的空闲。
enum CardState {
    case busy
    case idle
    case gone
    case waiting
    case unknown
    case unavailable
    case done
    case failed

    init(cpu: AgentActivity.State) {
        switch cpu {
        case .busy: self = .busy
        case .idle: self = .idle
        case .gone: self = .gone
        }
    }

    init(native: OpenCodeStatus.State) {
        switch native {
        case .busy: self = .busy
        case .idle: self = .idle
        case .waiting: self = .waiting
        case .unknown: self = .unknown
        case .unavailable: self = .unavailable
        }
    }

    /// 状态点配色：黄=跑、绿=闲、橙=等授权、红=失败、蓝=完成、灰=未知/退出/无服务
    var color: NSColor {
        switch self {
        case .busy: return .systemYellow
        case .idle: return .systemGreen
        case .waiting: return .systemOrange
        case .failed: return .systemRed
        case .done: return .systemBlue
        case .gone, .unknown, .unavailable: return NSColor.tertiaryLabelColor
        }
    }

    var label: String {
        switch self {
        case .busy: return "跑"
        case .idle: return "闲"
        case .waiting: return "等授权"
        case .unknown: return "未知"
        case .unavailable: return "无服务"
        case .done: return "完成"
        case .failed: return "失败"
        case .gone: return "退出"
        }
    }

    var isGone: Bool { self == .gone }
}

/// 一张 agent 卡片的数据
struct AgentCard {
    let name: String
    let icon: NSImage?
    let state: CardState
    /// true = OpenCode 原生信号；false = CPU 估算（卡片上以文字区分来源）
    let native: Bool
}

/// Touch Bar 卡片行：每个 agent 一格 —— 序号 + 图标 + 名称 + 状态点/文字。
/// 深色底圆角卡片，busy 态描边高亮（正在跑的一眼可见）。
final class AgentCardsView: NSView {
    var agents: [AgentCard] = [] {
        didSet {
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    private let cardWidth: CGFloat = 132
    private let cardHeight: CGFloat = 26
    private let spacing: CGFloat = 6

    override var intrinsicContentSize: NSSize {
        let n = max(1, agents.count)
        return NSSize(width: CGFloat(n) * cardWidth + CGFloat(n - 1) * spacing, height: 30)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !agents.isEmpty else { return }
        let y = (bounds.height - cardHeight) / 2
        for (index, agent) in agents.enumerated() {
            let rect = NSRect(x: CGFloat(index) * (cardWidth + spacing), y: y,
                              width: cardWidth, height: cardHeight)
            drawCard(agent, index: index + 1, in: rect)
        }
    }

    private func drawCard(_ agent: AgentCard, index: Int, in rect: NSRect) {
        let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
        NSColor(calibratedWhite: 0.16, alpha: 1).setFill()
        path.fill()
        // busy 描边高亮，其余淡边框
        if agent.state == .busy {
            agent.state.color.withAlphaComponent(0.9).setStroke()
            path.lineWidth = 1.5
        } else {
            NSColor(calibratedWhite: 0.32, alpha: 1).setStroke()
            path.lineWidth = 1
        }
        path.stroke()

        // 序号（对应 ⌃N 直达）
        let numberText = "\(index)" as NSString
        numberText.draw(at: NSPoint(x: rect.minX + 6, y: rect.midY - 6),
                        withAttributes: [
                            .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .semibold),
                            .foregroundColor: NSColor(calibratedWhite: 0.55, alpha: 1),
                        ])

        // 图标
        let iconSide: CGFloat = 16
        let iconRect = NSRect(x: rect.minX + 16, y: rect.midY - iconSide / 2,
                              width: iconSide, height: iconSide)
        if let icon = agent.icon {
            icon.draw(in: iconRect, from: .zero, operation: .sourceOver,
                      fraction: agent.state.isGone ? 0.4 : 1)
        }

        // 状态文字（右侧）：原生信号用彩色词（等授权/未知/完成/失败…），
        // CPU 估算用暗色单字（跑/闲/退出）——来源一眼可分
        let statusText = agent.state.label as NSString
        let statusAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: agent.native ? 8 : 9,
                                     weight: agent.native ? .semibold : .regular),
            .foregroundColor: agent.native
                ? agent.state.color : NSColor(calibratedWhite: 0.55, alpha: 1),
        ]
        let statusSize = statusText.size(withAttributes: statusAttrs)
        statusText.draw(at: NSPoint(x: rect.maxX - 6 - statusSize.width,
                                    y: rect.midY - statusSize.height / 2),
                        withAttributes: statusAttrs)

        // 名称（截断到状态文字前）
        let nameX = iconRect.maxX + 5
        let nameWidth = rect.maxX - 6 - statusSize.width - 4 - nameX
        let nameText = agent.name as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: agent.state.isGone
                ? NSColor(calibratedWhite: 0.5, alpha: 1) : NSColor.white,
        ]
        let truncated = truncate(nameText, toWidth: nameWidth, attributes: attrs)
        truncated.draw(at: NSPoint(x: nameX, y: rect.midY - 7), withAttributes: attrs)
    }

    private func truncate(_ text: NSString, toWidth width: CGFloat,
                          attributes: [NSAttributedString.Key: Any]) -> NSString {
        guard width > 0 else { return "" }
        if text.size(withAttributes: attributes).width <= width { return text }
        var end = text.length
        while end > 1 {
            end -= 1
            let candidate = (text.substring(to: end) + "…") as NSString
            if candidate.size(withAttributes: attributes).width <= width { return candidate }
        }
        return ""
    }
}
