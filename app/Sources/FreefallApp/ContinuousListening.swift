import AppKit
import AVFoundation
import FreefallClient
import FreefallCore

/// A spoken reply is valid for one visible prompt. Never use a caption
/// hypothesis, an earlier utterance or a generic "yes" as approval.
struct SpokenConfirmation {
    let id: String
    let code: String

    init(id: String, code: String = String(Int.random(in: 100...999))) {
        self.id = id
        self.code = code
    }

    var prompt: String { "核对顶部操作后说「确认 " + code.map(String.init).joined(separator: " ") + "」或「取消执行」" }

    func reply(to words: String, beganDuring promptID: String?, wakeWord: String) -> Bool? {
        guard id == promptID,
              case .task(let body) = ContinuousCommand.parse(words, requireWake: false, wakeWord: wakeWord)
        else { return nil }
        let digits: [Character: Character] = ["零":"0", "〇":"0", "一":"1", "幺":"1", "二":"2", "两":"2",
                                             "三":"3", "四":"4", "五":"5", "六":"6", "七":"7", "八":"8", "九":"9"]
        let text = String(body.filter { !$0.isWhitespace && !"，,。.!！".contains($0) }.map { digits[$0] ?? $0 })
        if text == "取消执行" || text == "取消執行" { return false }
        guard ["确认", "確認", "确认执行", "確認執行"].contains(where: { text == $0 + code }) else { return nil }
        return true
    }
}

/// Only a completed on-device transcript can create a pass for one clip.
/// The online result can never open a second wake window.
enum LocalWakeDecision: Equatable {
    case ignore, wake, stopListening, stopAll
    // The full local transcript corroborates a missing wake word online.
    // nil denotes the single follow-up to a standalone wake word.
    case upload(localTranscript: String?)

    static func check(_ words: String, word: String, window: inout WakeWindow,
                      began: TimeInterval, now: TimeInterval) -> Self {
        let armed = window.until.map { began <= $0 } ?? false
        window = WakeWindow()
        switch window.accept(words, requireWake: true, word: word, began: began, now: now) {
        case .stopListening: return .stopListening
        case .stopAll: return .stopAll
        case .wake: return .wake
        case .task: return .upload(localTranscript: words)
        case .ignore:
            guard armed, case .task = ContinuousCommand.parse(words, requireWake: false, wakeWord: word)
            else { return .ignore }
            return .upload(localTranscript: nil)
        }
    }

    func command(_ online: String, word: String) -> ContinuousCommand {
        guard case .upload(let localTranscript) = self else { return .ignore }
        var oneShot = WakeWindow()
        let result = oneShot.accept(online, requireWake: localTranscript != nil, word: word,
                                    began: 0, now: 0, preview: localTranscript ?? "")
        return result == .wake ? .ignore : result
    }
}

/// One explicit microphone session. A new session never inherits a partially
/// spoken command, queued audio, or a transcript from a previous session.
final class ContinuousCapture {
    let service: VoiceService?
    let localWakeWord: String?
    var phrase: LocalWakePhrase?
    var beganWhileBusy = false
    var segmenter: SpeechSegmenter
    var token: String?
    var timeout: DispatchWorkItem?
    struct Clip {
        let pcm: Data
        let number: Int
        let began: TimeInterval
        let preview: Bool
        var confirmationID: String?
        var phrase: LocalWakePhrase?
        var beganWhileBusy = false
        var authorization: LocalWakeDecision?
    }
    var confirmation: SpokenConfirmation?
    var beganDuringConfirmation: String?
    var number = 0
    var frames = 0
    var began: TimeInterval = 0
    var startOffset = 0.0
    var speaking = false
    var active: Clip?
    var pending = [Clip]()
    // Each preview belongs to one utterance, even if a slow reply arrives
    // after another utterance began. This map never leaves the capture.
    var previews = [Int: String]()
    var wake = WakeWindow()
    var subtitles: LocalCaptions?
    var fallback = false
    var subtitleVisible = false
    var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(pauseMS: Int, service: VoiceService? = nil, localWakeWord: String? = nil) {
        self.localWakeWord = localWakeWord
        self.service = service
        segmenter = SpeechSegmenter(pauseMS: pauseMS)
    }
    deinit { timeout?.cancel() }
}

