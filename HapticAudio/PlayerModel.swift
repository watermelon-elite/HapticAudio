import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers

@MainActor
@Observable
final class PlayerModel {
    private(set) var track: HapticTrack?
    private(set) var enhanced: EnhancedAnalysis?
    private(set) var mode: PlaybackMode = .mix
    private(set) var position = 0.0
    private(set) var isPlaying = false
    private(set) var isConnecting = false
    private(set) var importName: String?
    private(set) var importProgress = 0.0
    private(set) var enhancementStage: String?
    private(set) var enhancementProgress: Double?
    private(set) var message: String?
    private(set) var loop: PlaybackRange?
    private(set) var toneProfile = ToneProfile()
    private(set) var tuningMessage: String?
    private(set) var lyrics: LyricsTimeline?
    private(set) var lyricProgress: String?
    private(set) var lyricMessage: String?
    var lyricLanguage: LyricLanguage {
        didSet { defaults.set(lyricLanguage.rawValue, forKey: Key.lyricLanguage) }
    }
    var output: TrackpadOutput {
        didSet {
            if output != oldValue {
                pause()
                message = nil
                defaults.set(output.rawValue, forKey: Key.output)
                toneProfile = loadProfile(for: output)
            }
        }
    }
    private var storedIntensity: Double
    var intensity: Double {
        get { storedIntensity }
        set {
            let value = Self.clampedIntensity(newValue)
            guard value != storedIntensity else { return }
            storedIntensity = value
            defaults.set(value, forKey: Key.intensity)
            playback.setIntensity(Float(value))
        }
    }

    private enum Key {
        static let output = "player.output"
        static let intensity = "player.intensity"
        static let lyricLanguage = "player.lyricLanguage"
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored let playback = HapticPlayback()
    @ObservationIgnored private var analysisTask: Task<Void, Never>?
    @ObservationIgnored private var playbackID = UUID()
    @ObservationIgnored private var analysisID = UUID()
    @ObservationIgnored private var tuningID = UUID()
    @ObservationIgnored private var originalURL: URL?
    @ObservationIgnored private var pickerID = UUID()
    @ObservationIgnored private var lyricID = UUID()
    @ObservationIgnored private var lyricTask: Task<Void, Never>?
    @ObservationIgnored private var queuedLyricSetup: Bool?
    @ObservationIgnored private var preferredMode: PlaybackMode = .clarity

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        output = defaults.string(forKey: Key.output).flatMap(TrackpadOutput.init(rawValue:)) ?? .builtIn
        lyricLanguage = defaults.string(forKey: Key.lyricLanguage).flatMap(LyricLanguage.init(rawValue:)) ?? .system
        storedIntensity = Self.clampedIntensity(defaults.object(forKey: Key.intensity) as? Double ?? 0.8)
        toneProfile = loadProfile(for: output)
    }

    private static func clampedIntensity(_ value: Double) -> Double {
        value.isFinite ? min(1, max(0, value)) : 0.8
    }

    var canPlay: Bool { track != nil && importName == nil }

    func chooseFile() {
        chooseFile(onOpen: {})
    }

    func chooseFile(onOpen: @escaping @MainActor () -> Void) {
        chooseFile(prompt: "Open audio", contentTypes: [.audio]) { [weak self] url in
            guard let self else { return }
            onOpen()
            self.importFile(url)
        }
    }

    func chooseStem() {
        guard canPlay else { return }
        chooseFile(prompt: "Use vocal stem", contentTypes: [.audio]) { [weak self] stem in
            guard let self, let url = self.originalURL, let track = self.track else { return }
            self.analyzeVocals(url, mix: track, stem: stem)
        }
    }

    func analyzeVocalsAgain() {
        guard canPlay, let track, let originalURL else { return }
        analyzeVocals(originalURL, mix: track, stem: nil)
    }

    private func chooseFile(
        prompt: String, contentTypes: [UTType], using action: @escaping @MainActor (URL) -> Void
    ) {
        let id = UUID()
        pickerID = id
        let panel = NSOpenPanel()
        panel.allowedContentTypes = contentTypes
        panel.allowsMultipleSelection = false
        panel.prompt = prompt
        panel.begin { [weak self] response in
            guard self?.pickerID == id, response == .OK, let url = panel.url else { return }
            action(url)
        }
    }

