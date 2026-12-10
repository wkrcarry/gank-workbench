import SwiftUI

struct ProxySetupView: View {
    let onSave: (ManagedProxyProfile?) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var useProvider = false
    @State private var connection = ""
    @State private var kind = ManagedProxyProtocol.http
    @State private var useClash = false
    @State private var saving = false
    @State private var problem = ""

    init(editingProvider: Bool = false, onSave: @escaping (ManagedProxyProfile?) async throws -> Void) {
        _useProvider = State(initialValue: editingProvider)
        self.onSave = onSave
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("配置网络代理")
                .font(.title2.weight(.semibold))
            VStack(alignment: .leading, spacing: 14) {
                Picker("连接方式", selection: $useProvider) {
                    Text("已有本机代理").tag(false)
                    Text("供应商账号").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                if useProvider {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("供应商连接信息")
                        SecureField("服务器:端口:用户名:密码", text: $connection)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("供应商连接信息")
                        Text("工作台使用本机已安装的 ClashX Meta 核心连接，凭据保存在 Mac 钥匙串中。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Picker("供应商协议", selection: $kind) {
                        Text("HTTP").tag(ManagedProxyProtocol.http)
                        Text("SOCKS5").tag(ManagedProxyProtocol.socks5)
                    }
                    .pickerStyle(.radioGroup)
                    .horizontalRadioGroupLayout()

                    Toggle("通过本机 ClashX 中转（127.0.0.1:7890）", isOn: $useClash)
                } else {
                    Text(Runtime.localForwarderEndpoint)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                    Text("使用此前配置的本机转发器。工作区联网期间，请保持转发器运行。")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .disabled(saving)

            if !problem.isEmpty {
                Text(problem).foregroundStyle(.red)
            }
            HStack {
                if saving {
                    ProgressView().controlSize(.small)
                    Text("正在验证并保存…").foregroundStyle(.secondary)
                }
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                Button(useProvider ? "保存代理" : "使用本机代理", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || (useProvider && connection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
        }
        .padding(24)
        .frame(width: 460)
        .interactiveDismissDisabled(saving)
        .onChange(of: useProvider) { _, _ in
            problem = ""
            connection = ""
        }
        .onChange(of: connection) { _, _ in problem = "" }
        .onChange(of: kind) { _, _ in problem = "" }
        .onChange(of: useClash) { _, _ in problem = "" }
    }

    @MainActor private func save() {
        guard !saving else { return }
        saving = true
        problem = ""
        Task {
            defer { saving = false }
            do {
                let profile = useProvider ? try ManagedProxyProfile.parse(connection, kind: kind, useClash: useClash) : nil
                try await onSave(profile)
                connection = ""
                dismiss()
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