extension AppState {
    private var voiceTaskActive: Bool {
        session?.busy == true || TaskBook.activeIndex(session: brainSession, in: tasks) != nil
    }

    var wakeExample: String { ContinuousCommand.wakeNames(wakeWord).first ?? ContinuousCommand.defaultWake }
    var wakeValid: Bool { !requireWake || ContinuousCommand.validWake(wakeWord) }

    var usesLocalWake: Bool { onlineInput != nil && requireWake && localWakeBeforeUpload }
    var continuousTitle: String {
        if usesLocalWake { return "Live · 本地唤醒" }
        return onlineInput == nil ? "连续语音" : "Live · 在线连续语音"
    }

    var continuousHint: String {
        if continuous && showCaptions && (session?.config.capture.includeOwnWindows == true ||
            (captureMode == .app && sharedApp?.lowercased() == "freefall")) {
            return "共享 FreeFall Plus 窗口时已隐藏字幕"
        }
        if label == .waiting && continuous {
            if continuousCapture?.confirmation != nil {
                return continuousCapture?.active != nil ? "正在识别 · 请核对顶部操作" : "等待确认 · 可点击主屏幕顶部按钮或按字幕提示回答"
            }
            return "请在屏幕顶部确认操作，超时将取消"
        }
        if let continuousNote { return continuousNote }
        if speechModel.isEmpty && onlineInput == nil { return "请先选择本地语音模型或配置在线语音" }
        if !wakeValid { return "请在 Voice 设置有效的唤醒词" }
        if continuous && voiceTaskActive { return "任务执行中，可说「全部停止」" }
        if usesLocalWake, let input = onlineInput {
            if continuous { return "本地待命 · 请说「\(wakeExample)，…」" }
            return "唤醒后仅发送一条指令至 " + (input.endpoint?.recipient ?? input.base)
        }
        if continuous { return requireWake ? "请说「\(wakeExample)，…」或「停止监听」" : "直接说指令，结束时说「停止监听」" }
        if let input = onlineInput { return "逐句发送至 " + (input.endpoint?.recipient ?? input.base) }
        return requireWake ? "本地识别 · 每句先说「\(wakeExample)」" : "本地识别 · 每句话都会作为指令"
    }

    func refreshListeningHint() {
        guard continuous, let capture = continuousCapture else { return }
        if capture.segmenter.overflow { continuousNote = "这句话超过 25 秒，已跳过 · 请停顿后重说" }
        else if capture.segmenter.waitingForContinuation { continuousNote = "还在听 · 可以继续说" }
        else if capture.speaking { continuousNote = capture.subtitleVisible ? "正在听 · 临时字幕" : "正在听…" }
        else if capture.active?.phrase != nil { continuousNote = "正在本机检查唤醒词…" }
        else if capture.active != nil { continuousNote = "正在识别整句…" }
        else if let until = capture.wake.until, until > capture.now { continuousNote = "已唤醒 · 请说下一句" }
        else { continuousNote = nil }
        captions.status = continuousHint
    }

    func updateSpokenConfirmation(_ request: ConfirmRequest, approved: Bool?) {
        guard let capture = continuousCapture, capture.subtitleVisible else { return }
        if approved == nil {
            capture.wake = WakeWindow()
            capture.confirmation = SpokenConfirmation(id: request.confirm_id)
            captions.finish("", "")
        } else if capture.confirmation?.id == request.confirm_id {
            capture.confirmation = nil
            if approved == true { captions.finish("", "已确认 · 继续执行") }
        }
        captions.confirmation = capture.confirmation?.prompt
        refreshListeningHint()
    }

