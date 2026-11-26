import AppKit
import ApplicationServices

/// 整体锁定（位置 + 尺寸）：⌃⌥L 锁定当前聚焦窗口；AXObserver 监听
/// kAXResizedNotification + kAXMovedNotification，被改动（App 自己改 / 别的软件挪 /
/// 用户拖走）时自动回贴锁定 frame。isRestoring 防重入死循环。同一 pid 复用 observer。
///
/// 工具自身操作放行：
///  - 直达放大 / 拖拽贴靠等「单窗口持续改 frame」走 retargetIfLocked 更新锁定目标；
///  - tile / 收起等多窗口批量操作走 beginToolOperation/endToolOperation 时间窗放行
///    （批量期间 move/resize 通知可能延迟到达，单纯 per-call 标志挡不住）。
///
/// ⌥ 豁免：整体锁定的窗口被拖走时若按住 Option → 本次移动放行，窗口脱离整体
/// （清格子占用/贴靠记录/解锁）。判定用 CGEventSource.flagsState（tap 回调只监听鼠标事件，
/// flagsChanged 不在 mask 里，NSEvent.modifierFlags 在全局监听下不可靠）。
final class SizeLockManager {
    static let shared = SizeLockManager()
    private init() {}

    private struct Lock {
        let element: AXUIElement
        let frame: CGRect
        let key: String
    }
    private var locks: [pid_t: Lock] = [:]
    private var observers: [pid_t: AXObserver] = [:]
    private var isRestoring = false
    /// 工具批量操作放行窗口（key → 截止时间）；期间该窗口的 move/resize 通知不回贴
    private var toolOperationUntil: [String: CFAbsoluteTime] = [:]

    /// ⌥ 是否按住（豁免判定）。默认读 CGEventSource 会话 flags；单测注入替身用。
    var isOptionHeld: () -> Bool = {
        CGEventSource.flagsState(.combinedSessionState).contains(.maskAlternate)
    }


    /// 指定窗口当前的锁定 frame（nil = 未锁定）
    func lockedFrame(of element: AXUIElement) -> CGRect? {
        guard let pid = WindowAX.pid(of: element),
              let lock = locks[pid], lock.key == WindowAX.key(for: element) else { return nil }
        return lock.frame
    }

    /// 锁定/解锁当前聚焦窗口，返回锁定后的状态（nil = 无窗口可操作）
    @discardableResult
    func toggleLockForFocusedWindow() -> Bool? {
        guard let window = WindowAX.focusedWindow(),
              let pid = WindowAX.pid(of: window), pid != getpid(),
              WindowAX.isSizeSettable(window) else { return nil }
        let key = WindowAX.key(for: window)
        if let existing = locks[pid], existing.key == key {
            unlock(forKey: key)
            return false
        }
        guard let frame = WindowAX.frame(of: window) else { return nil }
        lock(element: window, pid: pid, frame: frame)
        return true
    }

    /// 锁定指定窗口位置+尺寸（toggleLockForFocusedWindow 和网格排列共用）
    func lock(element: AXUIElement, pid: pid_t, frame: CGRect) {
        // 同一 pid 只锁一个窗口：先解除旧的
        if let old = locks[pid] {
            removeNotification(pid: pid, element: old.element)
        }
        let key = WindowAX.key(for: element)
        locks[pid] = Lock(element: element, frame: frame, key: key)
        // 锁定动作紧随工具的 setFrame：放行落地余波，防止和 App 最小尺寸限制打架
        toolOperationUntil[key] = CFAbsoluteTimeGetCurrent() + 0.3
        ensureObserver(pid: pid)
        if let observer = observers[pid] {
            AXObserverAddNotification(observer, element, kAXResizedNotification as CFString, nil)
            AXObserverAddNotification(observer, element, kAXMovedNotification as CFString, nil)
        }
    }

    func unlock(forKey key: String) {
        for (pid, lock) in locks where lock.key == key {
            removeNotification(pid: pid, element: lock.element)
            locks.removeValue(forKey: pid)
        }
        toolOperationUntil.removeValue(forKey: key)
    }

    func unlockAll() {
        for (pid, lock) in locks {
            removeNotification(pid: pid, element: lock.element)
        }
        locks.removeAll()
        toolOperationUntil.removeAll()
    }

