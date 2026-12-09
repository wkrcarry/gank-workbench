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

/// All upstream sockets connect to the workspace proxy. While verifying a
/// desktop, only HTTPS tunnels to the two public-IP observers are permitted.
final class WorkbenchProxy: NSObject, VZVirtioSocketListenerDelegate {
    private enum Access { case probes, applications }
    static let port: UInt32 = 17895
    let probe: ExitProbe
    private let gate = NSLock()
    private var validUntil: ContinuousClock.Instant?
    private var access = Access.applications
    private var generation = 0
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

    func authorize(for duration: Duration, probesOnly: Bool = false) {
        gate.lock()
        defer { gate.unlock() }
        let now = ContinuousClock.now
        if let expiry = validUntil, now >= expiry { disconnectLocked() }
        let newAccess: Access = probesOnly ? .probes : .applications
        if access != newAccess { disconnectLocked() }
        access = newAccess
        validUntil = now.advanced(by: duration)
    }

    private func disconnectLocked() {
        validUntil = nil
        generation &+= 1
        for fd in activeSockets { Darwin.shutdown(fd, SHUT_RDWR) }
    }

    func revoke() {
        gate.lock()
        defer { gate.unlock() }
        disconnectLocked()
    }

    func renewApplicationLease(for duration: Duration) -> Bool {
        gate.lock()
        defer { gate.unlock() }
        let now = ContinuousClock.now
        guard access == .applications, let expiry = validUntil, expiry > now else { return false }
        validUntil = now.advanced(by: duration)
        return true
    }

    @discardableResult
    func expireIfNeeded() -> Bool {
        gate.lock()
        defer { gate.unlock() }
        guard let expiry = validUntil, ContinuousClock.now >= expiry else { return false }
        disconnectLocked()
        return true
    }

    private func register(_ fd: Int32, generation expected: Int? = nil) -> (Access, Int)? {
        gate.lock()
        defer { gate.unlock() }
        guard guestReady, let expiry = validUntil, ContinuousClock.now < expiry,
              expected == nil || expected == generation else { return nil }
        activeSockets.insert(fd)
        return (access, generation)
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
        guard let (access, epoch) = register(guest) else { return }
        defer { unregister(guest) }
        let target: String?
        if access == .probes {
            guard let line = Self.headerLine(from: guest),
                  let authority = Self.probeAuthority(line) else { return }
            target = authority
        } else { target = nil }
        guard let upstream = connectToProxy() else { return }
        defer { Darwin.close(upstream) }
        guard register(upstream, generation: epoch) != nil else { return }
        defer { unregister(upstream) }
        for fd in [guest, upstream] {
            let mode = fcntl(fd, F_GETFL)
            guard mode >= 0, fcntl(fd, F_SETFL, mode & ~O_NONBLOCK) == 0 else { return }
            var enabled: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled,
                             socklen_t(MemoryLayout.size(ofValue: enabled))) == 0 else { return }
        }
        if let target {
            // Build a fresh CONNECT, forwarding no guest-supplied headers. The
            // socket only becomes a TLS byte stream after the upstream accepts.
            guard Self.writeHeader("CONNECT " + target + " HTTP/1.1\r\nHost: " + target + "\r\n\r\n", to: upstream),
                  let response = Self.headerLine(from: upstream) else { return }
            let fields = response.split(separator: " ", maxSplits: 2)
            guard fields.count >= 2, ["HTTP/1.1", "HTTP/1.0"].contains(fields[0]), fields[1] == "200",
                  Self.writeHeader("HTTP/1.1 200 Connection Established\r\n\r\n", to: guest) else { return }
        }
        let response = DispatchGroup()
        workers.async(group: response) { Self.copy(from: upstream, to: guest) }
        Self.copy(from: guest, to: upstream)
        response.wait()
    }

    private static func probeAuthority(_ line: String) -> String? {
        let fields = line.split(separator: " ")
        guard fields.count == 3, fields[0] == "CONNECT",
              fields[2] == "HTTP/1.0" || fields[2] == "HTTP/1.1" else { return nil }
        switch fields[1] {
        case "ipv4.icanhazip.com:443", "api.ipify.org:443": return String(fields[1])
        default: return nil
        }
    }

    private static func headerLine(from fd: Int32) -> String? {
        var data = Data(), buffer = [UInt8](repeating: 0, count: 1024)
        let end = Data("\r\n\r\n".utf8), deadline = ProcessInfo.processInfo.systemUptime + 4
        while data.count < 8192 {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return nil }
            var pending = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pending, 1, Int32(remaining * 1000))
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { return nil }
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard n > 0 else { return nil }
            data.append(contentsOf: buffer.prefix(n))
            if let marker = data.range(of: end) {
                guard marker.upperBound == data.endIndex,
                      let first = data.range(of: Data("\r\n".utf8)) else { return nil }
                return String(data: data[..<first.lowerBound], encoding: .ascii)
            }
        }
        return nil
    }

    private static func writeHeader(_ text: String, to fd: Int32) -> Bool {
        let data = Array(text.utf8)
        return data.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let n = Darwin.write(fd, bytes.baseAddress!.advanced(by: sent), bytes.count - sent)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return false }
                sent += n
            }
            return true
        }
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
