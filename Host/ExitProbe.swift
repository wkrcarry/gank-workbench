import Darwin
import Foundation

struct ExitProbe {
    enum Failure: LocalizedError {
        case timedOut
        var errorDescription: String? { "两个出口 IP 检测服务均超时。" }
    }

    let proxyURL: String

    // All measurements go through the same HTTP proxy as the guest. Do not
    // inherit host proxy settings, authentication, cookies, or the user's .curlrc.
    private func fetch(_ endpoint: String) throws -> Data {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        var deadline = "5"
        var args = ["-q", "--silent", "--fail", "--proxy", proxyURL, "--noproxy", "",
                    "--proto", "=https", "--max-filesize", "32768", "--write-out", "\\n%{http_code}"]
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
        if process.terminationStatus == 28 { throw Failure.timedOut }
        guard process.terminationStatus == 0, data.count <= 32772, data.suffix(4) == Data("\n200".utf8) else {
            throw ExitPolicyError.unknown("通过代理查询出口失败。")
        }
        return Data(data.dropLast(4))
    }

    private func measureIP() throws -> String {
        var timeouts = 0
        for url in ["https://ipv4.icanhazip.com/", "https://api.ipify.org/"] {
            let bytes: Data
            do { bytes = try fetch(url) }
            catch Failure.timedOut { timeouts += 1; continue }
            catch { continue }
            if let text = String(data: bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) {
                var addr = in_addr()
                if inet_pton(AF_INET, text, &addr) == 1 { return text }
            }
        }
        if timeouts == 2 { throw Failure.timedOut }
        throw ExitPolicyError.unknown("通过指定代理未能确认公网 IPv4 出口。")
    }

    func observe(using store: ExitPolicyStore) throws -> ExitObservation {
        let ip = try measureIP()
        try store.validateIP(ip)
        let providers = [
            "https://ipwho.is/" + ip + "?fields=success,ip,country_code,region,city,timezone.id",
            "https://api.ip.sb/geoip/" + ip
        ]
        for (index, url) in providers.enumerated() {
            guard let data = try? fetch(url),
                  let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  index != 0 || fields["success"] as? Bool == true,
                  fields["error"] as? Bool != true else { continue }
            guard fields["ip"] as? String == ip else {
                throw ExitPolicyError.unknown("位置服务返回的 IP 与当前代理出口不一致。")
            }
            let country = (fields["country_code"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard !country.isEmpty else { continue }
            let zone = (fields["timezone"] as? [String: Any])?["id"] as? String ?? fields["timezone"] as? String ?? ""
            let sample = ExitObservation(ip: ip, country: country, region: fields["region"] as? String ?? "",
                                         city: fields["city"] as? String ?? "", timezone: zone)
            do { return try store.providerSample(sample) }
            catch ExitPolicyError.unknown { continue }
        }
        throw ExitPolicyError.unknown("无法通过指定代理确认出口国家或时区。")
    }
}
