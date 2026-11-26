import AppKit

/// 半透明蓝色圆角预览框：不拦截鼠标、不抢焦点
final class OverlayPanel {
    private let panel: NSPanel
    private let box: NSView
    private var shownFrame: CGRect = .zero

    init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered,
                        defer: false)
        panel.level = .floating
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false

        box = NSView(frame: panel.contentView?.bounds ?? .zero)
        box.wantsLayer = true
        box.layer?.cornerRadius = 12
        box.layer?.backgroundColor = NSColor.systemBlue.withAlphaComponent(0.22).cgColor
        box.layer?.borderColor = NSColor.systemBlue.withAlphaComponent(0.75).cgColor
        box.layer?.borderWidth = 2
        box.autoresizingMask = [.width, .height]
        panel.contentView = box
    }

    /// 显示/移动预览。frame 传 AX 坐标矩形，内部换算成 NS 坐标。
    func show(axFrame: CGRect) {
        let nsFrame = WindowAX.nsRect(fromAX: axFrame).insetBy(dx: 4, dy: 4)
        if panel.isVisible && nsFrame.equalTo(shownFrame) { return }
        shownFrame = nsFrame
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = panel.isVisible ? 0.12 : 0.08
            panel.animator().alphaValue = 1
            panel.animator().setFrame(nsFrame, display: true)
        }
        if !panel.isVisible {
            panel.setFrame(nsFrame, display: false)
            panel.orderFrontRegardless()
            panel.alphaValue = 1
        }
    }

    func hide() {
        guard panel.isVisible else { return }
        shownFrame = .zero
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.12
            panel.animator().alphaValue = 0
        }, completionHandler: { [panel] in
            if panel.alphaValue == 0 {
                panel.orderOut(nil)
            }
        })
    }
}