    func cleanup(pid: pid_t) {
        if let lock = locks[pid] {
            removeNotification(pid: pid, element: lock.element)
            locks.removeValue(forKey: pid)
            toolOperationUntil.removeValue(forKey: lock.key)
        }
        if let observer = observers[pid] {
            CFRunLoopRemoveSource(CFRunLoopGetMain(),
                                  AXObserverGetRunLoopSource(observer),
                                  .commonModes)
            observers.removeValue(forKey: pid)
        }
    }

    /// 工具自身改已锁定窗口的 frame（放大/缩回/拖拽贴靠）时，同步更新锁定目标
    func retargetIfLocked(element: AXUIElement, frame: CGRect) {
        guard let pid = WindowAX.pid(of: element),
              let lock = locks[pid], lock.key == WindowAX.key(for: element) else { return }
        locks[pid] = Lock(element: element, frame: frame, key: lock.key)
        toolOperationUntil[lock.key] = CFAbsoluteTimeGetCurrent() + 0.3
    }

    // MARK: - 工具批量操作放行（tile / 整体收起等多窗口动作）

    /// 批量操作开始：这些窗口的 move/resize 通知在窗口期内不回贴。
    /// 成对调用 endToolOperation（保留 0.3s 余波宽限，AX 通知可能延迟到达）。
    func beginToolOperation(forKeys keys: [String]) {
        let farFuture = CFAbsoluteTimeGetCurrent() + 10
        for key in keys { toolOperationUntil[key] = farFuture }
    }

    func endToolOperation() {
        let grace = CFAbsoluteTimeGetCurrent() + 0.3
        for (key, deadline) in toolOperationUntil where deadline > grace {
            toolOperationUntil[key] = grace
        }
    }

    private func removeNotification(pid: pid_t, element: AXUIElement) {
        if let observer = observers[pid] {
            AXObserverRemoveNotification(observer, element, kAXResizedNotification as CFString)
            AXObserverRemoveNotification(observer, element, kAXMovedNotification as CFString)
        }
    }

    private func ensureObserver(pid: pid_t) {
        guard observers[pid] == nil else { return }
        var observer: AXObserver?
        let err = AXObserverCreate(pid, { _, element, notification, _ in
            let name = notification as String
            guard name == (kAXResizedNotification as String)
                || name == (kAXMovedNotification as String) else { return }
            SizeLockManager.shared.handleFrameChange(of: element)
        }, &observer)
        guard err == .success, let observer else { return }
        observers[pid] = observer
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    private func handleFrameChange(of element: AXUIElement) {
        guard !isRestoring else { return }
        guard let pid = WindowAX.pid(of: element),
              let lock = locks[pid], lock.key == WindowAX.key(for: element) else { return }
        // 工具自身操作（放大/批量 tile/收起）放行
        if let until = toolOperationUntil[lock.key], CFAbsoluteTimeGetCurrent() < until { return }
        guard let current = WindowAX.frame(of: element) else { return }
        let tolerance: CGFloat = 2
        if abs(current.minX - lock.frame.minX) <= tolerance,
           abs(current.minY - lock.frame.minY) <= tolerance,
           abs(current.width - lock.frame.width) <= tolerance,
           abs(current.height - lock.frame.height) <= tolerance {
            return
        }
        // ⌥ 豁免：拖走时按住 Option → 放行本次移动，窗口脱离整体（格子置空 + 解锁）。
        // 先置 isRestoring 再 detach：unlock 会清掉放行时间窗，若解锁与摘除记录之间
        // 有迟到的 move/resize 通知插进来，会按旧锁定把窗口拽回去
        if isOptionHeld() {
            isRestoring = true
            AppState.shared.detachFromGrid(forKey: lock.key)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.isRestoring = false
            }
            return
        }
        // 整体回贴锁定 frame（位置+尺寸）。防重入：恢复动作自身触发的通知被 isRestoring 挡掉
        isRestoring = true
        WindowAX.setFrame(lock.frame, of: element)
        // App 的 move/resize 通知可能稍后才到，延迟一拍再解除标志
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.isRestoring = false
        }
    }
}