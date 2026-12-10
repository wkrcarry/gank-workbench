import Foundation
import Virtualization

enum WorkbenchMode: String {
    case shell, claude, desktop
}

enum Runtime {
    static let localForwarderEndpoint = "http://127.0.0.1:17868"

    static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ClaudeSandbox", isDirectory: true)
    }

    static func state(_ spec: SandboxSpec) -> URL {
        root.appendingPathComponent("instances", isDirectory: true)
            .appendingPathComponent(spec.id.uuidString.lowercased(), isDirectory: true)
    }

    private static func runner() throws -> URL {
        let path = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/vm-runner")
        guard FileManager.default.isExecutableFile(atPath: path.path) else {
            throw WorkspaceError("应用包缺少 Linux 启动程序，请重新构建或安装。")
        }
        return path
    }

    static let isDebianDesktop = Bundle.main.bundleIdentifier == "local.claudesandbox.debian"

    static func check() throws -> String {
        guard VZVirtualMachine.isSupported else { throw WorkspaceError("这台 Mac 当前无法使用硬件虚拟化。") }
        _ = try runner()
        let boot = try assets()
        let required = ["vmlinuz", "initramfs", "seed/session.sh",
                        isDebianDesktop ? "seed/debian-rootfs.tgz" : "seed/claude.zst"]
        for file in required {
            guard FileManager.default.fileExists(atPath: boot.appendingPathComponent(file).path) else {
                throw WorkspaceError("应用包缺少启动资源 " + file)
            }
        }
        return "本机虚拟化可用，Linux 环境已随应用安装。"
    }

    private static func assets() throws -> URL {
        guard let res = Bundle.main.resourceURL else { throw WorkspaceError("无法定位应用资源。") }
        return res.appendingPathComponent(isDebianDesktop ? "DesktopLinux" : "Linux", isDirectory: true)
    }

    static func proxyBridge(for spec: SandboxSpec) throws -> ManagedProxyBridge? {
        guard isDebianDesktop, let credential = spec.desktopProxyCredential else { return nil }
        return try ManagedProxyBridge(profile: ProxyCredentialStore.load(credential))
    }

    private static func resolvedProxy(_ spec: SandboxSpec, bridge: ManagedProxyBridge?) throws -> SandboxSpec {
        guard isDebianDesktop, spec.desktopProxyCredential != nil else { return spec }
        guard let bridge, bridge.isRunning else { throw WorkspaceError("工作区的代理转发尚未启动，请重新打开。") }
        return spec.usingHTTPProxy(bridge.endpoint)
    }

    static func launch(_ workspace: SandboxSpec, mode: WorkbenchMode, bridge: ManagedProxyBridge? = nil) throws -> Process {
        let spec = try resolvedProxy(workspace, bridge: bridge)
        try spec.validate()
        guard (mode == .desktop) == isDebianDesktop else {
            throw WorkspaceError(isDebianDesktop ? "请使用「打开 Claude 桌面版」或 --desktop 启动。"
                                                 : "请使用「打开终端」或「打开 Claude Code 命令行」启动。")
        }
        if mode == .desktop, spec.configuredProxy == nil {
            throw WorkspaceError("请先在工作台配置 HTTP 代理，验证通过后才能打开 Claude。")
        }
        _ = try check()
        let instance = state(spec)
        try FileManager.default.createDirectory(at: instance, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let proc = Process()
        proc.executableURL = try runner()
        var args = ["--assets", try assets().path, "--state", instance.path, "--cpus", String(spec.cpus),
                    "--memory-mib", String(spec.memoryMiB), "--hostname", spec.hostname,
                    "--mode", mode.rawValue]
        if mode == .desktop { args += ["--clipboard", spec.clipboardEnabled ? "on" : "off"] }
        if mode == .desktop, let project = spec.desktopProject {
            let folder = try project.resolved(excluding: [root, Bundle.main.bundleURL])
            args += ["--project", folder.path, "--project-id", project.identity, "--project-access", project.accessMode.rawValue]
        }
        if spec.online {
            guard let endpoint = spec.proxyEndpoint, !endpoint.isEmpty else {
                throw WorkspaceError("请在沙盒设置中填写 HTTP 代理，或选择离线模式。")
            }
            args += ["--proxy", endpoint]
        }
        proc.arguments = args
        return proc
    }

    private static func control(_ action: String, _ spec: SandboxSpec, arguments: [String] = []) throws -> String {
        let proc = Process(), output = Pipe()
        proc.executableURL = try runner()
        proc.arguments = [action, "--state", state(spec).path] + arguments
        proc.standardOutput = output
        proc.standardError = output
        try proc.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let result = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard proc.terminationStatus == 0 else { throw WorkspaceError(result.isEmpty ? "虚拟机控制请求失败。" : result) }
        return result
    }

    static func exitRule(_ spec: SandboxSpec) async throws -> ExitPolicyRecord {
        let json = try await exitControl("exit-status", spec)
        return try JSONDecoder().decode(ExitPolicyRecord.self, from: Data(json.utf8))
    }

    static func setExitScope(_ scope: ExitScope, for spec: SandboxSpec) async throws {
        _ = try await exitControl("exit-set", spec, arguments: ["--exit-scope", scope.rawValue])
    }

    static func previewExit(_ spec: SandboxSpec) async throws -> ExitObservation {
        let json = try await exitControl("exit-preview", spec)
        return try JSONDecoder().decode(ExitObservation.self, from: Data(json.utf8))
    }

    static func bindExit(_ observed: ExitObservation, for spec: SandboxSpec) async throws {
        let expected = try JSONEncoder().encode(observed)
        _ = try await exitControl("exit-bind", spec, arguments: [
            "--expect-observation", String(decoding: expected, as: UTF8.self)
        ])
    }

    private static func exitControl(_ action: String, _ spec: SandboxSpec, arguments: [String] = []) async throws -> String {
        return try await Task.detached(priority: .userInitiated) {
            var options = isDebianDesktop ? ["--mode", "desktop"] : []
            if isDebianDesktop && action == "exit-status" {
                return try control(action, spec, arguments: options + arguments)
            }
            let bridge = try proxyBridge(for: spec)
            defer { bridge?.stop() }
            guard let endpoint = try resolvedProxy(spec, bridge: bridge).configuredProxy else {
                throw WorkspaceError("请先在沙盒设置中保存指定代理。")
            }
            options += ["--proxy", endpoint]
            return try control(action, spec, arguments: options + arguments)
        }.value
    }

    static func transfer(_ spec: SandboxSpec, folder: URL, importing: Bool) throws -> String {
        _ = try check()
        let output = try control(importing ? "import" : "export", spec, arguments: [
            "--assets", try assets().path, "--cpus", String(spec.cpus), "--memory-mib", String(spec.memoryMiB),
            importing ? "--source" : "--destination", folder.path
        ] + (isDebianDesktop ? ["--mode", "desktop"] : []))
        return output.split(separator: "\n").last.map(String.init) ?? ""
    }

    static func stop(_ spec: SandboxSpec) throws { _ = try control("stop", spec) }
    static func isRunning(_ spec: SandboxSpec) throws -> Bool { try control("status", spec) == "running" }

    static func remove(_ spec: SandboxSpec) throws {
        guard try !isRunning(spec) else { throw WorkspaceError("请先停止这个沙盒。") }
        if FileManager.default.fileExists(atPath: state(spec).path) { try FileManager.default.removeItem(at: state(spec)) }
    }

    static func desktopDiskUsage(_ spec: SandboxSpec) -> String {
        let disk = state(spec).appendingPathComponent("desktop.img")
        var info = stat()
        guard lstat(disk.path, &info) == 0 else {
            return errno == ENOENT ? "首次启动时创建 · 自动扩容" : "暂时无法读取系统盘占用"
        }
        let allocated = ByteCountFormatter.string(fromByteCount: info.st_blocks * 512, countStyle: .file)
        return "已占用 " + allocated + " · 自动扩容"
    }

    static func usage() throws -> String {
        let proc = Process(), output = Pipe()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/du")
        proc.arguments = ["-sk", Bundle.main.bundlePath, root.path]
        proc.standardOutput = output
        try proc.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let rows = String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap {
            Int64($0.split(separator: "\t", maxSplits: 1).first ?? "")
        }
        guard proc.terminationStatus == 0, rows.count == 2 else { throw WorkspaceError("暂时无法统计磁盘占用。") }
        func size(_ blocks: Int64) -> String {
            ByteCountFormatter.string(fromByteCount: blocks * 1024, countStyle: .file)
        }
        return "应用与共享 Linux 镜像 " + size(rows[0]) + "，本机沙盒数据 " + size(rows[1]) + "。"
    }
}
