import CryptoKit
import Darwin
import Foundation

enum MoonshineError: LocalizedError {
    case unsupportedMac
    case download(String)
    case invalidRuntime
    case load(String)
    case recognize(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedMac:
            "Moonshine voice input requires an Apple silicon Mac running macOS 15 or later."
        case .download(let file):
            "Couldn’t download Moonshine’s \(file). Check your connection and try again."
        case .invalidRuntime:
            "The Moonshine download failed verification. Try again."
        case .load(let detail):
            "Couldn’t start Moonshine. \(detail)"
        case .recognize(let detail):
            "Moonshine couldn’t finish transcribing. \(detail)"
        }
    }
}

private enum MoonshineAssets {
    private static let version = "0.1.6"
    private static let wheelName = "moonshine_voice-0.1.6-py3-none-macosx_15_0_arm64.whl"
    private static let wheelSHA = "71f0fa9d0b01fa317f86a85e846e9faa247be985f92b50970817dd999e400ff4"
    private static let modelURL = URL(string: "https://download.moonshine.ai/model/medium-streaming-en/quantized_26_08_21")!
    private static let modelFiles = [
        "adapter.ort", "cross_kv.ort", "decoder_kv.ort", "encoder.ort",
        "frontend.model.ort", "frontend.weights.ort", "streaming_config.json", "tokenizer.bin"
    ]

    private struct ReleaseFiles: Decodable {
        struct File: Decodable {
            let filename: String
            let url: URL
        }
        let urls: [File]
    }

    static func install(report: @Sendable (String) async -> Void) async throws -> (runtime: URL, model: URL) {
        guard #available(macOS 15, *), supportsArchitecture else { throw MoonshineError.unsupportedMac }

        let manager = FileManager.default
        let root = try manager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Haptic Audio/Moonshine", isDirectory: true)
        let runtime = root.appendingPathComponent("Runtime-\(version)", isDirectory: true)
        let library = runtime.appendingPathComponent("moonshine_voice/libmoonshine.dylib")
        let model = root.appendingPathComponent("medium-streaming-en-26-08-21", isDirectory: true)
        try manager.createDirectory(at: model, withIntermediateDirectories: true)

        if !isInstalled(library) {
            await report("Downloading Moonshine runtime…")
            let index = URL(string: "https://pypi.org/pypi/moonshine-voice/\(version)/json")!
            let wheel: URL
            do {
                let (data, response) = try await URLSession.shared.data(from: index)
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      let file = try JSONDecoder().decode(ReleaseFiles.self, from: data).urls.first(where: {
                          $0.filename == wheelName && $0.url.scheme == "https" && $0.url.host == "files.pythonhosted.org"
                      }) else { throw MoonshineError.invalidRuntime }
                wheel = file.url
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                throw MoonshineError.download("runtime")
            }
            let staging = root.appendingPathComponent(".runtime-\(UUID().uuidString)", isDirectory: true)
            defer { try? manager.removeItem(at: staging) }
            try manager.createDirectory(at: staging, withIntermediateDirectories: true)
            let archive = staging.appendingPathComponent("runtime.zip")
            try await download(wheel, to: archive, label: "runtime")
            let digest = SHA256.hash(data: try Data(contentsOf: archive, options: .mappedIfSafe))
                .map { String(format: "%02x", $0) }.joined()
            guard digest == wheelSHA else { throw MoonshineError.invalidRuntime }
            let extracted = staging.appendingPathComponent("extracted", isDirectory: true)
            let unzip = Process()
            unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            unzip.arguments = ["-x", "-k", archive.path, extracted.path]
            try unzip.run()
            unzip.waitUntilExit()
            guard unzip.terminationStatus == 0,
                  isInstalled(extracted.appendingPathComponent("moonshine_voice/libmoonshine.dylib")) else {
                throw MoonshineError.invalidRuntime
            }
            try Task.checkCancellation()
            if !isInstalled(library) {
                if manager.fileExists(atPath: runtime.path) {
                    _ = try manager.replaceItemAt(runtime, withItemAt: extracted)
                } else {
                    try manager.moveItem(at: extracted, to: runtime)
                }
            }
        }

        for (index, file) in modelFiles.enumerated() {
            try Task.checkCancellation()
            let target = model.appendingPathComponent(file)
            guard !isInstalled(target) else { continue }
            await report("Downloading English model · \(index + 1)/\(modelFiles.count)")
            try await download(modelURL.appendingPathComponent(file), to: target, label: file)
        }
        return (library, model)
    }

