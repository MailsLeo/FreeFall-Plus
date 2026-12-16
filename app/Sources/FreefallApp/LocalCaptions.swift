import AVFoundation
import Foundation
import Speech

/// On-device hypothesis. It can corroborate the wake prefix for a matching
/// final transcript, but never supplies a command or downloads assets.
struct CaptionSlice {
    let text: AttributedString
    let end: Double
    func since(_ start: Double) -> String {
        guard #available(macOS 26.0, *), end > start else { return "" }
        let interval = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 24000),
                                   end: CMTime(seconds: end, preferredTimescale: 24000))
        guard let range = text.rangeOfAudioTimeRangeAttributes(intersecting: interval) else { return "" }
        return String(text[range].characters).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

final class LocalCaptions {
    private let input: AsyncStream<Data>.Continuation
    private let reader: Task<Void, Never>
    private let breaks: AsyncStream<Bool>.Continuation

    init(language: String, update: @escaping (CaptionSlice) -> Void, unavailable: @escaping () -> Void) {
        let (frames, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(150))
        let (endpoints, signals) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        breaks = signals
        input = continuation
        reader = Task.detached(priority: .userInitiated) {
            guard #available(macOS 26.0, *), SpeechTranscriber.isAvailable else { unavailable(); return }
            guard let locale = await installedSpeechLocale(language) else { unavailable(); return }
            let module = SpeechTranscriber(locale: locale, preset: .timeIndexedProgressiveTranscription)
            let analyzer = SpeechAnalyzer(modules: [module])
            guard let output = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]),
                  let converter = CaptionConverter(output) else { unavailable(); return }
            do {
                try Task.checkCancellation()
                try await analyzer.start(inputSequence: frames.compactMap { converter.convert($0) })
                let splitter = Task {
                    for await _ in endpoints { try? await analyzer.finalize(through: nil) }
                }
                defer { splitter.cancel() }
                for try await result in module.results {
                    try Task.checkCancellation()
                    update(CaptionSlice(text: result.text, end: result.range.end.seconds))
                }
            } catch {
                if !Task.isCancelled { unavailable() }
            }
            await analyzer.cancelAndFinishNow()
        }
    }

    func feed(_ frame: Data) { input.yield(frame) }
    func endPhrase() { breaks.yield(true) }
    deinit { input.finish(); breaks.finish(); reader.cancel() }
}

@available(macOS 26.0, *)
private func installedSpeechLocale(_ language: String) async -> Locale? {
    let requested = language.isEmpty ? Locale.current : Locale(identifier: language == "zh" ? "zh_CN" : language)
    guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested),
          await SpeechTranscriber.installedLocales.contains(locale) else { return nil }
    return locale
}

/// Each bounded utterance gets its own analyzer. Never authorize an upload
/// with a volatile caption, dropped frames or text left over from another clip.
final class LocalWakePhrase {
    static var supported: Bool {
        if #available(macOS 26.0, *) { return true }
        return false
    }

    static func available(language: String) async -> Bool {
        guard #available(macOS 26.0, *), SpeechTranscriber.isAvailable else { return false }
        return await installedSpeechLocale(language) != nil
    }

    private enum RecognitionError: Error { case invalidFrame }
    private let input: AsyncStream<Data>.Continuation
    let result: Task<String?, Never>

    init(language: String, update: @escaping (String) -> Void) {
        let (frames, continuation) = AsyncStream<Data>.makeStream()
        input = continuation
        result = Task.detached(priority: .userInitiated) {
            guard #available(macOS 26.0, *), SpeechTranscriber.isAvailable,
                  let locale = await installedSpeechLocale(language) else { return nil }
            let module = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
            let analyzer = SpeechAnalyzer(modules: [module])
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]),
                  let converter = CaptionConverter(format) else { return nil }
            do {
                try Task.checkCancellation()
                let audio = frames.map { frame in
                    guard let buffer = converter.convert(frame) else { throw RecognitionError.invalidFrame }
                    return buffer
                }
                try await analyzer.start(inputSequence: audio)
                async let finish: Void = analyzer.finalizeAndFinishThroughEndOfInput()
                var final = ""
                for try await part in module.results {
                    try Task.checkCancellation()
                    let words = String(part.text.characters)
                    update(final + words)
                    if part.isFinal { final += words }
                }
                try await finish
                return final
            } catch {
                await analyzer.cancelAndFinishNow()
                return nil
            }
        }
    }

    func feed(_ frame: Data) { input.yield(frame) }
    func finish() { input.finish() }
    deinit { input.finish(); result.cancel() }
}

/// Only used by the analyzer's serial input iterator.
@available(macOS 26.0, *)
private final class CaptionConverter: @unchecked Sendable {
    private let source = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000, channels: 1, interleaved: true)!
    private let converter: AVAudioConverter
    init?(_ output: AVAudioFormat) {
        guard let converter = AVAudioConverter(from: source, to: output) else { return nil }
        self.converter = converter
    }

    func convert(_ data: Data) -> AnalyzerInput? {
        guard data.count == 1920, let raw = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 960),
              let samples = raw.int16ChannelData?[0] else { return nil }
        raw.frameLength = 960
        data.copyBytes(to: UnsafeMutableRawBufferPointer(start: samples, count: data.count))
        let target = converter.outputFormat
        guard let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(target.sampleRate / 25) + 32) else { return nil }
        var fed = false
        var error: NSError?
        converter.convert(to: converted, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return raw
        }
        guard error == nil, converted.frameLength > 0 else { return nil }
        return AnalyzerInput(buffer: converted)
    }
}
