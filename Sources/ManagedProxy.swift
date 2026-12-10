import Darwin
import Foundation

enum ManagedProxyProtocol: String, Codable, CaseIterable {
    case http, socks5
}

struct ManagedProxyProfile: Codable, Equatable {
    var host: String
    var port: Int
    var username: String
    var password: String
    var kind: ManagedProxyProtocol
    var useClash: Bool

    static func parse(_ input: String, kind: ManagedProxyProtocol, useClash: Bool) throws -> Self {
        let invalid = ExitPolicyError.configuration("请输入主机:端口:用户名:密码，或完整的 HTTP / SOCKS5 代理地址。")
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 4096, value.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw invalid
        }
        let address: String, username: String, password: String
        var transport = kind
        if let colon = value.firstIndex(of: ":"), value[colon...].hasPrefix("://") {
            guard let parts = URLComponents(string: value, encodingInvalidCharacters: false),
                  let scheme = parts.scheme?.lowercased(), let protocolKind = ManagedProxyProtocol(rawValue: scheme),
                  let authority = parts.encodedHost, let port = parts.port,
                  parts.path.isEmpty || parts.path == "/", parts.query == nil, parts.fragment == nil else { throw invalid }
            transport = protocolKind
            address = "\(authority):\(port)"
            username = parts.user ?? ""
            password = parts.password ?? ""
        } else {
            let separatorStart: String.Index
            if value.hasPrefix("["), let end = value.firstIndex(of: "]") {
                separatorStart = value.index(after: end)
            } else {
                separatorStart = value.startIndex
            }
            guard let portStart = value[separatorStart...].firstIndex(of: ":") else { throw invalid }
            let fields = value[value.index(after: portStart)...].split(separator: ":", maxSplits: 2,
                                                                        omittingEmptySubsequences: false)
            guard fields.count == 1 || fields.count == 3 else { throw invalid }
            address = String(value[...portStart]) + fields[0]
            username = fields.count == 3 ? String(fields[1]) : ""
            password = fields.count == 3 ? String(fields[2]) : ""
        }
        guard username.isEmpty == password.isEmpty,
              username.rangeOfCharacter(from: .controlCharacters) == nil,
              password.rangeOfCharacter(from: .controlCharacters) == nil,
              let endpoint = try? HTTPProxyEndpoint(address),
              endpoint.host.utf8.allSatisfy({ byte in
                  (97...122).contains(byte) || (48...57).contains(byte) || [45, 46, 58].contains(byte)
              }) else { throw invalid }
        return Self(host: endpoint.host, port: endpoint.port, username: username, password: password,
                    kind: transport, useClash: useClash)
    }

    fileprivate func configuration(on localPort: UInt16) throws -> Data {
        var provider: [String: Any] = ["name": "Provider", "type": kind.rawValue, "server": host, "port": port]
        if !username.isEmpty {
            provider["username"] = username
            provider["password"] = password
        }
        var upstreams = [provider]
        if useClash {
            upstreams[0]["dialer-proxy"] = "MacProxy"
            upstreams.append(["name": "MacProxy", "type": "http", "server": "127.0.0.1", "port": 7890])
        }
        let config: [String: Any] = [
            "port": Int(localPort), "bind-address": "127.0.0.1", "allow-lan": false,
            "mode": "rule", "log-level": "silent", "proxies": upstreams, "rules": ["MATCH,Provider"]
        ]
        var data = try JSONSerialization.data(withJSONObject: config)
        data.append(10)
        return data
    }
}

/// A private ClashX Meta instance. Its supervisor's input pipe closes even if the GUI crashes.
// Published after initialization. All mutable lifecycle state is guarded by stateLock.
final class ManagedProxyBridge: @unchecked Sendable {
    let endpoint: String
    private let supervisor = Process()
    private let control = Pipe()
    private let localPort: UInt16
    private var corePID: pid_t = 0
    private let stateLock = NSLock()
    private var stopped = false

