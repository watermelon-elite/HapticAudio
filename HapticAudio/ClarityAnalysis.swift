import Accelerate
import Foundation

enum PlaybackMode: String, CaseIterable, Identifiable {
    case clarity = "Clarity"
    case vocals = "Vocal stem"
    case mix = "Original mix"

    var id: Self { self }
}

struct EnhancedAnalysis: Sendable {
    let clarity: HapticTrack
    let vocals: HapticTrack
    let source: VocalSource
    let usedFallback: Bool
    let vocalSamples: [Float]

    static func read(
        _ url: URL, mix: HapticTrack, stem: URL?, progress: (String, Double?) -> Void
    ) throws -> EnhancedAnalysis {
        let hasAccess = url.startAccessingSecurityScopedResource()
        defer { if hasAccess { url.stopAccessingSecurityScopedResource() } }

        progress("Reading song for separation", nil)
        let pcm = try AnalysisPCM(url, readStereo: stem == nil)
        var usedFallback = false
        let source: VocalSource
        var voice: [Float]
        if let stem {
            let hasAccess = stem.startAccessingSecurityScopedResource()
            defer { if hasAccess { stem.stopAccessingSecurityScopedResource() } }
            voice = try AnalysisPCM(stem, readStereo: false, expectedSampleCount: pcm.mid.count).mid
            source = .imported
        } else {
            var separated: [Float]?
            let scratch = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: scratch) }
            do {
                progress("Checking for HT Demucs", nil)
                separated = try DemucsSeparator.separate(url, in: scratch, expectedSampleCount: pcm.mid.count) {
                    progress("Separating vocals with HT Demucs", nil)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                separated = nil
                usedFallback = true
            }
            if let separated {
                voice = separated
                source = .demucs
            } else {
                voice = try RepetitionSeparator.separate(pcm) { fraction in
                    progress("Estimating vocals locally", fraction * 0.72)
                }
                source = .estimated
            }
        }
        let difference = pcm.mid.count - voice.count
        if difference > 0 { voice.append(contentsOf: repeatElement(0, count: difference)) }
        if difference < 0 { voice.removeLast(-difference) }

        let renderer = VoiceRenderer()
        let clarity = try renderer.render(voice, mixPCM: pcm.mid, mix: mix, estimated: source == .estimated) { fraction in
            progress("Rendering voice and melody", 0.72 + fraction * 0.28)
        }
        let vocals = try vocalReference(voice, mix: mix)
        return EnhancedAnalysis(clarity: clarity, vocals: vocals, source: source, usedFallback: usedFallback, vocalSamples: voice)
    }

    private static func vocalReference(_ voice: [Float], mix: HapticTrack) throws -> HapticTrack {
        let windowSize = 1_024
        let hop = AnalysisPCM.hop * 2
        let spectrum = try Spectrum(order: 10, rate: Double(AnalysisPCM.rate))
        var window = [Float](repeating: 0, count: windowSize)
        var frames: [HapticFrame] = []
        for start in stride(from: 0, to: voice.count, by: hop) {
            if start.isMultiple(of: hop * 128) { try Task.checkCancellation() }
            copyWindow(voice, starting: start + hop / 2 - windowSize / 2, into: &window)
            frames.append(spectrum.analyze(window))
        }
        return mix.withFrames(frames, interval: Double(hop) / Double(AnalysisPCM.rate))
    }
}

private extension HapticTrack {
    func withFrames(_ frames: [HapticFrame], interval: Double) -> HapticTrack {
        HapticTrack(name: name, format: format, duration: duration,
                    frameInterval: interval, frames: frames, waveform: waveform)
    }
}

func copyWindow(_ samples: [Float], starting: Int, into output: inout [Float]) {
    let lower = max(0, starting)
    let upper = min(samples.count, starting + output.count)
    output.withUnsafeMutableBufferPointer { buffer in
        let base = buffer.baseAddress!
        if upper - lower < buffer.count { base.update(repeating: 0, count: buffer.count) }
        if upper > lower {
            samples.withUnsafeBufferPointer {
                (base + lower - starting).update(from: $0.baseAddress! + lower, count: upper - lower)
            }
        }
    }
}

private struct VocalFrame {
    let activity: Float
    let highEnergy: Float
    let pitch: Float
    let residual: Float
}

