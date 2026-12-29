import SwiftUI

struct PlayerView: View {
    @Bindable var player: PlayerModel
    let palette: Palette
    @State private var isDropTargeted = false
    @State private var isSeeking = false
    @State private var seekPosition: Double?
    @AppStorage("music.showLyrics") private var showLyrics = false

    private var playhead: Double { seekPosition ?? player.position }

    var body: some View {
        VStack(spacing: 15) {
            if let name = player.importName {
                VStack(spacing: 14) {
                    caption("ANALYZING AUDIO")
                    Text(name).lineLimit(1).truncationMode(.middle)
                    ProgressView(value: player.importProgress)
                        .frame(width: 198)
                        .accessibilityLabel("Audio analysis")
                    Button("Cancel", action: player.cancelAnalysis)
                        .buttonStyle(InstrumentButton(palette: palette))
                }
                .padding(18)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let track = player.track {
                trackHeader(track)
                if showLyrics {
                    lyricsPanel
                        .frame(minHeight: 122)
                        .background(palette.surface, in: .rect(cornerRadius: 12))
                } else {
                    waveform(track)
                }
                timeline
                transport
                comparison
            } else {
                emptyPlayer
            }
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 14)
                    .fill(palette.accent.opacity(0.10))
                    .strokeBorder(palette.accent, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first, url.isFileURL else { return false }
            if url.pathExtension.lowercased() == "lrc" {
                guard player.canPlay else { return false }
                showLyrics = true
                player.importLyrics(url)
            } else {
                player.importFile(url)
            }
            return true
        } isTargeted: { isDropTargeted = $0 }
        .onChange(of: player.importName) { _, _ in
            isSeeking = false
            seekPosition = nil
        }
    }

    private var emptyPlayer: some View {
        VStack(spacing: 14) {
            Image(systemName: "waveform")
                .font(.system(size: 50, weight: .semibold))
                .foregroundStyle(Palette.signal)
                .accessibilityHidden(true)
            Text(isDropTargeted ? "Release to open" : "Drop an audio file here")
                .font(.system(size: 23, weight: .semibold))
            Text("Play music through your trackpad and follow synced lyrics.")
                .foregroundStyle(.white.opacity(0.75))
            Button(action: player.chooseFile) {
                Label("Open audio…", systemImage: "folder")
            }
            .buttonStyle(InstrumentButton(palette: palette, primary: true))
            .help("Open audio (⌘O)")
            .padding(.vertical, 6)
            caption("MP3   WAV   M4A   AIFF   FLAC").foregroundStyle(.white.opacity(0.68))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(.white)
        .background(Palette.display, in: .rect(cornerRadius: 15))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(.white.opacity(0.24), style: StrokeStyle(lineWidth: 1, dash: [4, 5]))
                .padding(10)
                .allowsHitTesting(false)
        }
    }

    private func trackHeader(_ track: HapticTrack) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(track.name)
                    .font(.system(size: 18, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(track.name)
                caption([track.format, status].filter { !$0.isEmpty }.joined(separator: "  ·  "))
                    .foregroundStyle(palette.muted)
            }
            Spacer(minLength: 10)
            if showLyrics { lyricMenu }
            Button {
                showLyrics.toggle()
            } label: {
                Label(showLyrics ? "Waveform" : "Lyrics", systemImage: showLyrics ? "waveform" : "quote.bubble")
            }
            .buttonStyle(InstrumentButton(palette: palette))
            Button("Change file", action: player.chooseFile)
                .buttonStyle(InstrumentButton(palette: palette))
        }
    }

