import Foundation
import Observation

@MainActor
@Observable
final class ChatModel {
    enum Phase { case ready, preparing, listening, finalizing, replying }

    struct Phrase: Sendable, Equatable {
        let text: String
        let start: Int
        var end: Int { start + text.count }
    }

    private(set) var phase: Phase = .ready
    private(set) var messages: [ChatMessage] = []
    private(set) var voicePreview: ChatMessage?
    private(set) var live = LiveTranscript()
    private(set) var activePhrase: Phrase?
    private(set) var activeMessage: UUID?
    private(set) var speechProgress: Double?
    private(set) var speechLevel: Float = 0
    private(set) var currentEffect: HapticEffect?
    var speechRate: Float = 0.44
    private(set) var preparation = "Preparing Moonshine…"
    private(set) var error: String?
    var draft = ""

    @ObservationIgnored private let player: PlayerModel
    @ObservationIgnored private let microphone = MicrophoneCapture()
    @ObservationIgnored private let decoder = MoonshineDecoder()
    @ObservationIgnored private let synthesis = HapticSpeechSynthesizer()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var operation = UUID()
    @ObservationIgnored private var streamingReply: UUID?
    @ObservationIgnored private var playing: (id: UUID, continuation: CheckedContinuation<Void, any Error>)?

    init(player: PlayerModel) { self.player = player }

    var displayMessages: [ChatMessage] { voicePreview.map { messages + [$0] } ?? messages }
    var canSend: Bool { phase == .ready && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var status: String {
        switch phase {
        case .ready: "READY"
        case .preparing: preparation
        case .listening: "LISTENING"
        case .finalizing: "FINALIZING"
        case .replying:
            if currentEffect != nil { "PLAYING" }
            else if activePhrase != nil { "SPEAKING" }
            else { speechProgress == nil ? "THINKING" : "PREPARING VOICE" }
        }
    }

    func listen() {
        guard phase == .ready else { return }
        voicePreview = nil
        phase = .preparing
        preparation = "Preparing Moonshine…"
        error = nil
        live = LiveTranscript()
        let existingDraft = draft
        let id = begin()
        task = Task { [weak self] in
            guard let self, self.operation == id else { return }
            do {
                try await self.decoder.prepare { [weak self] value in
                    await self?.reportPreparation(value, id: id)
                }
                try Task.checkCancellation()
                self.preparation = "Waiting for microphone access…"
                try await MicrophoneCapture.requestAccess()
                try await self.decoder.start(id: id)
                try Task.checkCancellation()
                let audio = try self.microphone.start()
                self.phase = .listening

                for try await buffer in audio {
                    try Task.checkCancellation()
                    if let transcript = try await self.decoder.add(buffer, id: id), self.operation == id {
                        self.live = transcript
                    }
                }
                try Task.checkCancellation()
                let transcript = try await self.decoder.finish(id: id)
                guard self.operation == id else { return }
                self.draft = [existingDraft, transcript.text].filter { !$0.isEmpty }.joined(separator: " ")
                if transcript.text.isEmpty { self.error = "Moonshine didn’t catch any speech. Try Talk again." }
            } catch {
                await self.decoder.abort(id: id)
                guard self.operation == id else { return }
                self.microphone.stop()
                self.draft = [existingDraft, self.live.text].filter { !$0.isEmpty }.joined(separator: " ")
                if !(error is CancellationError) { self.error = error.localizedDescription }
            }
            guard self.operation == id else { return }
            self.live = LiveTranscript()
            self.phase = .ready
            self.task = nil
        }
    }

    func stopListening() {
        guard phase == .listening else { return }
        phase = .finalizing
        microphone.stop()
    }

    func send() {
        guard canSend else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        draft = ""
        voicePreview = nil
        error = nil
        phase = .replying

        let user = ChatMessage(role: .user, content: text)
        let reply = ChatMessage(role: .assistant, content: "")
        messages.append(user)
        let history = messages
        messages.append(reply)
        streamingReply = reply.id
        let replyIndex = messages.count - 1
        let id = begin()

        task = Task { [weak self] in
            guard let self, self.operation == id else { return }
            let (phrases, stream) = AsyncStream<Phrase>.makeStream()
            async let playback: Void = self.playPhrases(phrases, message: reply.id, operation: id)
            var spokenCharacters = 0

            do {
                try await ChatReply.generate(messages: history) { snapshot in
                    guard self.operation == id else { return }
                    self.messages[replyIndex].content = snapshot
                    Self.queuePhrases(in: snapshot, offset: &spokenCharacters, finishing: false, stream: stream)
                }
                try Task.checkCancellation()
                guard self.operation == id else { throw CancellationError() }
                let complete = self.messages[replyIndex].content
                guard !complete.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ChatReply.Failure.emptyReply
                }
                Self.queuePhrases(in: complete, offset: &spokenCharacters, finishing: true, stream: stream)
            } catch {
                if self.operation == id {
                    if !(error is CancellationError) { self.error = error.localizedDescription }
                    if self.messages[replyIndex].content.allSatisfy(\.isWhitespace) {
                        self.messages.removeLast(2)
                        self.draft = text
                    }
                }
            }

            stream.finish()
            await playback
            guard self.operation == id else { return }
            self.finishOperation()
        }
    }