    private func startCaptions(_ capture: ContinuousCapture) {
        guard showCaptions else { return }
        // Never display room conversation in frames shared with the planner.
        guard session?.config.capture.includeOwnWindows == false,
              captureMode != .app || sharedApp?.lowercased() != "freefall" else {
            continuousNote = "共享 FreeFall Plus 窗口时已隐藏字幕"
            return
        }
        capture.subtitleVisible = true
        captions.source = capture.localWakeWord != nil ? "本地唤醒" : (capture.service == nil ? "本地识别" : "在线识别")
        captions.show()
        if capture.localWakeWord != nil { return } // Per-phrase recognizer also supplies captions.
        capture.subtitles = LocalCaptions(language: voiceLanguage, update: { [weak self, weak capture] slice in
            DispatchQueue.main.async {
                guard let self, let capture, self.continuousCapture === capture,
                      capture.speaking || capture.active?.number == capture.number || capture.pending.last?.number == capture.number else { return }
                let words = slice.since(capture.startOffset)
                if !words.isEmpty {
                    capture.previews[capture.number] = String(words.prefix(512))
                    self.captions.interim = String(words.suffix(150))
                }
            }
        }, unavailable: { [weak capture] in
            DispatchQueue.main.async { capture?.fallback = true }
        })
    }

    var localListenerReady: Bool {
        guard let session, status == .connected, !quietSessions, !live, !listening,
              !speechModel.isEmpty, voiceStaysLocal, autoStartBrain, brain.running,
              BrainLaunch.localEndpoint(session.config.brainURL.absoluteString) != nil else { return false }
        return true
    }

    /// Never substitute a cloud recognizer for a local session, even across
    /// configuration changes. Match a snapshot of the confirmed service.
    func listenerReady(for service: VoiceService?) -> Bool {
        guard let service else { return localListenerReady && onlineInput == nil }
        guard let session, status == .connected, !quietSessions, !live, !listening,
              onlineInput == service, service.endpoint?.base == service.base,
              brainReportsVoiceLocal == false, autoStartBrain, brain.running,
              BrainLaunch.localEndpoint(session.config.brainURL.absoluteString) != nil else { return false }
        return true
    }

    func onlineNotice(_ service: VoiceService) -> String {
        let route = service.endpoint?.recipient ?? service.base
        let model = service.input == .asr ? service.input.label : service.input.label + " · " + service.model
        let target = captureMode == .app ? (sharedApp ?? "所选应用") : "整个屏幕"
        if usesLocalWake {
            return "麦克风保持开启，由 Mac 本地检查「\(wakeExample)」。只将带唤醒词的整句，或单独唤醒后 6 秒内开始的下一句，发送至 \(route)（\(model)）转写，可能计费。每次只发送一条，可能误唤醒。本地识别不可用时停止监听。\n\n执行指令时，主模型仍会收到指令文字和共享内容（\(target)、应用文字）。可随时关闭开关或点 Stop 停止。"
        }
        let wake = requireWake ? "唤醒词在转写后判断，没说「\(wakeExample)」的谈话也会上传。" : "未使用唤醒词，每句话都可能触发任务。"
        return "麦克风将保持开启。每段检测到的语音都会发送到 \(route)（\(model)）转写，可能计费。\(wake)\n\n执行指令时，主模型仍会收到指令文字和共享内容（\(target)、应用文字）。可随时关闭开关或点 Stop 停止。"
    }

