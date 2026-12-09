import Darwin
import Foundation

struct BrowserChannelError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// Each browser operation is one JSON line on a fresh private local socket.
// No request data (including keystrokes) is written to a file or system log.
enum BrowserSocket {
    static let endpointFile = "browser.endpoint"
    static let maxRequest = 64 * 1024
    static let maxResponse = 4 * 1024 * 1024

    static func address(_ path: String, call: (UnsafePointer<sockaddr>, socklen_t) -> Int32) throws -> Int32 {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path), !bytes.contains(0) else {
            throw BrowserChannelError("浏览器本地通道路径无效")
        }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
        }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { call($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }

    static func sameUser(_ fd: Int32) -> Bool {
        var uid = uid_t.max, gid = gid_t.max
        return getpeereid(fd, &uid, &gid) == 0 && uid == getuid()
    }

    static func configure(_ fd: Int32) {
        var enabled: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled)))
        var timeout = timeval(tv_sec: 6, tv_usec: 0)
        for direction in [SO_RCVTIMEO, SO_SNDTIMEO] {
            setsockopt(fd, SOL_SOCKET, direction, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        }
        let mode = fcntl(fd, F_GETFL)
        if mode >= 0 { _ = fcntl(fd, F_SETFL, mode & ~O_NONBLOCK) }
    }

    static func writeLine(_ data: Data, to fd: Int32) throws {
        var packet = data
        packet.append(10)
        try packet.withUnsafeBytes { raw in
            var position = 0
            while position < packet.count {
                let written = Darwin.write(fd, raw.baseAddress!.advanced(by: position), raw.count - position)
                if written < 0 && errno == EINTR { continue }
                guard written > 0 else { throw BrowserChannelError("浏览器通道写入中断") }
                position += written
            }
        }
    }

    static func readLine(from fd: Int32, limit: Int) throws -> Data {
        var result = Data(), chunk = [UInt8](repeating: 0, count: 32 * 1024)
        while result.count < limit {
            let count = Darwin.read(fd, &chunk, min(chunk.count, limit - result.count))
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw BrowserChannelError("客机浏览器尚未响应") }
            let bytes = chunk.prefix(count)
            if let end = bytes.firstIndex(of: 10) {
                result.append(contentsOf: bytes[..<end])
                return result
            }
            result.append(contentsOf: bytes)
        }
        throw BrowserChannelError("浏览器通道数据超出允许大小")
    }
}