private final class VoiceRenderer {
    private let hop = AnalysisPCM.hop
    private var voiceWindow = [Float](repeating: 0, count: 704)
    private var mixWindow = [Float](repeating: 0, count: AnalysisPCM.hop)
    private let pitchTracker = VocalPitchTracker()
    private let formants = FormantTracker()

    func render(
        _ voice: [Float], mixPCM: [Float], mix: HapticTrack, estimated: Bool, progress: (Double) -> Void
    ) throws -> HapticTrack {
        let count = (voice.count - 1) / hop + 1
        let interval = Double(hop) / Double(AnalysisPCM.rate)
        var features = [VocalFrame]()
        var previousPitch: Float = 0
        var loudness: [Float] = []
        features.reserveCapacity(count)
        for index in 0..<count {
            if index.isMultiple(of: 128) {
                try Task.checkCancellation()
                progress(0.60 * Double(index) / Double(count))
            }
            let start = index * hop
            copyWindow(voice, starting: start + hop / 2 - voiceWindow.count / 2, into: &voiceWindow)
            copyWindow(mixPCM, starting: start, into: &mixWindow)
            let center = (voiceWindow.count - hop) / 2
            var level: Float = 0
            var residual: Float = 0
            var high: Float = 0
            for i in 0..<hop {
                let v = voiceWindow[center + i]
                let delta = v - voiceWindow[center + i - 1]
                let backing = mixWindow[i] - v
                level += v * v
                residual += backing * backing
                high += delta * delta
            }
            let rms = sqrt(level / Float(hop))
            let pitch = rms > 0.0012 ? pitchTracker.estimate(voiceWindow, prior: previousPitch) : 0
            previousPitch = pitch
            if pitch > 0, index.isMultiple(of: 4) { loudness.append(rms) }
            features.append(VocalFrame(activity: rms, highEnergy: sqrt(high / Float(hop)),
                                       pitch: pitch, residual: sqrt(residual / Float(hop))))
        }

        loudness.sort()
        let referenceLevel = loudness.isEmpty ? 0.025 : max(0.008, loudness[loudness.count * 3 / 4])
        let floor = max(0.0014, referenceLevel * 0.072)
        let voiced = features.map { frame in
            frame.pitch > 0 && frame.activity > floor && frame.activity > frame.residual * (estimated ? 0.12 : 0.045)
        }
        var recentBeat = -10
        var beatBaseline: Float = 0
        var melody: Float = 0
        var previousFormants = SIMD2<Float>.zero
        var frames: [HapticFrame] = []
        frames.reserveCapacity(count)
        for (index, feature) in features.enumerated() {
            if index.isMultiple(of: 128) {
                try Task.checkCancellation()
                progress(0.60 + 0.40 * Double(index) / Double(count))
            }
            let time = Double(index) * interval
            let mixFrame = mix.frames[min(mix.frames.count - 1, Int(time / mix.frameInterval))]
            let strength = min(0.95, 0.68 * pow(feature.activity / referenceLevel, 0.63))
            let beat = index > 1 && index - recentBeat >= 9 &&
                       feature.residual > max(0.011, beatBaseline * 1.7)
            beatBaseline += (feature.residual - beatBaseline) * (feature.residual > beatBaseline ? 0.14 : 0.054)
            if beat { recentBeat = index }

            if voiced[index] {
                copyWindow(voice, starting: index * hop + hop / 2 - voiceWindow.count / 2, into: &voiceWindow)
                let pair = formants.estimate(voiceWindow, pitch: feature.pitch, previous: previousFormants)
                previousFormants = pair
                // Each pair is triggered on the singer's pitch period. At high
                // pitches, hold a direct pitch tone instead of requesting sub-3 ms bursts.
                if feature.pitch <= 325 {
                    frames.append(HapticFrame(
                        frequencies: SIMD4(pair[0], pair[1], 0, 0),
                        strengths: SIMD4(0.41, 0.59, 0, 0), level: strength,
                        pulsePeriod: 1 / max(82, feature.pitch)
                    ))
                } else {
                    frames.append(HapticFrame(
                        frequencies: SIMD4(pair[0], pair[1], feature.pitch, 0),
                        strengths: SIMD4(0.32, 0.48, 0.20, 0), level: strength
                    ))
                }
            } else {
                previousFormants = .zero
                let nearVoice = voiced[max(0, index - 8)...min(count - 1, index + 6)].contains(true)
                if nearVoice, feature.highEnergy > max(floor * 0.90, feature.activity * 0.50) {
                    // Change the pair between frames to convey unvoiced edges without a steady whistle.
                    let upper = Float(3_200 + (index % 4) * 185)
                    frames.append(HapticFrame(
                        frequencies: SIMD4(2_440, upper, 0, 0), strengths: SIMD4(0.35, 0.65, 0, 0),
                        level: min(0.51, max(strength, 0.24) * 0.78), pulsePeriod: 0.0045
                    ))
                } else {
                    let beatLevel: Float = beat ? 0.16 : (index - recentBeat == 1 ? 0.07 : 0)
                    frames.append(instrumental(mixFrame, prior: &melody, beat: beatLevel, underVoice: nearVoice))
                }
            }
        }
        return mix.withFrames(frames, interval: interval)
    }

