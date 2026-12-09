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
    func measureIP(proxy: String) throws -> String {
        try engine.probe("measure", proxy: proxy, ip: "").ip
    }

    func locate(_ ip: String, proxy: String) throws -> ExitObservation {
        try engine.probe("locate", proxy: proxy, ip: ip)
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

    func providerSample(_ observation: ExitObservation) throws -> ExitObservation {
        try engine.validate(observation, scope: .any, anchor: nil)
    }

    func validateCandidate(_ observation: ExitObservation, for endpoint: String) throws {
        let record = try policy(for: endpoint)
        _ = try engine.validate(observation, scope: record.scope, anchor: nil)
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
        let sample = try providerSample(observation)
        let anchor = replace ? nil : record.anchor
        if desktop && !replace {
            guard let anchor else { throw Self.missingDesktopBinding }
            guard anchor.ip == sample.ip else {
                throw ExitPolicyError.denied("工作区绑定 IP 为 " + anchor.ip + "，Mac 通过代理实测为 " + sample.ip + "，出口不一致。")
            }
        }
        _ = try engine.validate(sample, scope: record.scope, anchor: anchor)
        if anchor != nil { return record }
        record.anchor = sample
        database.entries[key] = record
        try save(database)
        return record
    }
}
