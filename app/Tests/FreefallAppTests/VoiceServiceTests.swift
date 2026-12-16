import Foundation
import FreefallClient
import FreefallCore
import Testing
@testable import FreefallApp

@MainActor @Test func onlineVoiceDoesNotDisplaceLocalSpeech() {
    let state = onboardingState()
    var service = VoiceService()
    service.recognize = true
    service.shared = false
    service.base = "https://voice.invalid/v1"
    service.input = .chat
    service.model = "audio:7b"
    state.voiceService = service
    #expect(state.brainArguments.contains("voice-api:chat:audio:7b"))
    #expect(state.shownRecipients.contains("voice.invalid"))
    #expect(!state.disclosureAccepted)
    state.voiceLocal = true
    #expect(state.onlineInput == nil)
    #expect(!state.shownRecipients.contains("voice.invalid"))
    #expect(!state.brainArguments.contains("voice-api:chat:audio:7b"))
    #expect(state.brainArguments.contains("whisper-local"))
}

@Test func voiceAccountsAndModels() throws {
    var s = VoiceService()
    s.base = "https://voice.invalid/v1"
    let ep = try #require(s.endpoint)
    #expect(s.account == ep.account)
    s.shared = false
    #expect(s.account != ep.account)
    #expect(s.address("/v1/tools/asr") == "https://voice.invalid/v1/tools/asr")
    #expect(s.address("/audio/transcriptions") == "https://voice.invalid/v1/audio/transcriptions")
    let list = Data(#"{"data":[{"id":"x"},{"id":"a"},{"id":"a"},{"id":"bad id"}]}"#.utf8)
    #expect(try VoiceService.models(list) == ["a", "x"])
    s.output = .tts
    let synth = OpenAISpeech(key: "fake", voice: "stella", custom: s)
    let request = synth.request(for: "你好")
    #expect(request.url?.absoluteString == "https://voice.invalid/v1/tools/tts")
    let data = try #require(request.httpBody)
    let json = try JSONDecoder().decode([String: String].self, from: data)
    #expect(json == ["text": "你好", "voice_id": "stella", "format": "pcm"])
}

@MainActor @Test func onlineLiveUsesSelectedRouteOnly() {
    let state = onboardingState()
    state.provider = CompatibleEndpoint.name
    state.compatibleURL = "https://gateway.invalid"
    state.liveProvider = LiveProviders.appDefault
    state.voiceOn = false
    var voice = VoiceService()
    voice.recognize = true
    voice.input = .responses
    voice.base = state.compatibleURL
    voice.model = "test-audio"
    state.voiceService = voice
    let recipients = Set(state.recipients(includeLive: true))
    #expect(recipients == ["gateway.invalid"])
    #expect(!state.keyAccountsForBrain.contains("GEMINI_API_KEY"))
    #expect(state.onlineNotice(voice).contains("gateway.invalid"))
    #expect(state.brainArguments.contains("voice-api:responses:test-audio"))
    state.consent = Disclosure.Consent(accepted: recipients)
    state.status = .connecting
    state.setLive(true)
    #expect(!state.wantsLive && !state.live && !state.continuous)
    #expect(state.continuousHint.contains("Ready"))
    #expect(state.disclosureAccepted && !state.shownRecipients.contains("Google"))
}
