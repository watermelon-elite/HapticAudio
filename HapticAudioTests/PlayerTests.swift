import AVFoundation
import XCTest
@testable import Haptic_Audio

final class PlayerTests: XCTestCase {
    @MainActor
    func testRestoresOutputLanguageAndZeroIntensity() {
        let defaults = PlayerTestDefaults()
        let player = PlayerModel(defaults: defaults)
        XCTAssertEqual(player.output, .builtIn)
        XCTAssertEqual(player.lyricLanguage, .system)
        XCTAssertEqual(player.intensity, 0.8)
        XCTAssertTrue(defaults.values.isEmpty)

        player.output = .external
        player.lyricLanguage = .japanese
        player.intensity = 0
        let restored = PlayerModel(defaults: defaults)
        XCTAssertEqual(restored.output, .external)
        XCTAssertEqual(restored.lyricLanguage, .japanese)
        XCTAssertEqual(restored.intensity, 0)
    }

    @MainActor
    func testInvalidPreferencesAndIntensityBounds() {
        let defaults = PlayerTestDefaults()
        defaults.values = ["player.output": "unknown", "player.lyricLanguage": "unknown", "player.intensity": Double.nan]
        let player = PlayerModel(defaults: defaults)
        XCTAssertEqual(player.output, .builtIn)
        XCTAssertEqual(player.lyricLanguage, .system)
        XCTAssertEqual(player.intensity, 0.8)
        player.intensity = 1.5
        XCTAssertEqual(player.intensity, 1)
        XCTAssertEqual(PlayerModel(defaults: defaults).intensity, 1)
        defaults.values["player.intensity"] = -0.1
        XCTAssertEqual(PlayerModel(defaults: defaults).intensity, 0)
    }

    @MainActor
    func testTuningIsIndependentForEachOutput() {
        let defaults = PlayerTestDefaults()
        let player = PlayerModel(defaults: defaults)
        player.changeGain(.low, to: -6)
        player.output = .external
        XCTAssertEqual(player.toneProfile.decibels, .zero)
        player.changeGain(.high, to: -20)

        let restored = PlayerModel(defaults: defaults)
        XCTAssertEqual(restored.toneProfile.decibels, SIMD3(0, 0, -12))
        restored.resetProfile()
        restored.output = .builtIn
        XCTAssertEqual(restored.toneProfile.decibels, SIMD3(-6, 0, 0))
        restored.output = .external
        XCTAssertEqual(restored.toneProfile.decibels, .zero)
    }

    @MainActor
    func testInvalidSavedToneBands() {
        let defaults = PlayerTestDefaults()
        let key = "toneProfile." + TrackpadOutput.builtIn.rawValue
        defaults.values[key] = [-18.0, -2.5, 4.0]
        XCTAssertEqual(PlayerModel(defaults: defaults).toneProfile.decibels, SIMD3(-12, -2.5, 0))
        for invalid in [[-6.0], [-6.0, Double.infinity, -2.0]] {
            defaults.values[key] = invalid
            XCTAssertEqual(PlayerModel(defaults: defaults).toneProfile.decibels, .zero)
        }
    }

    func testLoopWrapsAtUpperBoundaryWithoutLosingOvershoot() {
        let loop = PlaybackRange(lower: 5.5, upper: 17.5)
        XCTAssertEqual(loop.position(17.25), 17.25)
        XCTAssertEqual(loop.position(17.5), 5.5)
        XCTAssertEqual(loop.position(41.75), 5.75)
    }

    func testTimelineContextWhileSeekingAcrossAGapAndLooping() throws {
        let timeline = try LyricsTimeline.parseLRC("[00:01]A\n[00:03]\n[00:05]B", duration: 7)
        XCTAssertEqual(timeline.context(at: 5).current?.text, "B")
        let gap = timeline.context(at: 3)
        XCTAssertNil(gap.current)
        XCTAssertEqual(gap.previous?.text, "A")
        XCTAssertEqual(gap.next?.text, "B")
        XCTAssertNil(timeline.context(at: 7).current)
        let loop = PlaybackRange(lower: 1, upper: 7)
        XCTAssertEqual(timeline.context(at: loop.position(7)).current?.text, "A")
    }

    func testVocalStemLengthToleranceAndPartialFrame() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: Double(AnalysisPCM.rate), channels: 1))
        let count = 4_097
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
        buffer.frameLength = buffer.frameCapacity
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for i in 0..<count { samples[i] = 0.25 * sin(Float(i) * 0.17) }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)

        let boundary = count + AnalysisPCM.rate / 8
        XCTAssertThrowsError(try AnalysisPCM(url, readStereo: false, expectedSampleCount: boundary + 1)) {
            XCTAssertEqual($0 as? SeparationError, .stemLength)
        }
        let pcm = try AnalysisPCM(url, readStereo: false, expectedSampleCount: boundary)
        let separated = try RepetitionSeparator.separate(pcm) { _ in }
        XCTAssertEqual(separated.count, count)
        XCTAssertTrue(separated.allSatisfy(\.isFinite))
    }
}

// Exercise the same getters and setters as the app without writing any preferences to disk.
private final class PlayerTestDefaults: UserDefaults {
    var values: [String: Any] = [:]
    override func object(forKey key: String) -> Any? { values[key] }
    override func string(forKey key: String) -> String? { values[key] as? String }
    override func array(forKey key: String) -> [Any]? { values[key] as? [Any] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Double, forKey key: String) { values[key] = value }
}
