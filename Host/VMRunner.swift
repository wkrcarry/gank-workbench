import AppKit
import Darwin
import Foundation
import Virtualization

private struct RunnerError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private func report(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

private func systemError(_ action: String) -> RunnerError {
    RunnerError("\(action)：\(String(cString: strerror(errno)))")
}

private struct Arguments {
    let action: String
    let state: URL
    let options: [String: String]

    init(_ arguments: [String]) throws {
        var rest = arguments[...]
        action = rest.first?.hasPrefix("--") == false ? rest.removeFirst() : "run"
        let accepted: Set<String>
        switch action {
        case "run":
            accepted = ["--assets", "--state", "--cpus", "--memory-mib", "--hostname",
                        "--mode", "--proxy", "--project", "--project-id", "--project-access", "--clipboard"]
        case "import": accepted = ["--assets", "--state", "--source", "--cpus", "--memory-mib", "--mode"]
        case "export": accepted = ["--assets", "--state", "--destination", "--cpus", "--memory-mib", "--mode"]
        case "exit-status": accepted = ["--state", "--proxy", "--mode"]
        case "exit-set": accepted = ["--state", "--proxy", "--exit-scope", "--mode"]
        case "exit-preview": accepted = ["--state", "--proxy", "--assets", "--mode"]
        case "exit-bind": accepted = ["--state", "--proxy", "--assets", "--expect-observation", "--mode"]
        case "status", "stop": accepted = ["--state"]
        default: throw RunnerError("未知操作 \(action)")
        }
        var options = [String: String]()
        while let key = rest.popFirst() {
            guard accepted.contains(key), options[key] == nil, let value = rest.popFirst(),
                  !value.isEmpty, !value.hasPrefix("--") else {
                throw RunnerError("参数无效：\(key)")
            }
            options[key] = value
        }
        guard let path = options["--state"], path.hasPrefix("/") else {
            throw RunnerError("需要 --state 指定工作区状态目录的绝对路径")
        }
        self.state = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        self.options = options
    }
}

private let files = FileManager.default

private func policyStore(_ state: URL, desktop: Bool = false) throws -> ExitPolicyStore {
    guard let binary = Bundle.main.executableURL else { throw RunnerError("无法定位出口规则资源。") }
    let helper = binary.resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent("exit-policy")
    return try ExitPolicyStore(state: state, helper: helper, desktop: desktop)
}

private final class Session {
    let state: URL
    let control: URL
    let active: URL
    private var lockFD: Int32 = -1
    private var ownsLock = false
    private var publishedControl = false

    init(state: URL) throws {
        self.state = state
        active = state.appendingPathComponent("active")
        control = state.appendingPathComponent("control-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: state, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        lockFD = open(state.appendingPathComponent("vm.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else { throw systemError("无法打开客机锁") }
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
            throw RunnerError("此沙盒已在运行。请返回已打开的沙盒窗口。")
        }
        ownsLock = true
        try ProjectTransfer.clearInterrupted(in: state)
        // A killed runner may leave the last session's dropped files on the Mac.
        if let name = try? String(contentsOf: active, encoding: .utf8),
           name.hasPrefix("control-"), UUID(uuidString: String(name.dropFirst(8))) != nil {
            let previous = state.appendingPathComponent(name, isDirectory: true)
            var info = stat()
            if lstat(previous.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() {
                let drops = previous.appendingPathComponent("drops", isDirectory: true)
                if lstat(drops.path, &info) == 0 { try files.removeItem(at: drops) }
            }
        }
        try files.createDirectory(at: control, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try Data(control.lastPathComponent.utf8).write(to: active, options: .atomic)
        publishedControl = true
    }

    deinit {
        if ownsLock {
            if publishedControl { try? files.removeItem(at: active) }
            try? files.removeItem(at: control)
        }
        if lockFD >= 0 { close(lockFD) }
    }

    var poweroff: URL { control.appendingPathComponent("poweroff") }

    func requestStop() throws {
        try Data().write(to: poweroff, options: .atomic)
    }

    static func isRunning(_ state: URL) throws -> Bool {
        let fd = open(state.appendingPathComponent("vm.lock").path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return false }
        guard fd >= 0 else { throw systemError("无法读取沙盒状态") }
        defer { close(fd) }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 { return false }
        guard errno == EWOULDBLOCK else { throw systemError("无法查询沙盒锁") }
        return true
    }

    static func stop(_ state: URL) throws {
        guard try isRunning(state) else { return }
        let active = state.appendingPathComponent("active")
        // A fresh session publishes its private control directory just after obtaining the lock.
        var name: String?
        for _ in 0..<20 {
            if let value = try? String(contentsOf: active, encoding: .utf8),
               value.hasPrefix("control-"), UUID(uuidString: String(value.dropFirst(8))) != nil {
                name = value
                break
            }
            if try !isRunning(state) { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard let name else { throw RunnerError("沙盒控制目录还未就绪，请重试停止") }
        let dir = state.appendingPathComponent(name)
        do {
            try Data().write(to: dir.appendingPathComponent("poweroff"), options: .atomic)
        } catch {
            if try !isRunning(state) { return }
            throw error
        }
        for _ in 0..<200 {
            if try !isRunning(state) { return }
            if (try? String(contentsOf: active, encoding: .utf8)) != name { return }
            Thread.sleep(forTimeInterval: 0.2)
        }
        throw RunnerError("客机仍在处理关机请求；可在客机终端退出后再次检查。")
    }

    func disk(desktop: Bool, autoGrow: Bool) throws -> URL {
        let url = state.appendingPathComponent(desktop ? "desktop.img" : "disk.img")
        if autoGrow {
            let properties = try state.resourceValues(forKeys: [.volumeSupportsSparseFilesKey])
            guard properties.volumeSupportsSparseFiles == true else {
                throw RunnerError("此存储位置不支持稀疏文件。请在支持稀疏文件的卷（如 APFS）存放 Debian 系统盘。")
            }
        }
        if !files.fileExists(atPath: url.path) {
            let temporary = state.appendingPathComponent("disk-\(UUID().uuidString).tmp")
            let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw systemError("无法建立客机磁盘") }
            defer {
                close(fd)
                try? files.removeItem(at: temporary)
            }
            let marker = Array("WORKBENCH-NEW-DISK-v1\n".utf8)
            guard marker.withUnsafeBytes({ write(fd, $0.baseAddress!, $0.count) }) == marker.count else {
                throw systemError("无法写入新磁盘标记")
            }
            // The disk is sparse. Only guest-written blocks occupy host storage.
            let capacity: off_t = desktop ? 5_000_000_000 : 2_684_354_560
            guard ftruncate(fd, capacity) == 0 else { throw systemError("无法分配稀疏磁盘") }
            try files.moveItem(at: temporary, to: url)
        }
        let info = try files.attributesOfItem(atPath: url.path)
        guard info[.type] as? FileAttributeType == .typeRegular,
              let bytes = info[.size] as? NSNumber, bytes.uint64Value > 0,
              bytes.uint64Value.isMultiple(of: 512) else {
            throw RunnerError("现有客机磁盘格式无效，未改动磁盘")
        }
        if autoGrow { try prepareDesktopDisk(url) }
        return url
    }

    // VZ captures the block device capacity at attachment. Give ext4 a sparse
    // address range on the stopped disk; the guest grows the filesystem online.
    private func prepareDesktopDisk(_ url: URL) throws {
        let fd = open(url.path, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw systemError("无法打开 Debian 系统盘") }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1 else {
            throw RunnerError("Debian 系统盘必须是工作区内的独立文件")
        }
        var header = [UInt8](repeating: 0, count: 2048)
        guard pread(fd, &header, header.count, 0) == header.count else {
            throw RunnerError("无法识别 Debian 系统盘")
        }
        let fresh = header.starts(with: "WORKBENCH-NEW-DISK-v1\n".utf8)
        // The persistent image is unpartitioned ext4. Its superblock starts at 1024.
        let desktop = header[1080..<1082].elementsEqual([0x53, 0xef]) &&
            header[1144..<1160].prefix(while: { $0 != 0 }).elementsEqual("WORKBENCH-DESK".utf8)
        guard fresh || desktop else { throw RunnerError("未识别的 Debian 系统盘，已保留原文件") }
        if desktop {
            func word(_ offset: Int) -> UInt64 {
                header[offset..<offset+4].reversed().reduce(0) { ($0 << 8) | UInt64($1) }
            }
            let shift = word(1048), blocks = word(1028) | (word(1360) << 32)
            guard shift <= 6, blocks > 0, blocks <= UInt64(st.st_size) / (1024 << shift) else {
                throw RunnerError("Debian 系统盘已截断或文件系统无效，已保留原文件")
            }
        }
        var volume = statfs()
        guard fstatfs(fd, &volume) == 0 else { throw systemError("无法读取本机剩余空间") }
        if fresh && volume.f_bavail * UInt64(volume.f_bsize) < 4 << 30 {
            throw RunnerError("首次安装 Debian 需要本机至少有 4 GiB 可用空间（含预留空间）。")
        }
        let capacity = Int64(volume.f_blocks * UInt64(volume.f_bsize))
        if capacity > st.st_size && ftruncate(fd, capacity) != 0 {
            throw systemError("无法扩展 Debian 稀疏系统盘")
        }
    }
}

private func share(_ directory: URL, tag: String, readOnly: Bool) throws -> VZVirtioFileSystemDeviceConfiguration {
    var isDirectory: ObjCBool = false
    guard files.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
        throw RunnerError("找不到目录 \(directory.path)")
    }
    let device = VZVirtioFileSystemDeviceConfiguration(tag: tag)
    device.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: directory, readOnly: readOnly))
    return device
}

private final class TerminalMode {
    private var saved: termios?
    init() {
        guard isatty(STDIN_FILENO) == 1 else { return }
        var settings = termios()
        guard tcgetattr(STDIN_FILENO, &settings) == 0 else { return }
        let original = settings
        cfmakeraw(&settings)
        if tcsetattr(STDIN_FILENO, TCSANOW, &settings) == 0 { saved = original }
    }
    deinit {
        if var original = saved { tcsetattr(STDIN_FILENO, TCSANOW, &original) }
    }
}

private final class Runner: NSObject, VZVirtualMachineDelegate {
    private let vm: VZVirtualMachine
    private let lifecycle = Pipe()
    private let session: Session
    let transfer: ProjectTransfer?
    private let proxy: WorkbenchProxy?
    private let exitGuard: ExitGuard?
    private var statusBuffer = Data()
    private let isDesktop: Bool
    private let clipboardEnabled: Bool
    private let clipboardSharing = ClipboardSharing()
    private var desktopWindow: DesktopWindow?
    private var desktopFailed = false
    private var reportedReady = false
    private var transferFinished = false
    private var browserBridge: GuestBrowserBridge?
    private var terminal: TerminalMode?
    private var signals: [DispatchSourceSignal] = []
    private var monitor: DispatchSourceTimer?
    private var exitCode: Int32?

    init(_ arguments: Arguments, session: Session) throws {
        self.session = session
        let settings = arguments.options
        let mode = arguments.action == "run" ? (settings["--mode"] ?? "shell") : arguments.action
        isDesktop = mode == "desktop"
        if let value = settings["--clipboard"], !isDesktop || !["on", "off"].contains(value) {
            throw RunnerError("--clipboard 仅适用于 Debian 桌面，可选值为 on 或 off。")
        }
        clipboardEnabled = isDesktop && settings["--clipboard"] != "off"
        if arguments.action != "run", let diskMode = settings["--mode"], diskMode != "desktop" {
            throw RunnerError("项目传输的 --mode 只能指定 desktop")
        }
        let desktopDisk = settings["--mode"] == "desktop"
        guard VZVirtualMachine.isSupported else { throw RunnerError("这台 Mac 没有可用的虚拟化支持") }
        guard let path = settings["--assets"] else { throw RunnerError("缺少 --assets 启动资源目录") }
        let assets = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
        if desktopDisk {
            for name in ["seed/debian-rootfs.tgz", "seed/desktop-session.sh"] {
                guard files.isReadableFile(atPath: assets.appendingPathComponent(name).path) else {
                    throw RunnerError("桌面版启动资源不完整，缺少 " + name)
                }
            }
        } else if files.fileExists(atPath: assets.appendingPathComponent("seed/debian-rootfs.tgz").path) {
            throw RunnerError("Debian 桌面资源需配合 --mode desktop 使用")
        }
        var protectedDirectories = [session.state, assets]
        if let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            protectedDirectories.append(support.appendingPathComponent("ClaudeSandbox", isDirectory: true))
        }
        if let binary = Bundle.main.executableURL,
           let app = sequence(first: binary, next: { $0.path == "/" ? nil : $0.deletingLastPathComponent() })
                .first(where: { $0.pathExtension == "app" }) {
            protectedDirectories.append(app)
        }
        guard let projectAccess = ProjectAccess(rawValue: settings["--project-access"] ?? ProjectAccess.readOnly.rawValue),
              settings["--project-access"] == nil || settings["--project"] != nil else {
            throw RunnerError("--project-access 需要 --project，可选值为 ro 或 rw。")
        }
        let selectedProject = try settings["--project"].map { path in
            guard mode == "desktop", path.hasPrefix("/") else { throw RunnerError("仅 Debian 桌面可以共享本机项目，请指定文件夹的绝对路径。") }
            return try SharedProjectFolder(URL(fileURLWithPath: path, isDirectory: true), accessMode: projectAccess, excluding: protectedDirectories)
        }
        if let expectedID = settings["--project-id"], selectedProject?.identity != expectedID {
            throw RunnerError("授权的项目文件夹已改变，请在工作台重新选择。")
        }
        let kernel = assets.appendingPathComponent("vmlinuz")
        let ramdisk = assets.appendingPathComponent("initramfs")
        for file in [kernel, ramdisk] where !files.isReadableFile(atPath: file.path) {
            throw RunnerError("缺少客机启动资源 \(file.path)")
        }
        let name = settings["--hostname"] ?? "sandbox"
        let configuredProxy = try settings["--proxy"].map(WorkbenchProxy.init(address:))
        if isDesktop && configuredProxy == nil {
            throw RunnerError("请先在 Gank 工作台配置 HTTP 代理，再打开 Claude 桌面版。")
        }
        if isDesktop && !files.isReadableFile(atPath: assets.appendingPathComponent("seed/check-desktop-exit.py").path) {
            throw RunnerError("桌面启动资源缺少 Debian 出口 IP 校验，请更新工作台。")
        }
        proxy = configuredProxy
        exitGuard = try configuredProxy.map {
            try ExitGuard(proxy: $0, store: policyStore(session.state, desktop: mode == "desktop"),
                          control: session.control, log: report)
        }
        if let ip = exitGuard?.boundIP {
            try Data(ip.utf8).write(to: session.control.appendingPathComponent("expected-ip"), options: .atomic)
        }
        let zone = exitGuard?.timezone ?? "UTC"
        report("客机时区 " + zone)
        if arguments.action == "run" {
            guard ["shell", "claude", "desktop"].contains(mode) else { throw RunnerError("启动模式无效") }
            transfer = nil
        } else {
            let key = arguments.action == "import" ? "--source" : "--destination"
            guard let selected = settings[key] else { throw RunnerError("缺少所选目录参数 " + key) }
            transfer = try ProjectTransfer(action: mode, path: selected, state: session.state, assets: assets)
        }
        guard name.range(of: "^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$", options: .regularExpression) != nil else { throw RunnerError("主机名、时区或启动模式无效") }
        let config = VZVirtualMachineConfiguration()
        guard let cpus = Int(settings["--cpus"] ?? "2"),
              (VZVirtualMachineConfiguration.minimumAllowedCPUCount...VZVirtualMachineConfiguration.maximumAllowedCPUCount).contains(cpus),
              let memory = UInt64(settings["--memory-mib"] ?? "4096"),
              (VZVirtualMachineConfiguration.minimumAllowedMemorySize >> 20...VZVirtualMachineConfiguration.maximumAllowedMemorySize >> 20).contains(memory)
        else { throw RunnerError("CPU 或内存超出本机虚拟化支持范围") }
        config.cpuCount = cpus
        config.memorySize = memory << 20
        let boot = VZLinuxBootLoader(kernelURL: kernel)
        boot.initialRamdiskURL = ramdisk
        var command = "console=hvc0 rdinit=/init panic=-1 sandbox.mode=\(mode) sandbox.hostname=\(name) sandbox.timezone=\(zone)"
        var shares = [try share(assets.appendingPathComponent("seed"), tag: "seed", readOnly: true),
                      try share(session.control, tag: "control", readOnly: true)]
        if let selectedProject {
            let directory = try selectedProject.resolved(excluding: protectedDirectories)
            try Data(selectedProject.name.utf8).write(to: session.control.appendingPathComponent("project-name"), options: .atomic)
            shares.append(try share(directory, tag: "project", readOnly: selectedProject.accessMode == .readOnly))
            command += " sandbox.project=" + selectedProject.accessMode.rawValue
        }
        if configuredProxy != nil {
            config.socketDevices = [VZVirtioSocketDeviceConfiguration()]
            command += " sandbox.proxy=17895"
        }
        if isDesktop {
            try files.createDirectory(at: session.control.appendingPathComponent("drops", isDirectory: true),
                                      withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
            if clipboardEnabled {
                clipboardSharing.configure(config)
                command += " sandbox.clipboard=1"
            }
            let display = VZVirtioGraphicsDeviceConfiguration()
            display.scanouts = [VZVirtioGraphicsScanoutConfiguration(widthInPixels: 1280, heightInPixels: 800)]
            config.graphicsDevices = [display]
            config.keyboards = [VZUSBKeyboardConfiguration()]
            config.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
        }
        config.directorySharingDevices = shares
        boot.commandLine = command
        config.bootLoader = boot
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        let autoGrow = desktopDisk && files.isReadableFile(atPath: assets.appendingPathComponent("seed/desktop-storage.py").path)
        let disk = try VZDiskImageStorageDeviceAttachment(url: session.disk(desktop: desktopDisk, autoGrow: autoGrow), readOnly: false,
                                                          cachingMode: .automatic, synchronizationMode: .full)
        config.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: disk)]
        if let transfer { config.storageDevices.append(try transfer.device()) }
        let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
        serial.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: transfer == nil && !isDesktop ? .standardInput : nil,
                                                             fileHandleForWriting: .standardOutput)
        let statusPort = VZVirtioConsoleDeviceSerialPortConfiguration()
        statusPort.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: nil,
                                                                  fileHandleForWriting: lifecycle.fileHandleForWriting)
        config.serialPorts = [serial, statusPort]
        try config.validate()
        vm = VZVirtualMachine(configuration: config)
        super.init()
        vm.delegate = self
    }

    private func complete(_ code: Int32) {
        guard exitCode == nil else { return }
        exitCode = code
        terminal = nil
        if let desktopWindow {
            MainActor.assumeIsolated { desktopWindow.finish() }
        } else {
            CFRunLoopStop(CFRunLoopGetMain())
        }
    }

    private func updateClipboard(_ focused: Bool) {
        if clipboardEnabled, vm.state == .running {
            clipboardSharing.setActive(focused, on: vm)
        }
    }

    private func readStatus() {
        let fd = lifecycle.fileHandleForReading.fileDescriptor
        var buffer = [UInt8](repeating: 0, count: 256)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            statusBuffer.append(contentsOf: buffer.prefix(count))
            while let newline = statusBuffer.firstIndex(of: 10) {
                let message = String(decoding: statusBuffer[..<newline], as: UTF8.self)
                    .trimmingCharacters(in: .newlines)
                statusBuffer.removeSubrange(...newline)
                if let desktopWindow {
                    MainActor.assumeIsolated { desktopWindow.showGuestStatus(message) }
                }
                switch message {
                case "NETWORK_READY": exitGuard?.guestReady()
                case "DESKTOP_PROXY_CHECK": report("[workbench] GUEST_CHECK_STARTED")
                case "READY": reportedReady = true
                case "DESKTOP_FAILED": desktopFailed = true
                case "TRANSFER_OK": transferFinished = true
                default:
                    let parts = message.split(separator: " ", maxSplits: 1)
                    if isDesktop, parts.count == 2, parts[0] == "EXIT_OK" || parts[0] == "EXIT_FAILED",
                       let token = UUID(uuidString: String(parts[1])) {
                        exitGuard?.guestResult(token: token, passed: parts[0] == "EXIT_OK")
                    }
                }
            }
            if statusBuffer.count > 256 { statusBuffer.removeAll() }
        }
    }

    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        readStatus()
        if transfer != nil {
            if !transferFinished { report("项目传输未完成，请检查客机输出。") }
            complete(transferFinished ? 0 : 1)
        } else if desktopFailed {
            report("Debian 中的 Claude 桌面启动失败或异常退出，请查看客机输出。")
            complete(1)
        } else if reportedReady || files.fileExists(atPath: session.poweroff.path) {
            complete(0)
        } else {
            report("客机在完成初始化之前已停止，请检查终端中的启动输出。")
            complete(1)
        }
    }

    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        report("客机异常停止：\(error.localizedDescription)")
        complete(1)
    }

    private func requestShutdown() {
        do { try session.requestStop() }
        catch { report("发送关机请求失败：\(error.localizedDescription)") }
    }

    func run() -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        for number in [SIGTERM, SIGHUP, SIGINT] {
            signal(number, SIG_IGN)
            let signalSource = DispatchSource.makeSignalSource(signal: number, queue: .main)
            signalSource.setEventHandler { [weak self] in self?.requestShutdown() }
            signalSource.resume()
            signals.append(signalSource)
        }
        let fd = lifecycle.fileHandleForReading.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            report("无法确认客机启动状态。"); return 1
        }
        let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        reader.setEventHandler { [weak self] in self?.readStatus() }
        reader.resume()
        exitGuard?.start()
        let parent = getppid()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            self?.exitGuard?.tick()
            if getppid() != parent { self?.requestShutdown() }
        }
        timer.resume()
        monitor = timer
        if isDesktop {
            desktopWindow = MainActor.assumeIsolated {
                DesktopWindow(vm: vm, control: session.control, clipboardEnabled: clipboardEnabled, clipboardFocus: { [weak self] focused in
                    self?.updateClipboard(focused)
                }) { [weak self] in self?.requestShutdown() }
            }
        } else if transfer == nil {
            terminal = TerminalMode()
        }
        vm.start { [self] result in
            do {
                try result.get()
                if clipboardEnabled {
                    MainActor.assumeIsolated { updateClipboard(desktopWindow?.isClipboardFocused == true) }
                    // The guest opens the agent only after this initial focus decision.
                    try Data().write(to: session.control.appendingPathComponent("clipboard-ready"), options: .atomic)
                }
                try proxy?.attach(to: vm)
                if proxy != nil && !isDesktop {
                    let bridge = GuestBrowserBridge(state: session.state)
                    try bridge.attach(to: vm)
                    browserBridge = bridge
                }
            } catch {
                report("启动客机失败：\(error.localizedDescription)")
                complete(1)
            }
        }
        if let desktopWindow, exitCode == nil {
            MainActor.assumeIsolated { desktopWindow.run() }
        } else {
            while exitCode == nil { CFRunLoopRun() }
        }
        signals.forEach { $0.cancel() }
        timer.cancel()
        reader.cancel()
        exitGuard?.stop()
        return exitCode ?? 1
    }
}

