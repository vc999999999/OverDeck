import AppKit
import ApplicationServices

// 私有 API：从 AXUIElement 拿 CGWindowID，比 CFHash 更稳（允许本地自用）
@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ identifier: UnsafeMutablePointer<CGWindowID>) -> AXError

/// AX 封装 + 坐标换算。
/// 三套坐标系：
///  - CGEvent.location / AX：全局左上原点（主屏左上角为 0,0）
///  - NSScreen / NSWindow：全局左下原点（主屏左下角为 0,0）
///  换算：nsY = 主屏高度 - cgY
enum WindowAX {

    /// 主屏（origin == .zero 的那块）高度，用于 Y 轴翻转
    static var primaryHeight: CGFloat {
        if let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) {
            return primary.frame.height
        }
        return NSScreen.screens.first?.frame.height ?? 0
    }

    /// CG/AX 点 → NS 点
    static func nsPoint(fromCG p: CGPoint) -> CGPoint {
        CGPoint(x: p.x, y: primaryHeight - p.y)
    }

    /// NS 矩形 → AX 矩形（左上原点）
    static func axRect(fromNS r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    /// AX 矩形 → NS 矩形（左下原点）
    static func nsRect(fromAX r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    /// 光标（CG 坐标）所在屏幕
    static func screen(atCG p: CGPoint) -> NSScreen? {
        let ns = nsPoint(fromCG: p)
        return NSScreen.screens.first(where: { $0.frame.contains(ns) }) ?? NSScreen.main
    }

    // MARK: - 属性读取

    static func copyAttribute(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success else { return nil }
        return value
    }

    static func role(of element: AXUIElement) -> String? {
        copyAttribute(element, kAXRoleAttribute) as? String
    }

    static func pid(of element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success else { return nil }
        return pid
    }

    static func position(of element: AXUIElement) -> CGPoint? {
        guard let value = copyAttribute(element, kAXPositionAttribute) else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(value as! AXValue, .cgPoint, &point) else { return nil }
        return point
    }

    static func size(of element: AXUIElement) -> CGSize? {
        guard let value = copyAttribute(element, kAXSizeAttribute) else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(value as! AXValue, .cgSize, &size) else { return nil }
        return size
    }

    /// 窗口 frame（AX 左上原点坐标系）
    static func frame(of element: AXUIElement) -> CGRect? {
        guard let p = position(of: element), let s = size(of: element) else { return nil }
        return CGRect(origin: p, size: s)
    }

    // MARK: - 属性写入

    static func setPosition(_ point: CGPoint, of element: AXUIElement) {
        var p = point
        guard let value = AXValueCreate(.cgPoint, &p) else { return }
        AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value)
    }

    static func setSize(_ size: CGSize, of element: AXUIElement) {
        var s = size
        guard let value = AXValueCreate(.cgSize, &s) else { return }
        AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value)
    }

    /// 经验顺序：先 position 再 size 再 position 一次
    /// （有些 App 先 size 会因最小尺寸限制失败）
    static func setFrame(_ rect: CGRect, of element: AXUIElement) {
        setPosition(rect.origin, of: element)
        setSize(rect.size, of: element)
        setPosition(rect.origin, of: element)
    }

    static func isSizeSettable(_ element: AXUIElement) -> Bool {
        var settable: DarwinBoolean = false
        let err = AXUIElementIsAttributeSettable(element, kAXSizeAttribute as CFString, &settable)
        return err == .success && settable.boolValue
    }

    static func isPositionSettable(_ element: AXUIElement) -> Bool {
        var settable: DarwinBoolean = false
        let err = AXUIElementIsAttributeSettable(element, kAXPositionAttribute as CFString, &settable)
        return err == .success && settable.boolValue
    }

    // MARK: - 窗口查找

    /// 当前聚焦窗口（systemWide → 聚焦 App → 聚焦窗口）
    static func focusedWindow() -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        if let appValue = copyAttribute(systemWide, kAXFocusedApplicationAttribute) {
            let appElement = appValue as! AXUIElement
            if let winValue = copyAttribute(appElement, kAXFocusedWindowAttribute) {
                return (winValue as! AXUIElement)
            }
        }
        // 兜底：用 frontmostApplication
        if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
            let appElement = AXUIElementCreateApplication(pid)
            if let winValue = copyAttribute(appElement, kAXFocusedWindowAttribute) {
                return (winValue as! AXUIElement)
            }
        }
        return nil
    }

    // MARK: - 窗口身份

    /// 稳定 key：优先 pid + CGWindowID，失败退回 pid + CFHash
    static func key(for element: AXUIElement) -> String {
        let pid = pid(of: element) ?? 0
        var windowID: CGWindowID = 0
        if _AXUIElementGetWindow(element, &windowID) == .success, windowID != 0 {
            return "p\(pid)-w\(windowID)"
        }
        return "p\(pid)-h\(CFHash(element))"
    }

    static func pidFromKey(_ key: String) -> pid_t? {
        guard key.hasPrefix("p"), let dash = key.firstIndex(of: "-") else { return nil }
        return pid_t(key[key.index(key.startIndex, offsetBy: 1)..<dash])
    }
}