    private static var supportsArchitecture: Bool {
        #if arch(arm64)
        true
        #else
        false
        #endif
    }

    private static func isInstalled(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        return values?.isRegularFile == true && (values?.fileSize ?? 0) > 0
    }

    private static func download(_ source: URL, to destination: URL, label: String) async throws {
        do {
            let (temporary, response) = try await URLSession.shared.download(from: source)
            defer { try? FileManager.default.removeItem(at: temporary) }
            try Task.checkCancellation()
            guard let response = response as? HTTPURLResponse, response.statusCode == 200,
                  isInstalled(temporary) else { throw MoonshineError.download(label) }
            let length = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard response.expectedContentLength < 0 || response.expectedContentLength == length else {
                throw MoonshineError.download(label)
            }
            let manager = FileManager.default
            if manager.fileExists(atPath: destination.path) {
                _ = try manager.replaceItemAt(destination, withItemAt: temporary)
            } else {
                try manager.moveItem(at: temporary, to: destination)
            }
        } catch {
            try Task.checkCancellation()
            throw MoonshineError.download(label)
        }
    }
}

struct LiveTranscript: Equatable, Sendable {
    var confirmed = ""
    var partial = ""

    var text: String { [confirmed, partial].filter { !$0.isEmpty }.joined(separator: " ") }
}

private final class MoonshineRuntime {
    typealias Version = @convention(c) () -> Int32
    typealias Load = @convention(c) (UnsafePointer<CChar>, UInt32, UnsafeRawPointer?, UInt64, Int32) -> Int32
    typealias Free = @convention(c) (Int32) -> Void
    typealias Create = @convention(c) (Int32, UInt32) -> Int32
    typealias StreamOperation = @convention(c) (Int32, Int32) -> Int32
    typealias Add = @convention(c) (Int32, Int32, UnsafePointer<Float>, UInt64, Int32, UInt32) -> Int32
    typealias Read = @convention(c) (Int32, Int32, UInt32, UnsafeMutablePointer<UnsafeMutablePointer<MoonshineTranscript>?>) -> Int32
    typealias Explain = @convention(c) (Int32) -> UnsafePointer<CChar>?

    private let library: UnsafeMutableRawPointer
    private let handle: Int32
    private let free: Free
    private let create: Create
    private let release: StreamOperation
    private let start: StreamOperation
    private let stop: StreamOperation
    private let add: Add
    private let read: Read
    private let explain: Explain

    init(libraryURL: URL, model: URL) throws {
        guard let library = dlopen(libraryURL.path, RTLD_NOW | RTLD_LOCAL | RTLD_NODELETE) else {
            let detail = dlerror().map { String(cString: $0) } ?? "The runtime could not be opened."
            throw MoonshineError.load(detail)
        }
        var loaded = false
        defer { if !loaded { dlclose(library) } }

        func symbol<T>(_ name: String, as type: T.Type) throws -> T {
            guard let address = dlsym(library, name) else {
                throw MoonshineError.load("The runtime is missing \(name).")
            }
            return unsafeBitCast(address, to: type)
        }

        let version = try symbol("moonshine_get_version", as: Version.self)
        let headerVersion: Int32 = 30_000
        guard version() == headerVersion else { throw MoonshineError.invalidRuntime }
        let load = try symbol("moonshine_load_transcriber_from_files", as: Load.self)
        self.free = try symbol("moonshine_free_transcriber", as: Free.self)
        self.create = try symbol("moonshine_create_stream", as: Create.self)
        self.release = try symbol("moonshine_free_stream", as: StreamOperation.self)
        self.start = try symbol("moonshine_start_stream", as: StreamOperation.self)
        self.stop = try symbol("moonshine_stop_stream", as: StreamOperation.self)
        self.add = try symbol("moonshine_transcribe_add_audio_to_stream", as: Add.self)
        self.read = try symbol("moonshine_transcribe_stream", as: Read.self)
        let explain = try symbol("moonshine_error_to_string", as: Explain.self)
        self.explain = explain
        let handle = model.path.withCString { load($0, 5, nil, 0, headerVersion) }
        guard handle >= 0 else { throw MoonshineError.load(Self.message(handle, using: explain)) }
        self.library = library
        self.handle = handle
        loaded = true
    }

