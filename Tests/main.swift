// OverDeck 单测：swift 解释/立即模式运行（EDR 杀新编译裸二进制，不落地产物）。
// JIT 下需要 app.run() 起真 runloop + DispatchQueue.main.asyncAfter 驱动异步段。
// 解释模式多文件只有首文件允许顶层语句，合并成单文件再跑：
//   SDK=$(xcrun --show-sdk-path)
//   awk 'FNR==1{print ""} {print}' Tests/main.swift \
//     $(ls Sources/*.swift | grep -v 'Sources/main.swift') > /tmp/overdeck-tests.swift
//   swift -sdk "$SDK" /tmp/overdeck-tests.swift
// 覆盖：网格规格/几何、放大缩回（自建测试窗口）、剪切板槽位队列语义。
import AppKit
import ApplicationServices

var failures = 0
var checks = 0
func expect(_ condition: Bool, _ label: String) {
    checks += 1
    if condition {
        print("  ✅ \(label)")
    } else {
        failures += 1
        print("  ❌ \(label)")
    }
}

// MARK: - 1. 网格规格与几何

print("[1] 网格几何")
let canvas = CGRect(x: 0, y: 25, width: 1728, height: 1055)
expect(GridTiler.gridSpec(forCount: 1) == (1, 1), "n=1 → 1x1")
expect(GridTiler.gridSpec(forCount: 2) == (2, 1), "n=2 → 2x1")
expect(GridTiler.gridSpec(forCount: 4) == (2, 2), "n=4 → 2x2")
expect(GridTiler.gridSpec(forCount: 7) == (3, 3), "n=7 → 3x3")
expect(GridTiler.gridSpec(forCount: 13) == (4, 4), "n=13 → 4x4")
let frames = GridTiler.cellFrames(forCount: 4, canvas: canvas)
expect(frames.count == 4, "n=4 生成 4 格")
expect(frames[0].minX == canvas.minX + 8 && frames[0].minY == canvas.minY + 8, "8px 外边距")
expect(frames[1].minX - frames[0].maxX == 8, "8px 格间距")
expect(frames[0].width == frames[3].width && frames[0].height == frames[3].height, "格子等尺寸")
expect(frames[3].maxX <= canvas.maxX - 8 + 1 && frames[3].maxY <= canvas.maxY - 8 + 1, "不越画布")
expect(GridTiler.cellFrames(forCount: 0, canvas: canvas).isEmpty, "n=0 空数组")

// MARK: - 2. 剪切板槽位队列语义（不触发合成按键，直接驱动内部状态）

print("[2] 剪切板槽位")
// paste 空槽只提示不崩溃
var hints: [String] = []
ClipboardSlots.shared.showHint = { hints.append($0) }
ClipboardSlots.shared.paste(slot: 1)
expect(hints.last?.contains("空的") == true, "空槽粘贴 → 提示")
expect(ClipboardSlots.shared.slots.count == 10, "固定 10 槽")
expect(ClipboardSlots.shared.slots.allSatisfy { $0 == nil }, "初始全空")
ClipboardSlots.shared.beginSlotSelection()
expect(ClipboardSlots.shared.isAwaitingSlot, "双击⌥进入等槽号窗口")
ClipboardSlots.shared.cancelSlotSelection()
expect(!ClipboardSlots.shared.isAwaitingSlot, "取消等槽号窗口")
ClipboardSlots.shared.clear()
expect(ClipboardSlots.shared.slots.allSatisfy { $0 == nil }, "清空槽位")

// MARK: - 3. OpenCode 原生信号状态机（直接驱动事件映射，不走网络）

print("[3] OpenCode 原生信号")
func ocEvent(_ type: String, _ data: [String: Any]) -> [String: Any] {
    ["type": type, "data": data]
}
let oc = OpenCodeStatus.shared
expect(oc.state == .unavailable, "初始未连接 → 不可用")
oc.handleEvent(ocEvent("session.execution.started", ["sessionID": "s1"]))
expect(oc.state == .busy, "execution.started → 运行中")
oc.handleEvent(ocEvent("permission.asked", ["sessionID": "s1", "id": "p1"]))
expect(oc.state == .waiting, "permission.asked → 等待授权（快照仍 running 也不误判）")
oc.handleEvent(ocEvent("permission.replied", ["sessionID": "s1", "requestID": "p1"]))
expect(oc.state == .busy, "permission.replied → 回到运行中")
oc.handleEvent(ocEvent("session.execution.succeeded", ["sessionID": "s1"]))
expect(oc.state == .idle, "execution.succeeded → 空闲（不补报成败）")
expect(oc.lastOutcome?.failed == false, "succeeded 记录完成闪现")
oc.handleEvent(ocEvent("session.execution.started", ["sessionID": "s1"]))
oc.handleEvent(ocEvent("session.execution.failed", ["sessionID": "s1", "error": ["type": "provider.no-route"]]))
expect(oc.state == .idle, "execution.failed → 空闲")
expect(oc.lastOutcome?.failed == true, "failed 记录失败闪现")
// 子会话独立活跃：父会话先结束，子会话还在跑 → 仍 busy
oc.handleEvent(ocEvent("session.execution.started", ["sessionID": "parent"]))
oc.handleEvent(ocEvent("session.execution.started", ["sessionID": "child"]))
oc.handleEvent(ocEvent("session.execution.succeeded", ["sessionID": "parent"]))
expect(oc.state == .busy, "父会话先结束、子会话在跑 → 仍运行中")
let outcomeBeforeInterrupt = oc.lastOutcome?.at
oc.handleEvent(ocEvent("session.execution.interrupted", ["sessionID": "child"]))
expect(oc.state == .idle, "interrupted 也清活跃")
expect(oc.lastOutcome?.at == outcomeBeforeInterrupt && oc.lastOutcome?.failed == false,
       "interrupted 不覆盖成败闪现")
