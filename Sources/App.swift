import AppKit
import SwiftUI

@main
struct ClaudeSandboxApp: App {
    @NSApplicationDelegateAdaptor(WorkbenchAppDelegate.self) private var appDelegate
    @StateObject private var workspace = SandboxWorkspace()
    private let title = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
        ?? ProcessInfo.processInfo.processName

    var body: some Scene {
        Window(Text(verbatim: title), id: "workspace") {
            Group {
                if let session = workspace.session {
                    ConsoleScreen(session: session) { workspace.finishConsole() }.id(session.id)
                } else {
                    WorkspaceView(model: workspace)
                }
            }.frame(minWidth: 740, minHeight: 530)
        }
        .defaultSize(width: 850, height: 590)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}

@MainActor
private final class SandboxWorkspace: ObservableObject {
    @Published var session: VMConsole?
    @Published var items: [SandboxSpec] = []
    @Published var selection: UUID?
    @Published var progress: String?
    @Published var startedAt = Date()
    @Published var message = ""
    @Published var isError = false
    @Published var canSave = false
    @Published var observedRunning: [UUID: Bool] = [:]
    @Published private(set) var lastDesktopMeasurement: [UUID: String] = [:]

    private let queue = DispatchQueue(label: "ClaudeSandbox.runtime", qos: .userInitiated)

    init() {
        // A closed runner pipe reports a failed write without terminating the GUI.
        signal(SIGPIPE, SIG_IGN)
        reload()
        let args = CommandLine.arguments
        if let spec = selected, let mode = [WorkbenchMode.desktop, .claude, .shell].first(where: { args.contains("--" + $0.rawValue) }) {
            start(spec, mode: mode)
        }
    }

    var selected: SandboxSpec? { items.first { $0.id == selection } }

    func reload() {
        do {
            items = try WorkspaceStore.load()
            if items.isEmpty {
                let spec = SandboxSpec(id: UUID(), name: "本地工作区", hostname: "workbench",
                                       cpus: 2, memoryMiB: 4096, online: false)
                try WorkspaceStore.save([spec])
                items = [spec]
            }
            if selected == nil { selection = items.first?.id }
            canSave = true
            message = ""
            isError = false
        } catch {
            canSave = false
            report("读取沙盒列表失败。\n\(error.localizedDescription)", error: true)
        }
    }

    func save(_ spec: SandboxSpec) throws {
        try spec.validate()
        var updated = items
        let index = updated.firstIndex { $0.id == spec.id }
        let previousCredential = index.flatMap { items[$0].desktopProxyCredential }
        if let index { updated[index] = spec } else { updated.append(spec) }
        try WorkspaceStore.save(updated)
        items = updated
        selection = spec.id
        report(index == nil ? "已创建「\(spec.name)」。Linux 环境已随应用准备。"
               : "已保存「\(spec.name)」的设置。若沙盒正在运行，请先停止再启动以应用修改。")
        discardUnusedCredential(previousCredential)
    }

    func start(_ spec: SandboxSpec, mode: WorkbenchMode) {
        if mode == .desktop, spec.desktopProxyCredential != nil {
            run("正在连接工作区代理…", work: { try Runtime.proxyBridge(for: spec) },
                finish: { bridge in self.openConsole(spec, mode: mode, bridge: bridge) })
        } else {
            openConsole(spec, mode: mode)
        }
    }

    private func openConsole(_ spec: SandboxSpec, mode: WorkbenchMode, bridge: ManagedProxyBridge? = nil) {
        if mode == .desktop { lastDesktopMeasurement.removeValue(forKey: spec.id) }
        do {
            let terminal = try VMConsole(spec, mode: mode, bridge: bridge)
            session = terminal
            WorkbenchAppDelegate.session = terminal
            if mode == .desktop {
                terminal.startDesktop { [weak self] problem in
                    self?.finishConsole()
                    self?.report(problem, error: true)
                }
            }
        } catch { report(error.localizedDescription, error: true) }
    }

