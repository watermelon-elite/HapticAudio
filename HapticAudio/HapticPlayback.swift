import Foundation

enum PlaybackEvent: Sendable {
    case playing(Double)
    case finished
    case failed(String)
}

enum ToneBand: Int, CaseIterable, Identifiable {
    case low, middle, high

    var id: Self { self }
    var frequency: Float {
        switch self {
        case .low: 440
        case .middle: 1_050
        case .high: 2_900
        }
    }
}

struct ToneProfile: Sendable {
    var decibels = SIMD3<Float>.zero

    func gain(at frequency: Float) -> Float {
        guard frequency > 0, decibels != .zero else { return 1 }
        let low = ToneBand.low.frequency
        let middle = ToneBand.middle.frequency
        let high = ToneBand.high.frequency
        let index = frequency < middle ? 0 : 1
        let lower = index == 0 ? low : middle
        let upper = index == 0 ? middle : high
        let fraction = max(0, min(1, log(frequency / lower) / log(upper / lower)))
        let db = decibels[index] + fraction * (decibels[index + 1] - decibels[index])
        return pow(10, db / 20)
    }
}

struct PlaybackRange: Sendable {
    let lower: Double
    let upper: Double

    func position(_ unwrapped: Double) -> Double {
        guard unwrapped >= upper else { return unwrapped }
        return lower + (unwrapped - lower).truncatingRemainder(dividingBy: upper - lower)
    }
}

final class HapticPlayback: @unchecked Sendable {
    // All motor I/O and session changes are serialized on this queue.
    private let queue = DispatchQueue(label: "HapticAudio.playback", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var motor: TrackpadMotor?
    private var intensity: Float = 0.8

    func play(
        _ track: HapticTrack,
        from position: Double,
        output: TrackpadOutput,
        intensity: Float,
        profile: ToneProfile,
        loop: PlaybackRange?,
        report: @escaping @Sendable (PlaybackEvent) -> Void
    ) {
        queue.async { [self] in
            stopSession()
            do {
                let motor = try TrackpadMotor(output: output)
                self.motor = motor
                self.intensity = intensity
                schedule(track, from: position, motor: motor, profile: profile, loop: loop, report: report)
            } catch {
                report(.failed(error.localizedDescription))
            }
        }
    }

    func preview(_ band: ToneBand, output: TrackpadOutput, intensity: Float, profile: ToneProfile,
                 report: @escaping @Sendable (PlaybackEvent) -> Void) {
        let frame = HapticFrame(frequencies: SIMD4(band.frequency, 0, 0, 0), strengths: SIMD4(1, 0, 0, 0), level: 0.65)
        let track = HapticTrack(name: "", format: "", duration: 0.36, frameInterval: 0.36, frames: [frame], waveform: [])
        play(track, from: 0, output: output, intensity: min(intensity, 0.65), profile: profile, loop: nil, report: report)
    }

    func stop() {
        queue.async { [self] in stopSession() }
    }

    func setIntensity(_ value: Float) {
        queue.async { [self] in intensity = value }
    }

    private func stopSession() {
        timer?.cancel()
        timer = nil
        motor = nil
    }

    private func schedule(
        _ track: HapticTrack,
        from initialPosition: Double,
        motor: TrackpadMotor,
        profile: ToneProfile,
        loop: PlaybackRange?,
        report: @escaping @Sendable (PlaybackEvent) -> Void
    ) {
        let interval = track.frameInterval
        let start = DispatchTime.now()
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        var next: Double = 0
        var lastReport = -1.0
        var failures = 0

        timer.setEventHandler { [weak self, weak motor] in
            guard let self, let motor else { return }
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000_000
            let unwrapped = initialPosition + elapsed
            guard loop != nil || unwrapped < track.duration else {
                stopSession()
                report(.finished)
                return
            }

            // Slip one pulse if late rather than running a burst of expired commands.
            if elapsed > next + 0.003 { next = elapsed }
            let scheduled = initialPosition + next
            let position = loop?.position(scheduled) ?? scheduled
            let index = min(Int((position + 0.000_000_1) / interval), track.frames.count - 1)
            let frame = track.frames[index]
            let boundary = min(track.duration, loop?.upper ?? track.duration)
            let requested = frame.pulsePeriod > 0 ? Double(frame.pulsePeriod) : Double(index + 1) * interval - position
            let step = min(boundary - position, max(0.001, requested))
            let skip = max(0, elapsed - next)
            let duration = step - skip
            if frame.level > 0, intensity > 0, duration >= min(step, 0.001) {
                if motor.play(frame, duration: duration, intensity: intensity, profile: profile) {
                    failures = 0
                } else {
                    failures += 1
                    if failures == 8 || interval > 0.1 {
                        stopSession()
                        report(.failed(TrackpadError.actuationFailed.localizedDescription))
                        return
                    }
                }
            }
            if elapsed - lastReport >= 0.055 {
                lastReport = elapsed
                report(.playing(loop?.position(unwrapped) ?? unwrapped))
            }

            next += max(0.000_01, step)
            let deadline = start + .nanoseconds(Int((next * 1_000_000_000).rounded()))
            self.timer?.schedule(deadline: deadline, leeway: .microseconds(200))
        }
        self.timer = timer
        timer.schedule(deadline: start, leeway: .microseconds(200))
        timer.activate()
    }
}