// 子会话挂起权限 → 等待授权
oc.handleEvent(ocEvent("permission.asked", ["sessionID": "child", "id": "p2"]))
expect(oc.state == .waiting, "子会话等授权 → 等待授权")
oc.handleEvent(ocEvent("permission.rejected", ["sessionID": "child", "requestID": "p2"]))
expect(oc.state == .idle, "permission.rejected 清挂起")
// CardState 映射与呈现
expect(CardState(native: .unknown) == .unknown && CardState(native: .unavailable) == .unavailable,
       "原生未知/无服务独立成态（不映射为空闲）")
expect(CardState(cpu: .busy) == .busy && CardState(cpu: .idle) == .idle && CardState(cpu: .gone) == .gone,
       "CPU 三态映射不变")
expect(CardState.waiting.label == "等授权" && CardState.unknown.label == "未知", "状态文字")
oc.stop()
expect(oc.state == .unavailable, "stop → 不可用")

// MARK: - 4. 放大/缩回（自建测试窗口，app.run() 驱动）

print("[4] 放大/缩回")
setbuf(stdout, nil)

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

func finish() -> Never {
    print("")
    if failures == 0 {
        print("全部通过：\(checks) 项断言 ✅")
        exit(0)
    } else {
        print("失败 \(failures) / \(checks) 项 ❌")
        exit(1)
    }
}

func later(_ delay: TimeInterval, _ work: @escaping () -> Void) {
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
}

func runZoomTests() {
    guard AXIsProcessTrusted() else {
        print("  ⚠️ 无辅助功能权限，跳过 AX 窗口测试（几何/槽位测试已完成）")
        finish()
    }
    let homeAX = CGRect(x: 30, y: 60, width: 360, height: 260)
    let window = NSWindow(contentRect: WindowAX.nsRect(fromAX: homeAX),
                          styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.title = "OverDeck 测试窗"
    window.orderFrontRegardless()
    let appElement = AXUIElementCreateApplication(getpid())
    let axStart = CFAbsoluteTimeGetCurrent()
    func findElement(_ cont: @escaping (AXUIElement) -> Void) {
        if let value = WindowAX.copyAttribute(appElement, kAXWindowsAttribute),
           let windows = value as? [AXUIElement], let first = windows.first {
            cont(first)
            return
        }
        if CFAbsoluteTimeGetCurrent() - axStart > 3 {
            expect(false, "拿不到测试窗口 AX element")
            window.orderOut(nil)
            finish()
        }
        later(0.1) { findElement(cont) }
    }
    findElement { axWindow in
        guard let home = WindowAX.frame(of: axWindow) else {
            expect(false, "读不到测试窗口 frame")
            window.orderOut(nil)
            finish()
        }
        let big = CGRect(x: home.minX, y: home.minY, width: 900, height: 700)
        // 放大：记住格子原位
        ZoomManager.shared.zoom(element: axWindow, to: big, returnTo: home)
        later(0.3) {
            expect(ZoomManager.shared.isZoomed(axWindow), "zoom 注册放大态")
            let f1 = WindowAX.frame(of: axWindow)
            expect(f1.map { abs($0.width - 900) <= 2 && abs($0.height - 700) <= 2 } == true, "放大到目标尺寸")
            // 已占满目标：只注册不重复设 frame，仍可缩回
            ZoomManager.shared.zoom(element: axWindow, to: big, returnTo: home)
            expect(ZoomManager.shared.isZoomed(axWindow), "满屏目标仍注册放大态（可 toggle）")
            // 缩回格子原位
            ZoomManager.shared.restoreCurrent()
            later(0.3) {
                expect(!ZoomManager.shared.isZoomed(axWindow), "缩回后清除放大态")
                let f2 = WindowAX.frame(of: axWindow)
                expect(f2.map { abs($0.minX - home.minX) <= 2 && abs($0.minY - home.minY) <= 2
                    && abs($0.width - home.width) <= 2 && abs($0.height - home.height) <= 2 } == true,
                       "缩回到格子原位")
                window.orderOut(nil)
                finish()
            }
        }
    }
}

later(0.3) { runZoomTests() }
// 看门狗：异步链卡死也能退出，不留僵尸测试进程
later(30) {
    expect(false, "看门狗超时")
    finish()
}
app.run()