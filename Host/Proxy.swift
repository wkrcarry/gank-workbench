import Darwin
import Foundation
import Virtualization

enum WorkbenchProxyError: LocalizedError {
    case missingSocketDevice

    var errorDescription: String? {
        switch self {
        case .missingSocketDevice: return "沙盒缺少代理传输设备。"
        }
    }
}

/// The guest never chooses the host-side destination. HTTP and CONNECT requests
/// go unchanged to the one explicitly configured proxy server.
final class WorkbenchProxy: NSObject, VZVirtioSocketListenerDelegate {
    static let port: UInt32 = 17895
    let probe: ExitProbe
    private let gate = NSLock()
    private var validUntil: ContinuousClock.Instant?
    private var guestReady = false
    private var activeSockets = Set<Int32>()
    private let hostname: String
    private let portNumber: Int
    private let slots = DispatchSemaphore(value: 32)
    private let workers = DispatchQueue(label: "workbench.proxy", attributes: .concurrent)
    private let listener = VZVirtioSocketListener()

    init(address: String) throws {
        let endpoint = try HTTPProxyEndpoint(address)
        self.probe = ExitProbe(proxyURL: endpoint.url)
        self.hostname = endpoint.host
        self.portNumber = endpoint.port
        super.init()
        listener.delegate = self
    }

    func markGuestReady() {
        gate.lock()
        guestReady = true
        gate.unlock()
    }

    func authorize(for duration: Duration) {
        gate.lock()
        defer { gate.unlock() }
        let now = ContinuousClock.now
        if let expiry = validUntil, now >= expiry { disconnectLocked() }
        validUntil = now.advanced(by: duration)
    }

    private func disconnectLocked() {
        validUntil = nil
        for fd in activeSockets { Darwin.shutdown(fd, SHUT_RDWR) }
    }

    func revoke() {
        gate.lock()
        defer { gate.unlock() }
        disconnectLocked()
    }

    @discardableResult
    func expireIfNeeded() -> Bool {
        gate.lock()
        defer { gate.unlock() }
        guard let expiry = validUntil, ContinuousClock.now >= expiry else { return false }
        disconnectLocked()
        return true
    }

    private func register(_ fd: Int32) -> Bool {
        gate.lock()
        defer { gate.unlock() }
        guard guestReady, let expiry = validUntil, ContinuousClock.now < expiry else { return false }
        activeSockets.insert(fd)
        return true
    }

    private func unregister(_ fd: Int32) {
        gate.lock()
        activeSockets.remove(fd)
        gate.unlock()
    }

    func attach(to vm: VZVirtualMachine) throws {
        guard let device = vm.socketDevices.first as? VZVirtioSocketDevice else {
            throw WorkbenchProxyError.missingSocketDevice
        }
        device.setSocketListener(listener, forPort: Self.port)
    }

    func listener(_ listener: VZVirtioSocketListener, shouldAcceptNewConnection connection: VZVirtioSocketConnection,
                  from socketDevice: VZVirtioSocketDevice) -> Bool {
        guard slots.wait(timeout: .now()) == .success else { return false }
        workers.async { [self, connection] in
            defer { connection.close(); slots.signal() }
            forward(connection.fileDescriptor)
        }
        return true
    }

    func forward(_ guest: Int32) {
        guard register(guest) else { return }
        defer { unregister(guest) }
        guard let upstream = connectToProxy() else { return }
        defer { Darwin.close(upstream) }
        guard register(upstream) else { return }
        defer { unregister(upstream) }
        for fd in [guest, upstream] {
            let mode = fcntl(fd, F_GETFL)
            guard mode >= 0, fcntl(fd, F_SETFL, mode & ~O_NONBLOCK) == 0 else { return }
            var enabled: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled,
                             socklen_t(MemoryLayout.size(ofValue: enabled))) == 0 else { return }
        }
        let response = DispatchGroup()
        workers.async(group: response) { Self.copy(from: upstream, to: guest) }
        Self.copy(from: guest, to: upstream)
        response.wait()
    }

    private func connectToProxy() -> Int32? {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(hostname, String(portNumber), &hints, &list) == 0 else { return nil }
        defer { freeaddrinfo(list) }
        var current = list
        while let entry = current {
            let a = entry.pointee
            current = a.ai_next
            let fd = Darwin.socket(a.ai_family, a.ai_socktype, a.ai_protocol)
            guard fd >= 0 else { continue }
            let flags = fcntl(fd, F_GETFL)
            if flags >= 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 {
                let connected = Darwin.connect(fd, a.ai_addr, a.ai_addrlen)
                if connected == 0 { return fd }
                if errno == EINPROGRESS {
                    var event = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    var result: Int32 = -1
                    var length = socklen_t(MemoryLayout.size(ofValue: result))
                    if poll(&event, 1, 8000) > 0,
                       getsockopt(fd, SOL_SOCKET, SO_ERROR, &result, &length) == 0,
                       result == 0 { return fd }
                }
            }
            Darwin.close(fd)
        }
        return nil
    }

    private static func copy(from source: Int32, to destination: Int32) {
        var bytes = [UInt8](repeating: 0, count: 32 * 1024)
        while true {
            let n = Darwin.read(source, &bytes, bytes.count)
            if n == 0 { Darwin.shutdown(destination, SHUT_WR); return }
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            var position = 0
            while position < n {
                let sent = bytes.withUnsafeBytes {
                    Darwin.write(destination, $0.baseAddress!.advanced(by: position), n - position)
                }
                if sent < 0 && errno == EINTR { continue }
                guard sent > 0 else {
                    Darwin.shutdown(source, SHUT_RDWR)
                    Darwin.shutdown(destination, SHUT_RDWR)
                    return
                }
                position += sent
            }
        }
        Darwin.shutdown(source, SHUT_RDWR)
        Darwin.shutdown(destination, SHUT_RDWR)
    }
}
