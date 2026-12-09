import Darwin
import Foundation

enum ExitScope: String, Codable, CaseIterable {
    case fixed, country, region, city, any

    var title: String {
        switch self {
        case .fixed: return "固定 IP"
        case .country: return "同一国家或地区"
        case .region: return "同一州或省"
        case .city: return "同一城市"
        case .any: return "不限地区"
        }
    }
}

struct ExitObservation: Codable, Equatable {
    let ip: String
    let country: String
    let region: String
    let city: String
    let timezone: String
}

struct ExitPolicyRecord: Codable, Equatable {
    var scope: ExitScope
    var anchor: ExitObservation?
}

enum ExitPolicyError: LocalizedError {
    case denied(String)
    case unknown(String)
    case configuration(String)

    var errorDescription: String? {
        switch self {
        case .denied(let message), .unknown(let message), .configuration(let message):
            return message
        }
    }
}

// The UI, probe, guest relay and persistent rules must agree on which proxy the
// user selected, including equivalent bracketed IPv6 spellings.
struct HTTPProxyEndpoint {
    let host: String
    let port: Int
    let url: String

    init(_ endpoint: String) throws {
        let value = endpoint.contains("://") ? endpoint : "http://" + endpoint
        let invalid = ExitPolicyError.configuration("请输入 HTTP 代理的主机和端口，例如 http://127.0.0.1:7890。")
        guard endpoint.utf8.allSatisfy({ $0 > 32 && $0 != 127 }), !endpoint.contains("%"), !endpoint.contains("\\"),
              let parts = URLComponents(string: value), parts.scheme?.lowercased() == "http",
              let name = parts.url?.host?.lowercased(), !name.isEmpty,
              let port = parts.port, (1...65535).contains(port),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/" else { throw invalid }
        self.port = port
        let bare = name.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if bare.contains(":") {
            var address = in6_addr()
            var rendered = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_pton(AF_INET6, bare, &address) == 1,
                  inet_ntop(AF_INET6, &address, &rendered, socklen_t(rendered.count)) != nil else { throw invalid }
            host = String(cString: rendered)
            url = "http://[" + host + "]:" + String(port)
        } else {
            host = bare
            url = "http://" + host + ":" + String(port)
        }
    }
}
