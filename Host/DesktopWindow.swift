import AppKit
import Virtualization

// Finder targets this container. Normal mouse and keyboard events still go to
// the VM view. Its frame always has the guest's aspect ratio, including when
// the host window is resized or enters full screen.
@MainActor
final class DesktopDropSurface: NSView {
    let display = VZVirtualMachineView()
    var acceptsDrop: () -> Bool = { false }
    var onDrop: ([URL], CGPoint) -> Bool = { _, _ in false }

    override init(frame: CGRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        addSubview(display)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let reported = display.virtualMachine?.graphicsDevices.first?.displays.first?.sizeInPixels ?? .zero
        let pixels = reported.width > 0 && reported.height > 0 ? reported : CGSize(width: 1280, height: 800)
        let scale = min(bounds.width / pixels.width, bounds.height / pixels.height)
        let width = pixels.width * scale, height = pixels.height * scale
        display.frame = CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
    }

    private func location(_ sender: NSDraggingInfo) -> CGPoint? {
        let point = convert(sender.draggingLocation, from: nil)
        let frame = display.frame
        guard acceptsDrop(), sender.draggingSourceOperationMask.contains(.copy),
              frame.width > 0, frame.height > 0, frame.contains(point) else { return nil }
        return CGPoint(x: (point.x - frame.minX) / frame.width, y: (frame.maxY - point.y) / frame.height)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        location(sender) == nil ? [] : .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { draggingEntered(sender) }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let point = location(sender), let items = sender.draggingPasteboard.pasteboardItems else { return false }
        // Ask AppKit for the file URLs themselves so Finder's access grants
        // survive the drop; reconstructing URLs from strings discards them.
        guard let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], urls.count == items.count else { return false }
        return onDrop(urls, point)
    }
}

@MainActor
final class DesktopWindow: NSObject, NSWindowDelegate, NSApplicationDelegate {
    private let window: NSWindow
    private let statusText = NSTextField(labelWithString: "正在启动 Debian")
    private let statusView = NSStackView()
    private let drops: URL
    private let clipboardFocus: (Bool) -> Void
    private var sharesClipboard: Bool
    private let onClose: () -> Void
    private var closing = false
    private var ready = false
    private var pendingDrop: String?
    private var dropInterrupted = false

    var isClipboardFocused: Bool { sharesClipboard && NSApp.isActive && window.isKeyWindow && !closing }

    init(vm: VZVirtualMachine, control: URL, clipboardEnabled: Bool, clipboardFocus: @escaping (Bool) -> Void,
         onClose: @escaping () -> Void) {
        self.drops = control.appendingPathComponent("drops", isDirectory: true)
        self.sharesClipboard = clipboardEnabled
        self.clipboardFocus = clipboardFocus
        self.onClose = onClose
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let visible = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1280, height: 800)
        let scale = min(1, visible.width * 0.92 / 1280, (visible.height - 60) / 800)
        let bounds = NSRect(x: 0, y: 0, width: 1280 * scale, height: 800 * scale)
        window = NSWindow(contentRect: bounds, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        super.init()
        app.delegate = self
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.title = "Claude 桌面 · Debian 正在启动"
        window.center()
        if clipboardEnabled {
            let toggle = NSButton(checkboxWithTitle: "同步剪贴板", target: self, action: #selector(toggleClipboard(_:)))
            toggle.state = .on
            toggle.toolTip = "仅在此窗口处于前台时共享文字和图片"
            toggle.sizeToFit()
            let accessory = NSTitlebarAccessoryViewController()
            accessory.view = toggle
            accessory.layoutAttribute = .right
            window.addTitlebarAccessoryViewController(accessory)
        }

        let content = DesktopDropSurface(frame: bounds)
        content.display.virtualMachine = vm
        // Let the registered container own Finder drops, including on SDKs
        // where attaching the VM installs drag types on its child view.
        content.display.unregisterDraggedTypes()
        content.acceptsDrop = { [weak self] in
            guard let self else { return false }
            return self.ready && !self.closing && self.pendingDrop == nil && self.window.attachedSheet == nil
        }
        content.onDrop = { [weak self] urls, point in self?.receiveDrop(urls, at: point) ?? false }
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.appearance = NSAppearance(named: .darkAqua)
        spinner.startAnimation(nil)
        statusText.textColor = .white
        statusView.orientation = .horizontal
        statusView.spacing = 10
        statusView.addArrangedSubview(spinner)
        statusView.addArrangedSubview(statusText)
        statusView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(statusView)
        NSLayoutConstraint.activate([
            statusView.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            statusView.centerYAnchor.constraint(equalTo: content.centerYAnchor)
        ])
        window.contentView = content
        window.makeFirstResponder(content.display)
    }

    func run() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        NSApp.run()
    }

