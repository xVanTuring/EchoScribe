import AppKit
import CoreGraphics

/// 「取词式」选窗口拾取器：盖一层覆盖全部屏幕的透明窗，十字光标跟随鼠标高亮光标下的窗口，
/// 点击回传该窗口所属进程的 pid（点空白或按 Esc 回传 nil = 取消）。
///
/// 只读窗口的 bounds + owner pid（`CGWindowListCopyWindowInfo`，不涉及像素，**不需要录屏权限**），
/// 再由调用方按 pid 匹配可采集的 `AudioProcess`。用于「快捷录制」：点哪个窗口就录哪个 App。
@MainActor
final class WindowPicker {
    private var overlay: NSWindow?
    private var retain: WindowPicker?          // 拾取期间自持，保证不被提前释放
    private var completion: ((pid_t?) -> Void)?

    /// 开始拾取。completion 在主线程回调：pid = 选中窗口所属进程；nil = 取消。
    func begin(_ completion: @escaping (pid_t?) -> Void) {
        self.completion = completion
        self.retain = self

        let frame = NSScreen.screens.reduce(CGRect.null) { $0.union($1.frame) }
        let window = PickerWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.level = .screenSaver
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.ignoresMouseEvents = false
        window.acceptsMouseMovedEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        let view = PickerView(frame: CGRect(origin: .zero, size: frame.size))
        view.originOffset = frame.origin
        view.onPick = { [weak self] pid in self?.finish(pid) }
        view.onCancel = { [weak self] in self?.finish(nil) }
        window.contentView = view

        self.overlay = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
    }

    private func finish(_ pid: pid_t?) {
        overlay?.orderOut(nil)
        overlay = nil
        let c = completion
        completion = nil
        retain = nil
        c?(pid)
    }
}

/// borderless 窗默认不能成为 key，重写放行——否则收不到 Esc / mouseMoved。
private final class PickerWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private final class PickerView: NSView {
    var onPick: ((pid_t) -> Void)?
    var onCancel: (() -> Void)?
    /// 覆盖窗（= 各屏 union）的 NS 全局原点，用于把 CG 全局坐标换算到本视图坐标。
    var originOffset: CGPoint = .zero

    private let highlightView = NSView()
    private let hint = HintView()

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { false }   // 底左原点

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        highlightView.wantsLayer = true
        highlightView.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.22).cgColor
        highlightView.layer?.borderColor = NSColor.controlAccentColor.cgColor
        highlightView.layer?.borderWidth = 3
        highlightView.layer?.cornerRadius = 6
        highlightView.isHidden = true
        addSubview(highlightView)

        addSubview(hint)
        layoutHint()

        window?.acceptsMouseMovedEvents = true
        addTrackingArea(NSTrackingArea(rect: bounds,
                                       options: [.mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
        updateHighlight()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func mouseMoved(with event: NSEvent) {
        NSCursor.crosshair.set()
        updateHighlight()
    }

    override func mouseEntered(with event: NSEvent) { NSCursor.crosshair.set() }

    override func mouseDown(with event: NSEvent) {
        if let info = Self.windowUnderCursor() {
            onPick?(info.pid)
        } else {
            onCancel?()          // 点在空白/桌面上 = 取消
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onCancel?() }   // Esc
    }
    override func cancelOperation(_ sender: Any?) { onCancel?() }

    private func updateHighlight() {
        guard let info = Self.windowUnderCursor() else {
            highlightView.isHidden = true
            return
        }
        let ns = Self.cgToNS(info.bounds)
        highlightView.frame = CGRect(x: ns.origin.x - originOffset.x,
                                     y: ns.origin.y - originOffset.y,
                                     width: ns.width, height: ns.height)
        highlightView.isHidden = false
    }

    /// 提示条固定在主屏顶部偏上、水平居中（换算到本视图坐标）。
    private func layoutHint() {
        hint.fitToContent()
        let mainFrame = NSScreen.main?.frame ?? NSScreen.screens.first?.frame ?? bounds
        let centerX = mainFrame.midX - originOffset.x
        let topY = (mainFrame.maxY - 120) - originOffset.y
        hint.setFrameOrigin(CGPoint(x: centerX - hint.frame.width / 2, y: topY))
    }

    // MARK: - CoreGraphics 查询 / 坐标换算

    /// CG 全局（左上原点，原点在主屏左上）→ NS 全局（左下原点，原点在主屏左下）。
    static func cgToNS(_ cg: CGRect) -> CGRect {
        let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.main?.frame.height ?? 0
        return CGRect(x: cg.origin.x, y: primaryHeight - cg.origin.y - cg.height, width: cg.width, height: cg.height)
    }

    /// 光标下最前面的普通窗口（跳过本 App 自己、菜单栏/Dock 等非 0 图层、以及过小的辅助窗）。
    static func windowUnderCursor() -> (pid: pid_t, bounds: CGRect)? {
        let mouse = NSEvent.mouseLocation
        let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.main?.frame.height ?? 0
        let cgPoint = CGPoint(x: mouse.x, y: primaryHeight - mouse.y)

        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return nil }
        let mypid = getpid()
        for info in list {   // 前→后顺序
            guard let pidNum = info[kCGWindowOwnerPID as String] as? NSNumber else { continue }
            let pid = pidNum.int32Value
            if pid == mypid { continue }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            if layer != 0 { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else { continue }
            if bounds.width < 40 || bounds.height < 40 { continue }
            if bounds.contains(cgPoint) { return (pid, bounds) }
        }
        return nil
    }
}

/// 覆盖层顶部的操作提示条（深色圆角胶囊 + 说明文字）。
private final class HintView: NSView {
    private let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.72).cgColor
        layer?.cornerRadius = 10

        label.stringValue = String(localized: "Click a window to record it · Esc to cancel")
        label.font = .systemFont(ofSize: 14, weight: .medium)
        label.textColor = .white
        label.isBezeled = false
        label.drawsBackground = false
        label.isEditable = false
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError() }

    func fitToContent() {
        label.sizeToFit()
        let padX: CGFloat = 16, padY: CGFloat = 9
        label.setFrameOrigin(CGPoint(x: padX, y: padY))
        setFrameSize(CGSize(width: label.frame.width + padX * 2, height: label.frame.height + padY * 2))
    }
}