    func finishConsole() {
        if let session {
            observedRunning[session.spec.id] = false
            if session.mode == .desktop {
                lastDesktopMeasurement[session.spec.id] = session.desktopStatus.lastMeasurement
            }
        }
        session = nil
        WorkbenchAppDelegate.session = nil
        message = ""
    }

    func stop(_ spec: SandboxSpec) {
        run("正在停止「\(spec.name)」…", work: {
            try Runtime.stop(spec)
        }, finish: { _ in
            self.observedRunning[spec.id] = false
            self.report("已停止「\(spec.name)」。")
        })
    }

    func transfer(_ spec: SandboxSpec, importing: Bool) {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.allowsMultipleSelection = false
        picker.prompt = importing ? "导入这个目录的副本" : "导出到这里"
        picker.message = importing ? "导入后，此目录的副本会成为当前工作副本。工作台跳过 .git、.env、常见密钥文件及链接。" : "工作台会在所选位置新建一个目录，供你检查和比较修改。"
        guard picker.runModal() == .OK, let folder = picker.url else { return }
        run(importing ? "正在导入项目副本…" : "正在导出项目副本…", work: {
            guard try !Runtime.isRunning(spec) else {
                throw WorkspaceError("请先停止沙盒，再导入或导出工作副本。")
            }
            return try Runtime.transfer(spec, folder: folder, importing: importing)
        }, finish: { result in
            self.report(importing ? result : "已导出到 " + result)
        })
    }

    func saveProxy(_ address: String, for spec: SandboxSpec) throws {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        try save(spec.usingHTTPProxy(value.isEmpty ? nil : try HTTPProxyEndpoint(value).url))
    }

    func configureProxy(_ profile: ManagedProxyProfile?, for spec: SandboxSpec) async throws -> ExitObservation {
        let localEndpoint = Runtime.localForwarderEndpoint
        let observed = try await Task.detached(priority: .userInitiated) {
            guard try !Runtime.isRunning(spec) else {
                throw WorkspaceError("请先停止这个工作区，再更换代理。")
            }
            let bridge = try profile.map { try ManagedProxyBridge(profile: $0) }
            defer { bridge?.stop() }
            let candidate = spec.usingHTTPProxy(bridge?.endpoint ?? localEndpoint)
            do { return try await Runtime.previewExit(candidate) }
            catch {
                if profile == nil {
                    throw WorkspaceError("本机转发器验证失败。请检查转发器是否在 17868 端口运行，或改选「供应商账号」。\n" + error.localizedDescription)
                }
                throw error
            }
        }.value

        guard var updated = items.first(where: { $0.id == spec.id }) else {
            throw WorkspaceError("此工作区已删除。")
        }
        if let profile {
            let id = UUID()
            try await Task.detached { try ProxyCredentialStore.save(profile, for: id) }.value
            updated.desktopProxyCredential = id
            do { try save(updated) }
            catch {
                try ProxyCredentialStore.remove(id)
                throw error
            }
        } else {
            try save(updated.usingHTTPProxy(localEndpoint))
        }
        if !isError { report("代理配置已保存，检测到的出口为 " + observed.ip + "。") }
        return observed
    }

    private func discardUnusedCredential(_ id: UUID?) {
        guard let id, !items.contains(where: { $0.desktopProxyCredential == id }) else { return }
        do { try ProxyCredentialStore.remove(id) }
        catch { report("工作区已更新，旧代理凭据未能从钥匙串移除。\n" + error.localizedDescription, error: true) }
    }

    func chooseProject(_ spec: SandboxSpec) {
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.allowsMultipleSelection = false
        picker.prompt = "只读共享此文件夹"
        picker.message = "Debian 和 Claude 可以读取此目录内的文件，包括隐藏文件。"
        guard picker.runModal() == .OK, let folder = picker.url else { return }
        changeProject(spec) { try SharedProjectFolder(folder, excluding: [Runtime.root, Bundle.main.bundleURL]) }
    }

