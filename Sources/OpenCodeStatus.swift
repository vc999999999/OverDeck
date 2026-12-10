import Foundation

/// OpenCode 原生状态信号（可选适配，默认关）：
/// 从 ~/.local/state/opencode/service.json 发现本机后台服务（url/pid/password），
/// Basic 鉴权读 GET /api/session/active 快照 + 订阅 GET /api/event SSE。
/// 协议要点（Issue #1 实测，服务 2.3.2）：
/// - 快照只含 {type:"running"}；等待授权/失败在快照中不可见，必须靠事件；
/// - SSE 契约 volatile：断线期间事件不补发，重连后必须重读快照；
///   快照缺席只能判「没在跑」（空闲），不得补报成功/失败；
/// - 子会话独立进快照且父会话可先结束 → 任一会话活跃即 busy，不做父子聚合；
/// - 等待授权可用 GET /api/session/:id/permission 兜底（重连后恢复挂起请求）。
final class OpenCodeStatus: NSObject, URLSessionDataDelegate {
    static let shared = OpenCodeStatus()

    enum State {
        /// 有会话在跑（含子会话）
        case busy
        /// 有会话挂起权限请求，等你授权
        case waiting
        /// 快照里没有活跃会话
        case idle
        /// 服务在但信号断开/过期，判不了
        case unknown
        /// 本机没有 OpenCode 后台服务
        case unavailable
    }

    private(set) var state: State = .unavailable
    /// 最近一次执行终结（succeeded/failed），供展示层短暂闪现「完成/失败」
    private(set) var lastOutcome: (failed: Bool, at: CFAbsoluteTime)?
    /// 状态变化回调（主线程）
    var onChange: (() -> Void)?

    private struct Service {
        let url: URL
        let pid: pid_t
        let authHeader: String
    }

    private var service: Service?
    private var session: URLSession?
    private var sseTask: URLSessionDataTask?
    private var sseBuffer = Data()
    private var sseConnected = false
    /// SSE 心跳 15s 一次；45s 无任何字节视为连接死亡
    private var lastSSEActivity = CFAbsoluteTimeGetCurrent()

    private var activeIDs: Set<String> = []
    private var pendingPermissions: [String: Set<String>] = [:]
    private var snapshotPending = false
    private var permissionFetchInFlight = false
    private var permissionFetchAgain = false
    private var retryDelay: TimeInterval = 1

    private var discoveryTimer: Timer?
    private var watchdogTimer: Timer?

    private static let busyEventTypes: Set<String> = [
        "session.execution.started",
    ]
    private static let doneEventTypes: Set<String> = [
        "session.execution.succeeded", "session.execution.failed", "session.execution.interrupted",
    ]

    // MARK: - 生命周期（主线程调用）

