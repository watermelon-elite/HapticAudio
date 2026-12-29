import Accelerate
import Darwin
import Foundation

enum VocalSource: Sendable {
    case demucs, estimated, imported

    var name: String {
        switch self {
        case .demucs: "HT Demucs"
        case .estimated: "Local estimate"
        case .imported: "Imported vocal stem"
        }
    }
}

struct AnalysisPCM {
    static let rate = 16_000
    static let hop = 160
    var mid: [Float]
    var side: [Float]?

    init(_ url: URL, readStereo: Bool, expectedSampleCount: Int? = nil) throws {
        let reader = try AudioPCMReader(url: url, sampleRate: Double(Self.rate))
        let count = Int(reader.length)
        // Allow a little encoder padding, but reject unrelated stems before allocating their PCM.
        if let expectedSampleCount, abs(count - expectedSampleCount) > Self.rate / 8 {
            throw SeparationError.stemLength
        }
        try Task.checkCancellation()
        mid = [Float](repeating: 0, count: count)
        if readStereo, reader.isStereo { side = mid }
        try mid.withUnsafeMutableBufferPointer { middle in
            for start in stride(from: 0, to: count, by: 16_384) {
                try Task.checkCancellation()
                let size = min(count - start, 16_384)
                if side != nil {
                    try side!.withUnsafeMutableBufferPointer {
                        try reader.fill(middle.baseAddress! + start, count: size, side: $0.baseAddress! + start)
                    }
                } else {
                    try reader.fill(middle.baseAddress! + start, count: size)
                }
            }
        }
    }
}

enum DemucsSeparator {
    // Finder's PATH normally omits Python's user and Homebrew bin directories.
    private static let defaultDirectories = [
        NSHomeDirectory() + "/Library/Application Support/Haptic Audio/Separator/bin",
        NSHomeDirectory() + "/.local/bin",
        "/opt/homebrew/bin",
        "/usr/local/bin"
    ]

