import Foundation
import FreefallClient
import FreefallCore
import Testing
@testable import FreefallApp

@Test func spokenReplyRequiresTheExactCurrentChallenge() {
    let prompt = SpokenConfirmation(id: "current", code: "527")
    func reply(_ words: String, _ id: String? = "current") -> Bool? {
        prompt.reply(to: words, beganDuring: id, wakeWord: "小助手")
    }
    #expect(reply("确认 5 2 7。") == true)
    #expect(reply("小助手，确认五二七。") == true)
    #expect(reply("取消执行") == false)
    #expect(reply("确认527", nil) == nil)
    #expect(reply("确认527", "old") == nil)
    for words in ["确认", "确定", "小助手", "确认525", "不要确认527", "确认527吗", "确认527然后发送"] {
        #expect(reply(words) == nil)
    }
}

@MainActor @Test func speechBindsToVisiblePromptAtOnsetAndClearsOnDismissal() throws {
    let s = onboardingState()
    #expect(s.countdown == 30)
    s.countdown = 100
    #expect(s.countdown == 55 && s.defaults.integer(forKey: "countdown") == 55)
    let capture = ContinuousCapture(pauseMS: 800)
    s.continuousCapture = capture
    s.continuous = true
    defer { s.stopContinuous() }
    let request = ConfirmRequest(confirmID: "prompt", cmdID: "c1", summary: "press return", countdown: 60)
    s.confirmationChanged(request, approved: nil)
    #expect(capture.confirmation == nil)
    capture.subtitleVisible = true
    s.confirmationChanged(request, approved: nil)
    let prompt = try #require(capture.confirmation)
    #expect(s.captions.confirmation == prompt.prompt)
    for _ in 0..<5 { s.feedContinuous(Data(repeating: 19, count: 1920), capture) }
    #expect(capture.beganDuringConfirmation == "prompt")
    s.confirmationChanged(request, approved: false)
    #expect(capture.confirmation == nil && s.captions.confirmation == nil)
}

@MainActor @Test func continuousRequiresLocalSessionAndExplicitStart() {
    let s = onboardingState()
    #expect(s.requireWake && !s.continuous && s.continuousPauseMS == 2400)
    #expect(!s.localListenerReady)
    s.setContinuous(true)
    #expect(s.continuousCapture == nil && !s.live && !s.listening && !s.continuous)
}

@MainActor @Test func continuousHoldsTheFirstClauseWhileSpeakerThinks() {
    let s = onboardingState()
    let capture = ContinuousCapture(pauseMS: s.continuousPauseMS)
    s.continuousCapture = capture
    s.continuous = true
    defer { s.stopContinuous() }
    let voice = Data(repeating: 19, count: 1920)
    for _ in 0..<12 { s.feedContinuous(voice, capture) }
    for _ in 0..<48 { s.feedContinuous(Data(count: 1920), capture) }
    #expect(s.continuousHint.contains("继续说"))
    for _ in 0..<12 { s.feedContinuous(voice, capture) }
    #expect(s.continuous && capture.speaking && capture.number == 1)
    #expect(capture.token == nil && capture.pending.isEmpty)
    #expect(!s.continuousHint.contains("继续说"))
}

@MainActor @Test func continuousIgnoresStaleResultsAndStopsOnDisconnect() {
    let s = onboardingState()
    s.continuousCapture = ContinuousCapture(pauseMS: 800)
    s.continuousCapture?.token = "current"
    s.continuous = true
    #expect(s.menuBarActivity.microphoneOpen)
    s.receiveContinuous(LocalTranscript(token: "old", text: "停止监听", status: "ok"))
    #expect(s.continuous)
    s.receiveContinuous(LocalTranscript(token: "current", text: "小助手，测试", status: "ok"))
    #expect(!s.continuous && s.continuousCapture == nil && s.pendingText.isEmpty)
}