    func showGuestStatus(_ event: String) {
        guard !closing else { return }
        if event.hasPrefix("DROP ") {
            let fields = event.split(separator: " ")
            guard fields.count == 3, let id = pendingDrop, fields[1] == id else { return }
            switch fields[2] {
            case "ACCEPTED":
                finishDrop(id)
                window.title = "Claude 桌面 · 文件已送达，请检查附件"
            case "SAVED":
                finishDrop(id)
                notify("文件已放入 Debian", detail: "在 Claude 中选择添加附件，按 Ctrl+L，输入 /run/gank-inbox/latest/ 选择文件。本次启动结束后会清理这些副本。")
            case "FAILED":
                finishDrop(id)
                notify("文件未送达", detail: "请检查沙盒空间，或缩小文件后重试。")
            default: break
            }
            return
        }
        let title: String
        switch event {
        case "DESKTOP_DISK": title = "正在准备新磁盘"
        case "DESKTOP_INSTALL": title = "首次启动，正在解包 Debian 系统"
        case "DESKTOP_DISPLAY": title = "正在启动 Debian 图形桌面"
        case "DESKTOP_PROXY_CHECK": title = "正在验证 Debian 的代理连接"
        case "DESKTOP_CLIENT":
            // X is available. Let the guest display its own prompts and accept input.
            statusView.isHidden = true
            title = "正在打开 Claude"
        case "READY":
            statusView.isHidden = true
            ready = true
            title = "Debian"
        case "DESKTOP_FAILED":
            statusView.isHidden = true
            title = "启动失败，请查看工作台日志"
        default: return
        }
        statusText.stringValue = title
        window.title = "Claude 桌面 · " + title
    }

    private func notify(_ title: String, detail: String) {
        guard !closing else { return }
        window.title = "Claude 桌面 · Debian"
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "好")
        alert.beginSheetModal(for: window)
    }

    private func receiveDrop(_ urls: [URL], at point: CGPoint) -> Bool {
        do {
            let drop = try DesktopDrop(urls: urls, location: point)
            let id = drop.id, directory = drops
            pendingDrop = id
            dropInterrupted = false
            let began = ProcessInfo.processInfo.systemUptime
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            window.title = "Claude 桌面 · 正在传入文件"
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let result = Result { try drop.stage(in: directory) }
                DispatchQueue.main.async { [weak self] in
                    Self.resolveDropFocus(since: began, sample: { [weak self] in
                        guard let self, self.pendingDrop == id, !self.closing else { return (false, true) }
                        return (self.window.isKeyWindow && NSApp.isActive, self.dropInterrupted)
                    }) { [weak self] attach in
                        defer { if let staging = try? result.get() { try? FileManager.default.removeItem(at: staging) } }
                        guard let self, self.pendingDrop == id, !self.closing else { return }
                        self.publishDrop(drop, result, attach: attach)
                    }
                }
            }
            return true
        } catch {
            notify("无法拖入文件", detail: error.localizedDescription)
            return false
        }
    }

    // Finder can still own keyboard focus when a small file finishes copying.
    // Allow AppKit's activation notification to arrive without blocking its event loop.
    static func resolveDropFocus(since start: TimeInterval, sample: @escaping () -> (front: Bool, interrupted: Bool),
                                 deliver: @escaping (Bool) -> Void) {
        let focus = sample()
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        if focus.front || focus.interrupted || elapsed >= 0.75 {
            deliver(focus.front && !focus.interrupted && elapsed < 5)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + min(0.05, 0.75 - elapsed)) {
                resolveDropFocus(since: start, sample: sample, deliver: deliver)
            }
        }
    }

    private func publishDrop(_ drop: DesktopDrop, _ result: Result<URL, Error>, attach: Bool) {
        let id = drop.id
        do {
            try drop.publish(try result.get(), attach: attach)
            window.title = "Claude 桌面 · 正在等待接收"
            DispatchQueue.main.asyncAfter(deadline: .now() + 75) { [weak self] in
                guard let self, self.pendingDrop == id else { return }
                self.finishDrop(id)
                self.notify("尚未收到投递确认", detail: "请先检查 Claude 的附件或 Debian 的 /run/gank-inbox/，再决定是否重新拖入。")
            }
        } catch {
            finishDrop(drop.id)
            let message = (error as? DesktopDropError)?.errorDescription ?? "无法暂存拖入的文件，请检查本机空间或重试。"
            notify("文件未送达", detail: message)
        }
    }

    private func finishDrop(_ id: String) {
        pendingDrop = nil
        try? FileManager.default.removeItem(at: drops.appendingPathComponent(id))
    }

    func windowDidBecomeKey(_ notification: Notification) { clipboardFocus(isClipboardFocused) }
    func windowDidResignKey(_ notification: Notification) {
        dropInterrupted = true
        clipboardFocus(false)
    }
    func windowDidResize(_ notification: Notification) { dropInterrupted = true }
    func applicationDidBecomeActive(_ notification: Notification) { clipboardFocus(isClipboardFocused) }
    func applicationDidResignActive(_ notification: Notification) {
        dropInterrupted = true
        clipboardFocus(false)
    }
    @objc private func toggleClipboard(_ sender: NSButton) {
        sharesClipboard = sender.state == .on
        clipboardFocus(isClipboardFocused)
    }

    private func requestClose() {
        guard !closing else { return }
        closing = true
        clipboardFocus(false)
        statusText.stringValue = "正在关闭 Debian"
        window.title = "Claude 桌面 · 正在关闭"
        onClose()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        requestClose()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        requestClose()
        return .terminateCancel
    }

    func finish() {
        closing = true
        clipboardFocus(false)
        window.delegate = nil
        window.close()
        NSApp.stop(nil)
        // stop() takes effect when the application receives its next event.
        if let wake = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                                         timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
            NSApp.postEvent(wake, atStart: true)
        }
    }
}
