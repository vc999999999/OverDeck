// OverDeck 单测：swift 解释/立即模式运行（EDR 杀新编译裸二进制，不落地产物）。
// JIT 下 RunLoop.pump 收不到 AXObserver / asyncAfter 回调，
// [3] 段必须 app.run() 起真 runloop + DispatchQueue.main.asyncAfter 驱动（探针已验证）。
// 解释模式多文件只有首文件允许顶层语句，稳妥起见合并成单文件再跑
// （awk 顺带补上部分源文件缺失的行尾换行，避免 }import 粘连；
//  走 driver 而非 -frontend 直调：JIT 的 ObjC 类符号要靠 driver 自动链接框架）：
//   SDK=$(xcrun --show-sdk-path)
//   awk 'FNR==1{print ""} {print}' Tests/main.swift \
//     $(ls Sources/*.swift | grep -v 'Sources/main.swift') > /tmp/overdeck-tests.swift
//   swift -sdk "$SDK" /tmp/overdeck-tests.swift
// 覆盖：无缝几何精确贴合（3 种 n）、格子分配、相邻格判定、
//       整体锁定回贴（自建测试窗口 AX 挪走 → 500ms 内回贴）、⌥ 豁免不拽回、
//       工具自身操作放行（retarget / 批量时间窗）、脱离后自由移动。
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

// MARK: - 1. 无缝几何：相邻格子边坐标像素级相等 + 精确覆盖画布

print("[1] 无缝几何（seamless：gap=0 margin=0 纯切分）")
let canvas = CGRect(x: 0, y: 25, width: 1728, height: 1055)  // 非整除尺寸，检验舍入
for n in [2, 3, 4] {
    let frames = GridTiler.cellFrames(forCount: n, canvas: canvas, preset: .seamless)
    let (cols, rows) = GridTiler.gridSpec(forCount: n)
    expect(frames.count == cols * rows, "n=\(n) 格子数 \(cols)x\(rows)")
    // 首格从画布原点开始（无内缩），末列/末行贴到画布对边
    expect(frames[0].minX == canvas.minX && frames[0].minY == canvas.minY, "n=\(n) 无外边距")
    expect(frames[cols - 1].maxX == canvas.maxX, "n=\(n) 末列贴右边界")
    expect(frames[(rows - 1) * cols].maxY == canvas.maxY, "n=\(n) 末行贴下边界")
    // 相邻格子共享边坐标严格相等（无缝的核心断言）
    var seamsOK = true
    for row in 0..<rows {
        for col in 0..<cols {
            let f = frames[row * cols + col]
            if col + 1 < cols {
                let right = frames[row * cols + col + 1]
                if f.maxX != right.minX || f.minY != right.minY || f.height != right.height { seamsOK = false }
            }
            if row + 1 < rows {
                let below = frames[(row + 1) * cols + col]
                if f.maxY != below.minY || f.minX != below.minX || f.width != below.width { seamsOK = false }
            }
        }
    }
    expect(seamsOK, "n=\(n) 相邻边坐标严格相等（无缝隙无重叠）")
    // 面积守恒：切分不丢像素
    let areaSum = frames.reduce(CGFloat(0)) { $0 + $1.width * $1.height }
    expect(abs(areaSum - canvas.width * canvas.height) < 0.5, "n=\(n) 面积精确覆盖画布")
    // 显式传入非 0 gap/margin 也被无缝模式强制归零
    let forced = GridTiler.cellFrames(forCount: n, canvas: canvas, preset: .seamless, gap: 8, margin: 8)
    expect(forced == frames, "n=\(n) gap/margin 参数被强制归零")
}
// 常规预设行为保留（有间距、有外边距）
let uniform = GridTiler.cellFrames(forCount: 4, canvas: canvas, preset: .uniform)
expect(uniform[0].minX == canvas.minX + 8 && uniform[0].maxX != uniform[1].minX, "均匀预设保留 8px 间距/边距")
expect(AppState.LayoutPreset.uniform.title == "均匀网格" && AppState.LayoutPreset.seamless.title == "无缝整体",
       "预设标题（默认仍为均匀）")
expect(AppState.LayoutPreset(rawValue: "seamless") == .seamless
       && AppState.LayoutPreset(rawValue: "不存在") == nil,
       "预设 rawValue 持久化往返")

// MARK: - 2. 格子分配 / 相邻格纯函数回归

print("[2] 格子分配与相邻格")
let items = ["a", "b", "c"]
let slots = GridTiler.assignToCells(items: items, cellCount: 4, bundleID: { $0 }, assignment: [2: "a"])
expect(slots == ["b", "c", "a", nil], "分配表优先 + 勾选顺序填空位")
let u4 = GridTiler.cellFrames(forCount: 4, canvas: canvas, preset: .uniform)
expect(GridTiler.adjacentCellIndex(from: 0, direction: .right, frames: u4) == 1, "2x2 左上右邻=右上")
expect(GridTiler.adjacentCellIndex(from: 0, direction: .down, frames: u4) == 2, "2x2 左上左下相邻")

