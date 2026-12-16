import FreefallClient
import FreefallCore
import SwiftUI

struct CompatibleSettings: View {
    @ObservedObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    @ViewState private var url = ""
    @ViewState private var model = ""
    @ViewState private var secret = ""
    @ViewState private var stored = false
    @ViewState private var running: Task<Void, Never>?
    @ViewState private var checking = false
    @ViewState private var results = [String: String]()
    @ViewState private var ids = [String]()
    @ViewState private var error: String?

    private var endpoint: CompatibleEndpoint? { CompatibleEndpoint(url) }
    private var modelID: String { model.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var key: String { secret.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool {
        endpoint != nil && VoiceService.validID(modelID)
            && !key.contains(where: \.isWhitespace) && !checking
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("第三方模型", systemImage: "network").font(.title2.bold())
            Text("OpenAI Compatible · Chat Completions").foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 14) {
                GridRow {
                    Text("Base URL")
                    TextField("https://api.example.com/v1", text: $url)
                }
                GridRow {
                    Text("Model")
                    HStack {
                        TextField("服务商提供的视觉模型 ID", text: $model)
                        ModelMenu(ids: ids, selection: $model)
                        Button("获取模型") { run("列表") }.disabled(endpoint == nil || key.contains(where: \.isWhitespace))
                    }
                }
                GridRow {
                    Text("API Key")
                    SecureField(stored ? "已存入钥匙串，留空沿用或输入新密钥" : "输入密钥，免密接口可留空", text: $secret)
                }
            }
            .textFieldStyle(.roundedBorder)
            .disabled(checking)
            .onChange(of: url) { old, new in
                if CompatibleEndpoint(old) != CompatibleEndpoint(new) { secret = ""; ids = [] }
                stored = endpoint.map { KeychainStore.has(account: $0.account) } ?? false
                clearResult()
            }
            .onChange(of: model) { clearResult() }
            .onChange(of: secret) { ids = []; clearResult() }

            if let endpoint {
                Text("POST \(endpoint.completions)").font(.system(.caption, design: .monospaced))
                    .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
            } else {
                Text("填写 HTTPS 地址，保留 /v1 等路径。本机服务也可使用 HTTP。")
                    .foregroundStyle(url.isEmpty ? Color.secondary : Color.red)
            }
            Text("密钥按地址保存在登录钥匙串。列表仅供选择，测试会发送内置文字、色块图或样音，可能计费。使用模型时，屏幕内容和任务文本会发往该接口。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                ForEach(["文字", "图片", "音频"], id: \.self) { kind in
                    Button("测试" + kind) { run(kind) }.disabled(!canSave)
                }
                if checking { ProgressView().controlSize(.small) }
            }
            if let error { Text(error).foregroundStyle(.red) }
            ForEach(["文字", "图片", "音频"], id: \.self) { kind in
                if let result = results[kind] {
                    Text(kind + " · " + result).foregroundStyle(result.hasPrefix("已通过") ? Color.green : Color.orange)
                }
            }
            Text("音频测试依次尝试 Responses、Chat，最多 2 次。专用转写接口和朗读请到 Voice → 在线语音 配置。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存并使用", action: save).keyboardShortcut(.defaultAction).disabled(!canSave)
            }
        }
        .padding(26).frame(width: 560)
        .onDisappear { running?.cancel() }
        .onAppear {
            url = state.compatibleURL
            model = state.provider == CompatibleEndpoint.name ? state.model :
                state.defaults.string(forKey: "compatibleModel") ?? ""
            stored = endpoint.map { KeychainStore.has(account: $0.account) } ?? false
        }
    }

    private func clearResult() {
        results.removeAll()
        error = nil
    }

    private func run(_ kind: String) {
        guard let endpoint, !checking else { return }
        error = nil
        results[kind] = nil
        let credential = key.isEmpty && stored ? KeychainStore.read(account: endpoint.account) : key
        guard let credential else { error = "无法读取钥匙串，请重新输入密钥。"; return }
        checking = true
        running = Task { @MainActor in
            if kind == "列表" {
                let list = await CompatibleProbe.list(endpoint, key: credential)
                ids = list.ids
                error = list.error
            } else if kind == "音频" {
                var service = VoiceService()
                service.base = endpoint.base
                service.model = modelID
                var errors = [String]()
                for mode in [VoiceService.Input.responses, .chat] {
                    guard !Task.isCancelled else { return }
                    service.input = mode
                    if let problem = await VoiceProbe.check(service, key: credential) {
                        errors.append(mode.label + " " + problem)
                    } else {
                        results[kind] = "已通过 · " + mode.label
                        break
                    }
                }
                if results[kind] == nil { results[kind] = errors.joined(separator: " / ") }
            } else {
                results[kind] = await CompatibleProbe.test(endpoint, model: modelID, key: credential, vision: kind == "图片") ?? "已通过"
            }
            checking = false
        }
    }

    private func save() {
        guard let endpoint, canSave else { return }
        guard state.autoStartBrain, BrainLaunch.localEndpoint(state.brainURL) != nil else {
            error = "请先在 Models 中开启本机 Brain 自动启动。"
            return
        }
        if !key.isEmpty && !KeychainStore.save(key, account: endpoint.account) {
            error = "密钥保存失败，请检查登录钥匙串。"
            return
        }
        secret = ""
        state.compatibleURL = endpoint.base
        state.defaults.set(modelID, forKey: "compatibleModel")
        state.provider = CompatibleEndpoint.name
        state.model = modelID
        dismiss()
        state.applyBrainSettings()
    }
}

struct ModelMenu: View {
    let ids: [String]
    @Binding var selection: String
    var body: some View {
        if !ids.isEmpty {
            Menu("选择（\(ids.count)）") {
                ForEach(ids, id: \.self) { id in Button(id) { selection = id } }
            }.fixedSize()
        }
    }
}
