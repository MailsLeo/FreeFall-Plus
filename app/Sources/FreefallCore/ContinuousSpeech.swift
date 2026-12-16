import Foundation

/// Short, bounded utterances from MicStreamer's 24 kHz mono PCM16, 40 ms frames.
/// The tail of a very long utterance must never become a separate command.
public struct SpeechSegmenter {
    public static let defaultPauseMS = 2400
    public static let pauseOptionsMS = [600, 800, 1200, 1600, 2000, defaultPauseMS, 3200]
    private static let maxBytes = 25 * 48_000
    public enum Event: Equatable {
        case began
        case clip(Data)
        case discarded
    }
    private var preRoll = [Data]()
    /// On .began this includes the pre-roll needed by a per-phrase recognizer.
    public private(set) var utterance = Data()
    private var noise = -62.0
    private var consecutive = 0
    private var voicedFrames = 0
    private var quietFrames = 0
    public private(set) var overflow = false
    public var waitingForContinuation: Bool { !overflow && voicedFrames >= 5 && quietFrames >= 15 }
    private let pauseFrames: Int
    private var background = [Double]()
    private var nextPreview = 0

    /// Snapshots are for subtitles only. Return at most one per second,
    /// skipping silence and never treating a preview as an endpoint.
    public mutating func preview() -> Data? {
        guard !overflow, voicedFrames >= 5, quietFrames < 5, utterance.count >= nextPreview,
              utterance.count <= Self.maxBytes else { return nil }
        nextPreview = utterance.count + 25 * 1920
        return utterance
    }

    public init(pauseMS: Int = Self.defaultPauseMS) {
        pauseFrames = (min(3200, max(400, pauseMS)) + 39) / 40
    }

    public mutating func feed(_ frame: Data) -> Event? {
        guard frame.count == 1920 else { return nil }
        let meanSquare: Double = frame.withUnsafeBytes { raw in
            var sum = 0.0
            for i in stride(from: 0, to: raw.count, by: 2) {
                let sample = Double(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i, as: Int16.self)))
                sum += sample * sample
            }
            return sum / (960 * 32768 * 32768)
        }
        let db = 10 * log10(max(1e-12, meanSquare))
        // A fan above the fixed threshold could hold the segment open forever.
        // Use the quietest part of a recent window, even while recording.
        background.append(db)
        if background.count > 45 { background.removeFirst() }
        let floor = background.count >= 35 ? min(-34, background.sorted()[4]) : -75
        // A quieter syllable can continue a sentence without being loud
        // enough to start one. Keep the hum floor for both thresholds.
        let idle = utterance.isEmpty && !overflow
        let voiced = db > (idle ? max(-48, noise + 8, floor + 6) : max(-53, noise + 5, floor + 3))
        if idle {
            if !voiced { noise = 0.95 * noise + 0.05 * max(-75, db) }
            preRoll.append(frame)
            if preRoll.count > 9 { preRoll.removeFirst() }
            consecutive = voiced ? consecutive + 1 : 0
            guard consecutive >= 2 else { return nil }
            for pcm in preRoll { utterance.append(pcm) }
            nextPreview = (preRoll.count + 19) * 1920
            preRoll.removeAll()
            voicedFrames = consecutive
            return .began
        }
        quietFrames = voiced ? 0 : quietFrames + 1
        if !overflow {
            if voiced { voicedFrames += 1 }
            utterance.append(frame)
            // Count internal pauses, but never reject an otherwise valid
            // command just because we waited longer for the speaker to resume.
            if voiced && utterance.count > Self.maxBytes {
                overflow = true
                utterance.removeAll()
                return .discarded
            }
        }
        guard quietFrames >= pauseFrames else { return nil }
        defer {
            utterance = Data()
            consecutive = 0
            voicedFrames = 0
            quietFrames = 0
            overflow = false
        }
        if overflow { return nil }
        guard voicedFrames >= 5 else { return .discarded }
        // Keep at most 800 ms of trailing silence in the transcription request.
        let end = utterance.count - max(0, quietFrames - 20) * 1920
        return .clip(utterance.prefix(min(end, Self.maxBytes)))
    }
}

public enum ContinuousCommand: Equatable {
    case ignore
    case wake
    case stopListening
    case stopAll
    case task(String)

