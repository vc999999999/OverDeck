import AppKit
import Carbon.HIToolbox

/// OverDeck 全部系统级热键（Carbon RegisterEventHotKey，任何 App 前台都生效）：
///  ⌃1~9   放大第 N 格 / 再按缩回（GridTiler.jumpToCell）
///  ⌃G     一键网格排列
///  ⌃`     整组窗口抬到最前
///  ⌃⌥1~9,0 粘贴第 1~10 槽到光标处（存槽 = 双击 ⌥，AppDelegate tap 检测）
/// 键位设计：全 ⌃ 家族单手可按；避开 ⌘数字（切标签）、⌥数字（特殊字符）、
/// ⌃F（文本光标右移）、⌃⇧（部分 App 占用）；⌃⌥ 仅 VoiceOver 使用。
final class HotKeys {
    static let shared = HotKeys()
    private init() {}

    private var refs: [EventHotKeyRef?] = []
    private var handler: EventHandlerRef?
    /// 菜单动作 / 状态栏提示（AppDelegate 注入）
    var tileAction: (() -> Void)?
    var frontAction: (() -> Void)?
    var showHint: ((String) -> Void)?

    private static let signature: OSType = 0x4F56_444B // 'OVDK'

    // id 分配：1~9 直达；10 排列；11 前置；20 存槽；21~30 取槽 1~10
    private static let tileID = 10
    private static let frontID = 11
    private static let pasteBaseID = 20 // 21~30

    func start() {
        guard refs.isEmpty else { return }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                      eventKind: UInt32(kEventHotKeyPressed))
        guard InstallEventHandler(GetApplicationEventTarget(), hotKeyCallback, 1,
                                  &eventType, nil, &handler) == noErr else {
            NSLog("OverDeck: InstallEventHandler 失败")
            return
        }
        // ⌃1~9 直达
        let digits: [UInt32] = [
            UInt32(kVK_ANSI_1), UInt32(kVK_ANSI_2), UInt32(kVK_ANSI_3),
            UInt32(kVK_ANSI_4), UInt32(kVK_ANSI_5), UInt32(kVK_ANSI_6),
            UInt32(kVK_ANSI_7), UInt32(kVK_ANSI_8), UInt32(kVK_ANSI_9),
        ]
        for (index, keyCode) in digits.enumerated() {
            register(keyCode: keyCode, modifiers: UInt32(controlKey), id: index + 1)
        }
        // ⌃G 排列 / ⌃` 前置
        register(keyCode: UInt32(kVK_ANSI_G), modifiers: UInt32(controlKey), id: Self.tileID)
        register(keyCode: UInt32(kVK_ANSI_Grave), modifiers: UInt32(controlKey), id: Self.frontID)
        // ⌃⌥1~9,0 取槽 1~10
        for (index, keyCode) in (digits + [UInt32(kVK_ANSI_0)]).enumerated() {
            register(keyCode: keyCode, modifiers: UInt32(controlKey | optionKey), id: Self.pasteBaseID + index + 1)
        }
    }

    private func register(keyCode: UInt32, modifiers: UInt32, id: Int) {
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: UInt32(id))
        let status = RegisterEventHotKey(keyCode, modifiers, hotKeyID,
                                         GetApplicationEventTarget(), 0, &ref)
        if status != noErr {
            NSLog("OverDeck: 注册热键 id=\(id) 失败 (\(status))")
        }
        refs.append(status == noErr ? ref : nil)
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
        switch id {
        case 1...9:
            if GridTiler.jumpToCell(id) == .invalid {
                showHint?("没有第 \(id) 格（先 ⌃G 排列）")
            }
        case Self.tileID:
            tileAction?()
        case Self.frontID:
            frontAction?()
        case (Self.pasteBaseID + 1)...(Self.pasteBaseID + 10):
            ClipboardSlots.shared.paste(slot: id - Self.pasteBaseID)
        default:
            break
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
    HotKeys.shared.handle(id: Int(hotKeyID.id))
    return noErr
}