    func importFile(_ url: URL) {
        // A drop or Finder open supersedes any picker, even for the same URL.
        pickerID = UUID()
        pause()
        resetAnalysis()
        let id = analysisID
        importName = url.lastPathComponent
        importProgress = 0
        message = nil

        analysisTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let loaded = try HapticTrack.read(url) { fraction in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.analysisID == id else { return }
                        self.importProgress = fraction
                    }
                }
                try Task.checkCancellation()
                await self?.installMix(loaded, url: url, id: id)
            } catch {
                await self?.failAnalysis(error, id: id)
            }
        }
    }

    func cancelAnalysis() {
        resetAnalysis()
        // A cancelled replacement keeps the old mix, but its vocal task is gone.
        runQueuedLyrics()
    }

    private func resetAnalysis() {
        analysisTask?.cancel()
        analysisTask = nil
        analysisID = UUID()
        importName = nil
        enhancementStage = nil
        enhancementProgress = nil
    }

    private func installMix(_ loaded: HapticTrack, url: URL, id: UUID) {
        guard analysisID == id else { return }
        importName = nil
        track = loaded
        originalURL = url
        cancelLyrics()
        lyrics = nil
        lyricMessage = nil
        queuedLyricSetup = false
        lyricProgress = "Waiting for vocal analysis…"
        enhanced = nil
        mode = .mix
        position = 0
        loop = nil
        analyzeVocals(url, mix: loaded, stem: nil)
    }

    private func analyzeVocals(_ url: URL, mix: HapticTrack, stem: URL?) {
        resetAnalysis()
        let id = analysisID
        enhancementStage = stem == nil ? "Preparing vocal analysis" : "Reading vocal stem"
        message = nil

        analysisTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let result = try EnhancedAnalysis.read(url, mix: mix, stem: stem) { stage, fraction in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.analysisID == id else { return }
                        self.enhancementStage = stage
                        self.enhancementProgress = fraction
                    }
                }
                try Task.checkCancellation()
                await self?.installEnhancement(result, id: id)
            } catch {
                await self?.failAnalysis(error, id: id)
            }
        }
    }

    private func installEnhancement(_ result: EnhancedAnalysis, id: UUID) {
        guard analysisID == id else { return }
        resetAnalysis()
        enhanced = result
        if !isPlaying, !isConnecting { mode = preferredMode }
        if result.usedFallback { message = SeparationError.failed.localizedDescription }
        runQueuedLyrics()
    }

    private func failAnalysis(_ error: Error, id: UUID) {
        guard analysisID == id else { return }
        cancelAnalysis()
        message = error.localizedDescription
    }

    func cancelVocalAnalysis() {
        guard enhancementStage != nil else { return }
        cancelAnalysis()
    }

    func generateLyrics() {
        guard canPlay else { return }
        cancelLyrics()
        lyricMessage = nil
        if enhanced == nil, enhancementStage != nil {
            queuedLyricSetup = true
            lyricProgress = "Waiting for vocal analysis…"
        } else {
            startLyrics(allowSetup: true)
        }
    }

    func cancelLyrics() {
        lyricTask?.cancel()
        lyricTask = nil
        queuedLyricSetup = nil
        lyricID = UUID()
        lyricProgress = nil
    }

    func chooseLyricsFile() {
        guard canPlay else { return }
        chooseFile(prompt: "Use timed lyrics", contentTypes: [UTType(filenameExtension: "lrc") ?? .plainText]) { [weak self] url in
            self?.importLyrics(url)
        }
    }

    func importLyrics(_ url: URL) {
        guard canPlay, let track else { return }
        cancelLyrics()
        let id = lyricID
        lyricMessage = nil
        lyricProgress = "Reading timed lyrics…"
        lyricTask = Task.detached(priority: .userInitiated) { [weak self] in
            let result = Result { try LyricsTimeline.readLRC(url, duration: track.duration) }
            await self?.finishLyrics(result, id: id)
        }
    }

    private func runQueuedLyrics() {
        guard let allowSetup = queuedLyricSetup else { return }
        queuedLyricSetup = nil
        startLyrics(allowSetup: allowSetup)
    }

    private func startLyrics(allowSetup: Bool) {
        guard let track, let originalURL else { return }
        let id = lyricID
        let vocals = enhanced?.vocalSamples
        let locale = lyricLanguage.locale
        lyricProgress = "Preparing lyrics…"
        let report: @Sendable (String) -> Void = { [weak self] status in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.lyricID == id, self.lyricTask != nil else { return }
                self.lyricProgress = status
            }
        }
        lyricTask = Task.detached(priority: .utility) { [weak self] in
            do {
                let timeline = try await LyricTranscriber.transcribe(
                    originalURL, duration: track.duration, vocals: vocals, locale: locale, allowSetup: allowSetup, report: report
                )
                try Task.checkCancellation()
                await self?.finishLyrics(.success(timeline), id: id)
            } catch {
                await self?.finishLyrics(.failure(error), id: id)
            }
        }
    }

    private func finishLyrics(_ result: Result<LyricsTimeline, any Error>, id: UUID) {
        guard lyricID == id else { return }
        lyricTask = nil
        lyricProgress = nil
        switch result {
        case .success(let timeline):
            lyrics = timeline
            lyricMessage = nil
        case .failure(let error):
            if let failure = error as? LyricsError {
                lyricMessage = failure.localizedDescription
            } else if !(error is CancellationError) {
                lyricMessage = "Couldn’t analyze lyrics on this Mac. Try again or import an LRC file."
            }
        }
    }

    func changeMode(_ choice: PlaybackMode) {
        guard canPlay, choice == .mix || enhanced != nil else { return }
        preferredMode = choice
        guard mode != choice else { return }
        mode = choice
        if isPlaying || isConnecting { startPlayback() }
    }

    func togglePlayback() {
        if isPlaying || isConnecting {
            pause()
        } else if canPlay, let track {
            if position >= track.duration { position = 0 }
            startPlayback()
        }
    }

    func pause() {
        playbackID = UUID()
        isPlaying = false
        isConnecting = false
        playback.stop()
    }

    func stop() {
        pause()
        position = loop?.lower ?? 0
    }

    func seek(to value: Double) {
        guard let track, importName == nil else { return }
        position = min(max(0, value), track.duration)
        if let loop, position < loop.lower || position >= loop.upper {
            self.loop = nil
        }
        if isPlaying || isConnecting {
            if position < track.duration {
                startPlayback()
            } else {
                pause()
            }
        }
    }

    func toggleLoop() {
        guard canPlay, let track else { return }
        if loop != nil {
            loop = nil
        } else {
            let length = min(12, track.duration)
            let start = min(position, track.duration - length)
            position = start
            loop = PlaybackRange(lower: start, upper: start + length)
        }
        if isPlaying || isConnecting { startPlayback() }
    }

    func replayPassage() {
        guard canPlay, let loop else { return }
        position = loop.lower
        startPlayback()
    }

    func dismissMessage() { message = nil }

    func beginTuning() {
        pause()
        tuningMessage = nil
    }

    func endTuning() {
        tuningID = UUID()
        playback.stop()
    }

    func previewBand(_ band: ToneBand) {
        let id = UUID()
        tuningID = id
        tuningMessage = nil
        playback.preview(band, output: output, intensity: Float(intensity), profile: toneProfile) { [weak self] event in
            if case .failed(let message) = event {
                DispatchQueue.main.async { [weak self] in
                    if self?.tuningID == id { self?.tuningMessage = message }
                }
            }
        }
    }

    func changeGain(_ band: ToneBand, to decibels: Double) {
        toneProfile.decibels[band.rawValue] = Float(min(0, max(-12, decibels)))
        saveProfile()
    }

    func resetProfile() {
        toneProfile = ToneProfile()
        saveProfile()
    }

    private func saveProfile() {
        let values = (0..<3).map { Double(toneProfile.decibels[$0]) }
        defaults.set(values, forKey: "toneProfile." + output.rawValue)
    }

    private func loadProfile(for output: TrackpadOutput) -> ToneProfile {
        guard let values = defaults.array(forKey: "toneProfile." + output.rawValue) as? [Double],
              values.count == 3, values.allSatisfy(\.isFinite) else { return ToneProfile() }
        return ToneProfile(decibels: SIMD3(values.map { Float(min(0, max(-12, $0))) }))
    }

    private func startPlayback() {
        let selected: HapticTrack?
        switch mode {
        case .mix: selected = track
        case .clarity: selected = enhanced?.clarity
        case .vocals: selected = enhanced?.vocals
        }
        guard let selected else { return }
        let id = UUID()
        playbackID = id
        message = nil
        isConnecting = !isPlaying
        playback.play(selected, from: position, output: output, intensity: Float(intensity),
                      profile: toneProfile, loop: loop) { [weak self] event in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.playbackID == id else { return }
                self.isConnecting = false
                switch event {
                case .playing(let position):
                    self.position = position
                    self.isPlaying = true
                case .finished:
                    self.position = selected.duration
                    self.isPlaying = false
                case .failed(let message):
                    self.message = message
                    self.isPlaying = false
                }
            }
        }
    }
}
