import AVFoundation
import Foundation
import Speech

enum LyricTranscriber {
    static func transcribe(
        _ song: URL, duration: Double, vocals: [Float]?, locale: Locale, allowSetup: Bool,
        report: @Sendable (String) -> Void
    ) async throws -> LyricsTimeline {
        if let vocals {
            report("Transcribing vocals…")
            let lines = try await recognize(vocals, locale: locale, allowSetup: allowSetup, report: report)
            if let timeline = try? LyricsTimeline(lines, duration: duration, source: .vocals) { return timeline }
        }

        try Task.checkCancellation()
        report("Transcribing original mix…")
        let access = song.startAccessingSecurityScopedResource()
        defer { if access { song.stopAccessingSecurityScopedResource() } }
        let mix = try AnalysisPCM(song, readStereo: false).mid
        let lines = try await recognize(mix, locale: locale, allowSetup: allowSetup, report: report)
        return try LyricsTimeline(lines, duration: duration, source: .mix)
    }

    private static func recognize(
        _ samples: [Float], locale: Locale, allowSetup: Bool, report: @Sendable (String) -> Void
    ) async throws -> [LyricLine] {
        if #available(macOS 26.0, *) {
            if SpeechTranscriber.isAvailable,
               let language = await SpeechTranscriber.supportedLocale(equivalentTo: locale) {
                let transcriber = SpeechTranscriber(
                    locale: language, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange]
                )
                return try await analyze(samples, with: transcriber, allowSetup: allowSetup, report: report) { $0.text }
            }
            if let language = await DictationTranscriber.supportedLocale(equivalentTo: locale) {
                let transcriber = DictationTranscriber(locale: language, preset: .timeIndexedLongDictation)
                return try await analyze(samples, with: transcriber, allowSetup: allowSetup, report: report) { $0.text }
            }
        }
        return try await LegacyLyricRecognition.transcribe(samples, locale: locale, allowSetup: allowSetup)
    }

    @available(macOS 26.0, *)
    private static func analyze<Module: SpeechModule>(
        _ samples: [Float], with module: Module, allowSetup: Bool,
        report: @Sendable (String) -> Void, text: @escaping @Sendable (Module.Result) -> AttributedString
    ) async throws -> [LyricLine] {
        let status = await AssetInventory.status(forModules: [module])
        guard status != .unsupported else { throw LyricsError.unsupportedLanguage }
        if status != .installed {
            guard allowSetup else { throw LyricsError.modelNeeded }
            report("Downloading the local language model…")
            if let installation = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
                try await installation.downloadAndInstall()
            }
            report("Transcribing audio…")
        }

        try Task.checkCancellation()
        let natural = AVAudioFormat(standardFormatWithSampleRate: Double(AnalysisPCM.rate), channels: 1)
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module], considering: natural),
              format.channelCount == 1,
              format.commonFormat == .pcmFormatFloat32 || format.commonFormat == .pcmFormatInt16 else {
            throw LyricsError.unavailable
        }

        let input = SpeechInput(samples, format: format)
        let sequence = AsyncThrowingStream<AnalyzerInput, any Error>(unfolding: { try await input.next() })
        let analyzer = SpeechAnalyzer(modules: [module])

        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: [LyricLine].self) { group in
                group.addTask {
                    var lines: [LyricLine] = []
                    for try await result in module.results where result.isFinal {
                        let timed = timedText(text(result), range: result.range)
                        lines.append(contentsOf: TimedLyricText.lines(from: timed))
                    }
                    return lines
                }
                group.addTask {
                    do {
                        _ = try await analyzer.analyzeSequence(sequence)
                        try await analyzer.finalizeAndFinishThroughEndOfInput()
                        return []
                    } catch {
                        await analyzer.cancelAndFinishNow()
                        throw error
                    }
                }
                var lines: [LyricLine] = []
                do {
                    for try await result in group { lines.append(contentsOf: result) }
                } catch {
                    await analyzer.cancelAndFinishNow()
                    throw error
                }
                return lines
            }
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    @available(macOS 26.0, *)
    private static func timedText(_ text: AttributedString, range: CMTimeRange) -> [TimedLyricText] {
        var fragments: [TimedLyricText] = []
        var leading = ""
        for run in text.runs {
            let part = String(text[run.range].characters)
            if let timing = run.audioTimeRange, !part.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                fragments.append(TimedLyricText(text: leading + part, start: timing.start.seconds, end: timing.end.seconds))
                leading = ""
            } else if let last = fragments.popLast() {
                fragments.append(TimedLyricText(text: last.text + part, start: last.start, end: last.end))
            } else {
                leading += part
            }
        }
        if fragments.isEmpty {
            return [TimedLyricText(text: String(text.characters), start: range.start.seconds, end: range.end.seconds)]
        }
        return fragments
    }
}

