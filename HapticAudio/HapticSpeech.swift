import AVFoundation
import Foundation

enum HapticSpeech {
    static let beatInterval = 0.01
    static let secondBeat = 0.16

    static func heartbeat() -> HapticTrack {
        let first: [Float] = [0.42, 0.90, 1.0, 0.80, 0.61, 0.42, 0.27, 0.13]
        let second: [Float] = [0.30, 0.62, 0.68, 0.49, 0.29, 0.13]
        var frames = [HapticFrame](repeating: HapticFrame(), count: 32)
        let secondOffset = Int((secondBeat / beatInterval).rounded())
        for (offset, envelope, frequency) in [(0, first, Float(370)), (secondOffset, second, Float(445))] {
            for (index, amplitude) in envelope.enumerated() {
                frames[offset + index] = HapticFrame(
                    frequencies: SIMD4(frequency, 0, 0, 0), strengths: SIMD4(1, 0, 0, 0), level: amplitude
                )
            }
        }
        return track(frames, duration: Double(frames.count) * beatInterval)
    }

    static func render(_ samples: [Float]) throws -> HapticTrack {
        let hop = AnalysisPCM.hop
        let frameCount = (samples.count + hop - 1) / hop
        var window = [Float](repeating: 0, count: 704)
        var previousPitch: Float = 0
        let pitchTracker = VocalPitchTracker()
        let formants = FormantTracker()
        var features: [(rms: Float, high: Float, bright: Float, pitch: Float)] = []
        features.reserveCapacity(frameCount)

        for index in 0..<frameCount {
            if index.isMultiple(of: 64) { try Task.checkCancellation() }
            let start = index * hop
            let end = min(start + hop, samples.count)
            var energy: Float = 0
            var high: Float = 0
            var bright: Float = 0
            for position in start..<end {
                let value = samples[position]
                let previous = position > 0 ? samples[position - 1] : 0
                let earlier = position > 1 ? samples[position - 2] : 0
                let difference = value - previous
                let edge = difference - (previous - earlier)
                energy += value * value
                high += difference * difference
                bright += edge * edge
            }
            let rms = sqrt(energy / Float(hop))
            copyWindow(samples, starting: start + hop / 2 - window.count / 2, into: &window)
            let pitch = rms > 0.001 ? pitchTracker.estimate(window, prior: previousPitch) : 0
            previousPitch = pitch
            features.append((rms, sqrt(high / Float(hop)), sqrt(bright / Float(hop)), pitch))
        }

        let voicedLevels = features.filter { $0.pitch > 0 }.map(\.rms).sorted()
        let reference = voicedLevels.isEmpty ? Float(0.035) : max(0.012, voicedLevels[voicedLevels.count * 3 / 4])
        let floor = max(0.001, reference * 0.026)
        var previousFormants = SIMD2<Float>.zero
        var frames: [HapticFrame] = []
        frames.reserveCapacity(frameCount)

        for (index, feature) in features.enumerated() {
            if index.isMultiple(of: 64) { try Task.checkCancellation() }
            if feature.pitch > 0, feature.rms >= floor {
                let start = index * hop + hop / 2 - window.count / 2
                copyWindow(samples, starting: start, into: &window)
                let pair = formants.estimate(window, pitch: feature.pitch, previous: previousFormants)
                previousFormants = pair
                let level = min(0.88, 0.60 * pow(feature.rms / reference, 0.62))
                frames.append(HapticFrame(
                    frequencies: SIMD4(pair[0], pair[1], 0, 0), strengths: SIMD4(0.39, 0.61, 0, 0),
                    level: level, pulsePeriod: 1 / min(330, max(80, feature.pitch))
                ))
            } else if feature.rms >= floor * 0.70,
                      feature.high >= max(floor * 0.75, feature.rms * 0.30) {
                previousFormants = .zero
                // Encode high-frequency consonant energy in the audible trackpad range.
                // Small frequency changes keep successive pulses from producing a steady note.
                let brightness = min(1, feature.bright / max(0.001, feature.high * 1.9))
                let center = 1_950 + 1_250 * brightness
                let variation = Float((index % 5) - 2) * 85
                let level = min(0.57, 0.70 * pow(feature.high / reference, 0.54))
                frames.append(HapticFrame(
                    frequencies: SIMD4(center - 320, center + 280 + variation, 0, 0),
                    strengths: SIMD4(0.42, 0.58, 0, 0), level: level, pulsePeriod: 0.005
                ))
            } else {
                previousFormants = .zero
                frames.append(HapticFrame())
            }
        }
        return track(frames, duration: Double(samples.count) / Double(AnalysisPCM.rate))
    }

    private static func track(_ frames: [HapticFrame], duration: Double) -> HapticTrack {
        HapticTrack(name: "", format: "", duration: duration, frameInterval: beatInterval, frames: frames, waveform: [])
    }
}

@MainActor
final class HapticSpeechSynthesizer {
    private let synthesizer = AVSpeechSynthesizer()

    func render(_ text: String, rate: Float = 0.44) async throws -> HapticTrack {
        try Task.checkCancellation()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        utterance.rate = min(0.54, max(0.34, rate))
        let (audio, continuation) = AsyncThrowingStream<[Float], Error>.makeStream()
        let writer = SpeechPCMWriter(continuation: continuation)
        synthesizer.write(utterance) { @Sendable buffer in writer.receive(buffer) }
        let deadline = Task {
            try await Task.sleep(for: .seconds(8))
            continuation.finish(throwing: SpeechFailure.noAudio)
        }
        defer { deadline.cancel() }
        var samples: [Float] = []
        do {
            for try await chunk in audio { samples.append(contentsOf: chunk) }
        } catch {
            // A cancelled task may resume after the next utterance has started.
            try Task.checkCancellation()
            stop()
            throw error
        }
        try Task.checkCancellation()
        guard !samples.isEmpty else { throw SpeechFailure.noAudio }
        let pcm = samples
        let render = Task.detached(priority: .userInitiated) { try HapticSpeech.render(pcm) }
        return try await withTaskCancellationHandler {
            try await render.value
        } onCancel: {
            render.cancel()
        }
    }

    func stop() { synthesizer.stopSpeaking(at: .immediate) }

    enum SpeechFailure: LocalizedError {
        case noAudio
        var errorDescription: String? { "The Mac voice couldn’t render speech. Check that an English voice is installed in System Settings → Accessibility → Read & Speak." }
    }
}

private final class SpeechPCMWriter: @unchecked Sendable {
    private let continuation: AsyncThrowingStream<[Float], Error>.Continuation
    // AVSpeechSynthesizer delivers buffers in order on its synthesis queue.
    private var resampler: PCMResampler?

    init(continuation: AsyncThrowingStream<[Float], Error>.Continuation) {
        self.continuation = continuation
    }

    func receive(_ buffer: AVAudioBuffer) {
        guard let pcm = buffer as? AVAudioPCMBuffer else { return }
        guard pcm.frameLength > 0 else {
            do {
                if let resampler { continuation.yield(try resampler.finish()) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
            return
        }
        if resampler == nil { resampler = PCMResampler(source: pcm.format, rate: Double(AnalysisPCM.rate)) }
        guard let resampler else {
            continuation.finish(throwing: HapticSpeechSynthesizer.SpeechFailure.noAudio)
            return
        }
        do {
            continuation.yield(try resampler.convert(pcm))
        } catch {
            continuation.finish(throwing: error)
        }
    }
}