// MARK: - 3. 整体锁定回贴 / ⌥ 豁免 / 工具放行（自建测试窗口，app.run() 驱动）

print("[3] 整体锁定（位置+尺寸）")
setbuf(stdout, nil)

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

/// 看门狗定位卡点用
var currentStage = "启动"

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

/// 异步轮询等条件成立（最多 timeout 秒），回调实际耗时（nil = 超时）。
/// 不用 RunLoop.pump：JIT 下只有 app.run() 的真 runloop 能派发 AXObserver 回调。
func waitUntil(_ timeout: TimeInterval,
               _ condition: @escaping () -> Bool,
               _ done: @escaping (TimeInterval?) -> Void) {
    let start = CFAbsoluteTimeGetCurrent()
    func poll() {
        if condition() { done(CFAbsoluteTimeGetCurrent() - start); return }
        if CFAbsoluteTimeGetCurrent() - start >= timeout { done(nil); return }
        later(0.02, poll)
    }
    poll()
}

/// [3] 各步共享的测试上下文（自建小窗，不碰用户 agent 窗口）
final class LockTestContext {
    let window: NSWindow
    let axWindow: AXUIElement
    let target: CGRect
    let key: String
    init(window: NSWindow, axWindow: AXUIElement, target: CGRect, key: String) {
        self.window = window
        self.axWindow = axWindow
        self.target = target
        self.key = key
    }
}

func runLockTests() {
    guard AXIsProcessTrusted() else {
        print("  ⚠️ 无辅助功能权限，跳过 AX 回贴测试（几何测试已完成）")
        finish()
    }
    currentStage = "等待测试窗口 AX 注册"
    // 测试窗口放屏幕左上角小尺寸，不抢焦点、不碰用户窗口。
    // 必须用 AX 坐标定位在屏幕上方：后续用例都是 AX minY 正向偏移（往下挪），
    // 若贴屏幕底边创建，NSWindow 会把越界 frame 钳制回屏内 → 目标 frame 落不了地。
    let homeAX = CGRect(x: 30, y: 60, width: 360, height: 260)
    let window = NSWindow(contentRect: WindowAX.nsRect(fromAX: homeAX),
                          styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.title = "OverDeck 测试窗"
    window.orderFrontRegardless()
    let appElement = AXUIElementCreateApplication(getpid())
    // JIT 宿主进程 AX 注册可能慢：异步轮询等窗口出现（最多 3s）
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
        guard let target = WindowAX.frame(of: axWindow) else {
            expect(false, "读不到测试窗口 frame")
            window.orderOut(nil)
            finish()
        }
        let key = WindowAX.key(for: axWindow)
        // 注册进 AppState（⌥ 豁免脱离链路需要）
        AppState.shared.noteSnap(element: axWindow, currentFrame: target, snappedFrame: target)
        AppState.shared.rebuildGrid(cells: [AppState.GridCell(frame: target, key: key)])
        step3a(LockTestContext(window: window, axWindow: axWindow, target: target, key: key))
    }
}

// 3a. AX 挪走（模拟用户拖走/别的软件挪动）→ 500ms 内位置+尺寸回贴
func step3a(_ c: LockTestContext) {
    currentStage = "3a 回贴"
    SizeLockManager.shared.isOptionHeld = { false }
    SizeLockManager.shared.lock(element: c.axWindow, pid: getpid(), frame: c.target)
    later(0.4) {  // 等 lock 自带 0.3s 落地余波过期
        let moved = CGRect(x: c.target.minX + 180, y: c.target.minY + 120,
                           width: c.target.width + 90, height: c.target.height + 60)
        WindowAX.setFrame(moved, of: c.axWindow)
        waitUntil(0.5, {
            WindowAX.frame(of: c.axWindow).map { GridTiler.frameMatches($0, c.target) } == true
        }) { elapsed in
            expect(elapsed != nil,
                   "3a AX 挪走+改尺寸 → 500ms 内整体回贴（实际 \(elapsed.map { String(format: "%.0fms", $0 * 1000) } ?? "超时")）")
            later(0.3) { step3b(c) }  // 等回贴的防重入标志解除（0.15s 延迟一拍）
        }
    }
}

