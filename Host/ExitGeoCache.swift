import Darwin
import Foundation

/// Only geolocation evidence may be reused. ExitProbe always measures and
/// validates the IP before selecting its cache entry.
struct ExitGeoCache {
    private let directory: URL
    private let lifetime: TimeInterval

    init() throws {
        #if WORKBENCH_TESTING
        if let ca = ProcessInfo.processInfo.environment["WORKBENCH_TEST_GEO_CA"] {
            directory = URL(fileURLWithPath: ca).deletingLastPathComponent().appendingPathComponent("geo-cache")
            lifetime = Double(ProcessInfo.processInfo.environment["WORKBENCH_TEST_GEO_TTL"] ?? "") ?? 900
            return
        }
        #endif
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        directory = support.appendingPathComponent("ClaudeSandbox/geo-cache-v1", isDirectory: true)
        lifetime = 15 * 60
    }

    private struct Evidence: Codable {
        let observed: Date
        let location: ExitObservation
    }

    private struct Entry: Codable {
        var evidence: Evidence?
        var rateLimit: ExitRateLimit?
    }

    func location(for ip: String, refresh: () throws -> ExitObservation) throws -> ExitObservation {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lockURL = directory.appendingPathComponent(ip + ".lock")
        let fd = open(lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ExitPolicyError.configuration("无法打开本地出口资料缓存锁。") }
        defer { close(fd) }
        // A stopped or suspended runner must not leave another workbench's
        // startup waiting indefinitely on an already sampled exit address.
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if errno == EINTR { continue }
            guard errno == EWOULDBLOCK else { throw ExitPolicyError.configuration("无法锁定本地出口资料缓存。") }
            guard ContinuousClock.now < deadline else { throw ExitPolicyError.unknown("等待其他工作区更新出口资料超时。") }
            Thread.sleep(forTimeInterval: 0.05)
        }
        let url = directory.appendingPathComponent(ip + ".json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let record = (try? Data(contentsOf: url)).flatMap { try? decoder.decode(Entry.self, from: $0) }
        let now = Date()
        if let limit = record?.rateLimit, limit.until > now { throw limit }
        if let hit = record?.evidence, hit.location.ip == ip {
            let age = now.timeIntervalSince(hit.observed)
            if age >= 0 && age < lifetime { return hit.location }
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        do {
            let location = try refresh()
            let entry = Entry(evidence: Evidence(observed: Date(), location: location))
            try encoder.encode(entry).write(to: url, options: .atomic)
            return location
        } catch let limit as ExitRateLimit {
            try encoder.encode(Entry(rateLimit: limit)).write(to: url, options: .atomic)
            throw limit
        }
    }
}

struct ExitRateLimit: LocalizedError, Codable {
    let provider: String
    let until: Date

    init(provider: String, retryAfter: String, now: Date = Date()) {
        self.provider = provider
        if !retryAfter.isEmpty, retryAfter.utf8.allSatisfy({ (48...57).contains($0) }),
           let seconds = UInt32(retryAfter) {
            until = now.addingTimeInterval(Double(seconds))
            return
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss 'GMT'"
        until = formatter.date(from: retryAfter) ?? now.addingTimeInterval(3600)
    }

    var errorDescription: String? {
        let time = DateFormatter.localizedString(from: until, dateStyle: .short, timeStyle: .medium)
        return provider + " 当前限流，下一次可查询时间为 " + time + "。"
    }
}
