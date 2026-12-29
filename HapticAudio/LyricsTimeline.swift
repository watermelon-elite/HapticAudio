import Foundation

struct LyricLine: Sendable {
    let start: Double
    let end: Double
    let text: String
}

struct LyricsTimeline: Sendable {
    enum Source: Sendable {
        case vocals, mix, lrc

        var label: String {
            switch self {
            case .vocals: "Estimated from vocals"
            case .mix: "Estimated from original mix"
            case .lrc: "Synced lyrics"
            }
        }
    }

    let source: Source
    let lines: [LyricLine]

    init(_ cues: [LyricLine], duration: Double, source: Source) throws {
        let ordered = cues.filter {
            $0.start.isFinite && $0.end.isFinite && $0.start < duration && $0.end > max(0, $0.start)
        }.sorted { $0.start < $1.start }
        var lines: [LyricLine] = []
        for index in ordered.indices {
            let cue = ordered[index]
            let nextStart = index + 1 < ordered.count ? ordered[index + 1].start : duration
            let start = max(0, cue.start)
            let end = min(duration, cue.end, nextStart)
            let text = cue.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if end > start, !text.isEmpty {
                lines.append(LyricLine(start: start, end: end, text: text))
            }
        }
        guard !lines.isEmpty else { throw LyricsError.noWords }
        self.lines = lines
        self.source = source
    }

    func context(at position: Double) -> (previous: LyricLine?, current: LyricLine?, next: LyricLine?) {
        var lower = 0
        var upper = lines.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if lines[middle].start <= position { lower = middle + 1 } else { upper = middle }
        }
        let current = lower > 0 && position < lines[lower - 1].end ? lines[lower - 1] : nil
        let previous = lower - (current == nil ? 1 : 2)
        return (previous >= 0 ? lines[previous] : nil, current, lower < lines.count ? lines[lower] : nil)
    }

    static func readLRC(_ url: URL, duration: Double) throws -> LyricsTimeline {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, size < 2_000_000 else {
            throw LyricsError.invalidLRC
        }
        let data = try Data(contentsOf: url)
        guard let contents = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .utf16) else { throw LyricsError.invalidLRC }
        return try parseLRC(contents, duration: duration)
    }

    static func parseLRC(_ contents: String, duration: Double) throws -> LyricsTimeline {
        let timeTag = try NSRegularExpression(pattern: #"\[(\d{1,4}):(\d{2})(?:[.:](\d{1,3}))?\]"#)
        let offsetTag = try NSRegularExpression(pattern: #"\[offset:\s*([+-]?\d+)\s*\]"#, options: .caseInsensitive)
        let offset = offsetTag.firstMatch(in: contents, range: NSRange(contents.startIndex..., in: contents))
            .flatMap { Range($0.range(at: 1), in: contents) }
            .flatMap { Double(contents[$0]) }.map { $0 / 1_000 } ?? 0
        var entries: [(time: Double, text: String)] = []
        for row in contents.split(whereSeparator: \.isNewline) {
            let line = String(row).trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\u{FEFF}")))
            let tags = timeTag.matches(in: line, range: NSRange(line.startIndex..., in: line))
            var end = line.startIndex
            var times: [Double] = []
            for tag in tags {
                guard let range = Range(tag.range, in: line), range.lowerBound == end,
                      let minute = Range(tag.range(at: 1), in: line).flatMap({ Double(line[$0]) }),
                      let second = Range(tag.range(at: 2), in: line).flatMap({ Double(line[$0]) }),
                      second < 60 else { break }
                let fraction = Range(tag.range(at: 3), in: line).flatMap { Double("0." + line[$0]) } ?? 0
                times.append(minute * 60 + second + fraction - offset)
                end = range.upperBound
            }
            let text = String(line[end...]).trimmingCharacters(in: .whitespacesAndNewlines)
            for time in times { entries.append((time, text)) }
        }
        var combined: [(time: Double, text: String)] = []
        for entry in entries.sorted(by: { $0.time < $1.time }) {
            if let previous = combined.last, previous.time == entry.time {
                if !entry.text.isEmpty, previous.text != entry.text {
                    combined[combined.count - 1].text = previous.text.isEmpty ? entry.text : previous.text + "\n" + entry.text
                }
            } else {
                combined.append(entry)
            }
        }
        let lines = combined.enumerated().map { index, entry in
            let end = index + 1 < combined.count ? combined[index + 1].time : min(duration, entry.time + 8)
            return LyricLine(start: entry.time, end: end, text: entry.text)
        }
        do {
            return try LyricsTimeline(lines, duration: duration, source: .lrc)
        } catch LyricsError.noWords {
            throw LyricsError.invalidLRC
        }
    }
}

enum LyricsError: LocalizedError {
    case requiresAction
    case modelNeeded
    case unsupportedLanguage
    case unavailable
    case denied
    case noWords
    case invalidLRC

    var errorDescription: String? {
        switch self {
        case .requiresAction: "Generate timed lyrics from this audio."
        case .modelNeeded: "Generate Lyrics to download the local language model."
        case .unsupportedLanguage: "On-device recognition is unavailable for this language."
        case .unavailable: "On-device recognition is unavailable on this Mac."
        case .denied: "Enable Speech Recognition for Haptic Audio in Privacy & Security to generate lyrics."
        case .noWords: "Couldn’t recognize enough words. Try another language or import timed lyrics."
        case .invalidLRC: "This LRC file has no valid timed lyrics for the song."
        }
    }
}

struct TimedLyricText: Sendable {
    let text: String
    let start: Double
    let end: Double

    // Keep phrases short enough to read at a glance and leave gaps between phrases.
    static func lines(from fragments: [TimedLyricText]) -> [LyricLine] {
        var result: [LyricLine] = []
        var start: Double?
        var end = 0.0
        var text = ""
        for fragment in fragments where fragment.start.isFinite && fragment.end.isFinite && fragment.end > fragment.start {
            let next = fragment.text
            guard !next.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let current = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let first = start,
               fragment.start - end > 0.62 || fragment.end - first > 4.7 ||
               current.count + next.count > 66 || current.last.map({ ".!?。！？".contains($0) }) == true {
                result.append(LyricLine(start: first, end: end + 0.24, text: current))
                start = nil
                text = ""
            }
            if start == nil { start = fragment.start; end = fragment.start }
            text += next
            end = max(end, fragment.end)
        }
        if let start { result.append(LyricLine(start: start, end: end + 0.24, text: text)) }
        return result
    }
}

enum LyricLanguage: String, CaseIterable, Identifiable {
    case system = ""
    case english = "en-US"
    case japanese = "ja-JP"
    case spanish = "es-ES"
    case french = "fr-FR"
    case german = "de-DE"
    case korean = "ko-KR"
    case mandarin = "zh-CN"

    var id: Self { self }
    var locale: Locale { self == .system ? .current : Locale(identifier: rawValue) }
    var label: String {
        switch self {
        case .system: "System language"
        case .english: "English"
        case .japanese: "Japanese"
        case .spanish: "Spanish"
        case .french: "French"
        case .german: "German"
        case .korean: "Korean"
        case .mandarin: "Mandarin"
        }
    }
}
