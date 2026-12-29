import SwiftUI

enum VoiceSpeed: String, CaseIterable {
    case slow = "Slow"
    case normal = "Normal"
    case fast = "Fast"

    var rate: Float {
        switch self {
        case .slow: 0.34
        case .normal: 0.44
        case .fast: 0.54
        }
    }
}

struct SpeakView: View {
    static let sample = "Hello. Can you hear me through the trackpad?"
    let chat: ChatModel
    @Binding var text: String
    @Binding var speed: VoiceSpeed
    let palette: Palette
    @FocusState private var focused: Bool

    private var playing: Bool { chat.phase != .ready }
    private var speaking: Bool { playing && chat.currentEffect == nil }

    var body: some View {
        VStack(spacing: 16) {
            monitor
            editor
            HStack(spacing: 12) {
                Text("Speed").fontWeight(.medium)
                Picker("Speed", selection: $speed) {
                    ForEach(VoiceSpeed.allCases, id: \.self) { value in
                        Text(value.rawValue).tag(value)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 210)
                .disabled(speaking)
                .help("Set speech speed for Speak and Voice Chat")
                Spacer()
                Button {
                    if playing { chat.stop() } else { chat.speak(text) }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: playing ? "stop.fill" : "play.fill").font(.system(size: 12))
                        Text(playing ? "Stop" : "Speak")
                        Text(playing ? "⌘." : "⌘↵")
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .opacity(0.73)
                            .padding(.leading, 10)
                            .accessibilityHidden(true)
                    }
                    .frame(minWidth: 124)
                }
                .buttonStyle(InstrumentButton(palette: palette, primary: true))
                .keyboardShortcut(.return, modifiers: [.command])
                .disabled(!playing && text.allSatisfy(\.isWhitespace))
                .help(playing ? "Stop playback" : "Speak this text through the trackpad on this Mac")
            }
        }
        .onExitCommand(perform: chat.stop)
    }

    private var monitor: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Circle().fill(Palette.signal).frame(width: 7, height: 7)
                Text(chat.currentEffect?.rawValue.uppercased() ?? chat.status).tracking(1)
                Spacer()
                if let progress = chat.speechProgress {
                    Text(progress, format: .percent.precision(.fractionLength(0)))
                } else {
                    Text("ON DEVICE").tracking(1)
                }
            }
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundStyle(Color.white.opacity(0.75))
            Button { trigger(.heartbeat) } label: {
                PulseDisplay(effect: chat.currentEffect, level: chat.speechLevel, active: playing)
                    .frame(minHeight: 92, idealHeight: 130, maxHeight: 240)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .allowsHitTesting(!speaking)
            .accessibilityHidden(speaking)
            .accessibilityLabel("Play heartbeat")
            .help("Feel two beats on your trackpad")

            HStack(spacing: 8) {
                ForEach(HapticEffect.allCases, id: \.self) { effect in
                    let selected = chat.currentEffect == effect
                    Button { trigger(effect) } label: {
                        HStack(spacing: 8) {
                            Image(systemName: symbol(for: effect))
                                .foregroundStyle(selected ? Palette.display : Palette.signal)
                            Text(effect.rawValue)
                        }
                        .frame(maxWidth: .infinity, minHeight: 34)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PadStyle(selected: selected))
                    .disabled(speaking)
                    .help("Play the \(effect.rawValue.lowercased()) pattern")
                }
            }
        }
        .padding(16)
        .background(Palette.display, in: .rect(cornerRadius: 15))
        .overlay { RoundedRectangle(cornerRadius: 15).strokeBorder(Color.white.opacity(0.10)) }
        .overlay(alignment: .bottomLeading) {
            if let progress = chat.speechProgress {
                GeometryReader { geometry in
                    Rectangle().fill(Palette.signal).frame(width: geometry.size.width * progress)
                }
                .frame(height: 3)
                .padding(.horizontal, 14)
            }
        }
    }

    private func trigger(_ effect: HapticEffect) {
        guard !speaking else { return }
        chat.stop()
        chat.playEffect(effect)
    }

    private func symbol(for effect: HapticEffect) -> String {
        switch effect {
        case .heartbeat: "heart.fill"
        case .ripple: "water.waves"
        case .rain: "cloud.rain.fill"
        case .purr: "cat.fill"
        }
    }

    private var editor: some View {
        VStack(spacing: 9) {
            HStack(spacing: 12) {
                Text(speaking ? "Now speaking" : "Text to speak")
                    .font(.system(size: 14, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if !speaking {
                    Button(text.isEmpty ? "Restore sample" : "Clear") {
                        text = text.isEmpty ? Self.sample : ""
                        focused = true
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(palette.muted)
                    .font(.system(size: 12, weight: .medium))
                }
            }
            ZStack(alignment: .topLeading) {
                if speaking {
                    ScrollView {
                        Text(chat.activePhrase?.text ?? "Preparing voice…")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 5)
                    }
                    .id(chat.activePhrase?.start)
                } else {
                    if text.isEmpty {
                        Text("Type or paste something to feel it on the trackpad.")
                            .foregroundStyle(palette.muted)
                            .padding(.horizontal, 5)
                            .allowsHitTesting(false)
                    }
                    TextEditor(text: $text)
                        .scrollContentBackground(.hidden)
                        .focused($focused)
                        .accessibilityLabel("Text to speak")
                }
            }
            .font(.system(size: 19))
            .lineSpacing(4)
            .padding(.vertical, 13)
            .padding(.horizontal, 11)
            .frame(minHeight: 84)
            .background(palette.surface, in: .rect(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(focused && !speaking ? palette.accent : palette.rule)
                    .allowsHitTesting(false)
            }
        }
    }
}

private struct PadStyle: ButtonStyle {
    let selected: Bool
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let active = selected || configuration.isPressed
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(active ? Palette.display : .white)
            .background(active ? Palette.signal : .white.opacity(hovering ? 0.15 : 0.075),
                        in: .rect(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(.white.opacity(0.11)) }
            .opacity(enabled ? 1 : 0.55)
            .onHover { hovering = $0 }
    }
}

/// The idle waveform is decorative. During playback the pulse follows the motor envelope.
private struct PulseDisplay: View {
    let effect: HapticEffect?
    let level: Float
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var glyph: [String] {
        switch effect {
        case .rain:
            ["......#......",".....###.....",".....###.....","....#####....","...#######...",
             "..#########..","..#########..","..##.######..","..###.#####..","...#######...","....#####...."]
        case .ripple:
            [".....###.....","...##...##...","..#.......#..",".#...###...#.",".#..#...#..#.",
             ".#..#.#.#..#.",".#..#...#..#.",".#...###...#.","..#.......#..","...##...##...",".....###....."]
        case .purr:
            [".#.........#.",".##.......##.",".###.....###.",".###########.","#############",
             "###..###..###","###..###..###","######.######",".####.#.####.","..#########..","....#####...."]
        case .heartbeat, nil:
            ["..###...###..",".#####.#####.","#############","#############","#############",
             ".###########.","..#########..","...#######...","....#####....",".....###.....","......#......"]
        }
    }

    var body: some View {
        Canvas { context, size in
            let midX = (size.width / 2).rounded()
            let midY = (size.height / 2).rounded()
            let scale = min(8, floor(size.height / 13))
            let response = reduceMotion || !active ? 0 : Double(level)
            let pitch = scale * (1 + 0.09 * response)
            var heart = Path()
            for (row, line) in glyph.enumerated() {
                for (column, pixel) in line.enumerated() where pixel == "#" {
                    let x = midX + (Double(column) - 6.5) * pitch
                    let y = midY + (Double(row) - 5.5) * pitch
                    heart.addRect(CGRect(x: x, y: y, width: pitch - 1, height: pitch - 1))
                }
            }

            var grid = Path()
            var wave = Path()
            let axis = Int(midX / 5) - 1
            let rows = Int(midY / 5) - 1
            guard rows > 0, axis > 0 else { return }
            for column in -axis...axis {
                let x = Double(column) * 5
                guard abs(x) > scale * 9 else { continue }
                let t = (abs(x) - scale * 9) / (midX - scale * 9)
                let envelope = 0.81 * exp(-pow((t - 0.24) * 8, 2)) + 0.34 * exp(-pow((t - 0.61) * 10, 2))
                let detail = 0.58 + 0.42 * abs(sin(x * 0.153 + response * 3.4))
                let height = (0.08 + envelope * detail) * (active && !reduceMotion ? 0.15 + 1.15 * response : 1)
                for row in -rows...rows {
                    let lit = Double(abs(row)) <= height * Double(min(rows, 11))
                    let point = CGPoint(x: midX + x, y: midY + Double(row) * 5)
                    if lit {
                        wave.addRect(CGRect(x: point.x - 1.5, y: point.y - 1.5, width: 3, height: 3))
                    } else {
                        grid.addRect(CGRect(x: point.x - 1, y: point.y - 1, width: 2, height: 2))
                    }
                }
            }
            context.fill(grid, with: .color(.white.opacity(0.064)))
            context.fill(wave, with: .color(Palette.signal.opacity(0.86)))
            context.fill(heart, with: .color(Palette.signal))
        }
    }
}
