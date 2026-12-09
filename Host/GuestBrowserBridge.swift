import Darwin
import Foundation
import Virtualization

// A same-user UNIX endpoint forwards UI operations to this VM's screen service.
// The guest cannot address arbitrary host sockets, files, or network destinations here.
final class GuestBrowserBridge {
    private let state: URL
    private let temporary: URL
    private let local: URL
    private var source: DispatchSourceRead?
    private let workers = DispatchQueue(label: "workbench.auth.display", attributes: .concurrent)
    private let slots = DispatchSemaphore(value: 4)

    init(state: URL) {
        self.state = state
        temporary = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("workbench-screen-" + UUID().uuidString, isDirectory: true)
        local = temporary.appendingPathComponent("session")
    }

    deinit {
        source?.cancel()
        let locator = state.appendingPathComponent(BrowserSocket.endpointFile)
        if (try? String(contentsOf: locator, encoding: .utf8)) == local.path {
            try? FileManager.default.removeItem(at: locator)
        }
        try? FileManager.default.removeItem(at: temporary)
    }

    func attach(to vm: VZVirtualMachine) throws {
        guard let device = vm.socketDevices.first as? VZVirtioSocketDevice else {
            throw BrowserChannelError("客机浏览器缺少显示通道")
        }
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw BrowserChannelError("无法建立本机浏览器显示通道") }
        var adopted = false
        defer { if !adopted { close(fd) } }
        let bound = try BrowserSocket.address(local.path) { Darwin.bind(fd, $0, $1) }
        guard bound == 0, chmod(local.path, 0o600) == 0, listen(fd, 4) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            throw BrowserChannelError("无法打开私有浏览器显示通道")
        }
        try Data(local.path.utf8).write(to: state.appendingPathComponent(BrowserSocket.endpointFile), options: .atomic)
        let listener = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        listener.setEventHandler { [weak self] in
            guard let self else { return }
            while true {
                let client = accept(fd, nil, nil)
                guard client >= 0 else { return }
                guard BrowserSocket.sameUser(client), self.slots.wait(timeout: .now()) == .success else {
                    close(client)
                    continue
                }
                self.workers.async { self.forward(client: client, device: device) }
            }
        }
        listener.setCancelHandler { close(fd) }
        source = listener
        adopted = true
        listener.resume()
    }

    private func finish(_ client: Int32) {
        close(client)
        slots.signal()
    }

    private func forward(client: Int32, device: VZVirtioSocketDevice) {
        BrowserSocket.configure(client)
        let request: Data
        do {
            request = try BrowserSocket.readLine(from: client, limit: BrowserSocket.maxRequest)
            guard let object = try JSONSerialization.jsonObject(with: request) as? [String: Any],
                  let operation = object["op"] as? String,
                  ["frame", "click", "key", "text", "scroll", "close"].contains(operation) else {
                finish(client)
                return
            }
        } catch {
            finish(client)
            return
        }

        DispatchQueue.main.async {
            device.connect(toPort: 17896) { result in
                self.workers.async {
                    defer { self.finish(client) }
                    do {
                        let connection = try result.get()
                        defer { connection.close() }
                        let guest = connection.fileDescriptor
                        BrowserSocket.configure(guest)
                        try BrowserSocket.writeLine(request, to: guest)
                        let response = try BrowserSocket.readLine(from: guest, limit: BrowserSocket.maxResponse)
                        try BrowserSocket.writeLine(response, to: client)
                    } catch {
                        let reply = Data(#"{"ok":false,"error":"等待客机授权浏览器。请先在沙盒内发起登录。"}"#.utf8)
                        try? BrowserSocket.writeLine(reply, to: client)
                    }
                }
            }
        }
    }
}