    func setProjectAccess(_ spec: SandboxSpec, project: SharedProjectFolder, to mode: ProjectAccess) {
        if mode == .readWrite {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "允许直接修改「\(project.name)」中的原件？"
            alert.informativeText = "Debian 中可访问此目录的程序都能修改或删除 Mac 上的原件。如果文件与目录外的文件是硬链接，原地修改也会影响外面的文件。"
            alert.addButton(withTitle: "取消")
            alert.addButton(withTitle: "允许直接写入")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        changeProject(spec) { try project.checkedGrant(for: mode, excluding: [Runtime.root, Bundle.main.bundleURL]) }
    }

    func changeProject(_ spec: SandboxSpec, prepare: @escaping () throws -> SharedProjectFolder?) {
        run("正在更新项目授权…", work: {
            guard try !Runtime.isRunning(spec) else {
                throw WorkspaceError("请先停止正在运行的沙盒，再更改项目授权。")
            }
            return try prepare()
        }, finish: { grant in
            var updated = spec
            updated.desktopProject = grant
            try self.save(updated)
            self.report(grant.map { "已保存「\($0.name)」的授权，下次打开 Claude 时生效。" } ?? "已取消共享本机文件夹。")
        })
    }

    func remove(_ spec: SandboxSpec) {
        run("正在删除「\(spec.name)」…", work: {
            try Runtime.remove(spec)
        }, finish: { _ in
            let updated = self.items.filter { $0.id != spec.id }
            try WorkspaceStore.save(updated)
            self.items = updated
            if self.selection == spec.id { self.selection = updated.first?.id }
            self.observedRunning.removeValue(forKey: spec.id)
            self.report("已删除「\(spec.name)」。")
            self.discardUnusedCredential(spec.desktopProxyCredential)
        })
    }

    func refresh(_ spec: SandboxSpec) {
        run("正在查询「\(spec.name)」的状态…", work: {
            try Runtime.isRunning(spec)
        }, finish: { state in
            self.observedRunning[spec.id] = state
            self.report("已更新「\(spec.name)」的运行状态。")
        })
    }

    func check() {
        run("正在检查本机运行环境…", work: { try Runtime.check() }, finish: { output in
            self.report(output.isEmpty ? "运行环境检查通过。" : output)
        })
    }

    func usage() {
        run("正在读取资源占用…", work: { try Runtime.usage() }, finish: { output in
            self.report(output.isEmpty ? "当前没有资源占用记录。" : output)
        })
    }

    func openHelp() {
        guard let url = Bundle.main.url(forResource: "使用说明", withExtension: "md"),
              NSWorkspace.shared.open(url) else {
            report("未能打开使用说明。请查看应用包 Contents/Resources 下的「使用说明.md」。", error: true)
            return
        }
    }

    private func run<Output>(_ label: String, work: @escaping () throws -> Output,
                             finish: @escaping (Output) throws -> Void) {
        guard progress == nil else { return }
        progress = label
        startedAt = Date()
        message = ""
        isError = false
        queue.async {
            let result = Result { try work() }
            DispatchQueue.main.async {
                defer { self.progress = nil }
                do {
                    try finish(result.get())
                } catch {
                    self.report(error.localizedDescription, error: true)
                }
            }
        }
    }

    private func report(_ text: String, error: Bool = false) {
        message = text
        isError = error
    }
}

private struct ExitRuleTarget: Identifiable {
    let spec: SandboxSpec
    var preview: ExitObservation? = nil
    var id: UUID { spec.id }
}

private struct WorkspaceView: View {
    @ObservedObject var model: SandboxWorkspace
    @State private var editor: EditorTarget?
    @State private var deleting: SandboxSpec?
    @State private var exitRules: ExitRuleTarget?
    @State private var bindingRevision = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("我的沙盒").font(.headline).padding(.horizontal, 14)
                    List(selection: $model.selection) {
                        ForEach(model.items) { spec in
                            Label(spec.name, systemImage: Runtime.isDebianDesktop ? "desktopcomputer" : "terminal").tag(spec.id)
                        }
                    }
                    .listStyle(.sidebar)
                    Button { editor = EditorTarget(existing: nil) } label: {
                        Label("新建沙盒", systemImage: "plus")
                    }
                    .keyboardShortcut("n", modifiers: .command)
                    .disabled(!model.canSave)
                    .padding(.horizontal, 14)
                }
                .padding(.vertical, 16)
                .frame(width: 215)
                .background(Color(nsColor: .controlBackgroundColor))
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if let spec = model.selected {
                            if Runtime.isDebianDesktop {
                                DesktopSettingsView(model: model, spec: spec, bindingRevision: bindingRevision,
                                    edit: { editor = EditorTarget(existing: spec) },
                                    rules: { preview in
                                        if let current = model.items.first(where: { $0.id == spec.id }) {
                                            exitRules = ExitRuleTarget(spec: current, preview: preview)
                                        }
                                    }, remove: { deleting = spec }).id(spec.id)
                            } else {
                                details(spec)
                            }
                        } else {
                            Text("创建第一个沙盒").font(.title2.weight(.semibold))
                            Text("点击左侧「新建沙盒」，设置独立的工作环境。")
                                .foregroundStyle(.secondary)
                        }
                        if let progress = model.progress {
                            Divider()
                            HStack(alignment: .top, spacing: 10) {
                                ProgressView().controlSize(.small)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(progress)
                                    HStack(spacing: 4) {
                                        Text("已用时间")
                                        Text(model.startedAt, style: .timer).monospacedDigit()
                                    }.font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        if !model.message.isEmpty {
                            Divider()
                            Label(model.isError ? "操作遇到问题" : "操作结果",
                                  systemImage: model.isError ? "exclamationmark.triangle" : "info.circle")
                                .font(.headline)
                            Text(model.message).textSelection(.enabled)
                            if !model.canSave {
                                Button("重新读取列表") { model.reload() }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(24)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack {
                Button("检查运行环境") { model.check() }.disabled(model.progress != nil)
                Button("查看资源占用") { model.usage() }.disabled(model.progress != nil)
                Spacer()
                if !Runtime.isDebianDesktop { Button("使用说明") { model.openHelp() } }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
        }
        .sheet(item: $exitRules, onDismiss: { bindingRevision += 1 }) { target in
            ExitRuleSettings(spec: target.spec, initialPreview: target.preview)
        }
        .sheet(item: $editor) { target in SandboxEditor(model: model, existing: target.existing) }
        .alert("删除这个沙盒？", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), presenting: deleting) { spec in
            Button("取消", role: .cancel) {}
            Button("删除沙盒", role: .destructive) { model.remove(spec) }
        } message: { spec in
            Text(Runtime.isDebianDesktop
                 ? "将删除「\(spec.name)」的 Debian 系统盘和盘内文件。共享的 Mac 项目文件保留。"
                 : "「\(spec.name)」的沙盒环境和专用数据将被删除。请先备份需要保留的文件。此操作无法撤销。")
        }
    }

    @ViewBuilder
    private func details(_ spec: SandboxSpec) -> some View {
        Text(spec.name).font(.largeTitle.weight(.semibold)).textSelection(.enabled)
        Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 8) {
            field("主机名", spec.hostname)
            field("时区", spec.online ? "自动跟随代理出口" : "UTC")
            field("资源上限", "\(spec.cpus) 核 CPU · \(spec.memoryMiB) MiB 内存")
            field("网络", spec.online && spec.proxyEndpoint?.isEmpty == false ? "使用指定 HTTP 代理" : "离线")
            field("项目", "终端磁盘内的独立副本")
            GridRow {
                Text("上次确认状态").foregroundStyle(.secondary)
                HStack {
                    Text(model.observedRunning[spec.id].map { $0 ? "运行中" : "已停止" } ?? "尚未检查")
                    Button("刷新") { model.refresh(spec) }.disabled(model.progress != nil)
                }
            }
        }
        HStack(spacing: 10) {
            Button("打开 Claude Code 命令行") { model.start(spec, mode: .claude) }.buttonStyle(.borderedProminent)
            Button("打开终端") { model.start(spec, mode: .shell) }
            Button("停止") { model.stop(spec) }
        }
        .disabled(model.progress != nil)
        HStack {
            Button("导入项目副本…") { model.transfer(spec, importing: true) }
            Button("导出工作目录…") { model.transfer(spec, importing: false) }
        }.disabled(model.progress != nil || model.observedRunning[spec.id] == true)
        Text(spec.online && spec.proxyEndpoint?.isEmpty == false
             ? "当前工作环境使用指定的 HTTP 代理。首次使用 Claude 时需要登录。"
             : "离线时可打开工作环境。要登录或连接模型，请在设置中填写 HTTP 代理。")
            .font(.callout).foregroundStyle(.secondary)
        HStack {
            Button("编辑设置") { editor = EditorTarget(existing: spec) }
            if spec.online, spec.proxyEndpoint?.isEmpty == false {
                Button("出口规则…") { exitRules = ExitRuleTarget(spec: spec) }
            }
            Button("删除…", role: .destructive) { deleting = spec }
        }
        .disabled(!model.canSave || model.progress != nil)
    }

    private func field(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }
}

private struct DesktopSettingsView: View {
    @ObservedObject var model: SandboxWorkspace
    let spec: SandboxSpec
    let bindingRevision: Int
    let edit: () -> Void
    let rules: (ExitObservation?) -> Void
    let remove: () -> Void
    @State private var address: String
    @State private var showingProxySetup = false
    @State private var savedPreview: ExitObservation?
    @State private var proxyError = ""
    @State private var binding: ExitPolicyRecord?
    @State private var bindingError = ""

