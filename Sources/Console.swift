import AppKit
import SwiftUI
import WebKit

@MainActor
final class VMConsole: ObservableObject, Identifiable {
    let id = UUID()
    let spec: SandboxSpec
    let mode: WorkbenchMode
    @Published private(set) var ended = false
    @Published private(set) var desktopStatus = DesktopStatus()
    @Published private(set) var notice = "正在启动 Linux…"
    private let process: Process
    private let input = Pipe(), output = Pipe()
    private let writer = DispatchQueue(label: "LocalWorkbench.input")
    private var recentOutput = Data()
    private var statusReader = DesktopStatusReader()
    private var started = false
    private var wantsStop = false
    private var desktopFailure: ((String) -> Void)?
    private var bridge: ManagedProxyBridge?
    weak var web: WKWebView?

    init(_ spec: SandboxSpec, mode: WorkbenchMode, bridge: ManagedProxyBridge? = nil) throws {
        self.spec = spec
        self.mode = mode
        do { process = try Runtime.launch(spec, mode: mode, bridge: bridge) }
        catch {
            Self.stopBridge(bridge)
            throw error
        }
        self.bridge = bridge
    }

    private nonisolated static func stopBridge(_ bridge: ManagedProxyBridge?) {
        guard let bridge else { return }
        DispatchQueue.global(qos: .utility).async { bridge.stop() }
    }

    deinit { Self.stopBridge(bridge) }

    func startDesktop(onFailure: @escaping (String) -> Void) {
        desktopFailure = onFailure
        notice = "正在验证代理并启动 Debian…"
        startProcess()
    }

    func attach(_ view: WKWebView) {
        web = view
        if !recentOutput.isEmpty { display(recentOutput) }
        guard mode != .desktop else { return }
        view.window?.makeFirstResponder(view)
        view.evaluateJavaScript("term.focus()")
        startProcess()
    }

    private func startProcess() {
        guard !started, !ended else { return }
        started = true
        process.standardInput = input
        process.standardOutput = output
        let hostOutput = mode == .desktop ? Pipe() : output
        process.standardError = hostOutput
        do {
            try process.run()
            try? input.fileHandleForReading.close()
            try? output.fileHandleForWriting.close()
            if mode == .desktop { try? hostOutput.fileHandleForWriting.close() }
            if mode != .desktop { notice = "Linux 串口终端" }
            let proc = process, readers = DispatchGroup(), queue = DispatchQueue.global(qos: .userInitiated)
            var streams: [(FileHandle, DesktopOutputSource)] = [(output.fileHandleForReading, .guest)]
            if mode == .desktop { streams.append((hostOutput.fileHandleForReading, .host)) }
            for (pipe, source) in streams {
                queue.async(group: readers) { [weak self] in
                    while true {
                        let data = pipe.availableData
                        if data.isEmpty { break }
                        DispatchQueue.main.async { [weak self] in self?.receive(data, from: source) }
                    }
                }
            }
            // Keep the session and its dedicated proxy until the runner actually exits.
            readers.notify(queue: queue) { [self, bridge] in
                proc.waitUntilExit()
                bridge?.stop()
                DispatchQueue.main.async {
                    self.bridge = nil
                    try? self.input.fileHandleForWriting.close()
                    self.ended = true
                    self.notice = proc.terminationStatus == 0 ? "沙盒已关闭" : "启动程序退出，状态码 " + String(proc.terminationStatus)
                    if proc.terminationStatus != 0, let failure = self.desktopFailure {
                        let lines = String(decoding: self.recentOutput, as: UTF8.self)
                            .split(whereSeparator: \.isNewline)
                        failure(self.desktopStatus.startupError ?? lines.last.map(String.init) ?? self.notice)
                    }
                }
            }
        } catch {
            Self.stopBridge(bridge)
            bridge = nil
            ended = true
            notice = error.localizedDescription
            desktopFailure?(notice)
        }
    }

    private func receive(_ data: Data, from source: DesktopOutputSource) {
        recentOutput.append(data)
        if recentOutput.count > 131_072 { recentOutput.removeFirst(recentOutput.count - 131_072) }
        if mode == .desktop {
            statusReader.receive(data, from: source)
            if !desktopStatus.ready && statusReader.status.ready { notice = "Claude 桌面已打开" }
            if desktopStatus != statusReader.status { desktopStatus = statusReader.status }
        }
        display(data)
    }

    private func display(_ data: Data) {
        web?.evaluateJavaScript("window.vmOutput('" + data.base64EncodedString() + "')")
    }

    func send(_ string: String) {
        guard mode != .desktop, started, !ended, !wantsStop else { return }
        let pipe = input.fileHandleForWriting, data = Data(string.utf8)
        writer.async { [weak self] in
            do { try pipe.write(contentsOf: data) }
            catch {
                DispatchQueue.main.async { [weak self] in
                    if let self, !self.ended { self.notice = "终端输入失败：" + error.localizedDescription }
                }
            }
        }
    }

