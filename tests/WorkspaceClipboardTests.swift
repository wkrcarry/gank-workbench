import Foundation

@main
struct WorkspaceClipboardTests {
    static func main() throws {
        let fresh = SandboxSpec(id: UUID(), name: "Work", hostname: "work",
                                cpus: 2, memoryMiB: 4096, online: false)
        precondition(fresh.clipboardEnabled)

        let legacy = Data(#"{"id":"00000000-0000-0000-0000-000000000001","name":"Work","hostname":"work","cpus":2,"memoryMiB":4096,"online":false}"#.utf8)
        var restored = try JSONDecoder().decode(SandboxSpec.self, from: legacy)
        precondition(restored.clipboardEnabled)
        precondition(!restored.hasDesktopProxy && restored.desktopProxyCredential == nil)
        let credentialID = UUID()
        restored.desktopProxyCredential = credentialID
        let managed = try JSONDecoder().decode(SandboxSpec.self, from: JSONEncoder().encode(restored))
        precondition(managed.hasDesktopProxy && managed.desktopProxyCredential == credentialID)
        let direct = managed.usingHTTPProxy("http://127.0.0.1:17868")
        precondition(direct.hasDesktopProxy && direct.desktopProxyCredential == nil)
        precondition(direct.configuredProxy == "http://127.0.0.1:17868")
        precondition(!direct.usingHTTPProxy(nil).hasDesktopProxy)
        for enabled in [false, true] {
            restored.shareClipboard = enabled
            let saved = try JSONEncoder().encode(restored)
            restored = try JSONDecoder().decode(SandboxSpec.self, from: saved)
            precondition(restored.clipboardEnabled == enabled)
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let grant = try SharedProjectFolder(folder, excluding: [])
        precondition(grant.accessMode == .readOnly)
        restored.desktopProject = try grant.checkedGrant(for: .readWrite, excluding: [])
        let saved = try JSONEncoder().encode(restored)
        let reopened = try JSONDecoder().decode(SandboxSpec.self, from: saved)
        precondition(reopened.desktopProject?.accessMode == .readWrite)

        var oldWorkspace = try JSONSerialization.jsonObject(with: saved) as! [String: Any]
        var oldProject = oldWorkspace["desktopProject"] as! [String: Any]
        oldProject.removeValue(forKey: "grantedAccess")
        oldWorkspace["desktopProject"] = oldProject
        let oldData = try JSONSerialization.data(withJSONObject: oldWorkspace)
        let migrated = try JSONDecoder().decode(SandboxSpec.self, from: oldData)
        precondition(migrated.desktopProject?.accessMode == .readOnly)
        precondition(migrated.desktopProject?.identity == grant.identity)
        if getuid() != 0 {
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
            _ = try grant.resolved(excluding: [])
            precondition((try? grant.checkedGrant(for: .readWrite, excluding: [])) == nil)
        }
        print("PASS: clipboard preferences, explicit project write access and read-only legacy grants")
    }
}
