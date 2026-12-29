import AVFoundation
import os

struct MicrophoneChunk: Sendable {
    let samples: [Float]
    let rate: Int32
}

@MainActor
final class MicrophoneCapture {
    enum Failure: LocalizedError {
        case permission, unavailable, interrupted

        var errorDescription: String? {
            switch self {
            case .permission: "Allow Haptic Audio in System Settings → Privacy & Security → Microphone to use Talk."
            case .unavailable: "No usable microphone input. Check Sound settings and try again."
            case .interrupted: "Microphone input fell behind or changed. Try this turn again."
            }
        }
    }

    private let engine = AVAudioEngine()
    private var feed: AsyncThrowingStream<MicrophoneChunk, Error>.Continuation?
    private var configurationObserver: NSObjectProtocol?

    static func requestAccess() async throws {
        guard await AVCaptureDevice.requestAccess(for: .audio) else { throw Failure.permission }
    }

    func start() throws -> AsyncThrowingStream<MicrophoneChunk, Error> {
        stop()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0,
              format.commonFormat == .pcmFormatFloat32 else { throw Failure.unavailable }
        let rate = Int32(format.sampleRate.rounded())
        let (audio, continuation) = AsyncThrowingStream<MicrophoneChunk, Error>.makeStream(bufferingPolicy: .bufferingOldest(90))
        feed = continuation
        input.installTap(onBus: 0, bufferSize: 1_024, format: format,
                         block: Self.makeTap(rate: rate, continuation: continuation))

        do {
            engine.prepare()
            try engine.start()
            configurationObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
            ) { _ in
                continuation.finish(throwing: Failure.interrupted)
            }
        } catch {
            stop()
            throw error
        }
        return audio
    }

    nonisolated static func makeTap(
        rate: Int32, continuation: AsyncThrowingStream<MicrophoneChunk, Error>.Continuation
    ) -> @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void {
        // AVAudioEngine calls the tap off the main actor.
        { buffer, _ in
            guard buffer.frameLength > 0, let channel = buffer.floatChannelData?[0] else { return }
            let count = Int(buffer.frameLength)
            let stride = buffer.stride
            // Moonshine resamples the captured mono PCM internally.
            let samples = stride == 1
                ? Array(UnsafeBufferPointer(start: channel, count: count))
                : (0..<count).map { channel[$0 * stride] }
            if case .dropped = continuation.yield(MicrophoneChunk(samples: samples, rate: rate)) {
                continuation.finish(throwing: Failure.interrupted)
            }
        }
    }

    func stop() {
        guard let feed else { return }
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        engine.reset()
        feed.finish()
        self.feed = nil
    }
}

final class PCMResampler: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let target: AVAudioFormat

    init?(source: AVAudioFormat, rate: Double) {
        guard let target = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let converter = AVAudioConverter(from: source, to: target) else { return nil }
        self.converter = converter
        self.target = target
        converter.primeMethod = .none
        // Select one input channel so a silent second channel cannot dilute the voice.
        if source.channelCount > 1 { converter.channelMap = [0] }
    }

    // Each converter is confined to a single audio producer.
    func convert(_ input: AVAudioPCMBuffer) throws -> [Float] {
        let ratio = target.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * ratio)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
            throw MicrophoneCapture.Failure.unavailable
        }

        let remaining = OSAllocatedUnfairLock(initialState: true)
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if remaining.withLock({ value in
                let needsInput = value
                value = false
                return needsInput
            }) {
                inputStatus.pointee = .haveData
                return input
            }
            inputStatus.pointee = .noDataNow
            return nil
        }
        if status == .error { throw error ?? MicrophoneCapture.Failure.unavailable as NSError }
        guard let channel = output.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
    }

    func finish() throws -> [Float] {
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 2_048) else {
            throw MicrophoneCapture.Failure.unavailable
        }
        var samples: [Float] = []
        while true {
            output.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, inputStatus in
                inputStatus.pointee = .endOfStream
                return nil
            }
            if status == .error { throw error ?? MicrophoneCapture.Failure.unavailable as NSError }
            guard output.frameLength > 0, let channel = output.floatChannelData?[0] else { return samples }
            samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
            if status == .endOfStream { return samples }
        }
    }
}
