import Foundation

struct SandboxSpec: Codable, Identifiable {
    let id: UUID
    var name: String
    var hostname: String
    var cpus: Int
    var memoryMiB: Int
    var online: Bool
    var proxyEndpoint: String?
    var desktopProject: SharedProjectFolder? = nil
    var shareClipboard: Bool? = nil
    var desktopProxyCredential: UUID? = nil
    var clipboardEnabled: Bool { shareClipboard ?? true }
    var hasDesktopProxy: Bool { desktopProxyCredential != nil || configuredProxy != nil }

    var configuredProxy: String? {
        guard online, let proxyEndpoint else { return nil }
        return (try? HTTPProxyEndpoint(proxyEndpoint))?.url
    }

    func usingHTTPProxy(_ address: String?) -> Self {
        var copy = self
        copy.online = address != nil
        copy.proxyEndpoint = address
        copy.desktopProxyCredential = nil
        return copy
    }

    func validate() throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 80,
              name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            throw WorkspaceError("名称需要 1 至 80 个可显示字符。")
        }
        let pattern = "^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$"
        guard hostname.utf8.count <= 63, hostname.range(of: pattern, options: .regularExpression) != nil,
              !hostname.contains("\n"), !hostname.contains("\r") else {
            throw WorkspaceError("主机名可用小写英文字母、数字和连字符，首尾要用字母或数字，最长 63 个字符。")
        }
        guard (1...8).contains(cpus), (512...8192).contains(memoryMiB) else {
            throw WorkspaceError("CPU 范围为 1 至 8 核，内存范围为 512 至 8192 MiB。")
        }

    }
}

struct WorkspaceError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum WorkspaceStore {
    private static func location() throws -> URL {
        let support = try FileManager.default.url(for: .applicationSupportDirectory,
                                                  in: .userDomainMask,
                                                  appropriateFor: nil,
                                                  create: false)
        return support.appendingPathComponent("ClaudeSandbox", isDirectory: true)
            .appendingPathComponent("sandboxes.json")
    }

    private static func validate(_ list: [SandboxSpec]) throws {
        guard Set(list.map(\.id)).count == list.count else {
            throw WorkspaceError("沙盒清单中有重复的标识，请先恢复备份。")
        }
        for spec in list { try spec.validate() }
    }

    static func load() throws -> [SandboxSpec] {
        do {
            let list = try JSONDecoder().decode([SandboxSpec].self, from: Data(contentsOf: location()))
            try validate(list)
            return list
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return []
        }
    }

    static func save(_ list: [SandboxSpec]) throws {
        try validate(list)
        let url = try location()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(list).write(to: url, options: [.atomic])
    }
}