// 3b. 工具自身操作放行：retargetIfLocked（放大/贴靠链路）后不被拽回
func step3b(_ c: LockTestContext) {
    currentStage = "3b retarget 放行"
    let toolTarget = CGRect(x: c.target.minX + 60, y: c.target.minY + 40, width: 500, height: 380)
    WindowAX.setFrame(toolTarget, of: c.axWindow)
    SizeLockManager.shared.retargetIfLocked(element: c.axWindow, frame: toolTarget)
    later(0.6) {
        expect(WindowAX.frame(of: c.axWindow).map { GridTiler.frameMatches($0, toolTarget) } == true,
               "3b retargetIfLocked 放行工具改 frame（不回贴旧目标）")
        expect(SizeLockManager.shared.lockedFrame(of: c.axWindow) == toolTarget,
               "3b 锁定目标已更新为新 frame")
        step3c(c, toolTarget: toolTarget)
    }
}

// 3c. 批量操作时间窗放行（tile/收起链路）；结束后外部挪动恢复回贴
func step3c(_ c: LockTestContext, toolTarget: CGRect) {
    currentStage = "3c 批量时间窗"
    let batchTarget = CGRect(x: c.target.minX + 20, y: c.target.minY + 10, width: 420, height: 300)
    SizeLockManager.shared.beginToolOperation(forKeys: [c.key])
    WindowAX.setFrame(batchTarget, of: c.axWindow)
    later(0.25) {
        expect(WindowAX.frame(of: c.axWindow).map { GridTiler.frameMatches($0, batchTarget) } == true,
               "3c beginToolOperation 窗口期内不回贴")
        SizeLockManager.shared.endToolOperation()
        later(0.5) {
            // 时间窗结束后外部挪动仍会被拽回（锁定目标还是 toolTarget）
            let moved = CGRect(x: c.target.minX + 180, y: c.target.minY + 120,
                               width: c.target.width + 90, height: c.target.height + 60)
            WindowAX.setFrame(moved, of: c.axWindow)
            waitUntil(0.5, {
                WindowAX.frame(of: c.axWindow).map { GridTiler.frameMatches($0, toolTarget) } == true
            }) { elapsed in
                expect(elapsed != nil, "3c 时间窗结束后恢复整体锁定")
                later(0.3) { step3d(c) }  // 等回贴的防重入标志解除（0.15s 延迟一拍）
            }
        }
    }
}

// 3d. ⌥ 豁免：按住 Option 挪走 → 不拽回 + 脱离整体（解锁、格子置空、贴靠记录清除）
func step3d(_ c: LockTestContext) {
    currentStage = "3d ⌥ 豁免"
    SizeLockManager.shared.isOptionHeld = { true }
    let escape = CGRect(x: c.target.minX + 220, y: c.target.minY + 160, width: 460, height: 340)
    WindowAX.setFrame(escape, of: c.axWindow)
    later(0.7) {
        expect(WindowAX.frame(of: c.axWindow).map { GridTiler.frameMatches($0, escape) } == true,
               "3d ⌥ 豁免挪走 → 不拽回")
        expect(SizeLockManager.shared.lockedFrame(of: c.axWindow) == nil,
               "3d ⌥ 豁免后已解锁")
        expect(AppState.shared.gridIndex(forKey: c.key) == nil,
               "3d ⌥ 豁免后格子置空（脱离整体）")
        expect(AppState.shared.snapRecord(forKey: c.key) == nil,
               "3d ⌥ 豁免后贴靠记录清除")
        step3e(c)
    }
}

// 3e. 脱离后自由移动：松开 ⌥ 再挪也不会有任何回贴
func step3e(_ c: LockTestContext) {
    currentStage = "3e 自由移动"
    SizeLockManager.shared.isOptionHeld = { false }
    let free = CGRect(x: c.target.minX + 260, y: c.target.minY + 200, width: 480, height: 360)
    WindowAX.setFrame(free, of: c.axWindow)
    later(0.4) {
        expect(WindowAX.frame(of: c.axWindow).map { GridTiler.frameMatches($0, free) } == true,
               "3e 脱离后自由移动（无 ⌥ 也不回贴）")
        step3f(c, frame: free)
    }
}

// 3f. 已占满目标 frame 的 zoom：不重复设 frame，但仍注册放大态（再按同数字能缩回）
func step3f(_ c: LockTestContext, frame: CGRect) {
    currentStage = "3f 满屏 zoom 注册"
    ZoomManager.shared.zoom(element: c.axWindow, to: frame)
    expect(ZoomManager.shared.zoomedKey == c.key,
           "3f frame 已等于目标时仍注册为放大中（无缝整屏格子可 toggle 缩回）")
    ZoomManager.shared.restoreCurrent()
    expect(ZoomManager.shared.zoomedKey == nil, "3f restoreCurrent 清除放大态")
    c.window.orderOut(nil)
    finish()
}

later(0.3) { runLockTests() }
// 看门狗：异步链任何一环卡死都能带卡点退出，不留僵尸测试进程
later(45) {
    expect(false, "看门狗超时（卡在：\(currentStage)）")
    finish()
}
app.run()
