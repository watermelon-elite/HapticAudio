import Accelerate
import AudioToolbox
import Foundation

struct HapticFrame: Sendable {
    var frequencies = SIMD4<Float>.zero
    var strengths = SIMD4<Float>.zero
    var level: Float = 0
    var pulsePeriod: Float = 0
}

struct HapticTrack: Sendable {
    let name: String
    let format: String
    let duration: Double
    let frameInterval: Double
    let frames: [HapticFrame]
    let waveform: [Float]

    static func read(_ url: URL, progress: (Double) -> Void) throws -> HapticTrack {
        let hasAccess = url.startAccessingSecurityScopedResource()
        defer { if hasAccess { url.stopAccessingSecurityScopedResource() } }
        guard url.isFileURL, (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw ImportError.notAFile
        }

        let reader = try AudioPCMReader(url: url)
        let rate = reader.sampleRate
        let length = reader.length

        let hop = Int((rate * 0.020).rounded())
        let interval = Double(hop) / rate
        let fftOrder = Int(log2(rate * 0.046).rounded())
        let fftLength = 1 << fftOrder
        let leadingPadding = (fftLength - hop) / 2
        let spectrum = try Spectrum(order: fftOrder, rate: rate)
        var window = [Float](repeating: 0, count: fftLength)
        let frameCount = Int((length - 1) / Int64(hop) + 1)
        var frames: [HapticFrame] = []
        frames.reserveCapacity(min(frameCount, 100_000))
        var waveform = [Float](repeating: 0, count: min(frameCount, 240))
        try window.withUnsafeMutableBufferPointer {
            try reader.fill($0.baseAddress! + leadingPadding, count: fftLength - leadingPadding)
        }

        for index in 0..<frameCount {
            if index.isMultiple(of: 64) {
                try Task.checkCancellation()
                progress(Double(index) / Double(frameCount))
            }

            var peak: Float = 0
            var energy: Float = 0
            window.withUnsafeBufferPointer { buffer in
                let start = buffer.baseAddress! + leadingPadding
                vDSP_maxmgv(start, 1, &peak, vDSP_Length(hop))
                vDSP_measqv(start, 1, &energy, vDSP_Length(hop))
            }
            let column = min(waveform.count - 1, Int(Double(index) / Double(frameCount) * Double(waveform.count)))
            waveform[column] = max(waveform[column], peak)
            frames.append(energy > 0.000_004 ? spectrum.analyze(window) : HapticFrame())

            if index + 1 < frameCount {
                try window.withUnsafeMutableBufferPointer { buffer in
                    let base = buffer.baseAddress!
                    memmove(base, base + hop, (fftLength - hop) * MemoryLayout<Float>.stride)
                    try reader.fill(base + fftLength - hop, count: hop)
                }
            }
        }

        let waveformPeak = waveform.max() ?? 0
        if waveformPeak > 0 {
            waveform = waveform.map { pow($0 / waveformPeak, 0.7) }
        }
        return HapticTrack(
            name: url.deletingPathExtension().lastPathComponent,
            format: url.pathExtension.uppercased(),
            duration: Double(length) / rate,
            frameInterval: interval,
            frames: frames,
            waveform: waveform
        )
    }
}

enum ImportError: LocalizedError {
    case notAFile, undecodable, empty, analysisUnavailable

    var errorDescription: String? {
        switch self {
        case .notAFile: "Choose a local audio file."
        case .undecodable: "Couldn’t read this audio file. Try an MP3, WAV, M4A, AIFF, or FLAC file."
        case .empty: "This file contains no usable audio."
        case .analysisUnavailable: "Couldn’t prepare the audio for trackpad playback."
        }
    }
}

final class AudioPCMReader {
    private static let capacity: UInt32 = 8_192
    private let file: ExtAudioFileRef
    let sampleRate: Double
    let length: Int64
    private let channelCount: Int
    var isStereo: Bool { channelCount == 2 }
    private let samples: UnsafeMutablePointer<Float>
    private var frameCount = 0
    private var offset = 0
    private var atEnd = false