    private func waveform(_ track: HapticTrack) -> some View {
        GeometryReader { geometry in
            let inset = 18.0
            let width = max(1, geometry.size.width - 2 * inset)
            let position: (CGFloat) -> Double = { x in
                min(1, max(0, (x - inset) / width)) * track.duration
            }
            Canvas { context, size in
                let mid = size.height * 0.5
                let head = inset + width * playhead / track.duration

                var grid = Path()
                for x in stride(from: inset, through: size.width - inset, by: 8.0) {
                    for y in stride(from: 14.0, to: size.height - 12, by: 8.0) {
                        grid.addRect(CGRect(x: x, y: y, width: 1.5, height: 1.5))
                    }
                }
                context.fill(grid, with: .color(.white.opacity(0.12)))

                if let loop = player.loop {
                    let start = inset + width * loop.lower / track.duration
                    let end = inset + width * loop.upper / track.duration
                    let band = CGRect(x: start, y: 0, width: end - start, height: size.height)
                    context.fill(Path(band), with: .color(Palette.signal.opacity(0.20)))
                    context.stroke(Path(band), with: .color(Palette.signal), lineWidth: 1)
                }
                var played = Path()
                var upcoming = Path()
                let step = width / Double(max(track.waveform.count, 1))
                let bar = max(1, min(4, step * 0.65))
                for (index, sample) in track.waveform.enumerated() {
                    let x = inset + (Double(index) + 0.5) * step
                    let height = max(2, Double(sample) * (size.height - 42))
                    let rect = CGRect(x: x - bar / 2, y: mid - height / 2, width: bar, height: height)
                    if x < head { played.addRect(rect) } else { upcoming.addRect(rect) }
                }
                context.fill(played, with: .color(Palette.signal))
                context.fill(upcoming, with: .color(.white.opacity(0.74)))
                context.fill(Path(CGRect(x: head - 1, y: 10, width: 2, height: size.height - 20)),
                             with: .color(Palette.signal))
            }
            .background(Palette.display, in: .rect(cornerRadius: 12))
            .clipShape(.rect(cornerRadius: 12))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { seekPosition = position($0.location.x) }
                .onEnded {
                    player.seek(to: position($0.location.x))
                    seekPosition = nil
                })
            .help("Click or drag to seek. Move outside the loop to clear it.")
            .accessibilityHidden(true)
        }
        .frame(minHeight: 122)
    }

    private var lyricMenu: some View {
        Menu {
            if player.lyricProgress != nil {
                Button("Cancel Lyric Analysis", action: player.cancelLyrics)
            } else {
                Button(player.lyrics == nil ? "Generate Lyrics" : "Transcribe Again", action: player.generateLyrics)
            }
            Button("Import Timed Lyrics…", action: player.chooseLyricsFile)
            Picker("Transcription language", selection: $player.lyricLanguage) {
                ForEach(LyricLanguage.allCases) { language in
                    Text(language.label).tag(language)
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 14))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("Lyrics options")
        .help("Generate lyrics, import an LRC file, or choose a transcription language")
    }

    private var lyricsPanel: some View {
        Group {
            if let lyrics = player.lyrics {
                let lines = lyrics.context(at: playhead)
                VStack(spacing: 2) {
                    Text(player.lyricProgress ?? player.lyricMessage ?? lyrics.source.label)
                        .foregroundStyle(palette.muted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                    Text(lines.previous?.text ?? " ")
                        .lineLimit(1)
                        .accessibilityHidden(true)
                        .foregroundStyle(palette.muted)
                        .font(.system(size: 11, design: .monospaced))
                    Text(lines.current?.text ?? "♪")
                        .lineLimit(2)
                        .foregroundStyle(lines.current == nil ? palette.muted : palette.ink)
                        .font(.system(size: 19, weight: .semibold, design: .monospaced))
                        .frame(height: 51)
                        .accessibilityLabel(lines.current?.text ?? "No lyrics at this point")
                    Text(lines.next?.text ?? " ")
                        .lineLimit(1)
                        .accessibilityHidden(true)
                        .foregroundStyle(palette.muted)
                        .font(.system(size: 11, design: .monospaced))
                }
            } else if let status = player.lyricProgress {
                VStack(spacing: 9) {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityHidden(true)
                    Text(status).foregroundStyle(palette.muted)
                    Button("Cancel", action: player.cancelLyrics)
                        .buttonStyle(InstrumentButton(palette: palette))
                }
            } else {
                VStack(spacing: 9) {
                    Text(player.lyricMessage ?? "Follow the words as the song plays.")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.muted)
                        .lineLimit(2)
                    Button("Generate Lyrics", action: player.generateLyrics)
                        .buttonStyle(InstrumentButton(palette: palette, prominent: true))
                }
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var timeline: some View {
        HStack(spacing: 12) {
            Text(Self.time(playhead))
                .accessibilityHidden(true)
            Slider(
                value: Binding(get: { playhead }, set: { value in
                    if isSeeking {
                        seekPosition = value
                    } else {
                        player.seek(to: value)
                    }
                }),
                in: 0...(player.track?.duration ?? 1)
            ) { editing in
                isSeeking = editing
                if !editing, let value = seekPosition {
                    player.seek(to: value)
                    seekPosition = nil
                }
            }
            .controlSize(.small)
            .disabled(!player.canPlay)
            .accessibilityLabel("Playback position")
            .accessibilityValue(Self.time(playhead))
            Text(player.track.map { Self.time($0.duration) } ?? "–:––")
                .accessibilityHidden(true)
        }
        .foregroundStyle(palette.muted)
        .font(.system(size: 11, design: .monospaced))
        .monospacedDigit()
    }

    private var transport: some View {
        HStack(spacing: 9) {
            let running = player.isPlaying || player.isConnecting
            Button(action: player.togglePlayback) {
                Label(running ? "Pause" : "Play", systemImage: running ? "pause.fill" : "play.fill")
                    .frame(minWidth: 64)
            }
            .buttonStyle(InstrumentButton(palette: palette, primary: true))
            .help("Play or pause (Space)")

            Button(action: player.stop) {
                Image(systemName: "stop.fill").frame(width: 14)
            }
            .buttonStyle(InstrumentButton(palette: palette))
            .accessibilityLabel("Stop")
            .help(player.loop == nil ? "Stop and return to the beginning" : "Stop at the start of the loop")

            ForEach([-5, 5], id: \.self) { seconds in
                Button { player.seek(to: player.position + Double(seconds)) } label: {
                    Image(systemName: seconds == -5 ? "gobackward.5" : "goforward.5")
                        .font(.system(size: 15, weight: .medium)).frame(width: 16)
                }
                .buttonStyle(InstrumentButton(palette: palette))
                .accessibilityLabel(seconds == -5 ? "Back five seconds" : "Forward five seconds")
            }
            Spacer()
            if let loop = player.loop {
                Text("\(Self.time(loop.lower)) – \(Self.time(loop.upper))")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.muted)
                Button("Replay", action: player.replayPassage)
                    .buttonStyle(InstrumentButton(palette: palette))
                    .help("Replay from the start of the loop (⌘R)")
            }
            Button(action: player.toggleLoop) {
                Label(player.loop == nil ? "Loop 12s" : "End loop", systemImage: "repeat")
            }
            .buttonStyle(InstrumentButton(palette: palette, prominent: player.loop != nil))
            .help("Repeat a passage from the playhead (⌘L)")
            .accessibilityAddTraits(player.loop == nil ? [] : .isSelected)
        }
    }

    private var comparison: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                ForEach(PlaybackMode.allCases) { mode in
                    Button(mode.rawValue) { player.changeMode(mode) }
                        .buttonStyle(InstrumentButton(palette: palette, prominent: player.mode == mode))
                        .disabled(mode != .mix && player.enhanced == nil)
                        .accessibilityAddTraits(player.mode == mode ? .isSelected : [])
                }
                Spacer()
                Menu("Vocal source") {
                    Button("Analyze Song Again", action: player.analyzeVocalsAgain)
                    Button("Import Vocal Stem…", action: player.chooseStem)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            HStack(spacing: 10) {
                if let stage = player.enhancementStage {
                    if let fraction = player.enhancementProgress {
                        ProgressView(value: fraction).frame(width: 70).accessibilityLabel("Vocal analysis")
                    } else {
                        ProgressView().controlSize(.small).accessibilityLabel("Vocal analysis")
                    }
                    Text(stage).lineLimit(1)
                    Button("Cancel", action: player.cancelVocalAnalysis).buttonStyle(.plain).underline()
                } else if let source = player.enhanced?.source {
                    Text("Vocals · " + source.name)
                } else {
                    Text("Choose Vocal source to analyze the song or import a stem.")
                }
                Spacer()
            }
            .frame(height: 18)
            .font(.system(size: 12))
            .foregroundStyle(palette.muted)
        }
    }

    private var status: String {
        if player.isConnecting { return "CONNECTING" }
        if player.isPlaying { return "PLAYING" }
        guard let track = player.track else { return "AWAITING AUDIO" }
        if player.position >= track.duration { return "FINISHED" }
        return player.position > 0 ? "PAUSED" : "READY"
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .tracking(1.1)
    }

    private static func time(_ seconds: Double) -> String {
        let whole = Int(seconds)
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }
}
