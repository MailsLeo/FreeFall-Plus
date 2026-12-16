import Foundation

/// Only non-secret preferences. Pin even a reused key to the URL the user approved.
public struct VoiceService: Codable, Equatable, Sendable {
    public enum Input: String, CaseIterable, Codable, Sendable {
        case transcriptions, responses, chat, asr
        public var label: String {
            switch self {
            case .transcriptions: "OpenAI 转写"
            case .responses: "Responses 音频"
            case .chat: "Chat 音频"
            case .asr: "DeepSeek ASR"
            }
        }
        public var path: String {
            switch self {
            case .transcriptions: "/audio/transcriptions"
            case .responses: "/responses"
            case .chat: "/chat/completions"
            case .asr: "/v1/tools/asr"
            }
        }
    }
    public enum Output: String, CaseIterable, Codable, Sendable {
        case speech, tts
        public var label: String { self == .tts ? "DeepSeek TTS" : "OpenAI 语音合成" }
        public var path: String { self == .tts ? "/v1/tools/tts" : "/audio/speech" }
    }
    public static let keyVariable = "FREEFALL_VOICE_API_KEY"
    public static let urlVariable = "FREEFALL_VOICE_BASE_URL"
    public var base = ""
    public var shared = true
    public var input: Input = .transcriptions
    public var model = "gpt-4o-mini-transcribe"
    public var output: Output = .speech
    public var ttsModel = "gpt-4o-mini-tts"
    public var voice = "alloy"
    public var recognize = false
    public var speak = false
    public init() {}
    public var endpoint: CompatibleEndpoint? { CompatibleEndpoint(base) }
    public var account: String {
        (shared ? CompatibleEndpoint.keyVariable : Self.keyVariable) + "@" + base
    }
    public var spec: String { input.rawValue + (input == .asr ? "" : ":" + model) }
    public func address(_ path: String) -> String {
        (base.hasSuffix("/v1") && path.hasPrefix("/v1/") ? String(base.dropLast(3)) : base) + path
    }

    public static func validID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 && value.utf8.allSatisfy { (33...126).contains($0) }
    }
    public static func models(_ data: Data) throws -> [String] {
        struct List: Decodable { struct Item: Decodable { let id: String }; let data: [Item] }
        let ids = try JSONDecoder().decode(List.self, from: data).data.map(\.id)
        return Set(ids.filter(validID)).sorted()
    }
}