    private func instrumental(
        _ mix: HapticFrame, prior: inout Float, beat: Float, underVoice: Bool
    ) -> HapticFrame {
        var lead: Float = 0
        var strongest: Float = 0
        for slot in 0..<4 {
            let hz = mix.frequencies[slot]
            guard hz >= 165, hz <= 1_850 else { continue }
            let continuity: Float = prior > 0 ? exp(-9 * abs(log2(hz / prior))) : 0
            let midrange: Float = hz >= 260 ? 1 : 0.67
            let score = mix.strengths[slot] * (midrange + 0.58 * continuity)
            if score > strongest {
                lead = hz
                strongest = score
            }
        }
        if prior > 0, lead > 0, abs(log2(lead / prior)) < 0.055 {
            lead = 0.20 * prior + 0.80 * lead
        }
        prior = lead
        let leadLevel: Float = lead > 0 ? mix.level * (underVoice ? 0.22 : 0.77) : 0
        let level = min(0.91, leadLevel + beat)
        guard level > 0 else { return HapticFrame() }
        return HapticFrame(
            frequencies: SIMD4(lead, 910, 0, 0),
            strengths: SIMD4(leadLevel / (leadLevel + beat), beat / (leadLevel + beat), 0, 0),
            level: level
        )
    }
}

final class VocalPitchTracker {
    private var pitchWindow = [Float](repeating: 0, count: 352)
    private var prefixEnergy = [Float](repeating: 0, count: 353)
    private var autocorrelation = [Float](repeating: 0, count: 113)

    func estimate(_ voiceWindow: [Float], prior: Float) -> Float {
        let rate: Float = 8_000
        let minLag = 14
        let maxLag = 111
        let span = 232
        let offset = 60
        for i in pitchWindow.indices {
            let j = i * 2
            pitchWindow[i] = 0.5 * (voiceWindow[j] + voiceWindow[j + 1])
            prefixEnergy[i + 1] = prefixEnergy[i] + pitchWindow[i] * pitchWindow[i]
        }
        let startEnergy = prefixEnergy[offset + span] - prefixEnergy[offset]
        guard startEnergy > 0.000_02 else { return 0 }
        var maximum: Float = 0
        pitchWindow.withUnsafeBufferPointer { window in
            let start = window.baseAddress! + offset
            for lag in (minLag - 1)...(maxLag + 1) {
                let beginning = offset - lag / 2
                let shift = beginning + lag
                // Center both windows around the same time for each pitch lag.
                let a = prefixEnergy[beginning + span] - prefixEnergy[beginning]
                let b = prefixEnergy[shift + span] - prefixEnergy[shift]
                var dot: Float = 0
                vDSP_dotpr(start - lag / 2, 1, window.baseAddress! + shift, 1, &dot, vDSP_Length(span))
                let score = dot / sqrt(max(1e-10, a * b))
                autocorrelation[lag] = score
                if lag >= minLag, lag <= maxLag { maximum = max(maximum, score) }
            }
        }
        guard maximum > 0.68 else { return 0 }
        var bestLag = 0
        var bestScore: Float = 0
        for lag in minLag...maxLag {
            let score = autocorrelation[lag]
            guard score >= max(0.65, maximum * 0.89), score > autocorrelation[lag - 1],
                  score >= autocorrelation[lag + 1] else { continue }
            let current = rate / Float(lag)
            let continuity = prior > 0 ? 0.13 * exp(-9 * abs(log2(current / prior))) : 0
            let ranking = score + continuity - 0.0028 * Float(lag)
            if ranking > bestScore {
                bestScore = ranking
                bestLag = lag
            }
        }
        guard bestLag > 0 else { return 0 }
        let left = autocorrelation[bestLag - 1]
        let middle = autocorrelation[bestLag]
        let right = autocorrelation[bestLag + 1]
        let adjustment = 0.5 * (left - right) / min(-1e-6, left - 2 * middle + right)
        return rate / (Float(bestLag) + min(0.5, max(-0.5, adjustment)))
    }
}

