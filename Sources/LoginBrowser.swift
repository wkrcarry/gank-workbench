import AppKit
import ImageIO
import SwiftUI

struct BrowserFrame {
    let image: NSImage
    let width: Int
    let height: Int
    let origin: String
}

// Only the pinned endpoint is mutable and all access to it is under lock.
final class BrowserClient: @unchecked Sendable {
    private let stateDirectory: URL
    private let lock = NSLock()
    private var sessionPath: String?

    init(stateDirectory: URL) { self.stateDirectory = stateDirectory }

    // An already-open window must never send a queued keystroke to a newly
    // restarted VM if its state directory gets a new endpoint.
    private func connect() throws -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        let locator = stateDirectory.appendingPathComponent(BrowserSocket.endpointFile)
        guard let path = sessionPath ?? (try? String(contentsOf: locator, encoding: .utf8)),
              path.hasPrefix("/tmp/workbench-screen-"), path.hasSuffix("/session") else {
            throw BrowserChannelError("正在等待已联网的沙盒。请先在终端发起 Claude 登录。")
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw BrowserChannelError("本地浏览器通道不可用") }
        do {
            let result = try BrowserSocket.address(path) { Darwin.connect(fd, $0, $1) }
            guard result == 0, BrowserSocket.sameUser(fd) else { throw BrowserChannelError("已断开客机浏览器连接") }
            sessionPath = path
            BrowserSocket.configure(fd)
            return fd
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    func call(_ body: [String: Any]) throws -> [String: Any] {
        let fd = try connect()
        defer { Darwin.close(fd) }
        let request = try JSONSerialization.data(withJSONObject: body)
        guard request.count < BrowserSocket.maxRequest else { throw BrowserChannelError("单次输入过长，请分段粘贴") }
        try BrowserSocket.writeLine(request, to: fd)
        let data = try BrowserSocket.readLine(from: fd, limit: BrowserSocket.maxResponse)
        guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BrowserChannelError("无法读取客机浏览器响应")
        }
        guard value["ok"] as? Bool == true else {
            throw BrowserChannelError(String((value["error"] as? String ?? "客机浏览器尚未就绪").prefix(180)))
        }
        return value
    }

    func frame() throws -> BrowserFrame {
        let value = try call(["op": "frame"])
        guard let width = value["width"] as? Int, (16...1920).contains(width),
              let height = value["height"] as? Int, (16...1200).contains(height),
              let encoded = value["image"] as? String, let body = Data(base64Encoded: encoded),
              let source = CGImageSourceCreateWithData(body as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              props[kCGImagePropertyPixelWidth] as? Int == width, props[kCGImagePropertyPixelHeight] as? Int == height,
              let bitmap = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw BrowserChannelError("客机画面格式无效")
        }
        let site = (value["origin"] as? String).flatMap(URLComponents.init(string:))
        let origin: String
        if let scheme = site?.scheme, ["https", "http"].contains(scheme), let host = site?.host {
            origin = scheme + "://" + host + (site?.port.map { ":" + String($0) } ?? "")
        } else { origin = "客机内的登录页" }
        return BrowserFrame(image: NSImage(cgImage: bitmap, size: NSSize(width: width, height: height)),
                            width: width, height: height, origin: origin)
    }
}

@MainActor
private final class BrowserDisplayModel: ObservableObject {
    @Published var frame: BrowserFrame?
    @Published var status = "等待客机登录页…"
    private let client: BrowserClient
    private let inputs = DispatchQueue(label: "workbench.login.input")
    private let frames = DispatchQueue(label: "workbench.login.frames")

    init(_ directory: URL) { client = BrowserClient(stateDirectory: directory) }

    func refresh() async {
        let client = self.client
        let result: Result<BrowserFrame, Error> = await withCheckedContinuation { continuation in
            frames.async { continuation.resume(returning: Result { try client.frame() }) }
        }
        guard !Task.isCancelled else { return }
        switch result {
        case .success(let next): frame = next; status = next.origin
        case .failure(let error): frame = nil; status = error.localizedDescription
        }
    }