    init(model: SandboxWorkspace, spec: SandboxSpec, bindingRevision: Int, edit: @escaping () -> Void,
         rules: @escaping (ExitObservation?) -> Void, remove: @escaping () -> Void) {
        self.model = model
        self.spec = spec
        self.bindingRevision = bindingRevision
        self.edit = edit
        self.rules = rules
        self.remove = remove
        _address = State(initialValue: spec.desktopProxyCredential == nil ? spec.configuredProxy ?? "" : "")
    }

    private var directAddress: String { spec.desktopProxyCredential == nil ? spec.configuredProxy ?? "" : "" }
    private var unsaved: Bool { address != directAddress }

    private var boundAddressText: String {
        if let binding { return binding.anchor?.ip ?? "尚未绑定" }
        return bindingError.isEmpty ? "正在读取…" : "读取失败"
    }

    private func saveProxy() {
        do {
            try model.saveProxy(address, for: spec)
            address = model.selected?.proxyEndpoint ?? ""
            proxyError = ""
        } catch { proxyError = error.localizedDescription }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(spec.name).font(.largeTitle.weight(.semibold))
                Spacer()
                Button("打开 Claude 桌面版") { model.start(spec, mode: .desktop) }
                    .buttonStyle(.borderedProminent)
                    .disabled(unsaved || !spec.hasDesktopProxy || binding?.anchor == nil)
            }
            Divider()
            HStack {
                Text("网络代理").font(.headline)
                Spacer()
                Button("一键配置代理…") { showingProxySetup = true }
            }
            if spec.desktopProxyCredential != nil {
                Label("供应商代理 · 工作台自动连接", systemImage: "checkmark.circle")
            }
            HStack {
                TextField(spec.desktopProxyCredential == nil ? "http://主机:端口" : "切换到其他 HTTP 代理地址", text: $address).textFieldStyle(.roundedBorder)
                    .accessibilityLabel("HTTP 代理地址").onSubmit { if unsaved { saveProxy() } }
                    .onChange(of: address) { _, _ in proxyError = "" }
                Button("保存代理", action: saveProxy).disabled(!unsaved)
            }
            if !proxyError.isEmpty {
                Text(proxyError).font(.callout).foregroundStyle(.red)
            }
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                GridRow {
                    Text("工作区绑定 IP").foregroundStyle(.secondary)
                    Text(boundAddressText).textSelection(.enabled)
                    Button(binding?.anchor == nil ? "绑定出口…" : "更换绑定…") { rules(nil) }
                        .disabled(!spec.hasDesktopProxy || unsaved)
                }
                GridRow {
                    Text("Debian 实测 IP").foregroundStyle(.secondary)
                    Text(model.lastDesktopMeasurement[spec.id].map { "上次启动 · " + $0 } ?? "尚未检测")
                        .textSelection(.enabled)
                }
            }
            if !bindingError.isEmpty {
                Text(bindingError).font(.callout).foregroundStyle(.red)
            } else if unsaved || !spec.hasDesktopProxy {
                Text("请先保存 HTTP 代理地址。").font(.callout).foregroundStyle(.secondary)
            } else if binding != nil && binding?.anchor == nil {
                Text("首次启动前，请检测并绑定工作区出口。").font(.callout).foregroundStyle(.secondary)
            }
            Divider()
            Text("本机项目").font(.headline)
            if let project = spec.desktopProject {
                Text(project.path).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                Text("Debian 路径  \(project.mountPath)")
                    .font(.callout).textSelection(.enabled)
                Text(project.accessMode == .readOnly ? "只读共享 · Mac 上的文件受写入保护" : "读写共享 · 编辑和删除会直接作用于 Mac 原件")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Text("尚未共享本机文件夹").foregroundStyle(.secondary)
            }
            HStack {
                Button(spec.desktopProject == nil ? "选择文件夹…" : "更换文件夹…") { model.chooseProject(spec) }
                if let project = spec.desktopProject {
                    if project.accessMode == .readOnly {
                        Button("允许直接写入…") { model.setProjectAccess(spec, project: project, to: .readWrite) }
                    } else {
                        Button("改为只读") { model.setProjectAccess(spec, project: project, to: .readOnly) }
                    }
                    Button("取消共享") { model.changeProject(spec) { nil } }
                }
            }
            Divider()
            Text("沙盒工作副本").font(.headline)
            Text("在 Debian 的文件选择窗口按 Ctrl+L，输入 /run/工作副本 即可打开。停止沙盒后可导入或导出副本。")
                .font(.callout).textSelection(.enabled)
            HStack {
                Button("导入工作副本…") { model.transfer(spec, importing: true) }
                Button("导出副本供审阅…") { model.transfer(spec, importing: false) }
            }
            Divider()
            HStack {
                Text("沙盒资源").font(.headline)
                Spacer()
                Button("编辑设置…", action: edit)
            }
            Text("\(spec.cpus) 核 CPU · \(spec.memoryMiB) MiB 内存")
            Text("系统盘   " + Runtime.desktopDiskUsage(spec))
            HStack {
                Button("停止沙盒") { model.stop(spec) }
                Spacer()
                Button("删除沙盒…", role: .destructive, action: remove)
            }
        }.disabled(model.progress != nil || !model.canSave)
        .onChange(of: directAddress) { _, value in address = value }
        .sheet(isPresented: $showingProxySetup, onDismiss: {
            guard let preview = savedPreview else { return }
            savedPreview = nil
            if binding?.anchor?.ip != preview.ip { rules(preview) }
        }) {
            ProxySetupView(editingProvider: spec.desktopProxyCredential != nil) { profile in
                savedPreview = try await model.configureProxy(profile, for: spec)
                address = profile == nil ? Runtime.localForwarderEndpoint : ""
                proxyError = ""
            }
        }
        .task(id: bindingRevision) {
            binding = nil
            bindingError = ""
            do {
                let saved = try await Runtime.exitRule(spec)
                if !Task.isCancelled { binding = saved }
            } catch {
                if !Task.isCancelled { bindingError = error.localizedDescription }
            }
        }
    }
}