    func setContinuous(_ on: Bool) {
        guard on else { stopContinuous(); return }
        guard !continuous, !confirmingOnline, wakeValid else { return }
        cancelPendingLive()
        continuousNote = nil
        guard disclosureAccepted else { needsDisclosure = true; showDisclosure(); return }
        guard captureMode != .app || sharedApp != nil else {
            continuousNote = "请先在 Privacy 选择共享的应用"
            return
        }
        let service = onlineInput
        guard listenerReady(for: service), let session else {
            continuousNote = service == nil ? "请选本地语音模型，等 Ready 后重试" : "请检查在线语音配置，等 Ready 后重试"
            return
        }
        guard MicStreamer.permission == .authorized else {
            continuousNote = "请在隐私设置中允许使用麦克风"
            return
        }
        if let service {
            let notice = onlineNotice(service)
            confirmingOnline = true
            defer { confirmingOnline = false }
            guard confirmOnline(notice), self.session === session, listenerReady(for: service),
                  disclosureAccepted, onlineNotice(service) == notice, !continuous,
                  MicStreamer.permission == .authorized else { return }
        }
        testVoice?.stop()
        session.suppressSpeech = true
        let capture = ContinuousCapture(pauseMS: continuousPauseMS, service: service,
                                        localWakeWord: usesLocalWake ? wakeWord : nil)
        continuousCapture = capture
        mic.deviceID = chosenMicrophone
        mic.onLevel = nil
        mic.onChunk = { [weak self, weak capture] frame in
            DispatchQueue.main.async {
                guard let self, let capture, self.continuousCapture === capture else { return }
                self.feedContinuous(frame, capture)
            }
        }
        do {
            try mic.start()
            session.resumeInput()
            continuous = true
            refreshListeningHint()
            startCaptions(capture)
            if capture.localWakeWord != nil {
                Task { @MainActor [weak self, weak capture, voiceLanguage] in
                    let available = await LocalWakePhrase.available(language: voiceLanguage)
                    guard !available, let self, let capture, self.continuousCapture === capture else { return }
                    self.stopContinuous(Self.localWakeUnavailable)
                }
            }
        } catch {
            stopContinuous("无法打开麦克风，请检查输入设备")
        }
    }

    func stopContinuous(_ message: String? = nil) {
        guard continuousCapture != nil else { return }
        if let capture = continuousCapture, capture.service != nil, let token = capture.token {
            session?.cancelOnlineTranscription(token)
        }
        continuousCapture?.subtitles = nil
        continuousCapture = nil
        captions.hide()
        continuous = false
        mic.stop()
        mic.onChunk = nil
        session?.suppressSpeech = false
        continuousNote = message
    }

    func feedContinuous(_ frame: Data, _ capture: ContinuousCapture) {
        guard continuousCapture === capture, frame.count == 1920 else { return }
        capture.frames += 1
        capture.subtitles?.feed(frame)
        capture.phrase?.feed(frame)
        let wasWaiting = capture.segmenter.waitingForContinuation
        let wasOverflow = capture.segmenter.overflow
        switch capture.segmenter.feed(frame) {
        case .began:
            capture.number += 1
            capture.beganDuringConfirmation = capture.confirmation?.id
            if capture.localWakeWord != nil {
                capture.beganWhileBusy = voiceTaskActive || capture.token != nil
                let number = capture.number
                let phrase = LocalWakePhrase(language: voiceLanguage) { [weak self, weak capture] words in
                    DispatchQueue.main.async {
                        guard let self, let capture, self.continuousCapture === capture,
                              capture.subtitleVisible, capture.speaking, capture.number == number else { return }
                        self.captions.interim = String(words.suffix(150))
                    }
                }
                let onset = capture.segmenter.utterance
                for i in stride(from: 0, to: onset.count, by: 1920) {
                    phrase.feed(onset.subdata(in: i..<(i + 1920)))
                }
                capture.phrase = phrase
            }
            capture.began = capture.now
            capture.startOffset = max(0, Double(capture.frames - 9) * 0.04)
            capture.speaking = true
            captions.interim = ""
            refreshListeningHint()
        case .discarded:
            capture.phrase = nil
            capture.previews[capture.number] = nil
            capture.speaking = false
            capture.subtitles?.endPhrase()
            captions.interim = ""
            refreshListeningHint()
        case .clip(let pcm):
            capture.speaking = false
            capture.subtitles?.endPhrase()
            let clip = ContinuousCapture.Clip(pcm: pcm, number: capture.number, began: capture.began, preview: false,
                                              confirmationID: capture.beganDuringConfirmation,
                                              phrase: capture.phrase, beganWhileBusy: capture.beganWhileBusy)
            capture.phrase?.finish()
            capture.phrase = nil
            if capture.active == nil {
                processClip(clip, capture)
            } else {
                // Finish a sentence even if it follows another closely. Never
                // defer commands until a running automation becomes available.
                if capture.pending.count >= 2 {
                    if capture.localWakeWord != nil {
                        stopContinuous("本地识别积压，监听已关闭")
                        return
                    }
                    let dropped = capture.pending.removeFirst()
                    capture.previews[dropped.number] = nil
                    captions.finish("", "说得太快 · 已跳过一句")
                }
                capture.pending.append(clip)
                refreshListeningHint()
            }
        case nil:
            if wasWaiting != capture.segmenter.waitingForContinuation || wasOverflow != capture.segmenter.overflow {
                refreshListeningHint()
            }
            if capture.service == nil, capture.fallback, capture.speaking, capture.token == nil,
               capture.frames % 25 == 0, capture.now - capture.began >= 2,
               let pcm = capture.segmenter.preview() {
                transcribeClip(.init(pcm: pcm, number: capture.number, began: capture.began, preview: true), capture)
            }
        }
    }