final class FormantTracker {
    private static let order = 12
    private static let sampleCount = 192
    private static let frequencies = (0..<85).map { Float(220 + $0 * 40) }
    private let sine: [[Float]]
    private let cosine: [[Float]]
    private var window = [Float](repeating: 0, count: sampleCount)
    private var analysis = [Float](repeating: 0, count: sampleCount)
    private var response = [Float](repeating: 0, count: frequencies.count)

    init() {
        sine = Self.frequencies.map { hz in (1...Self.order).map { sin(2 * .pi * hz * Float($0) / 8_000) } }
        cosine = Self.frequencies.map { hz in (1...Self.order).map { cos(2 * .pi * hz * Float($0) / 8_000) } }
        vDSP_hann_window(&window, vDSP_Length(Self.sampleCount), Int32(vDSP_HANN_DENORM))
    }

    func estimate(_ voiceWindow: [Float], pitch: Float, previous: SIMD2<Float>) -> SIMD2<Float> {
        let start = (voiceWindow.count - Self.sampleCount * 2) / 2
        var prior: Float = 0
        for i in 0..<Self.sampleCount {
            let j = start + 2 * i
            let sample = 0.25 * voiceWindow[j - 1] + 0.50 * voiceWindow[j] + 0.25 * voiceWindow[j + 1]
            analysis[i] = (sample - 0.93 * prior) * window[i]
            prior = sample
        }
        var correlations = [Float](repeating: 0, count: Self.order + 1)
        analysis.withUnsafeBufferPointer {
            let base = $0.baseAddress!
            for lag in 0...Self.order {
                vDSP_dotpr(base, 1, base + lag, 1, &correlations[lag], vDSP_Length(Self.sampleCount - lag))
            }
        }
        var coefficients = [Float](repeating: 0, count: Self.order + 1)
        var scratch = coefficients
        coefficients[0] = 1
        var error = max(1e-9, correlations[0] * 1.002)
        for i in 1...Self.order {
            var cross = correlations[i]
            for j in 1..<i { cross += coefficients[j] * correlations[i - j] }
            let reflection = min(0.985, max(-0.985, -cross / error))
            for j in 1..<i { scratch[j] = coefficients[j] + reflection * coefficients[i - j] }
            for j in 1..<i { coefficients[j] = scratch[j] }
            coefficients[i] = reflection
            error = max(1e-10, error * (1 - reflection * reflection))
        }
        for bin in Self.frequencies.indices {
            var real: Float = 1
            var imaginary: Float = 0
            for i in 0..<Self.order {
                real += coefficients[i + 1] * cosine[bin][i]
                imaginary += coefficients[i + 1] * sine[bin][i]
            }
            response[bin] = 1 / max(1e-7, real * real + imaginary * imaginary)
        }

        let f1 = peak(in: max(230, pitch * 0.8)...1_160, previous: previous[0], fallback: 520)
        let f2 = peak(in: max(840, f1 + 310)...3_260, previous: previous[1], fallback: max(1_340, f1 + 520))
        return SIMD2(f1, f2)
    }

    private func peak(in range: ClosedRange<Float>, previous: Float, fallback: Float) -> Float {
        var pick: Float = 0
        var strongest: Float = 0
        for i in 1..<(response.count - 1) {
            let hz = Self.frequencies[i]
            guard range.contains(hz), response[i] > response[i - 1], response[i] >= response[i + 1] else { continue }
            let continuity: Float = previous > 0 ? exp(-5 * abs(log2(hz / previous))) : 0
            let strength = response[i] * (1 + 0.5 * continuity)
            if strength > strongest {
                pick = hz
                strongest = strength
            }
        }
        if pick == 0 { return range.clamped(previous > 0 ? previous : fallback) }
        if previous > 0, abs(pick - previous) < 450 { return range.clamped(0.30 * previous + 0.70 * pick) }
        return pick
    }
}

private extension ClosedRange where Bound == Float {
    func clamped(_ value: Float) -> Float { Swift.min(upperBound, Swift.max(lowerBound, value)) }
}