private struct EditorTarget: Identifiable {
    let id = UUID()
    let existing: SandboxSpec?
}

private struct SandboxEditor: View {
    @ObservedObject var model: SandboxWorkspace
    private let id: UUID
    private let editing: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var hostname: String
    @State private var cpus: Int
    @State private var memory: String
    @State private var endpoint: String
    @State private var online: Bool
    @State private var clipboardEnabled: Bool
    @State private var error = ""

    init(model: SandboxWorkspace, existing: SandboxSpec?) {
        self.model = model
        let id = existing?.id ?? UUID()
        self.id = id
        editing = existing != nil
        _name = State(initialValue: existing?.name ?? "")
        _hostname = State(initialValue: existing?.hostname ?? "box-" + id.uuidString.prefix(8).lowercased())
        _cpus = State(initialValue: existing?.cpus ?? 2)
        _memory = State(initialValue: String(existing?.memoryMiB ?? 4096))
        _online = State(initialValue: existing?.online == true && existing?.proxyEndpoint?.isEmpty == false)
        _endpoint = State(initialValue: existing?.proxyEndpoint ?? "")
        _clipboardEnabled = State(initialValue: existing?.clipboardEnabled ?? true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(editing ? "编辑沙盒设置" : "新建沙盒").font(.title2.weight(.semibold))
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 12) {
                GridRow { Text("名称"); TextField("例如：文档项目", text: $name) }
                GridRow { Text("主机名"); TextField("box-project", text: $hostname) }
                GridRow { Text("时区"); Text(Runtime.isDebianDesktop || online ? "自动跟随代理出口" : "UTC") }
                GridRow { Text("CPU 上限"); Stepper("\(cpus) 核", value: $cpus, in: 1...8) }
                GridRow { Text("内存上限"); TextField("512–8192 MiB", text: $memory) }
                if Runtime.isDebianDesktop {
                    GridRow {
                        Text("剪贴板")
                        Toggle("同步 Mac 的文字和图片", isOn: $clipboardEnabled)
                    }
                } else {
                    GridRow {
                        Text("网络")
                        Picker("网络", selection: $online) {
                            Text("指定代理").tag(true)
                            Text("离线").tag(false)
                        }.pickerStyle(.segmented).labelsHidden()
                    }
                    if online {
                        GridRow {
                            Text("HTTP 代理")
                            TextField("http://主机:端口", text: $endpoint)
                        }
                    }
                }
            }
            .textFieldStyle(.roundedBorder)
            Text(editing ? "如沙盒正在运行，保存后先停止再启动。项目与登录数据保留。" : "内存以 MiB 为单位，可设为 512–8192。")
                .font(.callout).foregroundStyle(.secondary)
            if !error.isEmpty {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(editing ? "保存" : "创建") { save() }.keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24).frame(width: 490)
    }

    private func save() {
        guard let memoryMiB = Int(memory.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            error = "请填写整数内存上限，范围为 512–8192 MiB。"
            return
        }
        let upstream = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        if online && !Runtime.isDebianDesktop {
            guard (try? HTTPProxyEndpoint(upstream)) != nil else {
                error = "请输入 HTTP 代理主机和端口，例如 http://127.0.0.1:7890。"
                return
            }
        }
        let current = model.items.first { $0.id == id }
        let spec = SandboxSpec(id: id, name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                               hostname: hostname.trimmingCharacters(in: .whitespacesAndNewlines),
                               cpus: cpus, memoryMiB: memoryMiB,
                               online: online,
                               proxyEndpoint: online ? upstream : nil,
                               desktopProject: current?.desktopProject,
                               shareClipboard: Runtime.isDebianDesktop ? clipboardEnabled : current?.shareClipboard,
                               desktopProxyCredential: current?.desktopProxyCredential)
        do {
            try model.save(spec)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