    deinit {
        free(handle)
        dlclose(library)
    }

    func begin() throws -> Int32 {
        let stream = create(handle, 0)
        guard stream >= 0 else { throw MoonshineError.recognize(Self.message(stream, using: explain)) }
        do {
            try check(start(handle, stream))
            return stream
        } catch {
            close(stream)
            throw error
        }
    }

    func append(_ samples: [Float], rate: Int32, stream: Int32) throws {
        try samples.withUnsafeBufferPointer { buffer in
            guard let data = buffer.baseAddress else { return }
            try check(add(handle, stream, data, UInt64(buffer.count), rate, 0))
        }
    }

    func transcript(_ stream: Int32, finish: Bool = false) throws -> LiveTranscript {
        if finish { try check(stop(handle, stream)) }
        var output: UnsafeMutablePointer<MoonshineTranscript>?
        try check(read(handle, stream, 0, &output))
        guard let output, let lines = output.pointee.lines else { return LiveTranscript() }
        var confirmed = [String]()
        var partial = [String]()
        for index in 0..<Int(output.pointee.line_count) {
            let line = lines[index]
            guard let text = line.text.map({ String(cString: $0) })?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { continue }
            if finish || line.is_complete != 0 {
                confirmed.append(text)
            } else {
                partial.append(text)
            }
        }
        return LiveTranscript(confirmed: confirmed.joined(separator: " "), partial: partial.joined(separator: " "))
    }

    func close(_ stream: Int32) { _ = release(handle, stream) }

    private func check(_ code: Int32) throws {
        if code != 0 { throw MoonshineError.recognize(Self.message(code, using: explain)) }
    }

    private static func message(_ code: Int32, using explain: Explain) -> String {
        explain(code).map { String(cString: $0) } ?? "Code \(code)."
    }
}

actor MoonshineDecoder {
    private var runtime: MoonshineRuntime?
    private var active: (id: UUID, stream: Int32)?
    private var secondsSinceUpdate = 0.0

    func prepare(report: @Sendable (String) async -> Void) async throws {
        guard runtime == nil else { return }
        let assets = try await MoonshineAssets.install(report: report)
        try Task.checkCancellation()
        guard runtime == nil else { return }
        await report("Loading Moonshine…")
        try Task.checkCancellation()
        if runtime == nil { runtime = try MoonshineRuntime(libraryURL: assets.runtime, model: assets.model) }
    }

    func start(id: UUID) throws {
        try Task.checkCancellation()
        guard let runtime else { throw MoonshineError.load("Set up the English model first.") }
        if let active { runtime.close(active.stream) }
        active = nil
        active = (id, try runtime.begin())
        secondsSinceUpdate = 0
    }

    func add(_ chunk: MicrophoneChunk, id: UUID) throws -> LiveTranscript? {
        guard let runtime, let active, active.id == id else { throw CancellationError() }
        try runtime.append(chunk.samples, rate: chunk.rate, stream: active.stream)
        secondsSinceUpdate += Double(chunk.samples.count) / Double(chunk.rate)
        guard secondsSinceUpdate >= 0.30 else { return nil }
        secondsSinceUpdate = 0
        return try runtime.transcript(active.stream)
    }

    func finish(id: UUID) throws -> LiveTranscript {
        guard let runtime, let active, active.id == id else { throw CancellationError() }
        defer { abort(id: id) }
        return try runtime.transcript(active.stream, finish: true)
    }

    func abort(id: UUID) {
        guard let active, active.id == id else { return }
        runtime?.close(active.stream)
        self.active = nil
    }
}
