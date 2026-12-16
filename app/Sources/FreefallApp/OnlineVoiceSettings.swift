import FreefallClient
import FreefallCore
import SwiftUI

struct OnlineVoiceSettings: View {
    @ObservedObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    @ViewState private var service = VoiceService()
    @ViewState private var url = ""
    @ViewState private var secret = ""
    @ViewState private var ids = [String]()
    @ViewState private var output = false
    @ViewState private var running: Task<Void, Never>?
    @ViewState private var busy = ""
    @ViewState private var problem = ""
    @ViewState private var passed = ""
    @ViewState private var player = VoicePlayer()

    private var endpoint: CompatibleEndpoint? { CompatibleEndpoint(url) }
    private var key: String { secret.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var active: Bool { !busy.isEmpty }
    private var plannerID: String {
        state.provider == CompatibleEndpoint.name ? state.model : state.defaults.string(forKey: "compatibleModel") ?? ""
    }
    private var draft: VoiceService {
        var s = service
        s.base = endpoint?.base ?? ""
        s.model = s.model.trimmingCharacters(in: .whitespacesAndNewlines)
        s.ttsModel = s.ttsModel.trimmingCharacters(in: .whitespacesAndNewlines)
        s.voice = s.voice.trimmingCharacters(in: .whitespacesAndNewlines)
        return s
    }
    private var valid: Bool { endpoint != nil && !key.contains(where: \.isWhitespace) }
    private var inputReady: Bool { service.input == .asr || VoiceService.validID(draft.model) }
    private var outputReady: Bool {
        VoiceService.validID(draft.voice) && (service.output == .tts || VoiceService.validID(draft.ttsModel))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Label("在线语音", systemImage: "waveform").font(.title2.bold())
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Toggle("沿用第三方主模型地址和密钥", isOn: $service.shared)
                        .disabled(CompatibleEndpoint(state.compatibleURL) == nil && !service.shared)
                        .onChange(of: service.shared) { _, shared in
                            url = shared ? state.compatibleURL : (state.voiceService.shared ? "" : state.voiceService.base)
                            secret = ""
                            ids = []
                        }
                    Spacer()
                    Button("获取模型") { run(.list) }.disabled(!valid)
                }
                if service.shared {
                    Text(url).font(.body.monospaced()).textSelection(.enabled)
                    if endpoint != CompatibleEndpoint(state.compatibleURL) {
                        Button("切换到当前主模型地址") { url = state.compatibleURL }
                    }
                } else {
                    LabeledContent("Base URL") { TextField("https://api.example.com/v1", text: $url) }
                    LabeledContent("API Key") {
                        SecureField(KeychainStore.has(account: draft.account) ? "已保存在钥匙串，留空沿用" : "独立语音密钥，免密服务可留空", text: $secret)
                    }
                }
                Picker("", selection: $output) {
                    Text("语音识别").tag(false)
                    Text("回复朗读").tag(true)
                }.pickerStyle(.segmented).labelsHidden()
                if output { synthesis } else { recognition }
                if let endpoint {
                    Text(draft.address(output ? service.output.path : service.input.path))
                        .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                        .truncationMode(.middle).textSelection(.enabled).help(endpoint.base)
                } else { Text("请填写 HTTPS 地址，保留 /v1 等路径。本机也可用 HTTP。").foregroundStyle(.secondary) }
                HStack {
                    Button("自动检测") { run(.auto) }.disabled(!valid)
                    Button(output ? "试听" : "测试识别") { run(.single) }
                        .disabled(!valid || !(output ? outputReady : inputReady))
                    Spacer()
                    if active { ProgressView().controlSize(.small); Text(busy) }
                }
            }
            .textFieldStyle(.roundedBorder).disabled(active)
            .onChange(of: url) { old, new in
                if CompatibleEndpoint(old) != CompatibleEndpoint(new) { secret = ""; ids = [] }
                clear()
            }
            .onChange(of: secret) { ids = []; clear() }
            .onChange(of: service) { old, new in
                if !active && old != new && passed != signature { clear() }
            }
            .onChange(of: output) { clear(); player.flush() }
            if !problem.isEmpty {
                Text(problem).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            } else if passed == signature {
                Label(output ? "已收到合成音频，请确认试听效果。" : "已通过，样音识别正确。", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
            Text(output
                 ? "自动检测最多尝试 2 个合成接口，发送固定短句并试听。启用后，回复文本会发送到上方服务。"
                 : "自动检测会查询模型并尝试最多 4 个接口，只发内置样音。启用后，按键录音会发送到上方服务，转写文字交给主模型。Live 开启前会确认上传范围，可在 Voice 设置本地唤醒。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("检测可能计费。列表仅供选择，检测通过后会勾选对应功能，保存后生效。").font(.caption).foregroundStyle(.secondary)
            Divider()
            HStack {
                Text((service.recognize ? "识别已勾选" : "识别未勾选") + " · " + (service.speak ? "朗读已勾选" : "朗读未勾选"))
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存并应用", action: save).keyboardShortcut(.defaultAction)
                    .disabled(active || !valid || (service.recognize && !inputReady) || (service.speak && !outputReady))
            }
        }
        .padding(24).frame(width: 560)
        .onAppear {
            service = state.voiceService
            if service.base.isEmpty {
                service.shared = CompatibleEndpoint(state.compatibleURL) != nil
                service.base = service.shared ? state.compatibleURL : ""
            }
            service.recognize = state.onlineInput != nil
            service.speak = state.voiceOn && state.voiceEngine == .custom
            url = service.base
        }
        .onDisappear { running?.cancel(); player.flush() }
    }

    private var recognition: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("用于按键说话和 Live 在线识别" + (state.voiceKeptLocal ? "（保存后切换为在线识别）" : ""), isOn: $service.recognize)
            Picker("识别接口", selection: Binding(get: { service.input }, set: { mode in
                service.input = mode
                if mode == .transcriptions { service.model = suggestedSTT }
                if (mode == .chat || mode == .responses) && service.shared { service.model = plannerID }
            })) {
                ForEach(VoiceService.Input.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            if service.input != .asr {
                HStack {
                    TextField("转写或音频模型 ID", text: $service.model)
                    ModelMenu(ids: ids, selection: $service.model)
                }
            } else { Text("DeepSeek ASR 无需填写模型 ID。").foregroundStyle(.secondary) }
        }
    }

    private var synthesis: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("用于朗读回复（同时开启 Speak replies）", isOn: $service.speak)
            Picker("合成接口", selection: Binding(get: { service.output }, set: { mode in
                service.output = mode
                service.voice = mode == .tts ? "stella" : "alloy"
            })) {
                ForEach(VoiceService.Output.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            HStack {
                if service.output == .speech {
                    TextField("合成模型 ID", text: $service.ttsModel)
                    ModelMenu(ids: ids, selection: $service.ttsModel)
                }
                TextField("音色 ID", text: $service.voice)
                ModelMenu(ids: service.output == .tts ? ["stella", "tide"] : SpeechSettings.cloudVoices, selection: $service.voice)
            }
        }
    }

    private var signature: String {
        output ? service.output.rawValue + "/" + service.ttsModel + "/" + service.voice : service.spec
    }
    private var suggestedSTT: String {
        ids.first { $0.localizedCaseInsensitiveContains("transcribe") && !$0.contains("diarize") }
            ?? ids.first { $0.localizedCaseInsensitiveContains("whisper") } ?? "gpt-4o-mini-transcribe"
    }
    private func clear() { problem = ""; passed = "" }
    private enum Action { case list, single, auto }

    private func run(_ action: Action) {
        guard !active, valid, let endpoint else { return }
        clear()
        let stored = KeychainStore.has(account: draft.account)
        guard let credential = key.isEmpty && stored ? KeychainStore.read(account: draft.account) : key
        else { problem = "无法读取钥匙串，请检查密钥授权。"; return }
        busy = "准备检测…"
        running = Task { @MainActor in
            defer { busy = "" }
            if action == .list || (action == .auto && ids.isEmpty) {
                busy = "获取模型…"
                let list = await CompatibleProbe.list(endpoint, key: credential)
                ids = list.ids
                if action == .list {
                    problem = list.error ?? ""
                    if !ids.isEmpty && (output ? service.output == .tts : service.input == .asr) {
                        problem = "已获取 \(ids.count) 个候选模型，当前接口无需模型 ID。"
                    }
                    return
                }
            }
            var errors = [String]()
            for option in action == .auto ? candidates() : [draft] {
                if Task.isCancelled { return }
                let label = output ? option.output.label : option.input.label
                busy = label + "…"
                let error = output ? await preview(option, key: credential) : await VoiceProbe.check(option, key: credential)
                guard !Task.isCancelled else { return }
                if let error {
                    let model = output ? (option.output == .speech ? option.ttsModel : "") : (option.input == .asr ? "" : option.model)
                    errors.append(label + " " + String(model.prefix(35)) + " · " + error)
                    if error.contains("429") || error.contains("网络") || error.contains("跳转") { break }
                } else {
                    service = option
                    if output { service.speak = true } else { service.recognize = true }
                    passed = signature
                    return
                }
            }
            problem = errors.joined(separator: "\n")
        }
    }

    private func candidates() -> [VoiceService] {
        let deep = URL(string: draft.base)?.host == "api.deepseek.com"
        if output {
            var speech = draft, tts = draft
            speech.output = .speech
            tts.output = .tts
            if service.output != .speech { speech.voice = "alloy" } else { tts.voice = "stella" }
            if speech.voice.isEmpty { speech.voice = "alloy" }
            if tts.voice.isEmpty { tts.voice = "stella" }
            if speech.ttsModel.isEmpty { speech.ttsModel = "gpt-4o-mini-tts" }
            if let id = ids.first(where: { $0.contains("tts") }), !ids.contains(speech.ttsModel) { speech.ttsModel = id }
            return deep || service.output == .tts ? [tts, speech] : [speech, tts]
        }
        var transcribe = draft, asr = draft, audio = draft
        asr.input = .asr
        transcribe.input = .transcriptions
        if service.input != .transcriptions || !VoiceService.validID(transcribe.model) || (transcribe.model == "gpt-4o-mini-transcribe" && !ids.contains(transcribe.model)) {
            transcribe.model = suggestedSTT
        }
        if service.input != .chat && service.input != .responses {
            audio.model = ids.first { $0.contains("audio") && !$0.contains("realtime") }
                ?? ids.first { $0.contains("astra") } ?? (service.shared ? plannerID : "")
        }
        var options = [transcribe, asr]
        if VoiceService.validID(audio.model) {
            audio.input = .responses
            options.insert(audio, at: 1)
            audio.input = .chat
            options.insert(audio, at: 2)
        }
        let first: VoiceService.Input = deep ? .asr : service.input
        if let i = options.firstIndex(where: { $0.input == first }) { options.insert(options.remove(at: i), at: 0) }
        return options
    }

    private func preview(_ s: VoiceService, key: String) async -> String? {
        let speaker = OpenAISpeech(key: key, voice: s.voice, rate: state.voiceRate, custom: s)
        var pcm = Data()
        do {
            for try await data in OpenAISpeech.urlSessionFetch(speaker.request(for: "你好，这是一段语音测试。")) {
                guard pcm.count < 1_000_000 else { return "合成结果过长" }
                pcm.append(data)
            }
            guard pcm.count > 4800, pcm.contains(where: { $0 != 0 }) else { return "未返回有效音频" }
            guard !Task.isCancelled else { return "已取消" }
            player.flush()
            player.play(pcm)
            return nil
        } catch OpenAISpeech.FetchError.status(let code) { return CompatibleProbe.status(code) }
        catch { return "请检查网络或 PCM 音频格式" }
    }

    private func save() {
        let s = draft
        if s.recognize && (!state.autoStartBrain || BrainLaunch.localEndpoint(state.brainURL) == nil) {
            problem = "请先开启本机 Brain 自动启动。"
            return
        }
        if !s.shared && !key.isEmpty && !KeychainStore.save(key, account: s.account) {
            problem = "语音密钥保存失败。"
            return
        }
        state.updatingVoice = true
        state.voiceService = s
        if s.recognize {
            state.voiceLocal = false
            state.speechModel = ""
        }
        if s.speak {
            state.voiceEngine = .custom
            state.voiceOn = true
        } else if state.voiceEngine == .custom {
            state.voiceEngine = .system
            state.voiceOn = false
        }
        state.updatingVoice = false
        dismiss()
        state.applyBrainSettings()
    }
}
