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
        for enabled in [false, true] {
            restored.shareClipboard = enabled
            let saved = try JSONEncoder().encode(restored)
            restored = try JSONDecoder().decode(SandboxSpec.self, from: saved)
            precondition(restored.clipboardEnabled == enabled)
        }
        print("PASS: clipboard defaults and saved preferences")
    }
}
