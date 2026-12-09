import AppKit
import Virtualization

/// The view sends input only to the VM’s keyboard and pointing device.
@MainActor
final class DesktopWindow: NSObject, NSWindowDelegate, NSApplicationDelegate {
    private let window: NSWindow
    private let statusText = NSTextField(labelWithString: "正在启动 Debian")
    private let statusView = NSStackView()
    private let onClose: () -> Void
    private var closing = false

    init(vm: VZVirtualMachine, onClose: @escaping () -> Void) {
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

        let view = VZVirtualMachineView(frame: bounds)
        view.virtualMachine = vm
        let content = NSView(frame: bounds)
        view.autoresizingMask = [.width, .height]
        content.addSubview(view)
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
        window.makeFirstResponder(view)
    }

    func run() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        NSApp.run()
    }

    func showGuestStatus(_ event: String) {
        guard !closing else { return }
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
            title = "Debian"
        case "DESKTOP_FAILED":
            statusView.isHidden = true
            title = "启动失败，请查看工作台日志"
        default: return
        }
        statusText.stringValue = title
        window.title = "Claude 桌面 · " + title
    }

    private func requestClose() {
        guard !closing else { return }
        closing = true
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
