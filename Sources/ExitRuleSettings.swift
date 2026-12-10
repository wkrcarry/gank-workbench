import SwiftUI

struct ExitRuleSettings: View {
    let spec: SandboxSpec
    var initialPreview: ExitObservation? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var saved: ExitPolicyRecord?
    @State private var scope = ExitScope.country
    @State private var preview: ExitObservation?
    @State private var busy: String?
    @State private var problem = ""
    @State private var notice = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(Runtime.isDebianDesktop ? "工作区出口绑定" : "出口规则").font(.title2.weight(.semibold))
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                GridRow { Text("沙盒"); Text(spec.name) }
                GridRow {
                    Text("代理地址")
                    Text(Runtime.isDebianDesktop && spec.desktopProxyCredential != nil ? "工作台管理的供应商代理" : spec.proxyEndpoint ?? "")
                        .textSelection(.enabled)
                }
                if let saved {
                    if !Runtime.isDebianDesktop {
                        GridRow {
                            Text("允许的出口")
                            Picker("允许的出口", selection: $scope) {
                                ForEach(ExitScope.allCases, id: \.self) { item in Text(item.title).tag(item) }
                            }.labelsHidden().disabled(busy != nil)
                        }
                    }
                    GridRow {
                        Text(Runtime.isDebianDesktop ? "工作区绑定 IP" : "已绑定基准")
                        Text(saved.anchor.map(describe) ?? (Runtime.isDebianDesktop ? "尚未绑定" : "尚未绑定，首次联网检查通过后自动建立"))
                            .textSelection(.enabled)
                    }
                }
            }
            if saved != nil {
                Text(Runtime.isDebianDesktop
                     ? "更换代理地址或端口后，此工作区仍使用同一个绑定 IP。"
                     : "基准按沙盒和代理地址保存。同一地址背后切换节点时，仍沿用此基准。中国大陆出口或无法确认地区时，沙盒保持断网。")
                    .font(.callout).foregroundStyle(.secondary)
                HStack {
                    if !Runtime.isDebianDesktop {
                        Button("保存范围") {
                            let selected = scope
                            perform("正在保存范围…") {
                                try await Runtime.setExitScope(selected, for: spec)
                                try await load()
                                notice = "已保存出口范围。"
                            }
                        }.disabled(saved?.scope == scope || busy != nil)
                    }
                    Button(Runtime.isDebianDesktop ? "检测并预览出口…" : "检查并绑定出口…") {
                        perform("正在通过此代理检测出口…") {
                            preview = try await Runtime.previewExit(spec)
                        }
                    }.disabled(saved?.scope != scope || busy != nil)
                }
            } else if busy == nil, !problem.isEmpty {
                Button("重新读取") { perform("正在读取规则…", work: load) }
            }
            if let busy {
                HStack { ProgressView().controlSize(.small); Text(busy) }
                    .font(.callout)
            }
            if !notice.isEmpty { Text(notice).font(.callout) }
            if !problem.isEmpty {
                Text(problem).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy != nil)
            }
        }
        .padding(24).frame(width: 490)
        .onAppear {
            perform("正在读取规则…") {
                try await load()
                preview = initialPreview
            }
        }
        .interactiveDismissDisabled(busy != nil)
        .alert(saved?.anchor == nil ? "绑定这个出口？" : (Runtime.isDebianDesktop ? "更换工作区绑定 IP？" : "替换此代理的出口基准？"), isPresented: Binding(get: { preview != nil }, set: { if !$0 { preview = nil } }),
               presenting: preview) { observed in
            Button("取消", role: .cancel) {}
            Button("确认绑定") {
                perform("正在复核并绑定出口…") {
                    try await Runtime.bindExit(observed, for: spec)
                    try await load()
                    notice = "已绑定检测到的出口。"
                }
            }
        } message: { observed in
            let previous = saved?.anchor.map { "已有基准\n" + describe($0) + "\n\n" } ?? ""
            let source = Runtime.isDebianDesktop ? "Mac 通过指定代理检测到的出口" : "检测到的出口"
            let consequence = Runtime.isDebianDesktop ? "确认后将再次检测并绑定。启动时 Debian 会独立核对这个 IP。" : "确认后将再次检查，出口一致时保存为此代理的新基准。"
            Text(previous + source + "\n" + describe(observed) + "\n\n" + consequence)
        }
    }

    private func describe(_ observation: ExitObservation) -> String {
        let places = [observation.country, observation.region, observation.city].filter { !$0.isEmpty }
        return "\(observation.ip)\n" + (places + [observation.timezone]).joined(separator: " · ")
    }

    @MainActor private func load() async throws {
        saved = nil
        let record = try await Runtime.exitRule(spec)
        saved = record
        scope = record.scope
    }

    @MainActor private func perform(_ message: String, work: @escaping @MainActor () async throws -> Void) {
        guard busy == nil else { return }
        busy = message
        problem = ""
        notice = ""
        Task {
            defer { busy = nil }
            do { try await work() }
            catch { problem = error.localizedDescription }
        }
    }
}