    var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return !stopped && supervisor.isRunning && Self.ownsListener(pid: corePID, port: localPort)
    }

    init(profile: ManagedProxyProfile) throws {
        let manager = FileManager.default
        let core = manager.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Application Support/com.metacubex.ClashX.meta/.private_core/com.metacubex.ClashX.ProxyConfigHelper.meta")
        guard manager.isExecutableFile(atPath: core.path) else {
            throw ExitPolicyError.configuration("请先安装并打开一次 ClashX Meta，工作台需要它的代理核心。")
        }
        if profile.useClash && !Self.clashIsListening() {
            throw ExitPolicyError.configuration("请先打开 ClashX 并启用本机 HTTP 端口 7890，或取消使用 ClashX 中转。")
        }
        localPort = try Self.availablePort()
        endpoint = "http://127.0.0.1:\(localPort)"
        let data = try profile.configuration(on: localPort)
        let work = manager.temporaryDirectory.appendingPathComponent("gank-proxy-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])

        // Config is a single JSON line on stdin. EOF on the following read belongs to the GUI,
        // so both normal termination and SIGKILL of the GUI tear down the helper.
        let script = #"""
        child=
        work=$2
        owns_child() {
            [ -n "$child" ] && [ "$(/bin/ps -p "$child" -o ppid= | /usr/bin/tr -d ' ')" = "$$" ]
        }
        cleanup() {
            if owns_child; then
                kill "$child" 2>/dev/null
                for attempt in 1 2 3 4 5; do
                    owns_child || break
                    /bin/sleep 0.1
                done
                if owns_child; then kill -KILL "$child" 2>/dev/null; fi
                wait "$child" 2>/dev/null
            fi
            /bin/rm -rf "$work"
        }
        trap cleanup EXIT
        trap 'exit 0' HUP TERM INT
        IFS= read -r config || exit 1
        printf '%s\n' "$config" | "$1" -d "$work" -f /dev/stdin &
        child=$!
        unset config
        printf '%s\n' "$child" > "$2/core.pid"
        IFS= read -r unused
        """#
        supervisor.executableURL = URL(fileURLWithPath: "/bin/sh")
        supervisor.arguments = ["-c", script, "gank-proxy", core.path, work.path]
        supervisor.standardInput = control
        supervisor.standardOutput = FileHandle.nullDevice
        supervisor.standardError = FileHandle.nullDevice
        supervisor.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": work.path, "TMPDIR": work.path]
        _ = fcntl(control.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        do {
            try supervisor.run()
            try control.fileHandleForWriting.write(contentsOf: data)
            let deadline = ProcessInfo.processInfo.systemUptime + 5
            let pidFile = work.appendingPathComponent("core.pid")
            repeat {
                if corePID == 0, let text = try? String(contentsOf: pidFile, encoding: .utf8) {
                    corePID = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
                }
                if isRunning { return }
                if !supervisor.isRunning || (corePID > 0 && kill(corePID, 0) != 0) { break }
                Thread.sleep(forTimeInterval: 0.05)
            } while ProcessInfo.processInfo.systemUptime < deadline
            throw ExitPolicyError.configuration("工作台的本机代理未能启动，请检查 ClashX Meta 核心后重试。")
        } catch {
            stop()
            try? manager.removeItem(at: work)
            throw error
        }
    }

    func stop() {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !stopped else { return }
        stopped = true
        try? control.fileHandleForWriting.close()
        if supervisor.isRunning { supervisor.waitUntilExit() }
    }

    deinit { stop() }

    private static func withLoopbackAddress<T>(port: UInt16, _ perform: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                perform($0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    private static func clashIsListening() -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return withLoopbackAddress(port: 7890) { Darwin.connect(fd, $0, $1) == 0 }
    }

    private static func availablePort() throws -> UInt16 {
        let failed = ExitPolicyError.configuration("无法分配本机代理端口。")
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw failed }
        defer { close(fd) }
        guard withLoopbackAddress(port: 0, { Darwin.bind(fd, $0, $1) }) == 0 else { throw failed }
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard result == 0 else { throw failed }
        return UInt16(bigEndian: address.sin_port)
    }

    // A successful TCP connection alone would also accept a different process that won a port race.
    private static func ownsListener(pid: pid_t, port: UInt16) -> Bool {
        guard pid > 0 else { return false }
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return false }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride + 8)
        let read = descriptors.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard read > 0 else { return false }
        for descriptor in descriptors.prefix(Int(read) / stride) where descriptor.proc_fdtype == PROX_FDTYPE_SOCKET {
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                  info.psi.soi_family == AF_INET, info.psi.soi_kind == SOCKINFO_TCP else { continue }
            let tcp = info.psi.soi_proto.pri_tcp
            if tcp.tcpsi_state == TSI_S_LISTEN,
               tcp.tcpsi_ini.insi_laddr.ina_46.i46a_addr4.s_addr == inet_addr("127.0.0.1"),
               tcp.tcpsi_ini.insi_lport == Int32(port.bigEndian) { return true }
        }
        return false
    }
}