    /// A same-utterance preview can corroborate a missing name, never supply
    /// the action. Require the entire remaining command to match, including
    /// digits and internal punctuation. Never promote silence or a partial.
    static func corroborated(_ final: String, preview: String, word: String) -> Self? {
        guard case .task(let heard) = parse(preview, requireWake: true, wakeWord: word),
              case .task(let command) = parse(final, requireWake: false, wakeWord: word) else { return nil }
        let edges = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,。.！!？?"))
        let body = command.trimmingCharacters(in: edges)
        guard body.count >= 2, heard.trimmingCharacters(in: edges) == body else { return nil }
        return .task(command)
    }

    public static let defaultWake = "小助手"
    private static let separators = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "，,。.！!？?、：:；;…「」“”‘’《》【】（）()[]—-\""))
    private static func compact(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { !separators.contains($0) })
    }

    private static func stopCommand(_ text: String) -> Self? {
        switch compact(text) {
        case "停止监听", "停止監聽", "停止录音", "停止錄音", "关闭监听", "關閉監聽", "stoplistening":
            return .stopListening
        case "全部停止", "停止", "停下", "取消", "stop", "stopall": return .stopAll
        default: return nil
        }
    }

    public static func wakeNames(_ text: String) -> [String] {
        text.components(separatedBy: CharacterSet(charactersIn: "、,，"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    public static func validWake(_ text: String) -> Bool {
        let names = wakeNames(text)
        return names.count <= 3 && names.allSatisfy { name in
            let key = compact(name)
            return (2...16).contains(key.count) && key.allSatisfy { $0.isLetter || $0.isNumber }
                && stopCommand(key) == nil && name.count <= 32
        }
    }

    /// Match only at the beginning, tolerating recognition punctuation between
    /// syllables. Preserve punctuation, spacing and case in the actual command.
    public static func parse(_ text: String, requireWake: Bool, wakeWord: String = defaultWake) -> Self {
        if let stop = stopCommand(text) { return stop }
        let original = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var rest = original[...]
        var woke = false
        if validWake(wakeWord) {
            // Only explicit aliases. Prefer a longer name when two overlap.
            let keys = wakeNames(wakeWord).map(compact).sorted { $0.count > $1.count }
            // A short direct greeting is allowed only before a configured name.
            // Never scan the middle of an ambient conversation for a wake word.
            var starts = [original[...]]
            for greeting in ["你好", "您好", "嘿", "嗨", "哈喽"] where original.hasPrefix(greeting) {
                starts.append(original.dropFirst(greeting.count))
            }
            for start in starts {
                names: for key in keys {
                    rest = start
                    for character in key {
                        while let first = rest.first, first.unicodeScalars.allSatisfy(separators.contains) { rest.removeFirst() }
                        guard let first = rest.first, first.lowercased() == String(character) else { continue names }
                        rest.removeFirst()
                    }
                    if key.last?.isASCII == true, let next = rest.first, next.isASCII, next.isLetter || next.isNumber {
                        continue
                    }
                    woke = true
                    break
                }
                if woke { break }
            }
        }
        if !woke && requireWake { return .ignore }
        if woke {
            while let first = rest.first, first.unicodeScalars.allSatisfy(separators.contains) { rest.removeFirst() }
            if rest.isEmpty { return .wake }
        }
        let command = woke ? String(rest) : original
        if let stop = stopCommand(command) { return stop }
        guard command.contains(where: { $0.isLetter || $0.isNumber }) else { return .ignore }
        return .task(command)
    }
}

/// A wake word spoken alone applies to one following utterance. Check its
/// start time, so the model taking time to finish cannot expire a valid turn.
public struct WakeWindow {
    public private(set) var until: TimeInterval?
    public init() {}

    public mutating func accept(_ text: String, requireWake: Bool, word: String,
                                began: TimeInterval, now: TimeInterval, preview: String = "") -> ContinuousCommand {
        let armed = until.map { began <= $0 } ?? false
        var result = ContinuousCommand.parse(text, requireWake: requireWake && !armed, wakeWord: word)
        if requireWake && !armed && result == .ignore && !preview.isEmpty,
           let matched = ContinuousCommand.corroborated(text, preview: preview, word: word) {
            result = matched
        }
        if result == .wake { until = now + 6 }
        else if result != .ignore || !armed { until = nil }
        return result
    }
}
