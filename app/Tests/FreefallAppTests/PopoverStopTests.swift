import AppKit
import Foundation
import FreefallClient
import FreefallCore
import SwiftUI
import Testing
@testable import FreefallApp

private func testRecord(_ session: String, _ id: String = "1") -> TaskRecord {
    TaskRecord(id: UUID().uuidString, run: "\(session)/\(id)", title: "测试一条比较长的操作指令，必须能完整显示内容",
               state: "active", started: Date(timeIntervalSinceNow: -20), mode: "dry-run")
}

@MainActor @Test func popoverIgnoresPreviousSessionAndFreezeOnStop() {
    let s = onboardingState()
    s.brainSession = "new"
    s.status = .connected
    s.tasks = [testRecord("old")]
    #expect(s.current == nil)
    s.tasks.append(testRecord("new"))
    #expect(s.current?.run == "new/1")
    s.pendingText = ["do not replay"]
    s.continuous = true
    s.continuousCapture = ContinuousCapture(pauseMS: 800)
    s.continuousCapture?.token = "stale"
    s.stop()
    #expect(s.current == nil && s.tasks.allSatisfy { $0.state == "stopped" && $0.ended != nil })
    #expect(s.pendingText.isEmpty && !s.microphoneOpen && s.continuousCapture == nil)
    let ended = s.tasks
    s.stop()
    s.receiveContinuous(LocalTranscript(token: "stale", text: "小助手，打开计算器", status: "ok"))
    #expect(s.tasks == ended && s.pendingText.isEmpty)
}

@MainActor @Test func stopCancelsPushToTalkAndLiveWithoutSubmittingAudio() {
    let s = onboardingState()
    s.listening = true
    s.mic.onChunk = { _ in Issue.record("Unexpected audio submission") }
    s.stop()
    s.stopListening()
    #expect(!s.microphoneOpen && s.mic.onChunk == nil && s.mic.onLevel == nil)
    s.live = true
    s.liveDetail = "Live"
    s.stopLocally()
    #expect(!s.microphoneOpen && s.liveDetail == nil)
}

@MainActor @Test func isolatedHistoryAndLateTaskEvents() {
    let s = onboardingState()
    #expect(s.tasks.isEmpty)
    s.quietSessions = true
    s.brainSession = "first"
    s.tasks = [testRecord("first")]
    s.status = .connected
    s.session = ClientSession(config: SessionConfig())
    s.mode = .dryRun
    #expect(s.current == nil && s.tasks[0].state == "stopped")
}

@Test func interruptHistoryDoesNotChangeCompletedRecords() {
    var completed = testRecord("a")
    completed.state = "done"
    completed.ended = completed.started.addingTimeInterval(1)
    var running = testRecord("b")
    running.steps = [Step(id:"1",line:"wait",text:"wait",status:.waiting)]
    var records = [completed, running]
    #expect(TaskBook.interruptActive(in: &records, at: running.started.addingTimeInterval(5)))
    #expect(records[0] == completed && records[1].duration == 5)
    #expect(records[1].steps.first?.status == .failed)
    #expect(!TaskBook.interruptActive(in: &records))
}

@MainActor @Test func popoverBoundsContentForShortDisplays() {
    #expect(PopoverView.bodyHeight(content: 1300, screen: 650) == 506)
    #expect(PopoverView.bodyHeight(content: 1350, screen: 900) == 530)
    #expect(PopoverView.bodyHeight(content: 313, screen: 900) == 313)
}

@MainActor @Test func longPopoverScrollsWithFixedControls() async throws {
    let s = onboardingState()
    s.status = .connected
    s.brainSession = "preview"
    s.speechModel = "whisper:turbo"
    var t = testRecord("preview")
    t.steps = (0..<22).map { Step(id:String($0), line:"wait", text:"运行第 \($0) 步。这里是一段需要自动换行显示的文字。", status:.done) }
    s.tasks = [t]
    let host = NSHostingView(rootView: PopoverView(state:s))
    let size = host.fittingSize
    let window = NSWindow(contentRect: NSRect(origin:.zero, size:size), styleMask:.borderless, backing:.buffered, defer:false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { window.contentView = nil; window.close() }
    host.layoutSubtreeIfNeeded()
    await Task.yield()
    host.layoutSubtreeIfNeeded()
    func scrollView(_ view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for child in view.subviews { if let v = scrollView(child) { return v } }
        return nil
    }
    let scroll = try #require(scrollView(host))
    let doc = try #require(scroll.documentView)
    #expect(size.width == 360 && size.height <= 630)
    let visible = scroll.convert(scroll.bounds, to: host)
    #expect(visible.minY >= 25)
    #expect(visible.maxY <= host.bounds.height - 25)
    #expect(doc.bounds.height > scroll.contentSize.height + 100)
    let end = doc.bounds.height - scroll.contentSize.height
    scroll.contentView.scroll(to: NSPoint(x:0, y:end))
    scroll.reflectScrolledClipView(scroll.contentView)
    #expect(abs(scroll.documentVisibleRect.minY - end) <= 2)
    #expect(s.current != nil)
    s.stop()
    #expect(s.current == nil)
}

@MainActor @Test func confirmationShowsWhyReturnNeverRan() {
    let s = onboardingState()
    s.brainSession = "new"
    s.tasks = [testRecord("new")]
    let r = ConfirmRequest(confirmID: "prompt", cmdID: "one", summary: "press return (the focused element is unknown)", countdown: 60)
    s.confirmationChanged(r, approved: nil)
    #expect(s.tasks[0].steps.last?.status == .waiting)
    s.confirmationChanged(r, approved: false)
    #expect(s.tasks[0].steps.count == 1 && s.tasks[0].steps[0].status == .failed)
    #expect(s.tasks[0].steps[0].text.contains("回车未执行"))
    #expect(s.confirmStarted.isEmpty)
}
