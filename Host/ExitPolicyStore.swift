import Foundation

// The runner holds the sandbox's session lock for every mutation. Atomic file
// replacement also allows the settings window to read a coherent snapshot.
struct ExitPolicyStore {
    private let file: URL
    private let engine: UpstreamExitPolicy

    init(state: URL, helper: URL) throws {
        file = state.appendingPathComponent("exit-policies.json")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw ExitPolicyError.configuration("应用包缺少出口规则程序，外网保持关闭。")
        }
        engine = UpstreamExitPolicy(executable: helper)
    }

    private static let defaultRecord = ExitPolicyRecord(scope: .country, anchor: nil)
    private static let countries = Set(Locale.Region.isoRegions.map(\.identifier))
    private static let zones = Set(TimeZone.knownTimeZoneIdentifiers).union(["UTC"])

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

    func policy(for endpoint: String) throws -> ExitPolicyRecord {
        try read().entries[HTTPProxyEndpoint(endpoint).url] ?? Self.defaultRecord
    }

    func setScope(_ scope: ExitScope, for endpoint: String) throws {
        let key = try HTTPProxyEndpoint(endpoint).url
        var database = try read()
        var record = database.entries[key] ?? Self.defaultRecord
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
        guard Self.zones.contains(observation.timezone) else {
            throw ExitPolicyError.unknown("无法确认出口的 IANA 时区，外网保持关闭。")
        }
        func place(_ text: String) throws -> String {
            guard text.utf8.count <= 240, !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            else { throw ExitPolicyError.unknown("出口位置服务返回的地名无效。") }
            return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let region = try place(observation.region), city = try place(observation.city)
        return ExitObservation(ip: observation.ip, country: country, region: region, city: city,
                               timezone: observation.timezone)
    }

    func providerSample(_ observation: ExitObservation) throws -> ExitObservation {
        do { return try normalized(observation) }
        catch let error as ExitPolicyError {
            // A provider's incomplete timezone may permit a fallback. Its
            // explicit country denial must still take precedence.
            try engine.evaluate(observation, scope: .any, anchor: nil)
            throw error
        }
    }

    func validateCandidate(_ observation: ExitObservation, for endpoint: String) throws {
        let record = try policy(for: endpoint)
        try engine.evaluate(normalized(observation), scope: record.scope, anchor: nil)
    }

    // Only the first successful check or a deliberate settings action writes an anchor.
    // An observation that differs from a stored anchor must never replace it on restart.
    @discardableResult
    func evaluate(_ observation: ExitObservation, for endpoint: String) throws -> ExitPolicyRecord {
        try apply(observation, for: endpoint, replace: false)
    }

    @discardableResult
    func rebind(_ observation: ExitObservation, for endpoint: String) throws -> ExitPolicyRecord {
        try apply(observation, for: endpoint, replace: true)
    }

    private func apply(_ observation: ExitObservation, for endpoint: String, replace: Bool) throws -> ExitPolicyRecord {
        let key = try HTTPProxyEndpoint(endpoint).url
        var database = try read()
        var record = database.entries[key] ?? Self.defaultRecord
        let sample = try normalized(observation)
        let anchor = replace ? nil : record.anchor
        try engine.evaluate(sample, scope: record.scope, anchor: anchor)
        if anchor != nil { return record }
        record.anchor = sample
        database.entries[key] = record
        try save(database)
        return record
    }
}
