import Foundation

// The runner holds the sandbox's session lock for every mutation. Atomic file
// replacement also allows the settings window to read a coherent snapshot.
struct ExitPolicyStore {
    private let file: URL
    private let engine: UpstreamExitPolicy
    private let desktop: Bool

    init(state: URL, helper: URL, desktop: Bool = false) throws {
        self.desktop = desktop
        file = state.appendingPathComponent("exit-policies.json")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw ExitPolicyError.configuration("应用包缺少出口规则程序，外网保持关闭。")
        }
        engine = UpstreamExitPolicy(executable: helper)
    }

    private var defaultRecord: ExitPolicyRecord { ExitPolicyRecord(scope: desktop ? .fixed : .country, anchor: nil) }
    private static let countries = Set(Locale.Region.isoRegions.map(\.identifier))
    // zoneinfo on macOS may contain copies instead of symbolic links. Use
    // the IANA Link declarations, which also distinguish zones that merely
    // happen to have the same offset or daylight-saving rules today.
    private static let zoneNames: [String: String] = {
        guard let source = try? String(contentsOfFile: "/usr/share/zoneinfo/tzdata.zi", encoding: .utf8)
            else { return [:] }
        var names: [String: String] = [:]
        for line in source.split(whereSeparator: \.isNewline) where line.first == "L" || line.first == "Z" {
            let fields = line.split(whereSeparator: \.isWhitespace)
            if fields.count >= 2 && (fields[0] == "Zone" || fields[0] == "Z") {
                names[String(fields[1])] = String(fields[1])
            } else if fields.count >= 3 && (fields[0] == "Link" || fields[0] == "L") {
                names[String(fields[2])] = String(fields[1])
            }
        }
        return names
    }()

    private static func canonicalZone(_ name: String) -> String? {
        if !zoneNames.isEmpty {
            var current = name
            var seen = Set<String>()
            while seen.insert(current).inserted, let target = zoneNames[current] {
                if current == target { return current }
                current = target
            }
            return nil
        }
        // On older systems lacking tzdata.zi, use Foundation's CLDR zone ID
        // mapping. It canonicalizes aliases without comparing UTC offsets.
        guard !name.isEmpty, name.utf8.count <= 128,
              name.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
                  || (48...57).contains($0) || [43, 45, 47, 95].contains($0) }),
              TimeZone(identifier: name) != nil else { return nil }
        let tag = Locale(identifier: "en@timezone=" + name).identifier(.bcp47)
        return Locale(identifier: tag).timeZone?.identifier
    }

    private struct Database: Codable {
        var version = 1
        var entries: [String: ExitPolicyRecord] = [:]
    }

    private func read() throws -> Database {
        do {
            let database = try JSONDecoder().decode(Database.self, from: Data(contentsOf: file))
            guard database.version == 1 else {
                throw ExitPolicyError.configuration("当前工作台无法识别已保存的出口规则版本。")
            }
            return database
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return Database()
        } catch let error as ExitPolicyError {
            throw error
        } catch {
            throw ExitPolicyError.configuration("无法读取已保存的出口规则，外网保持关闭。")
        }
    }

    private func save(_ database: Database) throws {
        let parent = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(database)
        try data.write(to: file, options: .atomic)
    }

    private func key(for endpoint: String?) throws -> String {
        // Legacy keys are HTTP URLs. Older CLI writers preserve this distinct,
        // workspace-wide entry alongside their per-proxy rules.
        if desktop { return "desktop-workspace" }
        guard let endpoint else { throw ExitPolicyError.configuration("需要指定 HTTP 代理。") }
        return try HTTPProxyEndpoint(endpoint).url
    }

    private func record(in database: Database, key: String) throws -> ExitPolicyRecord {
        let record = database.entries[key] ?? defaultRecord
        guard !desktop || record.scope == .fixed else {
            throw ExitPolicyError.configuration("工作区的固定 IP 绑定记录无效。")
        }
        return record
    }

    func policy(for endpoint: String? = nil) throws -> ExitPolicyRecord {
        try record(in: read(), key: key(for: endpoint))
    }

    func requiredDesktopIP() throws -> String? {
        guard desktop else { return nil }
        guard let ip = try policy().anchor?.ip else { throw Self.missingDesktopBinding }
        try validateIP(ip)
        return ip
    }

    func setScope(_ scope: ExitScope, for endpoint: String) throws {
        guard !desktop else { throw ExitPolicyError.configuration("桌面工作区仅允许固定 IP。") }
        let key = try key(for: endpoint)
        var database = try read()
        var record = try record(in: database, key: key)
        guard record.scope != scope else { return }
        record.scope = scope
        database.entries[key] = record
        try save(database)
    }

    func validateIP(_ ip: String) throws { try engine.checkIP(ip) }

    private func normalized(_ observation: ExitObservation) throws -> ExitObservation {
        let country = observation.country.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard country.utf8.count == 2, country.utf8.allSatisfy({ (65...90).contains($0) }),
              country != "XX", country != "ZZ", Self.countries.contains(country) else {
            throw ExitPolicyError.unknown("无法确认出口国家或地区，外网保持关闭。")
        }
        guard let zone = Self.canonicalZone(observation.timezone) else {
            throw ExitPolicyError.unknown("无法确认出口的 IANA 时区，外网保持关闭。")
        }
        func place(_ text: String) throws -> String {
            guard text.utf8.count <= 240, !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            else { throw ExitPolicyError.unknown("出口位置服务返回的地名无效。") }
            return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let region = try place(observation.region), city = try place(observation.city)
        return ExitObservation(ip: observation.ip, country: country, region: region, city: city,
                               timezone: zone)
    }

    func providerSample(_ observation: ExitObservation) throws -> ExitObservation {
        do { return try normalized(observation) }
        catch let error as ExitPolicyError {
            // Preserve an explicit country denial even if the same provider
            // returned an incomplete or unknown time zone.
            try engine.evaluate(observation, scope: .any, anchor: nil)
            throw error
        }
    }

    func validateCandidate(_ observation: ExitObservation, for endpoint: String) throws {
        let record = try policy(for: endpoint)
        try engine.evaluate(normalized(observation), scope: record.scope, anchor: nil)
    }

    private static let missingDesktopBinding = ExitPolicyError.configuration(
        "工作区尚未绑定出口 IP。请在工作台检测并确认绑定后再启动。"
    )

    // Legacy CLI rules bind on the first successful check. Desktop bindings
    // are established only by an explicit settings action.
    @discardableResult
    func evaluate(_ observation: ExitObservation, for endpoint: String) throws -> ExitPolicyRecord {
        try apply(observation, for: endpoint, replace: false)
    }

    @discardableResult
    func rebind(_ observation: ExitObservation, for endpoint: String) throws -> ExitPolicyRecord {
        try apply(observation, for: endpoint, replace: true)
    }

    private func apply(_ observation: ExitObservation, for endpoint: String, replace: Bool) throws -> ExitPolicyRecord {
        let key = try key(for: endpoint)
        var database = try read()
        var record = try record(in: database, key: key)
        let sample = try normalized(observation)
        let anchor = replace ? nil : record.anchor
        if desktop && !replace {
            guard let anchor else { throw Self.missingDesktopBinding }
            guard anchor.ip == sample.ip else {
                throw ExitPolicyError.denied("工作区绑定 IP 为 " + anchor.ip + "，Mac 通过代理实测为 " + sample.ip + "，出口不一致。")
            }
        }
        try engine.evaluate(sample, scope: record.scope, anchor: anchor)
        if anchor != nil { return record }
        record.anchor = sample
        database.entries[key] = record
        try save(database)
        return record
    }
}