    init(url: URL, sampleRate requestedRate: Double? = nil) throws {
        var openedFile: ExtAudioFileRef?
        guard ExtAudioFileOpenURL(url as CFURL, &openedFile) == noErr, let openedFile else {
            throw ImportError.undecodable
        }
        var configured = false
        defer { if !configured { ExtAudioFileDispose(openedFile) } }

        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard ExtAudioFileGetProperty(openedFile, kExtAudioFileProperty_FileDataFormat, &size, &format) == noErr,
              format.mChannelsPerFrame > 0, format.mChannelsPerFrame <= 256,
              (1_000...768_000).contains(format.mSampleRate) else {
            throw ImportError.undecodable
        }

        var frames: Int64 = 0
        var lengthSize = UInt32(MemoryLayout<Int64>.size)
        guard ExtAudioFileGetProperty(openedFile, kExtAudioFileProperty_FileLengthFrames, &lengthSize, &frames) == noErr else {
            throw ImportError.undecodable
        }
        guard frames > 0 else { throw ImportError.empty }

        let bytesPerFrame = UInt32(MemoryLayout<Float>.stride) * format.mChannelsPerFrame
        var pcm = AudioStreamBasicDescription(
            mSampleRate: requestedRate ?? format.mSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: format.mChannelsPerFrame,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        guard ExtAudioFileSetProperty(openedFile, kExtAudioFileProperty_ClientDataFormat, size, &pcm) == noErr else {
            throw ImportError.undecodable
        }

        file = openedFile
        sampleRate = pcm.mSampleRate
        length = Int64(ceil(Double(frames) * pcm.mSampleRate / format.mSampleRate))
        channelCount = Int(format.mChannelsPerFrame)
        samples = .allocate(capacity: Int(Self.capacity) * channelCount)
        configured = true
    }

    deinit {
        samples.deallocate()
        ExtAudioFileDispose(file)
    }

    func fill(_ destination: UnsafeMutablePointer<Float>, count: Int, side: UnsafeMutablePointer<Float>? = nil) throws {
        var written = 0
        while written < count {
            if offset == frameCount, !atEnd {
                var frames = Self.capacity
                var buffer = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: UInt32(channelCount),
                        mDataByteSize: frames * UInt32(channelCount * MemoryLayout<Float>.stride),
                        mData: samples
                    )
                )
                guard ExtAudioFileRead(file, &frames, &buffer) == noErr else { throw ImportError.undecodable }
                frameCount = Int(frames)
                offset = 0
                atEnd = frames == 0
            }

            if atEnd {
                destination.advanced(by: written).update(repeating: 0, count: count - written)
                side?.advanced(by: written).update(repeating: 0, count: count - written)
                return
            }

            let available = min(count - written, frameCount - offset)
            let source = samples + offset * channelCount
            let output = destination + written
            let stride = vDSP_Stride(channelCount)
            let length = vDSP_Length(available)
            vDSP_mmov(source, output, 1, length, vDSP_Length(channelCount), 1)
            if let sideOutput = side?.advanced(by: written), isStereo {
                vDSP_vsub(source + 1, 2, output, 1, sideOutput, 1, length)
                var half: Float = 0.5
                vDSP_vsmul(sideOutput, 1, &half, sideOutput, 1, length)
                for index in 0..<available where !sideOutput[index].isFinite {
                    sideOutput[index] = 0
                }
            }
            if channelCount > 1 {
                for channel in 1..<channelCount {
                    vDSP_vadd(output, 1, source + channel, stride, output, 1, length)
                }
                var scale = 1 / Float(channelCount)
                vDSP_vsmul(output, 1, &scale, output, 1, length)
            }
            for index in 0..<available where !output[index].isFinite {
                output[index] = 0
            }
            written += available
            offset += available
        }
    }
}

final class Spectrum {
    private let setup: FFTSetup
    private let order: vDSP_Length
    private let binWidth: Float
    private let firstBin: Int
    private let lastBin: Int
    private let windowGain: Float
    private var hann: [Float]
    private var real: [Float]
    private var imaginary: [Float]
    private var power: [Float]

    init(order: Int, rate: Double) throws {
        self.order = vDSP_Length(order)
        guard let setup = vDSP_create_fftsetup(self.order, FFTRadix(kFFTRadix2)) else {
            throw ImportError.analysisUnavailable
        }
        self.setup = setup
        let count = 1 << order
        binWidth = Float(rate) / Float(count)
        firstBin = max(1, Int(floor(100 / binWidth)))
        lastBin = min(count / 2 - 2, Int(ceil(4_000 / binWidth)))
        real = [Float](repeating: 0, count: count)
        imaginary = real
        hann = real
        power = [Float](repeating: 0, count: lastBin + 2)
        vDSP_hann_window(&hann, vDSP_Length(count), Int32(vDSP_HANN_NORM))
        windowGain = 2 / hann.reduce(0, +)
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    func analyze(_ samples: [Float]) -> HapticFrame {
        vDSP_vmul(samples, 1, hann, 1, &real, 1, vDSP_Length(samples.count))
        imaginary.withUnsafeMutableBufferPointer { buffer in
            buffer.baseAddress!.update(repeating: 0, count: buffer.count)
        }
        real.withUnsafeMutableBufferPointer { realBuffer in
            imaginary.withUnsafeMutableBufferPointer { imaginaryBuffer in
                var split = DSPSplitComplex(realp: realBuffer.baseAddress!, imagp: imaginaryBuffer.baseAddress!)
                vDSP_fft_zip(setup, &split, 1, order, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &power, 1, vDSP_Length(power.count))
            }
        }

        var frame = HapticFrame()
        for bin in firstBin...lastBin {
            let center = power[bin]
            guard center > power[bin - 1], center >= power[bin + 1] else { continue }
            let amplitude = sqrt(center) * windowGain
            guard amplitude > 0.0015, amplitude > frame.strengths[3] else { continue }

            // A parabolic fit on log magnitudes resolves notes between FFT bins.
            let left = log(max(1e-12, power[bin - 1]))
            let middle = log(center)
            let right = log(max(1e-12, power[bin + 1]))
            let offset = 0.5 * (left - right) / (left - 2 * middle + right)
            let frequency = (Float(bin) + min(0.5, max(-0.5, offset))) * binWidth
            guard (100...4_000).contains(frequency) else { continue }

            var slot = 3
            while slot > 0, amplitude > frame.strengths[slot - 1] {
                frame.strengths[slot] = frame.strengths[slot - 1]
                frame.frequencies[slot] = frame.frequencies[slot - 1]
                slot -= 1
            }
            frame.strengths[slot] = amplitude
            frame.frequencies[slot] = frequency
        }

        let threshold = frame.strengths[0] * 0.12
        var sum: Float = 0
        var energy: Float = 0
        for index in 0..<4 {
            let strength = frame.strengths[index]
            if strength >= threshold {
                sum += strength
                energy += strength * strength
            } else {
                frame.strengths[index] = 0
            }
        }
        if sum > 0 {
            frame.strengths /= sum
            // Keep the song's dynamics while making quiet passages audible.
            frame.level = min(1, pow(sqrt(energy) * 2.4, 0.68))
        }
        return frame
    }
}
