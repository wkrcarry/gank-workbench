import Darwin
import Foundation

struct ExitProbe {
    let proxyURL: String

    // All measurements go through the same HTTP proxy as the guest. Do not
    // inherit host proxy settings, authentication, cookies, or the user's .curlrc.
    private func fetch(_ endpoint: String) throws -> Data {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        var deadline = "5"
        var args = ["-q", "--silent", "--fail", "--proxy", proxyURL, "--noproxy", "",
                    "--proto", "=https", "--max-filesize", "32768", "--write-out", "\\n%{http_code}\\n%header{retry-after}"]
        #if WORKBENCH_TESTING
        if let ca = ProcessInfo.processInfo.environment["WORKBENCH_TEST_GEO_CA"] { args += ["--cacert", ca] }
        if ProcessInfo.processInfo.environment["WORKBENCH_TEST_FAST_CHECKS"] == "1" { deadline = "1" }
        #endif
        process.arguments = args + ["--connect-timeout", deadline, "--max-time", deadline, endpoint]
        process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let provider = URL(string: endpoint)?.host ?? "出口检测服务"
        if process.terminationStatus == 28 { throw ExitPolicyError.unknown("通过代理查询 " + provider + " 超时。") }
        guard let last = data.lastIndex(of: 10), let previous = data[..<last].lastIndex(of: 10) else {
            throw ExitPolicyError.unknown("通过代理查询 " + provider + " 失败。")
        }
        let status = String(decoding: data[(previous + 1)..<last], as: UTF8.self)
        if status == "429" {
            let retry = String(decoding: data[(last + 1)...], as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw ExitRateLimit(provider: provider, retryAfter: retry)
        }
        guard process.terminationStatus == 0, previous <= 32768, status == "200" else {
            throw ExitPolicyError.unknown("通过代理查询 " + provider + " 失败。")
        }
        return Data(data[..<previous])
    }

    private func readIP(at url: String) throws -> String {
        let bytes = try fetch(url)
        guard let ip = String(data: bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              ip.utf8.allSatisfy({ $0 == 46 || (48...57).contains($0) }) else {
            throw ExitPolicyError.unknown("出口检测未返回有效的 IPv4 地址。")
        }
        var address = in_addr()
        guard inet_pton(AF_INET, ip, &address) == 1 else {
            throw ExitPolicyError.unknown("出口检测未返回有效的 IPv4 地址。")
        }
        return ip
    }

    func observe(using store: ExitPolicyStore) throws -> ExitObservation {
        let ip = try readIP(at: "https://ipv4.icanhazip.com/")
        guard try readIP(at: "https://api.ipify.org/") == ip else {
            throw ExitPolicyError.denied("两家检测服务看到不同的出口 IPv4，无法确认当前线路。")
        }
        try store.validateIP(ip)
        let cache = try ExitGeoCache()
        let sample = try cache.location(for: ip) { try lookupLocation(of: ip, using: store) }
        return try store.providerSample(sample)
    }

    private func lookupLocation(of ip: String, using store: ExitPolicyStore) throws -> ExitObservation {
        let providers = [
            "https://ipwho.is/" + ip + "?fields=success,ip,country_code,region,city,timezone.id",
            "https://api.ip.sb/geoip/" + ip
        ]
        var first: ExitObservation?
        for (index, url) in providers.enumerated() {
            let data = try fetch(url)
            guard let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  index != 0 || fields["success"] as? Bool == true,
                  fields["error"] as? Bool != true else {
                throw ExitPolicyError.unknown("出口位置服务未能提供有效的查询结果。")
            }
            guard fields["ip"] as? String == ip else {
                throw ExitPolicyError.unknown("位置服务返回的 IP 与当前代理出口不一致。")
            }
            let country = (fields["country_code"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let zone = (fields["timezone"] as? [String: Any])?["id"] as? String ?? fields["timezone"] as? String ?? ""
            let sample = ExitObservation(ip: ip, country: country, region: fields["region"] as? String ?? "",
                                         city: fields["city"] as? String ?? "", timezone: zone)
            let validated = try store.providerSample(sample)
            if let first {
                guard first.country == validated.country, first.timezone == validated.timezone else {
                    throw ExitPolicyError.denied("两家位置服务报告的出口国家或时区不一致。")
                }
                return first
            }
            first = validated
        }
        throw ExitPolicyError.unknown("无法取得两家位置服务一致的出口信息。")
    }
}
