import Foundation

// Measurements contact only the specified proxy. Policy validation stays offline.
struct UpstreamExitPolicy {
    let executable: URL

    private struct Request: Encodable {
        let operation: String
        let scope: ExitScope?
        let anchor: ExitObservation?
        var observation: ExitObservation? = nil
        var proxy: String? = nil
        #if WORKBENCH_TESTING
        struct Fixture: Encodable { let ca: String; let fast: Bool }
        var fixture: Fixture? = nil
        #endif
    }

    private struct Verdict: Decodable {
        let state: String
        let message: String
        let observation: ExitObservation?
        let provider: String?
        let retry_after: String?
    }

    func validate(_ sample: ExitObservation, scope: ExitScope, anchor: ExitObservation?) throws -> ExitObservation {
        try sampleReply(Request(operation: "validate", scope: scope, anchor: anchor, observation: sample))
    }

    func checkIP(_ ip: String) throws {
        let sample = ExitObservation(ip: ip, country: "", region: "", city: "", timezone: "")
        _ = try run(Request(operation: "ip", scope: nil, anchor: nil, observation: sample))
    }

    func probe(_ operation: String, proxy: String, ip: String) throws -> ExitObservation {
        let sample = ExitObservation(ip: ip, country: "", region: "", city: "", timezone: "")
        var request = Request(operation: operation, scope: .any, anchor: nil, observation: sample, proxy: proxy)
        #if WORKBENCH_TESTING
        let env = ProcessInfo.processInfo.environment
        if let file = env["WORKBENCH_TEST_GEO_CA"] {
            request.fixture = .init(ca: try String(contentsOfFile: file, encoding: .utf8),
                                    fast: env["WORKBENCH_TEST_FAST_CHECKS"] == "1")
        }
        #endif
        return try sampleReply(request)
    }

    private func sampleReply(_ request: Request) throws -> ExitObservation {
        guard let sample = try run(request).observation else {
            throw ExitPolicyError.configuration("出口检测程序未返回观测结果。")
        }
        return sample
    }

    private func run(_ request: Request) throws -> Verdict {
        let failure = ExitPolicyError.configuration("未能运行随应用提供的出口规则，外网保持关闭。")
        let process = Process(), input = Pipe(), output = Pipe()
        let data = try JSONEncoder().encode(request)
        guard data.count <= 16384 else { throw failure }
        process.executableURL = executable
        process.environment = ["LC_ALL": "C"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: data)
            try input.fileHandleForWriting.close()
        } catch {
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate(); process.waitUntilExit() }
            throw failure
        }
        let reply = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, reply.count <= 4096,
              let verdict = try? JSONDecoder().decode(Verdict.self, from: reply) else { throw failure }
        switch verdict.state {
        case "passed": return verdict
        case "failed": throw ExitPolicyError.denied(verdict.message)
        case "unknown":
            if let provider = verdict.provider { throw ExitRateLimit(provider: provider, retryAfter: verdict.retry_after ?? "") }
            throw ExitPolicyError.unknown(verdict.message)
        default: throw failure
        }
    }
}