    func send(_ event: [String: Any]) {
        let client = self.client
        inputs.async {
            do { _ = try client.call(event) }
            catch {
                DispatchQueue.main.async { self.status = error.localizedDescription }
            }
        }
    }
}

struct BrowserSurface: NSViewRepresentable {
    let frame: BrowserFrame
    let send: ([String: Any]) -> Void

    final class Display: NSView {
        var frameData: BrowserFrame? { didSet { needsDisplay = true } }
        var send: (([String: Any]) -> Void)?
        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        private var viewport: NSRect {
            guard let image = frameData else { return .zero }
            let width = CGFloat(image.width), height = CGFloat(image.height)
            let scale = min(bounds.width / width, bounds.height / height)
            let size = NSSize(width: width * scale, height: height * scale)
            return NSRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                          width: size.width, height: size.height)
        }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.windowBackgroundColor.setFill()
            dirtyRect.fill()
            frameData?.image.draw(in: viewport, from: .zero, operation: .copy, fraction: 1,
                                  respectFlipped: true, hints: nil)
        }

        private func location(_ event: NSEvent) -> (Int, Int)? {
            let point = convert(event.locationInWindow, from: nil)
            let box = viewport
            guard let image = frameData, box.contains(point), box.width > 0, box.height > 0 else { return nil }
            let x = Int((point.x - box.minX) * CGFloat(image.width) / box.width)
            let y = Int((point.y - box.minY) * CGFloat(image.height) / box.height)
            return (min(image.width - 1, x), min(image.height - 1, y))
        }

        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            if let (x, y) = location(event) { send?(["op": "click", "x": x, "y": y]) }
        }

        override func scrollWheel(with event: NSEvent) {
            if let (x, y) = location(event) {
                let delta = Int(-event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 28))
                if delta != 0 { send?(["op": "scroll", "x": x, "y": y, "dy": max(-1000, min(1000, delta))]) }
            }
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard window?.firstResponder === self, event.modifierFlags.contains(.command) else {
                return super.performKeyEquivalent(with: event)
            }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "v":
                if let text = NSPasteboard.general.string(forType: .string), !text.isEmpty {
                    send?(["op": "text", "text": text])
                }
            case "a": send?(["op": "key", "key": "Ctrl+a"])
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }

        override func keyDown(with event: NSEvent) {
            let special: [UInt16: String] = [36: "Enter", 76: "Enter", 48: "Tab", 51: "Backspace",
                                             53: "Escape", 117: "Delete", 123: "ArrowLeft", 124: "ArrowRight",
                                             125: "ArrowDown", 126: "ArrowUp", 115: "Home", 119: "End"]
            if let key = special[event.keyCode] {
                send?(["op": "key", "key": event.modifierFlags.contains(.shift) && key == "Tab" ? "Shift+Tab" : key])
            } else if event.modifierFlags.contains(.control), event.charactersIgnoringModifiers?.lowercased() == "a" {
                send?(["op": "key", "key": "Ctrl+a"])
            } else if let text = event.characters, !text.isEmpty,
                      text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) {
                send?(["op": "text", "text": text])
            }
        }
    }

    func makeNSView(context: Context) -> Display { Display() }
    func updateNSView(_ view: Display, context: Context) { view.frameData = frame; view.send = send }
}

struct LoginBrowserView: View {
    @StateObject private var model: BrowserDisplayModel
    @Environment(\.dismiss) private var dismiss
    init(stateDirectory: URL) { _model = StateObject(wrappedValue: BrowserDisplayModel(stateDirectory)) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("客机登录窗口").font(.headline)
                Text(model.status).font(.caption).lineLimit(2).foregroundStyle(.secondary)
                Spacer()
                Button("关闭") { dismiss() }
            }.padding(12)
            Divider()
            if let frame = model.frame {
                BrowserSurface(frame: frame, send: model.send)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("在沙盒里的 Claude Code 发起登录后，授权页会显示在这里。")
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 600, idealWidth: 820, maxWidth: 1024, minHeight: 420, idealHeight: 585, maxHeight: 780)
        .onDisappear { model.send(["op": "close"]) }
        .task {
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(nanoseconds: 350_000_000)
            }
        }
    }
}