    private static let localWakeUnavailable = "本地唤醒不可用，监听已关闭。请检查系统语音资源和 Voice 语言设置"

    private func processClip(_ clip: ContinuousCapture.Clip, _ capture: ContinuousCapture) {
        guard let word = capture.localWakeWord else { transcribeClip(clip, capture); return }
        guard let phrase = clip.phrase else { stopContinuous(Self.localWakeUnavailable); return }
        capture.active = clip
        refreshListeningHint()
        let timeout = DispatchWorkItem { [weak self, weak capture, weak phrase] in
            guard let self, let capture, let phrase, self.continuousCapture === capture,
                  capture.active?.phrase === phrase else { return }
            self.stopContinuous("本地唤醒超时，监听已关闭")
        }
        capture.timeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: timeout)
        let result = phrase.result
        Task { @MainActor [weak self, weak capture, weak phrase] in
            let words = await result.value
            guard let self, let capture, let phrase, self.continuousCapture === capture,
                  var current = capture.active, current.phrase === phrase else { return }
            timeout.cancel()
            capture.active = nil
            current.phrase = nil
            guard let words else {
                self.stopContinuous(Self.localWakeUnavailable)
                return
            }
            if current.number == capture.number { self.captions.interim = "" }
            let decision = LocalWakeDecision.check(words, word: word, window: &capture.wake,
                                                   began: current.began, now: capture.now)
            switch decision {
            case .stopListening: self.stopContinuous(); return
            case .stopAll: self.stop(); return
            default: break
            }
            if current.confirmationID != nil || capture.confirmation != nil {
                capture.wake = WakeWindow()
                self.handleSpokenReply(words, clip: current, capture: capture)
            } else if current.beganWhileBusy || self.voiceTaskActive {
                capture.wake = WakeWindow()
            } else if decision == .wake {
                self.scheduleWakeExpiry(capture)
                if capture.subtitleVisible { self.captions.finish(words, "已唤醒") }
            } else if case .upload = decision {
                current.authorization = decision
                self.transcribeClip(current, capture)
                return
            }
            self.advanceTranscription(capture)
        }
    }

    private func transcribeClip(_ clip: ContinuousCapture.Clip, _ capture: ContinuousCapture) {
        guard listenerReady(for: capture.service), disclosureAccepted, let session, !session.stopped else {
            stopContinuous("连接或设置已变更，监听已关闭")
            return
        }
        let token = UUID().uuidString
        capture.token = token
        capture.active = clip
        refreshListeningHint()
        let timeout = DispatchWorkItem { [weak self] in
            guard self?.continuousCapture?.token == token else { return }
            self?.stopContinuous("语音识别超时，监听已关闭")
        }
        capture.timeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + (capture.service == nil ? 30 : 40), execute: timeout)
        if let service = capture.service {
            guard !clip.preview else { stopContinuous(); return }
            if capture.localWakeWord != nil {
                guard case .upload = clip.authorization else { stopContinuous(); return }
            }
            session.transcribeOnline(clip.pcm, token: token, service: service)
        } else {
            session.transcribeLocally(clip.pcm, token: token)
        }
    }

    func receiveContinuous(_ result: LocalTranscript, online: Bool = false) {
        guard let capture = continuousCapture, capture.token == result.token,
              (capture.service != nil) == online else { return }
        capture.timeout?.cancel()
        capture.token = nil
        guard ["ok", "busy"].contains(result.status), listenerReady(for: capture.service), disclosureAccepted,
              let session, !session.stopped, let clip = capture.active else {
            let reasons = ["auth": "密钥无效或无权限", "limit": "额度不足或请求过多",
                           "network": "网络错误或超时", "format": "请检查语音接口和模型",
                           "unavailable": "配置已变更，请重新连接"]
            let message = online ? "在线识别失败 · " + (reasons[result.status] ?? "请在 Voice 测试识别") : "本地识别不可用，监听已关闭"
            stopContinuous(message)
            if online { overlay.model.showError(message) }
            return
        }
        capture.active = nil
        if clip.preview {
            if (capture.speaking && clip.number == capture.number) || capture.pending.contains(where: { $0.number == clip.number }) {
                capture.previews[clip.number] = String(result.text.prefix(512))
                if clip.number == capture.number { captions.interim = result.text }
            }
        } else {
            if clip.number == capture.number { captions.interim = "" }
            let preview = capture.previews.removeValue(forKey: clip.number) ?? ""
            // The planner is busy by design while it waits for confirmation.
            // Consume replies here even when late, so they never become tasks.
            if clip.confirmationID != nil || capture.confirmation != nil {
                switch ContinuousCommand.parse(result.text, requireWake: false, wakeWord: wakeWord) {
                case .stopListening: stopContinuous(); return
                case .stopAll: stop(); return
                default: break
                }
                handleSpokenReply(result.text, clip: clip, capture: capture)
                advanceTranscription(capture)
                return
            }
            let action: ContinuousCommand
            if let word = capture.localWakeWord {
                action = clip.authorization?.command(result.text, word: word) ?? .ignore
            } else {
                action = capture.wake.accept(result.text, requireWake: requireWake, word: wakeWord,
                                             began: clip.began, now: capture.now, preview: preview)
            }
            let outcome: String
            switch action {
            case .stopListening:
                stopContinuous()
                return
            case .stopAll:
                stop()
                return
            case .wake:
                outcome = "已唤醒"
                scheduleWakeExpiry(capture)
            case .ignore:
                if result.status == "busy" || voiceTaskActive { outcome = "任务执行中 · 未提交新指令" }
                else if result.text.isEmpty { outcome = "没听清 · 请重说" }
                else if capture.localWakeWord != nil { outcome = "两次识别不一致 · 请重说" }
                else if case .task = ContinuousCommand.parse(preview, requireWake: true, wakeWord: wakeWord) {
                    outcome = "两次识别不一致 · 请重说"
                } else { outcome = "请先说「\(wakeExample)」" }
            case .task(let text):
                // Only the brain knows if the previous turn is still running.
                // Task history and the state at voice onset can be stale.
                if result.status == "busy" || session.busy {
                    outcome = "任务忙 · 请重说"
                } else {
                    outcome = "已提交"
                    session.sendText(text)
                }
            }
            if capture.subtitleVisible { captions.finish(result.text, outcome) }
        }
        advanceTranscription(capture)
    }

    private func handleSpokenReply(_ words: String, clip: ContinuousCapture.Clip, capture: ContinuousCapture) {
        if let prompt = capture.confirmation, overlay.model.confirm?.id == prompt.id,
           let approved = prompt.reply(to: words, beganDuring: clip.confirmationID, wakeWord: wakeWord) {
            overlay.model.answerConfirm(approved, id: prompt.id)
        } else if clip.confirmationID == capture.confirmation?.id {
            captions.finish("", "未听清确认口令 · 请重说或点击顶部按钮")
        }
    }

    private func scheduleWakeExpiry(_ capture: ContinuousCapture) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 6.05) { [weak self, weak capture] in
            guard let self, let capture, self.continuousCapture === capture else { return }
            self.refreshListeningHint()
        }
    }

    private func advanceTranscription(_ capture: ContinuousCapture) {
        if !capture.pending.isEmpty {
            processClip(capture.pending.removeFirst(), capture)
        } else {
            refreshListeningHint()
        }
    }
}
