import AppKit
import ApplicationServices

/// 全局共享状态：网格格子映射。单例，不过度设计。
final class AppState {
    static let shared = AppState()
    private init() {
        Self.migrateLegacyDefaults()
    }

    /// 改名 OverDeck 前的旧 bundle id（com.local.windowtiler）域一次性迁移（勾选应用等）
    private static func migrateLegacyDefaults() {
        let marker = "LegacyDefaultsMigrated"
        guard !UserDefaults.standard.bool(forKey: marker),
              let legacy = UserDefaults.standard.persistentDomain(forName: "com.local.windowtiler") else { return }
        for (key, value) in legacy where UserDefaults.standard.object(forKey: key) == nil {
            UserDefaults.standard.set(value, forKey: key)
        }
        UserDefaults.standard.set(true, forKey: marker)
    }

    /// agent 状态监测（默认开）：菜单栏状态点常驻 + Touch Bar（OverDeck 前台时）
    var agentStatusEnabled = UserDefaults.standard.object(forKey: "AgentStatusEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(agentStatusEnabled, forKey: "AgentStatusEnabled") }
    }

    /// OpenCode 原生状态信号（可选，默认关）：开启后 OpenCode 卡片用服务事件判态，其余应用仍走 CPU 估算
    var openCodeSignalEnabled = UserDefaults.standard.object(forKey: "OpenCodeSignalEnabled") as? Bool ?? false {
        didSet { UserDefaults.standard.set(openCodeSignalEnabled, forKey: "OpenCodeSignalEnabled") }
    }

    // MARK: - 网格格子映射（⌃1~9 直达）

    /// 一个格子：目标 frame + 占用窗口（nil = 空格）。
    /// 数组下标 = 格子序号 - 1（GridTiler.tile() 的排列顺序，含空格子）。
    struct GridCell {
        let frame: CGRect
        var element: AXUIElement?
    }

    private(set) var gridCells: [GridCell] = []

    var gridCellCount: Int { gridCells.count }

    /// tile 时整体重建（含空格子）
    func rebuildGrid(cells: [GridCell]) {
        gridCells = cells
    }

    func clearGrid() {
        gridCells.removeAll()
    }

    /// 第 n 格（1 起）；越界返回 nil
    func gridCell(number n: Int) -> GridCell? {
        guard n >= 1, n <= gridCells.count else { return nil }
        return gridCells[n - 1]
    }

    /// 应用退出：清掉该 pid 的格子占用（格子几何保留）
    func removeOccupants(forPID pid: pid_t) {
        for index in gridCells.indices {
            if let element = gridCells[index].element, WindowAX.pid(of: element) == pid {
                gridCells[index].element = nil
            }
        }
    }

    /// 定期弱校验：窗口已关闭 / AX 属性拿不到 → 格子置空
    func prune() {
        for index in gridCells.indices {
            if let element = gridCells[index].element, WindowAX.position(of: element) == nil {
                gridCells[index].element = nil
            }
        }
    }
}