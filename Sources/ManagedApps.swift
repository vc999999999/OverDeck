import AppKit

/// 管理的应用：勾选哪些 App 参与一键网格排列，按 bundleIdentifier 持久化到 UserDefaults。
/// 数组顺序 = 勾选顺序，是未指定格子分配时的格子填充顺序。
/// 应用退出后保留选择，下次启动仍然生效。
final class ManagedApps {
    static let shared = ManagedApps()
    private static let defaultsKey = "ManagedAppBundleIDs"
    private init() {
        selectedOrder = UserDefaults.standard.stringArray(forKey: Self.defaultsKey) ?? []
    }

    /// 已勾选的 bundleID，按勾选先后排列（先勾的排前面）
    private(set) var selectedOrder: [String]

    var selected: Set<String> { Set(selectedOrder) }

    func isSelected(_ bundleID: String) -> Bool {
        selectedOrder.contains(bundleID)
    }

    func toggle(_ bundleID: String) {
        if let index = selectedOrder.firstIndex(of: bundleID) {
            selectedOrder.remove(at: index)
        } else {
            selectedOrder.append(bundleID)
        }
        UserDefaults.standard.set(selectedOrder, forKey: Self.defaultsKey)
    }

    /// 当前运行中的 regular 应用（排除自己），按应用名排序保证菜单显示稳定
    func runningRegularApps() -> [NSRunningApplication] {
        let myPID = getpid()
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != myPID }
            .sorted {
                ($0.localizedName ?? "").localizedStandardCompare($1.localizedName ?? "") == .orderedAscending
            }
    }

    /// 已勾选且正在运行的应用，按勾选顺序（格子分配的 fallback 填充顺序）
    func selectedRunningApps() -> [NSRunningApplication] {
        var running: [String: NSRunningApplication] = [:]
        for app in runningRegularApps() {
            guard let bundleID = app.bundleIdentifier else { continue }
            if running[bundleID] == nil { running[bundleID] = app }
        }
        return selectedOrder.compactMap { running[$0] }
    }

    /// 显示名：运行中取应用名，退化的取 bundleID 尾段
    func displayName(for bundleID: String) -> String {
        if let app = NSWorkspace.shared.runningApplications
            .first(where: { $0.bundleIdentifier == bundleID }) {
            return app.localizedName ?? bundleID
        }
        return bundleID.components(separatedBy: ".").last ?? bundleID
    }
}