@main
private enum VMRunner {
    private static func boot(_ arguments: Arguments) throws -> Int32 {
        let session = try Session(state: arguments.state)
        let runner = try Runner(arguments, session: session)
        let code = runner.run()
        if code == 0, let transfer = runner.transfer { print(try transfer.finish()) }
        return code
    }

    private static func exitSettings(_ args: Arguments) throws {
        let mode = args.options["--mode"]
        guard mode == nil || mode == "desktop" else { throw RunnerError("出口规则的 --mode 只能指定 desktop。") }
        let store = try policyStore(args.state, desktop: mode == "desktop")
        let encoder = JSONEncoder()
        func output<T: Encodable>(_ value: T) throws { print(String(decoding: try encoder.encode(value), as: UTF8.self)) }
        if args.action == "exit-status" {
            try output(store.policy(for: args.options["--proxy"]))
            return
        }
        guard let endpoint = args.options["--proxy"] else { throw RunnerError("需要指定 HTTP 代理。") }
        let proxy = try WorkbenchProxy(address: endpoint)
        switch args.action {
        case "exit-preview":
            let sample = try proxy.probe.observe(using: store)
            try store.validateCandidate(sample, for: endpoint)
            try output(sample)
        default:
            let session = try Session(state: args.state)
            try withExtendedLifetime(session) {
                if args.action == "exit-set" {
                    guard let scope = args.options["--exit-scope"].flatMap(ExitScope.init(rawValue:)) else {
                        throw RunnerError("请选择有效的出口规则。")
                    }
                    try store.setScope(scope, for: endpoint)
                } else {
                    guard let json = args.options["--expect-observation"],
                          let expected = try? JSONDecoder().decode(ExitObservation.self, from: Data(json.utf8)) else {
                        throw RunnerError("请先预览并确认当前代理出口。")
                    }
                    let sample = try proxy.probe.observe(using: store)
                    guard sample == expected else { throw RunnerError("出口与刚才显示的信息不同，请重新预览。") }
                    _ = try store.rebind(sample, for: endpoint)
                }
                try output(store.policy(for: endpoint))
            }
        }
    }

    static func main() {
        do {
            let arguments = try Arguments(Array(CommandLine.arguments.dropFirst()))
            switch arguments.action {
            case "exit-status", "exit-set", "exit-preview", "exit-bind": try exitSettings(arguments)
            case "status":
                print(try Session.isRunning(arguments.state) ? "running" : "stopped")
            case "stop":
                try Session.stop(arguments.state)
                print("stopped")
            default:
                let code = try boot(arguments)
                if code != 0 { exit(code) }
            }
        } catch {
            report(error.localizedDescription)
            exit(1)
        }
    }
}