    static func separate(_ url: URL, in scratch: URL, expectedSampleCount: Int, onStart: () -> Void) throws -> [Float]? {
        let manager = FileManager.default
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let directories = defaultDirectories + path.split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        let executables = ["mlx-demucs", "demucs"]
        guard let executable = executables.lazy.flatMap({ name in
            directories.map { URL(fileURLWithPath: $0).appending(path: name) }
        }).first(where: { manager.isExecutableFile(atPath: $0.path) }) else { return nil }

        let loggedOutput = scratch.appending(path: "separator.log")
        if !manager.createFile(atPath: loggedOutput.path, contents: nil) { throw SeparationError.failed }
        let log = try FileHandle(forWritingTo: loggedOutput)
        defer { try? log.close() }
        let process = Process()
        process.executableURL = executable
        if executable.lastPathComponent == "mlx-demucs" {
            process.arguments = [url.path, "-m", "htdemucs", "--stems", "vocals", "-o", scratch.path]
        } else {
            process.arguments = ["-n", "htdemucs", "--two-stems=vocals", "-o", scratch.path, url.path]
        }
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = (directories + ["/usr/bin", "/bin"]).joined(separator: ":")
        process.environment = environment
        process.standardOutput = log
        process.standardError = log
        onStart()
        try process.run()
        while process.isRunning {
            if Task.isCancelled {
                process.terminate()
                for _ in 0..<10 where process.isRunning { Thread.sleep(forTimeInterval: 0.05) }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                process.waitUntilExit()
                throw CancellationError()
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard process.terminationStatus == 0,
              let files = manager.enumerator(at: scratch, includingPropertiesForKeys: nil),
              let stem = files.compactMap({ $0 as? URL }).first(where: {
                  $0.lastPathComponent.lowercased() == "vocals.wav" ||
                  $0.lastPathComponent.lowercased().hasSuffix("(vocals).wav")
              }) else {
            throw SeparationError.failed
        }
        return try AnalysisPCM(stem, readStereo: false, expectedSampleCount: expectedSampleCount).mid
    }
}

enum SeparationError: LocalizedError {
    case failed, stemLength

    var errorDescription: String? {
        switch self {
        case .failed: "HT Demucs couldn’t process this file. Using the local vocal estimate."
        case .stemLength: "Choose a vocal stem that starts at the same point and has the same duration as the song."
        }
    }
}

// A conservative center/recurrence mask inspired by REPET-SIM. A magnitude
// recurring across similar, distant passages is likely to belong to the backing.
struct RepetitionSeparator {
    private static let searchStep = 8
    private static let searchRadius = 1_200
    private static let bandCount = 80
    private static let keptBins = 257

    static func separate(_ pcm: AnalysisPCM, progress: (Double) -> Void) throws -> [Float] {
        let hop = AnalysisPCM.hop
        let fft = try SeparationFFT()
        let frameCount = (pcm.mid.count - 1) / hop + 1
        let bins = Self.keptBins
        let anchors = (frameCount - 1) / searchStep + 1
        var features = [Float](repeating: 0, count: anchors * bandCount)
        var bands = [Int](repeating: 0, count: bins)
        for bin in bands.indices {
            bands[bin] = bin < 64 ? bin : min(bandCount - 1, 64 + (bin - 64) / 12)
        }
        // Only anchor frames contribute to the similarity search.
        for anchor in 0..<anchors {
            if anchor.isMultiple(of: 16) {
                try Task.checkCancellation()
                progress(0.04 * Double(anchor) / Double(anchors))
            }
            fft.forward(pcm.mid, center: anchor * searchStep * hop + hop / 2)
            let feature = anchor * bandCount
            for bin in 3..<bins {
                let amplitude = fft.magnitude(bin)
                features[feature + bands[bin]] += amplitude * amplitude
            }
            var sum: Float = 0
            for band in 0..<bandCount {
                let weight = pow(features[feature + band], 0.40)
                features[feature + band] = weight
                sum += weight * weight
            }
            if sum > 0 {
                let norm = sqrt(sum)
                for band in 0..<bandCount { features[feature + band] /= norm }
            }
        }
        let matches = try nearestRepeats(features, count: anchors, progress: progress)
        try Task.checkCancellation()

        // A repeat always has the same offset within its anchor. Keep just the
        // inclusive ±96 s search window, reusing slots as old frames fall out.
        let radius = searchRadius * searchStep
        let capacity = min(frameCount, 2 * radius + 1)
        var magnitudes = [Float](repeating: 0, count: capacity * bins)
        var nextFrame = 0
        var output = [Float](repeating: 0, count: pcm.mid.count)
        var overlap = output
        let sideFFT = try pcm.side == nil ? nil : SeparationFFT()
        var nearby = [Float](repeating: 0, count: 5)
        for frame in 0..<frameCount {
            while nextFrame < min(frameCount, frame + radius + 1) {
                if nextFrame.isMultiple(of: 128) {
                    try Task.checkCancellation()
                    progress(0.23 + (0.28 * Double(nextFrame) + 0.49 * Double(frame)) / Double(frameCount))
                }
                fft.forward(pcm.mid, center: nextFrame * hop + hop / 2)
                let base = (nextFrame % capacity) * bins
                for bin in 0..<bins { magnitudes[base + bin] = fft.magnitude(bin) }
                nextFrame += 1
            }
            if nextFrame == frameCount, frame.isMultiple(of: 128) {
                try Task.checkCancellation()
                progress(0.51 + 0.49 * Double(frame) / Double(frameCount))
            }
            let center = frame * hop + hop / 2
            fft.forward(pcm.mid, center: center)
            if let side = pcm.side { sideFFT?.forward(side, center: center) }
            let neighbors = matches[frame / searchStep]
            let offset = frame % searchStep
            let base = (frame % capacity) * bins
            let references = neighbors.compactMap { anchor -> Int? in
                let other = anchor * searchStep + offset
                return other < frameCount ? (other % capacity) * bins : nil
            }

            for bin in 0..<bins {
                let amplitude = magnitudes[base + bin]
                var gain: Float = 1
                if references.count >= 3, amplitude > 0.000_01 {
                    for (index, reference) in references.enumerated() {
                        let value = magnitudes[reference + bin]
                        var slot = index
                        while slot > 0, nearby[slot - 1] > value {
                            nearby[slot] = nearby[slot - 1]
                            slot -= 1
                        }
                        nearby[slot] = value
                    }
                    let background = nearby[references.count / 2]
                    let ratio = background / amplitude
                    gain *= max(0.085, 1 - 1.14 * ratio * ratio)
                }
                if let sideFFT, amplitude > 0.000_01 {
                    let sideRatio = sideFFT.magnitude(bin) / amplitude
                    gain *= 0.22 + 0.78 / (1 + 2.8 * sideRatio * sideRatio)
                }
                let hz = Float(bin * AnalysisPCM.rate) / Float(SeparationFFT.count)
                gain *= min(1, max(0.08, (hz - 60) / 170))
                fft.scale(bin, by: gain)
            }
            fft.addInverse(center: center, into: &output, overlap: &overlap)
        }
        for i in output.indices {
            if i.isMultiple(of: 65_536) { try Task.checkCancellation() }
            if overlap[i] > 0.000_01 { output[i] /= overlap[i] }
        }
        return output
    }

    private static func nearestRepeats(
        _ features: [Float], count: Int, progress: (Double) -> Void
    ) throws -> [[Int]] {
        try features.withUnsafeBufferPointer { buffer in
            let start = buffer.baseAddress!
            return try (0..<count).map { index in
                if index.isMultiple(of: 32) {
                    try Task.checkCancellation()
                    progress(0.04 + 0.19 * Double(index) / Double(count))
                }
                var best: [(position: Int, score: Float)] = []
                let anchor = start + index * bandCount
                // Limit search duration for long recordings without cutting their audio.
                for other in max(0, index - searchRadius)..<min(index + searchRadius + 1, count) {
                    if abs(other - index) < 24 { continue }
                    var score: Float = 0
                    vDSP_dotpr(anchor, 1, start + other * bandCount, 1, &score, vDSP_Length(bandCount))
                    guard score >= 0.94 else { continue }
                    if let match = best.firstIndex(where: { abs($0.position - other) < 7 }) {
                        guard score > best[match].score else { continue }
                        best.remove(at: match)
                    }
                    if best.count == 5, score <= best[4].score { continue }
                    let insertion = best.firstIndex(where: { $0.score < score }) ?? best.count
                    best.insert((other, score), at: insertion)
                    if best.count > 5 { best.removeLast() }
                }
                return best.map(\.position)
            }
        }
    }
}

private final class SeparationFFT {
    static let count = 512
    private static let order: vDSP_Length = 9
    private let setup: FFTSetup
    private var real = [Float](repeating: 0, count: count)
    private var imaginary = [Float](repeating: 0, count: count)
    private var window = [Float](repeating: 0, count: count)

    init() throws {
        guard let setup = vDSP_create_fftsetup(Self.order, FFTRadix(kFFTRadix2)) else {
            throw ImportError.analysisUnavailable
        }
        self.setup = setup
        vDSP_hann_window(&window, vDSP_Length(Self.count), Int32(vDSP_HANN_DENORM))
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    func forward(_ source: [Float], center: Int) {
        let start = center - Self.count / 2
        real.withUnsafeMutableBufferPointer { buffer in
            buffer.baseAddress!.update(repeating: 0, count: Self.count)
            let lower = max(0, start)
            let upper = min(source.count, start + Self.count)
            if upper > lower {
                source.withUnsafeBufferPointer { input in
                    let offset = lower - start
                    window.withUnsafeBufferPointer { window in
                        vDSP_vmul(
                            input.baseAddress! + lower, 1, window.baseAddress! + offset, 1,
                            buffer.baseAddress! + offset, 1, vDSP_Length(upper - lower)
                        )
                    }
                }
            }
        }
        imaginary.withUnsafeMutableBufferPointer { $0.baseAddress!.update(repeating: 0, count: Self.count) }
        transform(FFTDirection(FFT_FORWARD))
    }

    func magnitude(_ bin: Int) -> Float { hypot(real[bin], imaginary[bin]) }

    func scale(_ bin: Int, by factor: Float) {
        real[bin] *= factor
        imaginary[bin] *= factor
        let mirror = Self.count - bin
        if mirror != bin, mirror < Self.count {
            real[mirror] *= factor
            imaginary[mirror] *= factor
        }
    }

    func addInverse(center: Int, into output: inout [Float], overlap: inout [Float]) {
        transform(FFTDirection(FFT_INVERSE))
        let start = center - Self.count / 2
        for i in max(0, start)..<min(output.count, start + Self.count) {
            let offset = i - start
            let weight = window[offset]
            output[i] += real[offset] * weight / Float(Self.count)
            overlap[i] += weight * weight
        }
    }

    private func transform(_ direction: FFTDirection) {
        real.withUnsafeMutableBufferPointer { upper in
            imaginary.withUnsafeMutableBufferPointer { lower in
                var split = DSPSplitComplex(realp: upper.baseAddress!, imagp: lower.baseAddress!)
                vDSP_fft_zip(setup, &split, 1, Self.order, direction)
            }
        }
    }
}
