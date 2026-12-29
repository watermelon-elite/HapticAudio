import Foundation

/// Short tactile patterns at the same 10 ms resolution as speech.
enum HapticEffect: String, CaseIterable, Sendable {
    case heartbeat = "Heartbeat"
    case ripple = "Ripple"
    case rain = "Rain"
    case purr = "Purr"

    var track: HapticTrack {
        var frames = [HapticFrame](repeating: HapticFrame(), count: 140)
        func pulse(_ start: Int, count: Int, frequency: Float, strength: Float) {
            for offset in 0..<count where start + offset < frames.count {
                let t = Float(offset) / Float(count)
                let level = strength * (1 - t) * (1 - t)
                frames[start + offset] = HapticFrame(
                    frequencies: SIMD4(frequency, 0, 0, 0), strengths: SIMD4(1, 0, 0, 0), level: level
                )
            }
        }

        switch self {
        case .heartbeat:
            return HapticSpeech.heartbeat()
        case .ripple:
            for index in 0..<5 {
                pulse(index * 28, count: 23, frequency: 580, strength: 0.9 * pow(0.72, Float(index)))
            }
        case .rain:
            for (index, start) in [0, 15, 20, 37, 48, 53, 57, 69, 78, 98, 105, 111, 126, 136].enumerated() {
                pulse(start, count: 4, frequency: Float(1100 + (index * 719) % 1500),
                      strength: 0.35 + 0.08 * Float(index % 5))
            }
        case .purr:
            for index in stride(from: 0, to: frames.count, by: 5) {
                let envelope = sin(.pi * Float(index) / Float(frames.count))
                pulse(index, count: 5, frequency: 320, strength: 0.68 * envelope)
            }
        }
        let interval = HapticSpeech.beatInterval
        return HapticTrack(name: rawValue, format: "", duration: Double(frames.count) * interval,
                           frameInterval: interval, frames: frames, waveform: [])
    }
}
