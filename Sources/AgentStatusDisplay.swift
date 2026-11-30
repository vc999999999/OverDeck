import AppKit

/// agent 状态显示（两路，同一份 AgentActivity 采样）：
///  1. 菜单栏图标右侧状态点 —— 任何 App 前台都常驻可见
///  2. Touch Bar 系统模态 bar —— 私有类方法 presentSystemModalTouchBar:systemTrayItemIdentifier:
///     强制常驻显示，不受「App 必须前台」限制（Pock/MTMR 同款路径）。
///     无 Touch Bar 的机器该 selector 不生效，第 1 路照常工作。
/// 黄=正在跑、绿=空闲等你、灰=已退出。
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

    // 私有类方法：系统模态呈现/撤销（常驻 Touch Bar，不要求 App 前台）
    private static let presentSel = NSSelectorFromString("presentSystemModalTouchBar:systemTrayItemIdentifier:")
    private static let dismissSel = NSSelectorFromString("dismissSystemModalTouchBar:")

    /// 菜单栏绘制回调（AppDelegate 注入：重画状态栏图标）
    var redrawStatusItem: (() -> Void)?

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
        AgentActivity.shared.stop()
        AgentActivity.shared.onChange = nil
        dismissModalTouchBar()
        NSApp.touchBar = nil
        bar = nil
        item = nil
        redrawStatusItem?()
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
        redrawStatusItem?()
    }

    /// 按勾选顺序的 agent 卡片数据（名称/图标/状态）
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
            return AgentCard(name: name, icon: icon,
                             state: AgentActivity.shared.states[bundleID] ?? .gone)
        }
    }

    /// 按勾选顺序的状态列表（未运行的显示灰点占位）
    func orderedStates() -> [AgentActivity.State] {
        ManagedApps.shared.selectedOrder.map { AgentActivity.shared.states[$0] ?? .gone }
    }

    var isActive: Bool { running }

    func touchBar(_ touchBar: NSTouchBar, makeItemForIdentifier identifier: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        identifier == Self.itemIdentifier ? item : nil
    }
}

/// 状态点行：等距圆点，黄=busy、绿=idle、灰=gone。
/// Touch Bar 与菜单栏共用同一套配色；菜单栏尺寸更小。
final class AgentDotsView: NSView {
    var states: [AgentActivity.State] = [] {
        didSet {
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    private let dotSize: CGFloat = 10
    private let spacing: CGFloat = 7
    private let padding: CGFloat = 8

    override var intrinsicContentSize: NSSize {
        let n = max(1, states.count)
        let width = padding * 2 + CGFloat(n) * dotSize + CGFloat(n - 1) * spacing
        return NSSize(width: width, height: 30)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !states.isEmpty else { return }
        let totalWidth = CGFloat(states.count) * dotSize + CGFloat(states.count - 1) * spacing
        var x = (bounds.width - totalWidth) / 2
        let y = (bounds.height - dotSize) / 2
        for state in states {
            AgentDotsView.color(for: state).setFill()
            NSBezierPath(ovalIn: NSRect(x: x, y: y, width: dotSize, height: dotSize)).fill()
            x += dotSize + spacing
        }
    }

    static func color(for state: AgentActivity.State) -> NSColor {
        switch state {
        case .busy: return .systemYellow
        case .idle: return .systemGreen
        case .gone: return NSColor.tertiaryLabelColor
        }
    }
}

/// 一张 agent 卡片的数据
struct AgentCard {
    let name: String
    let icon: NSImage?
    let state: AgentActivity.State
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
            AgentDotsView.color(for: .busy).withAlphaComponent(0.9).setStroke()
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
                      fraction: agent.state == .gone ? 0.4 : 1)
        }

        // 状态点
        let dotSide: CGFloat = 6
        let dotRect = NSRect(x: rect.maxX - 10, y: rect.midY - dotSide / 2,
                             width: dotSide, height: dotSide)
        AgentDotsView.color(for: agent.state).setFill()
        NSBezierPath(ovalIn: dotRect).fill()

        // 名称（截断到状态点前）
        let nameX = iconRect.maxX + 5
        let nameWidth = dotRect.minX - 5 - nameX
        let nameText = agent.name as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: agent.state == .gone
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
