import Darwin
import Foundation

enum DesktopOutputSource { case host, guest }

enum DesktopNetworkStatus: Equatable {
    case checking, online, blocked(String), rechecking(String)
}

struct DesktopStatus: Equatable {
    var ready = false
    var boundIP: String?
    var guestIP: String?
    var guestCheckStarted = false
    var network: DesktopNetworkStatus = .checking
    var startupError: String?

    var lastMeasurement: String {
        guestIP ?? (guestCheckStarted ? "未取得一致的公网 IP" : "未执行客机检测")
    }
}

// stdout carries the guest serial console. Only stderr carries the runner's network decisions.
struct DesktopStatusReader {
    private(set) var status = DesktopStatus()
    private var hostLines = StatusLines()
    private var guestLines = StatusLines()

    mutating func receive(_ data: Data, from source: DesktopOutputSource) {
        switch source {
        case .host:
            for line in hostLines.consume(data) {
                if line == "[workbench:network] checking" {
                    switch status.network {
                    case .blocked(let reason), .rechecking(let reason): status.network = .rechecking(reason)
                    default: status.network = .checking
                    }
                } else if line == "[workbench:network] online" {
                    status.network = .online
                } else if line.hasPrefix("[workbench:network] blocked ") {
                    let reason = String(line.dropFirst("[workbench:network] blocked ".count))
                    status.network = .blocked(reason.isEmpty ? "出口核验未通过" : reason)
                } else if line == "[workbench] GUEST_CHECK_STARTED" {
                    status.guestCheckStarted = true
                } else if status.boundIP == nil, let ip = Self.address(in: line, prefix: "[workbench] BOUND_IP ") {
                    status.boundIP = ip
                }
            }
        case .guest:
            guard !status.ready else { return }
            for line in guestLines.consume(data) {
                if line == "[workbench] READY mode=desktop" {
                    status.ready = true
                    break
                } else if let ip = Self.address(in: line, prefix: "[workbench] GUEST_IP ") {
                    status.guestIP = ip
                } else if line.hasPrefix("[workbench:error] ") {
                    status.startupError = String(line.dropFirst("[workbench:error] ".count))
                }
            }
        }
    }

    private static func address(in line: String, prefix: String) -> String? {
        guard line.hasPrefix(prefix) else { return nil }
        let value = String(line.dropFirst(prefix.count))
        var address = in_addr()
        guard value.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }),
              inet_pton(AF_INET, value, &address) == 1 else { return nil }
        return value
    }

    private struct StatusLines {
        private var pending = Data()
        private var discardUntilNewline = false

        mutating func consume(_ bytes: Data) -> [String] {
            pending.append(bytes)
            var lines: [String] = []
            while let newline = pending.firstIndex(of: 10) {
                let raw = pending[..<newline]
                if !discardUntilNewline, raw.count <= 8192, raw.first == 91 {
                    lines.append(String(decoding: raw, as: UTF8.self).trimmingCharacters(in: .newlines))
                }
                pending.removeSubrange(...newline)
                discardUntilNewline = false
            }
            if pending.count > 8192 {
                pending.removeAll()
                discardUntilNewline = true
            }
            return lines
        }
    }
}