// Pulls file samples at the analyzer's pace, keeping memory bounded and preserving
// the original recording's timebase even when the model chooses another sample rate.
@available(macOS 26.0, *)
private actor SpeechInput {
    private let samples: [Float]
    private let format: AVAudioFormat
    private let ratio: Double
    private let length: Int
    private var index = 0

    init(_ samples: [Float], format: AVAudioFormat) {
        self.samples = samples
        self.format = format
        ratio = Double(AnalysisPCM.rate) / format.sampleRate
        length = Int(ceil(Double(samples.count) / ratio))
    }

    func next() throws -> AnalyzerInput? {
        try Task.checkCancellation()
        guard index < length else { return nil }
        let count = min(4_096, length - index)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else {
            throw LyricsError.unavailable
        }
        buffer.frameLength = AVAudioFrameCount(count)

        if let output = buffer.floatChannelData?[0] {
            for offset in 0..<count { output[offset] = sample(at: index + offset) }
        } else if let output = buffer.int16ChannelData?[0] {
            for offset in 0..<count {
                output[offset] = Int16(min(1, max(-1, sample(at: index + offset))) * 32_767)
            }
        } else {
            throw LyricsError.unavailable
        }
        index += count
        return AnalyzerInput(buffer: buffer)
    }

    private func sample(at position: Int) -> Float {
        let exact = Double(position) * ratio
        let a = min(samples.count - 1, Int(exact))
        let b = min(samples.count - 1, a + 1)
        return samples[a] + Float(exact - Double(a)) * (samples[b] - samples[a])
    }
}

@MainActor
private final class LegacyLyricRecognition {
    private let recognizer: SFSpeechRecognizer
    private var task: SFSpeechRecognitionTask?
    private var continuation: CheckedContinuation<[TimedLyricText], any Error>?

    private init(_ recognizer: SFSpeechRecognizer) {
        self.recognizer = recognizer
    }

    static func transcribe(_ samples: [Float], locale: Locale, allowSetup: Bool) async throws -> [LyricLine] {
        guard let recognizer = SFSpeechRecognizer(locale: locale) else { throw LyricsError.unsupportedLanguage }
        guard recognizer.supportsOnDeviceRecognition else { throw LyricsError.unavailable }
        var status = SFSpeechRecognizer.authorizationStatus()
        if status == .notDetermined {
            guard allowSetup else { throw LyricsError.requiresAction }
            status = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { @Sendable in continuation.resume(returning: $0) }
            }
        }
        guard status == .authorized else { throw LyricsError.denied }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(AnalysisPCM.rate), channels: 1) else {
            throw LyricsError.unavailable
        }

        let rate = AnalysisPCM.rate
        let window = rate * 42
        let overlap = rate
        var fragments: [TimedLyricText] = []
        for start in stride(from: 0, to: samples.count, by: window) {
            try Task.checkCancellation()
            // Late callbacks must only see their own window's continuation.
            let session = LegacyLyricRecognition(recognizer)
            let first = max(0, start - overlap)
            let last = min(samples.count, start + window + overlap)
            let offset = Double(first) / Double(rate)
            let words = try await session.recognize(samples[first..<last], format: format, offset: offset)
            let lower = Double(start) / Double(rate)
            let upper = Double(min(samples.count, start + window)) / Double(rate)
            fragments.append(contentsOf: words.filter {
                let midpoint = ($0.start + $0.end) / 2
                return lower <= midpoint && midpoint < upper
            })
        }
        return TimedLyricText.lines(from: fragments)
    }

    private func recognize(_ samples: ArraySlice<Float>, format: AVAudioFormat, offset: Double) async throws -> [TimedLyricText] {
        let count = AVAudioFrameCount(samples.count)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
              let output = buffer.floatChannelData?[0] else { throw LyricsError.unavailable }
        buffer.frameLength = count
        samples.withUnsafeBufferPointer { output.update(from: $0.baseAddress!, count: samples.count) }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.taskHint = .dictation

        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                task = recognizer.recognitionTask(with: request) { @Sendable [weak self] result, error in
                    let outcome: Result<[TimedLyricText], any Error>
                    if let result, result.isFinal {
                        let words = result.bestTranscription.segments.map {
                            TimedLyricText(text: " " + $0.substring, start: offset + $0.timestamp,
                                           end: offset + $0.timestamp + max(0.08, $0.duration))
                        }
                        outcome = .success(words)
                    } else if let error {
                        // An instrumental window is valid even when the recognizer
                        // finds no speech. Preserve errors from the engine itself.
                        let speechError = error as NSError
                        if speechError.domain == "kAFAssistantErrorDomain", speechError.code == 1110 {
                            outcome = .success([])
                        } else {
                            outcome = .failure(error)
                        }
                    } else {
                        return
                    }
                    Task { @MainActor in self?.finish(outcome) }
                }
                request.append(buffer)
                request.endAudio()
            }
        } onCancel: {
            Task { @MainActor in self.finish(.failure(CancellationError())) }
        }
    }

    private func finish(_ result: Result<[TimedLyricText], any Error>) {
        guard let continuation else { return }
        self.continuation = nil
        task?.cancel()
        task = nil
        continuation.resume(with: result)
    }
}