@MainActor @Test func continuousSwitchDuringLaunchInvalidatesOnlineAttempt() {
    let state = onboardingState()
    state.autoStartBrain = true
    state.brainURL = "ws://127.0.0.1:8765/v1/session"
    var callbacks: [(FreefallClient.BrainProcess.Outcome) -> Void] = []
    state.ensureBrain = { _, done in callbacks.append(done) }
    state.connect()
    #expect(state.status == .connecting)
    state.speechModel = "whisper:turbo"
    #expect(state.brainArguments.contains("whisper:turbo"))
    guard callbacks.count == 2 else {
        Issue.record("Missing replacement attempt")
        return
    }
    callbacks[0](.failed("old"))
    #expect(state.status == .connecting)
    callbacks[1](.failed("new"))
    #expect(state.status == .unreachable("new"))
}

@MainActor @Test func continuousWakePersistsOnlyValidEdits() {
    let s = onboardingState()
    #expect(s.showCaptions && s.wakeWord == "小助手")
    s.wakeWord = "小管家"
    #expect(s.defaults.string(forKey: "continuousWakeWord") == "小管家")
    s.wakeWord = "停止监听"
    #expect(!s.wakeValid && s.defaults.string(forKey: "continuousWakeWord") == "小管家")
    s.captions.finish("字幕测试", "已提交")
    s.continuousCapture = ContinuousCapture(pauseMS: 800)
    s.stopContinuous()
    #expect(s.captions.last.isEmpty && s.captions.outcome.isEmpty)
}

@Test func localWakeOnlyAllowsOneClipAndNeverRearmsFromOnlineText() {
    var window = WakeWindow()
    let names = "小助手、小管家"
    func check(_ text: String, _ start: Double) -> LocalWakeDecision {
        LocalWakeDecision.check(text, word: names, window: &window, began: start, now: start + 2)
    }
    #expect(check("今天聊点什么", 0) == .ignore)
    #expect(check("跟小助手说打开浏览器", 3) == .ignore)
    #expect(check("小管家。", 6) == .wake)
    #expect(check("打开浏览器", 14) == .upload(localTranscript: nil))
    #expect(check("打开计算器", 15) == .ignore)
    #expect(check("小助手。", 18) == .wake)
    #expect(check("打开浏览器", 26.1) == .ignore)
    let pass = check("小助手，打开计算器", 30)
    #expect(pass == .upload(localTranscript: "小助手，打开计算器"))
    #expect(pass.command("打开计算器。", word: names) == .task("打开计算器。"))
    #expect(pass.command("打开音乐", word: names) == .ignore)
    #expect(pass.command("小助手", word: names) == .ignore)
    #expect(check("打开浏览器", 33) == .ignore)
    #expect(check("停止监听", 34) == .stopListening)
    #expect(check("全部停止", 35) == .stopAll)
    #expect(check("小助手", 36) == .wake)
    #expect(check("", 39) == .ignore)
    #expect(check("晚来的对话", 40) == .ignore)
}

@MainActor @Test func localWakeSettingsAndDisclosureMatchRoute() {
    let s = onboardingState()
    var service = VoiceService()
    service.recognize = true
    service.base = "https://voice.invalid"
    s.voiceService = service
    #expect(s.usesLocalWake == LocalWakePhrase.supported)
    s.localWakeBeforeUpload = true
    s.showCaptions = false
    #expect(s.usesLocalWake && s.continuousTitle.contains("本地唤醒"))
    #expect(s.onlineNotice(service).contains("6 秒") && s.continuousHint.contains("voice.invalid"))
    #expect(s.defaults.bool(forKey: "localWakeBeforeUpload"))
    s.requireWake = false
    #expect(!s.usesLocalWake && s.onlineNotice(service).contains("每段检测到的语音"))
    s.requireWake = true
    s.localWakeBeforeUpload = false
    #expect(!s.usesLocalWake && s.onlineNotice(service).contains("转写后判断"))
    #expect(!s.defaults.bool(forKey: "localWakeBeforeUpload"))
    s.localWakeBeforeUpload = true
    s.voiceLocal = true
    #expect(!s.usesLocalWake)
}