    /// Speaks locally without adding the text to the conversation or sending it to a model.
    func speak(_ text: String) {
        guard phase == .ready, !text.allSatisfy(\.isWhitespace) else { return }
        startLocalSpeech(text, message: nil)
    }

    func playEffect(_ effect: HapticEffect) {
        guard phase == .ready else { return }
        currentEffect = effect
        let id = beginLocalPlayback()
        task = Task { [weak self] in
            guard let self, self.operation == id else { return }
            do {
                try await self.play(effect.track)
            } catch {
                guard self.operation == id else { return }
                if !(error is CancellationError) { self.error = error.localizedDescription }
            }
            guard self.operation == id else { return }
            self.finishOperation()
        }
    }

    func replay(_ message: ChatMessage) {
        guard phase == .ready, let stored = displayMessages.first(where: { $0.id == message.id }),
              !stored.content.allSatisfy(\.isWhitespace) else { return }
        startLocalSpeech(stored.content, message: stored.id)
    }

    func clearConversation() {
        guard phase == .ready else { return }
        messages.removeAll()
        voicePreview = nil
        error = nil
    }

    func dismissError() { error = nil }

    func previewVoice() {
        guard phase == .ready else { return }
        let text = "Hello. Can you hear me through the trackpad?"
        let sample = ChatMessage(role: .assistant, content: text)
        voicePreview = sample
        startLocalSpeech(text, message: sample.id)
    }

    private func beginLocalPlayback() -> UUID {
        phase = .replying
        error = nil
        speechProgress = 0
        return begin()
    }

    private func startLocalSpeech(_ text: String, message: UUID?) {
        let id = beginLocalPlayback()
        task = Task { [weak self] in
            guard let self, self.operation == id else { return }
            let (phrases, stream) = AsyncStream<Phrase>.makeStream()
            var offset = 0
            Self.queuePhrases(in: text, offset: &offset, finishing: true, stream: stream)
            stream.finish()
            await self.playPhrases(phrases, message: message, operation: id, totalCharacters: offset)
            guard self.operation == id else { return }
            self.finishOperation()
        }
    }

    private func finishOperation() {
        streamingReply = nil
        currentEffect = nil
        clearSpeechIndicators()
        phase = .ready
        task = nil
    }

    private func clearSpeechIndicators() {
        activePhrase = nil
        activeMessage = nil
        speechProgress = nil
        speechLevel = 0
    }

    func stop() {
        guard phase != .ready else { return }
        if phase == .listening || phase == .finalizing {
            draft = [draft, live.text].filter { !$0.isEmpty }.joined(separator: " ")
        }
        if let last = messages.last, last.id == streamingReply,
           last.content.allSatisfy(\.isWhitespace), messages.count >= 2 {
            draft = messages[messages.count - 2].content
            messages.removeLast(2)
        }
        operation = UUID()
        task?.cancel()
        microphone.stop()
        synthesis.stop()
        if let playing { cancelPlayback(playing.id) }
        live = LiveTranscript()
        finishOperation()
    }

    func setOutput(_ output: TrackpadOutput) {
        guard player.output != output else { return }
        stop()
        error = nil
        player.output = output
    }

