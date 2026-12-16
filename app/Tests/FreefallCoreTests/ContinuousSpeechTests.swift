import Foundation
import FreefallCore
import Testing

@Test func continuousWakeAndStopPhrases() {
    func parse(_ s: String) -> ContinuousCommand { ContinuousCommand.parse(s, requireWake: true) }
    #expect(parse("小助手，打开计算器。") == .task("打开计算器。"))
    #expect(parse(" 小 助 手: 输入 A.B! ") == .task("输入 A.B!"))
    #expect(parse("小助手。") == .wake)
    #expect(parse("跟小助手说打开计算器") == .ignore)
    #expect(parse("打开计算器。") == .ignore)
    #expect(ContinuousCommand.parse("打开计算器。", requireWake: false) == .task("打开计算器。"))
    #expect(ContinuousCommand.parse(" … ", requireWake: false) == .ignore)
    #expect(parse("停止监听。") == .stopListening)
    #expect(parse("小助手，停止監聽！") == .stopListening)
    #expect(parse("Stop listening!") == .stopListening)
    #expect(parse("全部停止。") == .stopAll)
    #expect(parse("小助手，停止播放") == .task("停止播放"))
}

private let quiet = Data(count: 1920)
private let voiced = Data(repeating: 19, count: 1920)
@Test func continuousSegmentsAfterPauseAndRearms() {
    var segmenter = SpeechSegmenter(pauseMS: 800)
    for _ in 0..<2 {
        for _ in 0..<40 { #expect(segmenter.feed(quiet) == nil) }
        #expect(segmenter.feed(voiced) == nil)
        #expect(segmenter.feed(voiced) == .began)
        for _ in 0..<9 { #expect(segmenter.feed(voiced) == nil) }
        for _ in 0..<19 { #expect(segmenter.feed(quiet) == nil) }
        guard case .clip(let data) = segmenter.feed(quiet) else {
            Issue.record("Expected a clip at 800 ms")
            return
        }
        #expect(data.count == (7 + 11 + 20) * 1920)
    }
}

@Test func continuousKeepsPausesAndSoftWordsInOneCommand() {
    var segmenter = SpeechSegmenter()
    // About -51 dBFS. Below the onset threshold but audible mid-sentence.
    let soft = Data(Array(repeating: [UInt8(92), 0], count: 960).joined())
    let speech = [voiced, quiet, soft, quiet, voiced]
    let counts = [12, 45, 10, 48, 12]
    var audio = Data()
    var events = [SpeechSegmenter.Event]()
    for (frame, count) in zip(speech, counts) {
        for _ in 0..<count {
            audio.append(frame)
            if let event = segmenter.feed(frame) { events.append(event) }
        }
    }
    #expect(events == [.began])
    for _ in 0..<59 { #expect(segmenter.feed(quiet) == nil) }
    audio.append(Data(count: 20 * 1920))
    #expect(segmenter.feed(quiet) == .clip(audio))
}

@Test func continuousLongPauseDoesNotConsumeAudioLimit() {
    var segmenter = SpeechSegmenter(pauseMS: 3200)
    let events = (0..<625).compactMap { _ in segmenter.feed(voiced) }
    #expect(events == [.began])
    for _ in 0..<79 { #expect(segmenter.feed(quiet) == nil) }
    guard case .clip(let data) = segmenter.feed(quiet) else {
        Issue.record("A full 25 seconds of speech should still be accepted")
        return
    }
    #expect(data.count == 25 * 48_000)
}

@Test func continuousRejectsNoiseAndOverlongSpeech() {
    var segmenter = SpeechSegmenter(pauseMS: 600)
    #expect(segmenter.feed(Data(count: 184)) == nil)
    _ = segmenter.feed(voiced)
    _ = segmenter.feed(voiced)
    for _ in 0..<14 { #expect(segmenter.feed(quiet) == nil) }
    #expect(segmenter.feed(quiet) == .discarded)
    var events = (0..<1500).compactMap { _ in segmenter.feed(voiced) }
    events += (0..<15).compactMap { _ in segmenter.feed(quiet) }
    #expect(events == [.began, .discarded])
    _ = segmenter.feed(voiced)
    #expect(segmenter.feed(voiced) == .began)
}

@Test func continuousCustomPrefixAndStandaloneWake() {
    #expect(ContinuousCommand.validWake("小管家"))
    #expect(!ContinuousCommand.validWake("..."))
    #expect(ContinuousCommand.parse("萧管家。", requireWake: true, wakeWord: "小管家、萧管家") == .wake)
    #expect(!ContinuousCommand.validWake("小管家、停止"))
    #expect(!ContinuousCommand.validWake("小管家、"))
    #expect(!ContinuousCommand.validWake("停止监听"))
    #expect(ContinuousCommand.parse("小 管家，打开设置。", requireWake: true, wakeWord: "小管家") == .task("打开设置。"))
    #expect(ContinuousCommand.parse("小助手，打开设置。", requireWake: true, wakeWord: "小管家") == .ignore)
    #expect(ContinuousCommand.parse("停止监听。", requireWake: true, wakeWord: "小管家") == .stopListening)
    #expect(ContinuousCommand.parse("Hey Leo, Read A.B", requireWake: true, wakeWord: "hey leo") == .task("Read A.B"))
    #expect(ContinuousCommand.parse("Leonard", requireWake: true, wakeWord: "leo") == .ignore)
    var window = WakeWindow()
    func say(_ words: String, _ start: Double) -> ContinuousCommand {
        window.accept(words, requireWake: true, word: "小管家", began: start, now: start + 3)
    }
    #expect(say("小管家。", 0) == .wake)
    #expect(say("打开设置", 8) == .task("打开设置"))
    #expect(say("向下滚动", 8.5) == .ignore)
    #expect(say("小管家。", 10) == .wake)
    #expect(say("打开设置", 20) == .ignore)
    #expect(say("小管家。", 21) == .wake)
    #expect(say("向下滚动", 23) == .task("向下滚动"))
}

@Test func continuousRearmsWithBackgroundHumAndPreviews() {
    var segmenter = SpeechSegmenter(pauseMS: 800)
    let hum = Data(repeating: 2, count: 1920)
    for _ in 0..<90 { _ = segmenter.feed(hum) }
    for _ in 0..<3 {
        let events = (0..<35).compactMap { _ in segmenter.feed(voiced) }
        #expect(events == [.began])
        #expect(segmenter.preview() != nil)
        #expect(segmenter.preview() == nil)
        let tail = (0..<26).compactMap { _ in segmenter.feed(hum) }
        #expect(tail.count == 1)
        guard case .clip = tail.first else { Issue.record("No endpoint"); return }
    }
}

@Test func continuousWakeRequiresMatchingFinalCommand() {
    var window = WakeWindow()
    func say(_ text: String, _ preview: String = "", at start: Double = 1) -> ContinuousCommand {
        window.accept(text, requireWake: true, word: "小助手、阿明", began: start, now: start + 1, preview: preview)
    }
    #expect(say("打开计算器。", "小助手，打开计算器") == .task("打开计算器。"))
    #expect(say("打开计算器。") == .ignore)
    #expect(say("阿明，打开设置。") == .task("打开设置。"))
    #expect(say("嘿，小助手，打开浏览器") == .task("打开浏览器"))
    #expect(say("你好，打开浏览器") == .ignore)
    #expect(say("跟小助手说打开计算器") == .ignore)
    #expect(say("删除草稿", "小助手，保存草稿") == .ignore)
    #expect(say("输入200", "小助手，输入20") == .ignore)
    #expect(say("", "小助手，打开设置") == .ignore)
    #expect(say("停止监听", "小助手，打开浏览器") == .stopListening)
    #expect(say("阿明") == .wake)
    #expect(say("……", at: 2) == .ignore)
    #expect(say("打开设置", at: 3) == .task("打开设置"))
    #expect(say("打开浏览器", at: 4) == .ignore)
}
