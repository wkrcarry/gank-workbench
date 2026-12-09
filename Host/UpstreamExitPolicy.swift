import Foundation

// A one-shot local request to the bundled Super Cage policy engine. It needs no
// proxy endpoint, project path, account credentials, or network connection.
struct UpstreamExitPolicy {
    let executable: URL

    private struct Request: Encodable {
        let operation: String
        let scope: ExitScope?
        let anchor: ExitObservation?
        let observation: ExitObservation
    }

    private struct Verdict: Decodable {
        let state: String
        let message: String
    }

    func checkIP(_ ip: String) throws {
        let sample = ExitObservation(ip: ip, country: "", region: "", city: "", timezone: "")
        try run(Request(operation: "ip", scope: nil, anchor: nil, observation: sample))
    }

    func evaluate(_ sample: ExitObservation, scope: ExitScope, anchor: ExitObservation?) throws {
        try run(Request(operation: "evaluate", scope: scope, anchor: anchor, observation: sample))
    }

    private func run(_ request: Request) throws {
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
        case "passed": return
        case "failed": throw ExitPolicyError.denied(verdict.message)
        case "unknown": throw ExitPolicyError.unknown(verdict.message)
        default: throw failure
        }
    }
}
