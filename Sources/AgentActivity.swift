import AppKit

/// agent 运行状态采样（CPU 启发式，零权限）：
/// 每 1.5s 用 proc_pid_rusage / host_processor_info 取各 agent 进程 CPU 时间增量，
/// 连续高占用 = 正在跑（busy），回落到低 = 空闲等你（idle），进程没了 = 退出（gone）。
/// 判定用「两次采样间的 CPU 秒数 / 墙钟秒数」= 核占用率，阈值见 busyThreshold。
/// 说明：这是启发式——渲染动画/索引也吃 CPU，可能误判；趋势（停下来等我了）较可靠。
final class AgentActivity {
    static let shared = AgentActivity()
    private init() {}

    enum State {
        /// 正在跑（CPU 持续占用）
        case busy
        /// 空闲，可能在等你输入
        case idle
        /// 应用已退出
        case gone
    }

    /// bundleID → 状态
    private(set) var states: [String: State] = [:]
    /// 状态变化回调（主线程）
    var onChange: (() -> Void)?

    /// 核占用率阈值：> 12% 视为在干活（单核百分比，多核可 > 1）
    private let busyThreshold = 0.12
    /// 连续几次低采样才判 idle（防抖：生成中的短暂停顿不算结束）
    private let idleStreakNeeded = 2

    private var timer: Timer?
    /// pid → (上次 CPU 总秒数, 上次采样时刻)
    private var lastSample: [pid_t: (cpu: Double, at: CFAbsoluteTime)] = [:]
    private var idleStreak: [String: Int] = [:]

    func start() {
        if AppState.shared.openCodeSignalEnabled {
            OpenCodeStatus.shared.onChange = { [weak self] in self?.onChange?() }
            OpenCodeStatus.shared.start()
        }
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.sample()
        }
        sample()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        OpenCodeStatus.shared.stop()
        OpenCodeStatus.shared.onChange = nil
    }

    private func sample() {
        var next: [String: State] = [:]
        var seenPIDs = Set<pid_t>()
        for app in ManagedApps.shared.selectedRunningApps() {
            guard let bundleID = app.bundleIdentifier else { continue }
            let pid = app.processIdentifier
            seenPIDs.insert(pid)
            let now = CFAbsoluteTimeGetCurrent()
            guard let cpu = Self.cpuSeconds(pid: pid) else {
                next[bundleID] = .gone
                continue
            }
            defer { lastSample[pid] = (cpu, now) }
            guard let last = lastSample[pid], now > last.at else {
                // 首次采样没有增量，先按 idle 显示
                next[bundleID] = states[bundleID] ?? .idle
                continue
            }
            let rate = (cpu - last.cpu) / (now - last.at)
            if rate > busyThreshold {
                idleStreak[bundleID] = 0
                next[bundleID] = .busy
            } else {
                let streak = (idleStreak[bundleID] ?? 0) + 1
                idleStreak[bundleID] = streak
                next[bundleID] = streak >= idleStreakNeeded ? .idle : (states[bundleID] ?? .idle)
            }
        }
        // 勾选但没运行的应用 → gone（Touch Bar 上显示灰点占位）
        for bundleID in ManagedApps.shared.selectedOrder where next[bundleID] == nil {
            next[bundleID] = .gone
        }
        lastSample = lastSample.filter { seenPIDs.contains($0.key) }
        if next != states {
            states = next
            onChange?()
        }
    }

    /// 进程累计 CPU 时间（用户+系统，秒）
    private static func cpuSeconds(pid: pid_t) -> Double? {
        var usage = rusage_info_v2()
        let ok = withUnsafeMutablePointer(to: &usage) { ptr in
            proc_pid_rusage(pid, RUSAGE_INFO_V2, UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: rusage_info_t?.self))
        }
        guard ok == 0 else { return nil }
        return Double(usage.ri_user_time + usage.ri_system_time) / 1_000_000_000
    }
}