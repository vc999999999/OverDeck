import AppKit
import Carbon.HIToolbox

/// ⌃1~9 直达热键（Carbon RegisterEventHotKey，系统级拦截）：
/// 按 ⌃N 前置并放大第 N 格（GridTiler.jumpToCell），再按同一数字缩回。
/// Control+数字 系统和其他 App 几乎不用，无冲突。
final class CmdNumberHotKeys {
    static let shared = CmdNumberHotKeys()
    private init() {}

    private var refs: [EventHotKeyRef?] = []
    private var handler: EventHandlerRef?
    /// 状态栏提示（AppDelegate 注入）
    var showHint: ((String) -> Void)?

    private static let signature: OSType = 0x4F56_444B // 'OVDK'

    func start() {
        guard refs.isEmpty else { return }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                      eventKind: UInt32(kEventHotKeyPressed))
        let installStatus = InstallEventHandler(GetApplicationEventTarget(), hotKeyCallback, 1,
                                                &eventType, nil, &handler)
        guard installStatus == noErr else {
            NSLog("OverDeck: InstallEventHandler 失败 (\(installStatus))")
            return
        }
        // 主键盘区 1~9 的 keyCode（与 AppDelegate.numberKeyCodes 一致，不含小键盘）
        let keyCodes: [UInt32] = [
            UInt32(kVK_ANSI_1), UInt32(kVK_ANSI_2), UInt32(kVK_ANSI_3),
            UInt32(kVK_ANSI_4), UInt32(kVK_ANSI_5), UInt32(kVK_ANSI_6),
            UInt32(kVK_ANSI_7), UInt32(kVK_ANSI_8), UInt32(kVK_ANSI_9),
        ]
        for (index, keyCode) in keyCodes.enumerated() {
            var ref: EventHotKeyRef?
            let hotKeyID = EventHotKeyID(signature: Self.signature, id: UInt32(index + 1))
            let status = RegisterEventHotKey(keyCode, UInt32(controlKey), hotKeyID,
                                             GetApplicationEventTarget(), 0, &ref)
            if status == noErr {
                refs.append(ref)
            } else {
                NSLog("OverDeck: 注册 ⌃\(index + 1) 失败 (\(status))")
                refs.append(nil)
            }
        }
    }

    func stop() {
        for ref in refs {
            if let ref { UnregisterEventHotKey(ref) }
        }
        refs = []
        if let handler {
            RemoveEventHandler(handler)
            self.handler = nil
        }
    }

    fileprivate func handle(id: Int) {
        if GridTiler.jumpToCell(id) == .invalid {
            showHint?("没有第 \(id) 格（先 ⌃⌥G 排列）")
        }
    }
}

/// C 函数指针回调：不能捕获上下文，走单例
private func hotKeyCallback(_ nextHandler: EventHandlerCallRef?,
                            _ event: EventRef?,
                            _ userData: UnsafeMutableRawPointer?) -> OSStatus {
    var hotKeyID = EventHotKeyID()
    guard GetEventParameter(event, EventParamName(kEventParamDirectObject),
                            EventParamType(typeEventHotKeyID), nil,
                            MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID) == noErr else {
        return OSStatus(eventNotHandledErr)
    }
    CmdNumberHotKeys.shared.handle(id: Int(hotKeyID.id))
    return noErr
}