    private func begin() -> UUID {
        operation = UUID()
        return operation
    }

    private func reportPreparation(_ value: String, id: UUID) {
        if operation == id { preparation = value }
    }

    private func playPhrases(
        _ phrases: AsyncStream<Phrase>, message: UUID?, operation id: UUID, totalCharacters: Int? = nil
    ) async {
        do {
            for await phrase in phrases {
                try Task.checkCancellation()
                guard operation == id else { return }
                // For a streaming reply only the current phrase's length is known.
                let count = Double(phrase.text.count)
                let length = totalCharacters.map(Double.init) ?? count
                let start = totalCharacters == nil ? 0 : Double(phrase.start)
                let progress = (start / length)...((start + count) / length)
                speechProgress = progress.lowerBound
                let track = try await synthesis.render(phrase.text, rate: speechRate)
                try Task.checkCancellation()
                guard operation == id else { return }
                activeMessage = message
                activePhrase = phrase
                try await play(track, progress: progress)
                guard operation == id else { return }
                speechLevel = 0
                activePhrase = nil
                activeMessage = nil
                if totalCharacters == nil { speechProgress = nil }
            }
        } catch {
            guard operation == id else { return }
            clearSpeechIndicators()
            if !(error is CancellationError) { self.error = error.localizedDescription }
        }
    }

    private func play(_ track: HapticTrack, progress: ClosedRange<Double> = 0...1) async throws {
        guard !track.frames.isEmpty, track.duration > 0, track.frameInterval > 0 else {
            throw HapticSpeechSynthesizer.SpeechFailure.noAudio
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                playing = (id, continuation)
                player.playback.play(track, from: 0, output: player.output, intensity: Float(player.intensity),
                                     profile: player.toneProfile, loop: nil) { [weak self] event in
                    DispatchQueue.main.async {
                        guard let self, let playing = self.playing, playing.id == id else { return }
                        switch event {
                        case .playing(let position):
                            let fraction = min(1, position / track.duration)
                            self.speechProgress = progress.lowerBound + (progress.upperBound - progress.lowerBound) * fraction
                            // Report a short peak so brief taps between playback updates are visible.
                            let index = min(Int(position / track.frameInterval), track.frames.count - 1)
                            let first = max(0, index - Int(0.060 / track.frameInterval))
                            let peak = track.frames[first...index].reduce(Float.zero) { max($0, $1.level) }
                            self.speechLevel = min(1, peak * Float(self.player.intensity))
                        case .finished:
                            self.playing = nil
                            playing.continuation.resume()
                        case .failed(let description):
                            self.playing = nil
                            playing.continuation.resume(throwing: HapticReplyFailure(errorDescription: description))
                        }
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelPlayback(id) }
        }
    }

    private func cancelPlayback(_ id: UUID) {
        guard let playing, playing.id == id else { return }
        self.playing = nil
        player.playback.stop()
        playing.continuation.resume(throwing: CancellationError())
    }

    static func queuePhrases(
        in text: String, offset: inout Int, finishing: Bool, stream: AsyncStream<Phrase>.Continuation
    ) {
        guard offset < text.count else { return }
        var head = text.index(text.startIndex, offsetBy: offset)

        func emit(through end: String.Index) {
            let piece = text[head..<end]
            if let first = piece.firstIndex(where: { !$0.isWhitespace }),
               let last = piece.lastIndex(where: { !$0.isWhitespace }) {
                let start = offset + text.distance(from: head, to: first)
                stream.yield(Phrase(text: String(piece[first...last]), start: start))
            }
            offset += text.distance(from: head, to: end)
            head = end
        }

        var index = head
        var characters = 0
        while index < text.endIndex {
            let next = text.index(after: index)
            characters += 1
            // Bound the render size even when a pasted URL or a script has no spaces.
            let sentenceEnd = next < text.endIndex && ".!?".contains(text[index]) && text[next].isWhitespace
            if sentenceEnd || text[index].isNewline || characters >= 200 ||
               (characters >= 155 && text[index].isWhitespace) {
                emit(through: next)
                characters = 0
            }
            index = next
        }
        if finishing, head < text.endIndex { emit(through: text.endIndex) }
    }
}

private struct HapticReplyFailure: LocalizedError {
    let errorDescription: String?
}