    func stop(completion: ((Bool) -> Void)? = nil) {
        guard started, !ended else {
            Self.stopBridge(bridge)
            bridge = nil
            ended = true
            completion?(true)
            return
        }
        guard !wantsStop else { completion?(false); return }
        wantsStop = true
        notice = "正在关闭 Linux 并保存磁盘…"
        let target = spec
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try Runtime.stop(target)
                DispatchQueue.main.async { self.wantsStop = false; completion?(true) }
            } catch {
                DispatchQueue.main.async {
                    self.wantsStop = false
                    self.notice = error.localizedDescription
                    completion?(false)
                }
            }
        }
    }
}

struct GuestConsoleView: NSViewRepresentable {
    let session: VMConsole

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        let session: VMConsole
        init(_ session: VMConsole) { self.session = session }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, message.frameInfo.request.url?.isFileURL == true else { return }
            if message.name == "vmReady", let view = message.webView { session.attach(view) }
            if message.name == "vmInput", let text = message.body as? String { session.send(text) }
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            webView.reload()
        }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let expected = Bundle.main.resourceURL?.appendingPathComponent("Terminal/index.html").standardizedFileURL
            decisionHandler(action.request.url?.standardizedFileURL == expected ? .allow : .cancel)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(session) }
    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(context.coordinator, name: "vmReady")
        config.userContentController.add(context.coordinator, name: "vmInput")
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        if let url = Bundle.main.resourceURL?.appendingPathComponent("Terminal/index.html") {
            web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
        return web
    }
    func updateNSView(_ view: WKWebView, context: Context) {}
    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "vmInput")
        view.configuration.userContentController.removeScriptMessageHandler(forName: "vmReady")
    }
}

struct ConsoleScreen: View {
    @ObservedObject var session: VMConsole
    let back: () -> Void
    @State private var confirmingStop = false
    @State private var showLoginBrowser = false
    @State private var showDesktopLog = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading) {
                    Text(session.spec.name).font(.headline)
                    if session.mode != .desktop { Text(session.notice).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
                if session.ended {
                    Button("返回工作台", action: back)
                } else {
                    if session.spec.online && session.mode != .desktop {
                        Button("客机登录窗口") { showLoginBrowser = true }
                    }
                    Button("停止沙盒") { confirmingStop = true }
                }
            }.padding(12)
            Divider()
            if session.mode == .desktop {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        if !session.desktopStatus.ready && !session.ended { ProgressView().controlSize(.small) }
                        Text(session.notice).font(.title3)
                    }
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                        GridRow {
                            Text("当前网络").foregroundStyle(.secondary)
                            if session.ended {
                                Text("已关闭")
                            } else {
                                switch session.desktopStatus.network {
                                case .checking: Text("正在核验出口")
                                case .online: Text("已联网")
                                case .blocked(let reason): Text("已断网 · " + reason).foregroundStyle(.red)
                                case .rechecking(let reason): Text("已断网，正在复检 · " + reason).foregroundStyle(.red)
                                }
                            }
                        }
                        GridRow {
                            Text("工作区绑定 IP").foregroundStyle(.secondary)
                            Text(session.desktopStatus.boundIP ?? "待确认").textSelection(.enabled)
                        }
                        GridRow {
                            Text("启动时 Debian 实测 IP").foregroundStyle(.secondary)
                            Text(session.desktopStatus.guestIP ?? (session.ended ? session.desktopStatus.lastMeasurement : "等待客机检测")).textSelection(.enabled)
                        }
                    }
                    DisclosureGroup("运行日志", isExpanded: $showDesktopLog) {
                        if showDesktopLog { GuestConsoleView(session: session).frame(minHeight: 180) }
                    }
                    Spacer()
                }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
            } else {
                GuestConsoleView(session: session)
            }
        }
        .onChange(of: session.ended) { _, ended in
            if ended { showLoginBrowser = false }
        }
        .sheet(isPresented: $showLoginBrowser) {
            LoginBrowserView(stateDirectory: Runtime.state(session.spec))
        }
        .alert("停止正在运行的沙盒？", isPresented: $confirmingStop) {
            Button("取消", role: .cancel) {}
            Button("停止") { session.stop() }
        } message: { Text("运行中的命令会结束，已写入磁盘的文件会保留。") }
    }
}

@MainActor
final class WorkbenchAppDelegate: NSObject, NSApplicationDelegate {
    static weak var session: VMConsole?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let session = Self.session, !session.ended else { return .terminateNow }
        session.stop { ok in
            DispatchQueue.main.async { sender.reply(toApplicationShouldTerminate: ok) }
        }
        return .terminateLater
    }
}
