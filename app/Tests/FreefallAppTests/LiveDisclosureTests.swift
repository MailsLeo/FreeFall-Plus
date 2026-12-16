import FreefallClient
import FreefallCore
import Testing
@testable import FreefallApp

@MainActor
private func pendingLiveState() -> AppState {
    let state = onboardingState()
    state.provider = CompatibleEndpoint.name
    state.compatibleURL = "https://gateway.invalid"
    state.liveProvider = LiveProviders.appDefault
    state.privateApp = ""
    state.captureMode = .app
    state.consent = Disclosure.Consent(accepted: Set(state.recipients(includeLive: false)))
    state.setLive(true)
    #expect(state.wantsLive && state.needsDisclosure && !state.live)
    #expect(state.shownRecipients.contains("Google"))
    return state
}

@MainActor @Test func closingLiveDisclosureLeavesOriginalConsentOnly() {
    let state = pendingLiveState()
    state.cancelPendingLive(closeWindow: false)
    #expect(!state.wantsLive && !state.needsDisclosure && !state.listening)
    #expect(state.disclosureAccepted && !state.shownRecipients.contains("Google"))
    #expect(state.consent.accepted == ["gateway.invalid"])
    state.setLive(true)
    #expect(state.wantsLive && !state.disclosureAccepted)
    state.setLive(false)
    #expect(state.disclosureAccepted && !state.live && !state.wantsLive)
}

@MainActor @Test func emptyPrivateTargetCannotConfirmOrStartLive() {
    let state = pendingLiveState()
    let before = state.consent
    #expect(!state.confirmSharing(mode: .app, app: ""))
    #expect(state.wantsLive && state.consent == before && !state.live && !state.listening)
    #expect(state.captureMode == .app && state.sharedApp == nil)
}

@MainActor @Test func localSpeechCancelsPendingLiveBeforeReconnect() {
    for whisperServer in [false, true] {
        let state = pendingLiveState()
        var closed = 0
        state.closeDisclosure = { closed += 1 }
        if whisperServer { state.setVoiceLocal(true) } else { state.speechModel = "whisper:turbo" }
        #expect(closed == 1)
        #expect(!state.live && !state.wantsLive && state.disclosureAccepted)
        #expect(!state.shownRecipients.contains("Google") && !state.consent.covers(["Google"]))
        #expect(state.brainArguments.contains(whisperServer ? "whisper-local" : "whisper:turbo"))
    }
}

@MainActor @Test func ordinaryTalkNeverReopensPendingGoogleRequest() {
    let state = pendingLiveState()
    // No real session, microphone, or network. Exercise the connecting branch.
    state.status = .connecting
    var requests = 0
    state.showDisclosure = { requests += 1 }
    state.startListening()
    #expect(requests == 0 && !state.wantsLive && !state.listening)
    #expect(!state.consent.covers(["Google"]))
    // A new planner must still require its own consent.
    state.compatibleURL = "https://new.invalid"
    state.startListening()
    #expect(requests == 1 && !state.disclosureAccepted && !state.listening)
    #expect(state.shownRecipients == ["new.invalid"])
}

@MainActor @Test func privateSelectionConnectsOnlyAfterConfirmation() {
    let state = onboardingState()
    state.captureMode = .app
    state.privateApp = ""
    state.consent = Disclosure.Consent()
    state.autoStartBrain = true
    state.brainURL = "ws://127.0.0.1:8765/v1/session"
    var starts = 0
    state.ensureBrain = { _, done in
        starts += 1
        done(.failed("isolated test"))
    }
    state.connect()
    #expect(starts == 0 && state.needsDisclosure)
    #expect(!state.confirmSharing(mode: .app, app: ""))
    #expect(starts == 0 && !state.disclosureAccepted)
    #expect(state.confirmSharing(mode: .app, app: "Calculator"))
    #expect(starts == 1 && state.sharedApp == "Calculator")
    #expect(state.disclosureAccepted && !state.live && !state.listening)
}
