import AppKit
import Carbon.HIToolbox

/// 编号剪切板槽位（固定 10 个位置，仅内存）：
/// 存：选中内容后**双击 ⌥**（AppDelegate tap 检测）→ 进入 0.6s 等槽号窗口 →
///     按数字 N（0=10 号槽，tap 拦截不进输入框）→ 合成 ⌘C → 读剪切板写入 N 号槽（覆盖）。
/// 取：**⌃⌥+数字（0=10 号槽）**（HotKeys.swift Carbon 注册）→ 写回剪切板 + 合成 ⌘V。
final class ClipboardSlots {
    static let shared = ClipboardSlots()
    private init() {}

    /// 固定 10 槽，nil = 空
    private(set) var slots: [String?] = Array(repeating: nil, count: 10)
    /// 状态栏提示（AppDelegate 注入）
    var showHint: ((String) -> Void)?

    /// 双击 ⌥ 后的等槽号窗口截止时间；期间裸数字被 tap 拦截作为槽号
    private(set) var awaitingSlotUntil: CFAbsoluteTime = 0
    private var captureWork: DispatchWorkItem?

    var isAwaitingSlot: Bool { CFAbsoluteTimeGetCurrent() < awaitingSlotUntil }

    /// 双击 ⌥：开等槽号窗口，提示按数字
    func beginSlotSelection() {
        awaitingSlotUntil = CFAbsoluteTimeGetCurrent() + 0.6
        showHint?("存入哪个槽？按 1~9、0")
    }

    func cancelSlotSelection() {
        awaitingSlotUntil = 0
    }

    /// 等槽号窗口内收到数字 N：合成 ⌘C → 等 App 写剪切板 → 覆盖 N 号槽
    func capture(toSlot n: Int) {
        awaitingSlotUntil = 0
        captureWork?.cancel()
        let pb = NSPasteboard.general
        let before = pb.changeCount
        postCommandKey(CGKeyCode(kVK_ANSI_C))
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.captureWork = nil
            // changeCount 没变 = 没有选中内容/App 未响应
            guard pb.changeCount != before else {
                self.showHint?("没有选中内容，未存入槽位")
                return
            }
            guard let text = pb.string(forType: .string),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                self.showHint?("剪切板不是文本，未存入槽位")
                return
            }
            self.slots[n - 1] = text
            self.showHint?("已存入 \(n) 号槽")
        }
        captureWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    /// 槽 n（1 起）内容写回剪切板 + 合成 ⌘V 贴到当前光标处
    func paste(slot n: Int) {
        guard slots.indices.contains(n - 1), let text = slots[n - 1] else {
            showHint?("\(n) 号槽是空的（双击 ⌥ + \(n == 10 ? "0" : "\(n)") 存入）")
            return
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        // 稍等一拍再 ⌘V，确保 pasteboard 写入对目标 App 可见
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.postCommandKey(CGKeyCode(kVK_ANSI_V))
        }
    }

    func clear() {
        slots = Array(repeating: nil, count: 10)
        showHint?("槽位已清空")
    }

    /// 合成 ⌘+key 的 keyDown/keyUp（需要辅助功能权限）
    private func postCommandKey(_ keyCode: CGKeyCode) {
        let source = CGEventSource(stateID: .combinedSessionState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else { return }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cgSessionEventTap)
        up.post(tap: .cgSessionEventTap)
    }
}