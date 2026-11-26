import AppKit
import ApplicationServices

/// 全局共享状态：功能开关 + 贴靠记录。单例，不过度设计。
final class AppState {
    static let shared = AppState()
    private init() {
        Self.migrateLegacyDefaults()
    }

    /// 改名 OverDeck 前的旧 bundle id（com.local.windowtiler）域一次性迁移，
    /// 勾选应用/布局/格子分配等设置在改名后不丢
    private static func migrateLegacyDefaults() {
        let marker = "LegacyDefaultsMigrated"
        guard !UserDefaults.standard.bool(forKey: marker),
              let legacy = UserDefaults.standard.persistentDomain(forName: "com.local.windowtiler") else { return }
        for (key, value) in legacy where UserDefaults.standard.object(forKey: key) == nil {
            UserDefaults.standard.set(value, forKey: key)
        }
        UserDefaults.standard.set(true, forKey: marker)
    }

    // MARK: - 功能开关

    var dragSnapEnabled = true

    /// 排列后整体锁定（位置+尺寸，默认开，UserDefaults 持久化）。
    /// 旧键 LockAfterTileEnabled（只锁尺寸）的值自动迁移为新键的初值。
    var lockAfterTileEnabled = UserDefaults.standard.object(forKey: "GroupLockAfterTileEnabled") as? Bool
        ?? UserDefaults.standard.object(forKey: "LockAfterTileEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(lockAfterTileEnabled, forKey: "GroupLockAfterTileEnabled") }
    }

    /// 整体收起状态（⌃⌥H）：true = 格子里的窗口已全部最小化。不持久化（重启后窗口状态未知）。
    var groupCollapsed = false

    // MARK: - 布局预设与格子分配（UserDefaults 持久化）

    /// 格子几何布局预设：GridTiler.cellFrames
    enum LayoutPreset: String, CaseIterable {
        /// 均匀网格：n≤4 → 2x2 等（默认）
        case uniform
        /// 无缝整体：gap=0、margin=0，格子精确切分画布，相邻边框像素级贴合（拼接大屏）
        case seamless

        var title: String {
            switch self {
            case .uniform: return "均匀网格"
            case .seamless: return "无缝整体"
            }
        }

        /// 无缝整体：纯切分无内缩
        var isSeamless: Bool { self == .seamless }
    }

    /// 已删除的旧预设（mainSide/mainBottom）rawValue 读不回 → 自动落回均匀网格
    var layoutPreset: LayoutPreset = LayoutPreset(rawValue: UserDefaults.standard.string(forKey: "LayoutPreset") ?? "") ?? .uniform {
        didSet { UserDefaults.standard.set(layoutPreset.rawValue, forKey: "LayoutPreset") }
    }

    /// 格子分配：格子下标（0 起）→ bundleID。nil/未分配的应用按勾选顺序填空位。
    private(set) var gridAssignment: [Int: String] = {
        guard let dict = UserDefaults.standard.dictionary(forKey: "GridAssignment") as? [String: String] else { return [:] }
        var result: [Int: String] = [:]
        for (key, value) in dict {
            if let index = Int(key) { result[index] = value }
        }
        return result
    }()

    func assignCell(_ index: Int, bundleID: String?) {
        if let bundleID {
            // 同一应用只能占一格：清掉它在其他格子的旧分配
            for (key, value) in gridAssignment where value == bundleID {
                gridAssignment.removeValue(forKey: key)
            }
            gridAssignment[index] = bundleID
        } else {
            gridAssignment.removeValue(forKey: index)
        }
        var dict: [String: String] = [:]
        for (key, value) in gridAssignment { dict[String(key)] = value }
        UserDefaults.standard.set(dict, forKey: "GridAssignment")
    }

    // MARK: - 贴靠记录

    struct SnapRecord {
        let element: AXUIElement
        let pid: pid_t
        /// 第一次贴靠前的 frame（AX 坐标），供 ⌃⌥R 还原用
        let originalFrame: CGRect
        /// 最近一次贴靠后的目标 frame
        var snappedFrame: CGRect
    }

    private(set) var snaps: [String: SnapRecord] = [:]

    func snapRecord(for element: AXUIElement) -> SnapRecord? {
        snaps[WindowAX.key(for: element)]
    }

    /// 按 key 直查（CGWindowList 命中判定已有 key 时用，省去 AX 查询）
    func snapRecord(forKey key: String) -> SnapRecord? {
        snaps[key]
    }

    /// 记录一次贴靠。originalFrame 只在第一次贴靠时保留。
    func noteSnap(element: AXUIElement, currentFrame: CGRect, snappedFrame: CGRect) {
        let key = WindowAX.key(for: element)
        let pid = WindowAX.pid(of: element) ?? 0
        if var existing = snaps[key] {
            existing.snappedFrame = snappedFrame
            snaps[key] = existing
        } else {
            snaps[key] = SnapRecord(element: element, pid: pid,
                                    originalFrame: currentFrame, snappedFrame: snappedFrame)
        }
    }