    func start() {
        guard discoveryTimer == nil else { return }
        discover()
        discoveryTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.discover()
        }
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.watchdog()
        }
    }

    func stop() {
        discoveryTimer?.invalidate()
        discoveryTimer = nil
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        teardownConnection()
        service = nil
        update(.unavailable)
    }

    // MARK: - 服务发现

    private func discover() {
        let found = Self.readService()
        // 服务重启（pid/url 变化）→ 重连；文件消失或服务进程退出 → 不可用
        if let found {
            if let old = service, old.pid != found.pid || old.url != found.url {
                teardownConnection()
                service = nil
            }
            if service == nil {
                service = found
                retryDelay = 1
                connect()
            }
        } else if service != nil {
            teardownConnection()
            service = nil
            update(.unavailable)
        }
    }

    private static func readService() -> Service? {
        let path = NSString(string: "~/.local/state/opencode/service.json").expandingTildeInPath
        guard let data = FileManager.default.contents(atPath: path),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let urlString = obj["url"] as? String,
              let url = URL(string: urlString),
              let pidNumber = obj["pid"] as? Int,
              let password = obj["password"] as? String else { return nil }
        let pid = pid_t(pidNumber)
        guard kill(pid, 0) == 0 else { return nil }
        let token = Data("opencode:\(password)".utf8).base64EncodedString()
        return Service(url: url, pid: pid, authHeader: "Basic \(token)")
    }

    // MARK: - 连接与恢复

    private func connect() {
        guard let service else { return }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3600
        config.timeoutIntervalForResource = 0
        let session = URLSession(configuration: config, delegate: self, delegateQueue: .main)
        self.session = session
        sseBuffer.removeAll()
        lastSSEActivity = CFAbsoluteTimeGetCurrent()
        var request = URLRequest(url: service.url.appendingPathComponent("api/event"))
        request.setValue(service.authHeader, forHTTPHeaderField: "Authorization")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let task = session.dataTask(with: request)
        sseTask = task
        task.resume()
        // 断线重连后状态先标未知，快照读回来才恢复
        update(.unknown)
        fetchSnapshot()
    }

    private func teardownConnection() {
        sseTask?.cancel()
        sseTask = nil
        session?.invalidateAndCancel()
        session = nil
        sseConnected = false
        activeIDs = []
        pendingPermissions = [:]
        snapshotPending = false
        lastOutcome = nil
    }

    private func connectionLost() {
        guard service != nil else { return }
        teardownConnection()
        update(.unknown)
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 30)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.service != nil, self.sseTask == nil else { return }
            self.connect()
        }
    }

    private func watchdog() {
        guard sseConnected, CFAbsoluteTimeGetCurrent() - lastSSEActivity > 45 else { return }
        connectionLost()
    }

    // MARK: - 快照与挂起权限

    private func fetchSnapshot() {
        guard let service, let session, !snapshotPending else { return }
        snapshotPending = true
        var request = URLRequest(url: service.url.appendingPathComponent("api/session/active"))
        request.setValue(service.authHeader, forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 10
        session.dataTask(with: request) { [weak self] data, _, error in
            guard let self else { return }
            self.snapshotPending = false
            guard self.service != nil else { return }
            guard let data, error == nil,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let active = obj["data"] as? [String: Any] else {
                self.connectionLost()
                return
            }
            self.retryDelay = 1
            self.activeIDs = Set(active.keys)
            // 活跃会话逐个查挂起权限（重连后恢复「等待授权」的唯一途径）
            self.permissionFetchAgain = false
            self.fetchPermissions(ids: Array(active.keys))
        }.resume()
    }

    private func fetchPermissions(ids: [String]) {
        guard let service, let session else { return }
        guard !permissionFetchInFlight else {
            permissionFetchAgain = true
            return
        }
        guard let id = ids.first else {
            recompute()
            return
        }
        permissionFetchInFlight = true
        var request = URLRequest(url: service.url.appendingPathComponent("api/session/\(id)/permission"))
        request.setValue(service.authHeader, forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 10
        session.dataTask(with: request) { [weak self] data, _, _ in
            guard let self else { return }
            self.permissionFetchInFlight = false
            guard self.service != nil else { return }
            if let data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let list = obj["data"] as? [[String: Any]], !list.isEmpty {
                let requestIDs = Set(list.compactMap { $0["id"] as? String })
                if !requestIDs.isEmpty { self.pendingPermissions[id] = requestIDs }
            }
            if self.permissionFetchAgain {
                self.permissionFetchAgain = false
                self.fetchSnapshot()
            } else {
                self.fetchPermissions(ids: Array(ids.dropFirst()))
            }
        }.resume()
    }

    // MARK: - SSE（URLSessionDataDelegate，主队列）

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            completionHandler(.cancel)
            connectionLost()
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lastSSEActivity = CFAbsoluteTimeGetCurrent()
        sseBuffer.append(data)
        while let range = sseBuffer.firstRange(of: Data([0x0A])) {
            let lineData = sseBuffer.subdata(in: sseBuffer.startIndex..<range.lowerBound)
            sseBuffer.removeSubrange(sseBuffer.startIndex..<range.upperBound)
            guard let line = String(data: lineData, encoding: .utf8) else { continue }
            if line.hasPrefix("data:") {
                let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if let obj = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] {
                    handleEvent(obj)
                }
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard task === sseTask, service != nil else { return }
        if let error = error as NSError?, error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled {
            return
        }
        connectionLost()
    }

    // MARK: - 事件映射（内部逻辑，单测直接驱动）

    func handleEvent(_ event: [String: Any]) {
        sseConnected = true
        guard let type = event["type"] as? String,
              let data = event["data"] as? [String: Any] else { return }
        if type == "server.connected" {
            fetchSnapshot()
            return
        }
        guard let sessionID = data["sessionID"] as? String else { return }
        switch type {
        case "permission.asked":
            if let requestID = data["id"] as? String {
                pendingPermissions[sessionID, default: []].insert(requestID)
                recompute()
            }
        case "permission.replied", "permission.rejected":
            if let requestID = data["requestID"] as? String {
                pendingPermissions[sessionID]?.remove(requestID)
                if pendingPermissions[sessionID]?.isEmpty == true {
                    pendingPermissions[sessionID] = nil
                }
                recompute()
            }
        default:
            if Self.busyEventTypes.contains(type) {
                activeIDs.insert(sessionID)
                recompute()
            } else if Self.doneEventTypes.contains(type) {
                activeIDs.remove(sessionID)
                pendingPermissions[sessionID] = nil
                if type != "session.execution.interrupted" {
                    lastOutcome = (failed: type == "session.execution.failed", at: CFAbsoluteTimeGetCurrent())
                }
                recompute()
            }
        }
    }

    private func recompute() {
        guard sseConnected else { return }
        let waiting = pendingPermissions.contains { !$0.value.isEmpty }
        let next: State = waiting ? .waiting : (activeIDs.isEmpty ? .idle : .busy)
        update(next)
    }

    private func update(_ next: State) {
        guard next != state else { return }
        state = next
        onChange?()
    }
}