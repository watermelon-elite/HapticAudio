import SwiftUI

struct Instrument: View {
    @Bindable var player: PlayerModel
    let chat: ChatModel
    @Binding var mode: AppMode
    @Binding var isTuning: Bool
    @AppStorage("darkAppearance") private var darkAppearance = false
    @AppStorage("voiceSpeed") private var speed = VoiceSpeed.normal
    @State private var text = SpeakView.sample

    private var palette: Palette { Palette(dark: darkAppearance) }

    var body: some View {
        VStack(spacing: 20) {
            header
            Group {
                switch mode {
                case .speak: SpeakView(chat: chat, text: $text, speed: $speed, palette: palette)
                case .chat: ChatView(chat: chat, palette: palette)
                case .music: PlayerView(player: player, palette: palette)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if mode == .music, let message = player.message {
                notice(message, dismiss: player.dismissMessage)
            } else if mode != .music, let message = chat.error {
                notice(message, dismiss: chat.dismissError)
            }
            outputBar
        }
        .padding(.horizontal, 26)
        .padding(.top, 14)
        .padding(.bottom, 20)
        .frame(minWidth: 664, minHeight: 550)
        .background(palette.paper.ignoresSafeArea())
        .foregroundStyle(palette.ink)
        .tint(palette.accent)
        .preferredColorScheme(darkAppearance ? .dark : .light)
        .onChange(of: speed, initial: true) { _, value in chat.speechRate = value.rate }
        .sheet(isPresented: $isTuning, onDismiss: player.endTuning) {
            tuning.preferredColorScheme(darkAppearance ? .dark : .light)
        }
    }

    private var header: some View {
        HStack(spacing: 16) {
            Wordmark(ink: palette.ink)
                .frame(width: 214, height: 27)
                .accessibilityLabel("Haptic Audio")
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            HStack(spacing: 3) {
                ForEach(AppMode.allCases, id: \.self) { choice in
                    let selected = mode == choice
                    Button { mode = choice } label: {
                        HStack(spacing: 7) {
                            Image(systemName: choice.symbol)
                            Text(choice.rawValue)
                        }
                        .padding(.horizontal, 12)
                        .frame(height: 32)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(selected ? palette.paper : palette.muted)
                        .background(selected ? palette.ink : .clear, in: .rect(cornerRadius: 7))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(3)
            .background(palette.well, in: .rect(cornerRadius: 10))
            Button { darkAppearance.toggle() } label: {
                Image(systemName: darkAppearance ? "sun.max" : "moon")
                    .font(.system(size: 16, weight: .medium))
                    .frame(width: 30, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(darkAppearance ? "Switch to light appearance" : "Switch to dark appearance")
            .accessibilityLabel(darkAppearance ? "Switch to light appearance" : "Switch to dark appearance")
        }
    }

    private var outputBar: some View {
        VStack(spacing: 14) {
            Rectangle().fill(palette.rule).frame(height: 1)
            HStack(spacing: 14) {
                HStack(spacing: 5) {
                    Image(systemName: "hand.tap").font(.system(size: 16)).accessibilityHidden(true)
                    Menu(player.output.rawValue) {
                        // The explicit closure avoids a Swift 6.3 compiler crash converting the actor-isolated method.
                        Picker("Trackpad output", selection: Binding(
                            get: { player.output }, set: { output in chat.setOutput(output) }
                        )) {
                            ForEach(TrackpadOutput.allCases) { output in Text(output.rawValue).tag(output) }
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .tint(palette.ink)
                    .fixedSize()
                    .accessibilityLabel("Trackpad output")
                    .accessibilityValue(player.output.rawValue)
                }
                Button {
                    chat.stop()
                    player.beginTuning()
                    isTuning = true
                } label: {
                    Label("Tune", systemImage: "slider.horizontal.3")
                }
                .buttonStyle(InstrumentButton(palette: palette))
                .help("Tune the frequency balance for this trackpad")

                Spacer(minLength: 6)
                Text(player.intensity == 0 ? "Muted" : "Intensity").fontWeight(.medium)
                Slider(value: Binding(get: { player.intensity }, set: { player.intensity = ($0 * 100).rounded() / 100 }))
                    .controlSize(.small)
                    .frame(width: 132)
                    .accessibilityLabel("Motor intensity")
                    .accessibilityValue(player.intensity.formatted(.percent.precision(.fractionLength(0))))
                Text(player.intensity, format: .percent.precision(.fractionLength(0)))
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.muted)
                    .frame(width: 38, alignment: .trailing)
                    .accessibilityHidden(true)
            }
        }
    }

    private func notice(_ message: String, dismiss: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(palette.accent)
                .accessibilityHidden(true)
            Text(message)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            Button(action: dismiss) {
                Image(systemName: "xmark").frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss message")
        }
        .font(.system(size: 12))
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(palette.accent.opacity(0.10), in: .rect(cornerRadius: 8))
    }

    private var tuning: some View {
        VStack(alignment: .leading, spacing: 17) {
            Text("Tune trackpad")
                .font(.system(size: 21, weight: .semibold, design: .monospaced))
                .accessibilityAddTraits(.isHeader)
            Text(player.intensity == 0
                 ? "Your trackpad is muted. Close this sheet and raise the intensity to hear the test tones."
                 : "Play each tone and turn down bands that buzz or overpower the others.")
                .foregroundStyle(palette.muted)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(ToneBand.allCases) { band in
                let label = "\(Int(band.frequency)) Hz"
                HStack(spacing: 12) {
                    Button(action: { player.previewBand(band) }) {
                        Label(label, systemImage: "play.fill")
                            .frame(width: 76, alignment: .leading)
                    }
                    .buttonStyle(InstrumentButton(palette: palette))
                    .accessibilityLabel("Play " + label)
                    .disabled(player.intensity == 0)

                    Slider(value: Binding(
                        get: { Double(player.toneProfile.decibels[band.rawValue]) },
                        set: { player.changeGain(band, to: $0) }
                    ), in: -12...0, step: 1)
                    .accessibilityLabel(label + " gain")
                    Text("\(Int(player.toneProfile.decibels[band.rawValue])) dB")
                        .monospacedDigit()
                        .frame(width: 52, alignment: .trailing)
                }
            }
            if let message = player.tuningMessage {
                Text(message)
                    .foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Reset", action: player.resetProfile)
                    .buttonStyle(InstrumentButton(palette: palette))
                Spacer()
                Button("Done") { isTuning = false }
                    .buttonStyle(InstrumentButton(palette: palette, prominent: true))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(26)
        .frame(width: 452)
        .foregroundStyle(palette.ink)
        .tint(palette.ink)
        .background(palette.paper.ignoresSafeArea())
        .font(.system(size: 12, design: .monospaced))
    }

}

struct Palette {
    let dark: Bool
    var paper: Color { dark ? Color(white: 0.117) : Color(red: 0.967, green: 0.963, blue: 0.946) }
    var ink: Color { Color(white: dark ? 0.96 : 0.10) }
    var muted: Color { Color(white: dark ? 0.71 : 0.34) }
    var rule: Color { ink.opacity(dark ? 0.21 : 0.16) }
    var well: Color { ink.opacity(dark ? 0.09 : 0.065) }
    var surface: Color { dark ? Color(white: 0.155) : Color(white: 0.997) }
    var accent: Color { dark ? Self.signal : Color(red: 0.92, green: 0.29, blue: 0.07) }
    static let signal = Color(red: 1, green: 0.415, blue: 0.176)
    static let display = Color(red: 0.089, green: 0.094, blue: 0.094)
}

struct InstrumentButton: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    let palette: Palette
    var prominent = false
    var primary = false
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let fill = primary ? Palette.signal : prominent ? palette.ink : palette.surface
        let foreground = primary ? Palette.display : prominent ? palette.paper : palette.ink
        let shape = RoundedRectangle(cornerRadius: primary ? 9 : 7, style: .continuous)
        configuration.label
            .font(.system(size: primary ? 14 : 12, weight: .semibold))
            .padding(.horizontal, primary ? 18 : 11)
            .frame(minHeight: primary ? 40 : 30)
            .foregroundStyle(foreground)
            .background(fill, in: shape)
            .overlay {
                shape.fill(foreground.opacity(configuration.isPressed ? 0.16 : hovered && isEnabled ? 0.06 : 0))
                shape.strokeBorder(primary || prominent ? Color.black.opacity(0.08) : palette.rule)
            }
            .contentShape(shape)
            .onHover { hovered = $0 }
            .opacity(isEnabled ? 1 : 0.44)
    }
}

struct Wordmark: View {
    let ink: Color

    private static let glyphs: [Character: [Int]] = [
        "H": [17, 17, 17, 31, 17, 17, 17],
        "A": [14, 17, 17, 31, 17, 17, 17],
        "P": [30, 17, 17, 30, 16, 16, 16],
        "T": [31, 4, 4, 4, 4, 4, 4],
        "I": [31, 4, 4, 4, 4, 4, 31],
        "C": [15, 16, 16, 16, 16, 16, 15],
        "U": [17, 17, 17, 17, 17, 17, 14],
        "D": [30, 17, 17, 17, 17, 17, 30],
        "O": [14, 17, 17, 17, 17, 17, 14]
    ]

    var body: some View {
        Canvas { context, size in
            let stepX = size.width / 73
            let stepY = size.height / 7
            var pixels = Path()
            for (index, letter) in "HAPTIC AUDIO".enumerated() {
                guard let rows = Self.glyphs[letter] else { continue }
                for (row, bits) in rows.enumerated() {
                    for column in 0..<5 where bits & (1 << (4 - column)) != 0 {
                        let x = Double(index * 6 + column) * stepX
                        let y = Double(row) * stepY
                        let shear = (size.height - y) * 0.19
                        let lowerShear = shear - stepY * 0.19
                        pixels.move(to: CGPoint(x: x + shear, y: y))
                        pixels.addLine(to: CGPoint(x: x + shear + stepX, y: y))
                        pixels.addLine(to: CGPoint(x: x + lowerShear + stepX, y: y + stepY))
                        pixels.addLine(to: CGPoint(x: x + lowerShear, y: y + stepY))
                        pixels.closeSubpath()
                    }
                }
            }
            context.fill(pixels, with: .color(ink))
        }
        .accessibilityElement()
    }
}