    func removeSnap(forKey key: String) {
        snaps.removeValue(forKey: key)
        clearGridOccupant(forKey: key)
    }

    func removeSnaps(forPID pid: pid_t) {
        for (key, record) in snaps where record.pid == pid {
            snaps.removeValue(forKey: key)
            clearGridOccupant(forKey: key)
        }
    }

    /// 定期弱校验：窗口已关闭 / AX 属性拿不到 → 清理记录，并联动清理锁定与放大状态
    func prune() {
        for (key, record) in snaps {
            if WindowAX.position(of: record.element) == nil {
                snaps.removeValue(forKey: key)
                SizeLockManager.shared.unlock(forKey: key)
                ZoomManager.shared.forget(forKey: key)
            }
        }
        // 格子占用弱校验：记录没了 / 窗口失效 → 格子置空（格子几何保留，仍可交换进来）
        for index in gridCells.indices {
            guard let key = gridCells[index].key else { continue }
            if snaps[key] == nil {
                gridCells[index].key = nil
            } else if let element = gridCells[index].element,
                      WindowAX.position(of: element) == nil {
                gridCells[index].key = nil
            }
        }
    }

    // MARK: - 无缝布局读回偏差记录

    /// 一条读回偏差：目标 frame 设置后实际落地 frame 与之不符（App 最小尺寸等限制）。
    /// 每次 tile() 重建；布局菜单里逐条展示是哪个 App 贴不齐。
    struct TileMisfit {
        let name: String
        let target: CGRect
        let actual: CGRect

        /// 各边最大偏差（px）
        var maxDeviation: CGFloat {
            max(max(abs(actual.minX - target.minX), abs(actual.minY - target.minY)),
                max(abs(actual.width - target.width), abs(actual.height - target.height)))
        }

        var summary: String {
            "\(name)：目标 \(Int(target.width))×\(Int(target.height)) → 实际 \(Int(actual.width))×\(Int(actual.height))（偏差 \(Int(maxDeviation.rounded()))px，受该 App 窗口尺寸限制）"
        }
    }

    private(set) var tileMisfits: [TileMisfit] = []

    func setTileMisfits(_ misfits: [TileMisfit]) {
        tileMisfits = misfits
    }

    // MARK: - 网格格子映射（⌃1~9 直达 / ⌃⌥⇧方向键 交换）

    /// 一个格子：目标 frame + 占用窗口的 key（nil = 空格）。
    /// 数组下标 = 格子序号 - 1（GridTiler.tile() 的排列顺序，含空格子）。
    struct GridCell {
        let frame: CGRect
        var key: String?

        var element: AXUIElement? {
            key.flatMap { AppState.shared.snaps[$0]?.element }
        }
    }

    private(set) var gridCells: [GridCell] = []

    var gridCellCount: Int { gridCells.count }

    /// tile 时整体重建（含空格子）
    func rebuildGrid(cells: [GridCell]) {
        gridCells = cells
    }

    /// restoreAll / 没有可排列窗口时清空
    func clearGrid() {
        gridCells.removeAll()
    }

    /// 第 n 格（1 起）；越界返回 nil
    func gridCell(number n: Int) -> GridCell? {
        guard n >= 1, n <= gridCells.count else { return nil }
        return gridCells[n - 1]
    }

    /// 窗口 key 所在格子下标（0 起）；手动拖拽贴靠的窗口不在格子里 → nil
    func gridIndex(forKey key: String) -> Int? {
        gridCells.firstIndex { $0.key == key }
    }

    /// 互换两格的占用（frame 不动），并同步贴靠记录的 snappedFrame
    func swapGridOccupants(_ a: Int, _ b: Int) {
        guard gridCells.indices.contains(a), gridCells.indices.contains(b) else { return }
        let keyA = gridCells[a].key
        gridCells[a].key = gridCells[b].key
        gridCells[b].key = keyA
        syncSnappedFrame(at: a)
        syncSnappedFrame(at: b)
    }

    private func syncSnappedFrame(at index: Int) {
        guard let key = gridCells[index].key, var record = snaps[key] else { return }
        record.snappedFrame = gridCells[index].frame
        snaps[key] = record
    }

    private func clearGridOccupant(forKey key: String) {
        for index in gridCells.indices where gridCells[index].key == key {
            gridCells[index].key = nil
        }
    }

    /// ⌥ 豁免拖走 / 单个还原：把窗口从格子整体里摘出去（格子置空、贴靠记录清除、解锁），
    /// 窗口留在用户拖到的位置。格子几何保留，其他窗口仍可交换进来。
    func detachFromGrid(forKey key: String) {
        ZoomManager.shared.forget(forKey: key)
        SizeLockManager.shared.unlock(forKey: key)
        removeSnap(forKey: key)
    }
}