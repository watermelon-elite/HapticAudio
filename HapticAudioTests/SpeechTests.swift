import XCTest
@testable import Haptic_Audio

final class SpeechTests: XCTestCase {
    @MainActor
    func testChatDoesNotForwardMessagesOnRedirect() async throws {
        let endpoint = try XCTUnwrap(URL(string: "https://example.com/chat"))
        let destination = try XCTUnwrap(URL(string: "https://example.org/chat"))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: endpoint)
        let response = try XCTUnwrap(HTTPURLResponse(url: endpoint, statusCode: 307, httpVersion: nil,
                                                     headerFields: ["Location": destination.absoluteString]))
        let redirect = await ChatEndpointDelegate().urlSession(
            session, task: task, willPerformHTTPRedirection: response, newRequest: URLRequest(url: destination)
        )
        XCTAssertNil(redirect)
    }

    @MainActor
    func testEndpointValidationMatchesSettings() {
        XCTAssertNotNil(ChatReply.endpointURL(" https://example.com/v1/chat/completions "))
        XCTAssertNotNil(ChatReply.endpointURL("http://localhost:11434/v1/chat/completions"))
        XCTAssertNotNil(ChatReply.endpointURL("http://[::1]:11434/v1/chat/completions"))
        XCTAssertNil(ChatReply.endpointURL("http://example.com"))
        XCTAssertNil(ChatReply.endpointURL("https://name:password@example.com"))
        XCTAssertNil(ChatReply.endpointURL("file:///tmp/chat"))
        XCTAssertNil(ChatReply.endpointURL("https://"))
    }

    func testEffectEnvelopesAreFiniteAndBounded() {
        for effect in HapticEffect.allCases {
            let track = effect.track
            XCTAssertEqual(track.duration, Double(track.frames.count) * track.frameInterval, accuracy: 0.0001)
            XCTAssertTrue(track.frames.contains { $0.level > 0 })
            for frame in track.frames {
                XCTAssertTrue((0...1).contains(frame.level))
                if frame.level > 0 {
                    XCTAssertTrue(frame.frequencies[0] > 0)
                    XCTAssertEqual(frame.strengths.sum(), 1)
                }
            }
        }
    }

    @MainActor
    func testPartialPhrasesAreEmittedOnceWithCharacterOffsets() async {
        let (phrases, stream) = AsyncStream<ChatModel.Phrase>.makeStream()
        var offset = 0
        ChatModel.queuePhrases(in: "  Hi 👋🏽. One", offset: &offset, finishing: false, stream: stream)
        XCTAssertEqual(offset, 7)
        ChatModel.queuePhrases(in: "  Hi 👋🏽. One more.\n\n  End", offset: &offset, finishing: true, stream: stream)
        stream.finish()
        var result: [ChatModel.Phrase] = []
        for await phrase in phrases { result.append(phrase) }
        XCTAssertEqual(result.map(\.text), ["Hi 👋🏽.", "One more.", "End"])
        XCTAssertEqual(result.map(\.start), [2, 8, 21])
        XCTAssertEqual(result.last?.end, offset)
    }

    @MainActor
    func testPastedTextWithoutSpacesIsSplitWithoutLoss() async {
        let (phrases, stream) = AsyncStream<ChatModel.Phrase>.makeStream()
        let pasted = String(repeating: "字", count: 501)
        var offset = 0
        ChatModel.queuePhrases(in: pasted, offset: &offset, finishing: true, stream: stream)
        stream.finish()
        var joined = ""
        for await phrase in phrases {
            XCTAssertLessThanOrEqual(phrase.text.count, 200)
            XCTAssertEqual(phrase.start, joined.count)
            joined += phrase.text
        }
        XCTAssertEqual(joined, pasted)
    }

    @MainActor
    func testLocalPlaybackAndClearingPreserveUnsentDraft() throws {
        // Stop on the same actor turn, before any task can synthesize or touch the motor.
        let chat = ChatModel(player: PlayerModel())
        chat.draft = "Unsent"
        chat.speak("  \n  ")
        XCTAssertEqual(chat.phase, .ready)
        chat.speak("Private text")
        XCTAssertEqual(chat.phase, .replying)
        XCTAssertEqual(chat.speechProgress, 0)
        chat.stop()
        XCTAssertTrue(chat.displayMessages.isEmpty)
        XCTAssertNil(chat.speechProgress)

        chat.playEffect(.ripple)
        XCTAssertEqual(chat.currentEffect, .ripple)
        chat.stop()
        XCTAssertNil(chat.currentEffect)
        chat.previewVoice()
        chat.stop()
        let sample = try XCTUnwrap(chat.displayMessages.first)
        chat.replay(sample)
        XCTAssertEqual(chat.phase, .replying)
        chat.stop()
        chat.clearConversation()
        XCTAssertTrue(chat.displayMessages.isEmpty)
        XCTAssertEqual(chat.draft, "Unsent")
        chat.replay(sample)
        XCTAssertEqual(chat.phase, .ready)
    }
}
