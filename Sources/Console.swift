import AppKit
import SwiftUI
import WebKit

@MainActor
final class VMConsole: ObservableObject, Identifiable {
    let id = UUID()
    let spec: SandboxSpec
    let mode: WorkbenchMode
    @Published private(set) var ended = false
    @Published private(set) var desktopReady = false
    @Published private(set) var notice = "正在启动 Linux…"
    private let process: Process
    private let input = Pipe(), output = Pipe()
    private let writer = DispatchQueue(label: "LocalWorkbench.input")
    private var recentOutput = Data()
    private var started = false
    private var wantsStop = false
    private var desktopFailure: ((String) -> Void)?
    weak var web: WKWebView?

    init(_ spec: SandboxSpec, mode: WorkbenchMode) throws {
        self.spec = spec
        self.mode = mode
        process = try Runtime.launch(spec, mode: mode)
    }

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
        process.standardError = output
        do {
            try process.run()
            try? input.fileHandleForReading.close()
            try? output.fileHandleForWriting.close()
            if mode != .desktop { notice = "Linux 串口终端" }
            let pipe = output.fileHandleForReading, proc = process
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                while true {
                    let data = pipe.availableData
                    if data.isEmpty { break }
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        self.recentOutput.append(data)
                        if self.recentOutput.count > 131_072 { self.recentOutput.removeFirst(self.recentOutput.count - 131_072) }
                        if self.mode == .desktop, !self.desktopReady,
                           self.recentOutput.range(of: Data("[workbench] READY mode=desktop".utf8)) != nil {
                            self.desktopReady = true
                            self.notice = "Claude 桌面已打开"
                        }
                        self.display(data)
                    }
                }
                proc.waitUntilExit()
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    try? self.input.fileHandleForWriting.close()
                    self.ended = true
                    self.notice = proc.terminationStatus == 0 ? "沙盒已关闭" : "启动程序退出，状态码 " + String(proc.terminationStatus)
                    if proc.terminationStatus != 0, let failure = self.desktopFailure {
                        let lines = String(decoding: self.recentOutput, as: UTF8.self)
                            .split(whereSeparator: \.isNewline)
                        let prefix = "[workbench:error] "
                        let detail = lines.last(where: { $0.hasPrefix(prefix) }).map { String($0.dropFirst(prefix.count)) }
                        failure(detail ?? lines.last.map(String.init) ?? self.notice)
                    }
                }
            }
        } catch {
            ended = true
            notice = error.localizedDescription
            desktopFailure?(notice)
        }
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
                        if !session.desktopReady && !session.ended { ProgressView().controlSize(.small) }
                        Text(session.notice).font(.title3)
                    }
                    DisclosureGroup("启动日志", isExpanded: $showDesktopLog) {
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
