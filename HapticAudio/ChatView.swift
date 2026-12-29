import SwiftUI

struct ChatView: View {
    @Bindable var chat: ChatModel
    let palette: Palette
    @AppStorage(ChatReply.useEndpointKey) private var useEndpoint = false
    @FocusState private var composerFocused: Bool
    @State private var confirmClear = false

    private var needsSetup: Bool { !useEndpoint && !ChatReply.appleAvailable }

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 12) {
                SettingsLink {
                    Label(useEndpoint ? "Chat endpoint" : "Apple Intelligence", systemImage: "gearshape")
                }
                .buttonStyle(InstrumentButton(palette: palette))
                .help("Configure chat responses")
                Spacer()
                if !chat.displayMessages.isEmpty {
                    Button("Clear chat") { confirmClear = true }
                        .buttonStyle(.plain)
                        .disabled(chat.phase != .ready)
                        .confirmationDialog("Clear this conversation?", isPresented: $confirmClear, titleVisibility: .visible) {
                            Button("Clear chat", role: .destructive, action: chat.clearConversation)
                        } message: {
                            Text("This removes all messages from this window. Your unsent draft stays here.")
                        }
                }
                Button(action: chat.previewVoice) {
                    Label("Test voice", systemImage: "waveform")
                }
                .buttonStyle(InstrumentButton(palette: palette))
                .disabled(chat.phase != .ready)
            }
            conversation
            composer
        }
        .onExitCommand(perform: chat.stop)
        .onChange(of: chat.phase, initial: true) { _, phase in
            if phase == .ready { composerFocused = true }
        }
    }

    private var conversation: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(chat.displayMessages) { message in
                        if !message.content.isEmpty {
                            row(message).id(message.id)
                        }
                    }
                    if chat.phase == .listening || chat.phase == .finalizing {
                        VStack(alignment: .leading, spacing: 6) {
                            caption("YOU")
                            liveTranscript
                        }
                    }
                    Color.clear.frame(height: 1).id("latest")
                }
                .padding(16)
            }
            .onChange(of: chat.displayMessages.last?.content, initial: true) { _, _ in
                scroll.scrollTo("latest", anchor: .bottom)
            }
            .onChange(of: chat.live) { _, _ in scroll.scrollTo("latest", anchor: .bottom) }
            .onChange(of: chat.activeMessage) { _, id in
                if let id { scroll.scrollTo(id) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if chat.displayMessages.isEmpty, chat.phase == .ready {
                VStack(spacing: 9) {
                    Image(systemName: "bubble.left.and.bubble.right.fill")
                        .font(.system(size: 34))
                        .foregroundStyle(palette.accent)
                        .accessibilityHidden(true)
                    Text(needsSetup ? "Choose a chat model" : "Talk or type a message")
                        .font(.system(size: 19, weight: .semibold))
                    if needsSetup {
                        Text("Apple Intelligence is unavailable. Connect a chat endpoint or use Speak to try the trackpad without a model.")
                            .foregroundStyle(palette.muted)
                            .frame(maxWidth: 390)
                            .fixedSize(horizontal: false, vertical: true)
                        SettingsLink { Text("Open chat settings") }
                            .buttonStyle(InstrumentButton(palette: palette, prominent: true))
                            .padding(.top, 5)
                    } else {
                        Text(useEndpoint
                             ? "Your endpoint receives the transcript and recent messages."
                             : "Apple Intelligence replies through your trackpad.")
                            .foregroundStyle(palette.muted)
                        Text("Talk downloads a local voice model on first use (about 275 MB).")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.muted)
                    }
                }
                .multilineTextAlignment(.center)
                .padding(20)
            }
        }
        .background(palette.surface, in: .rect(cornerRadius: 12))
        .clipShape(.rect(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(palette.rule).allowsHitTesting(false) }
    }

    private func row(_ message: ChatMessage) -> some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                caption(message.id == chat.voicePreview?.id ? "SAMPLE" : message.role == .user ? "YOU" : "REPLY")
                rendered(message).textSelection(.enabled).lineSpacing(3).font(.system(size: 15))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button { chat.replay(message) } label: {
                Image(systemName: "arrow.counterclockwise").frame(width: 12)
            }
            .buttonStyle(InstrumentButton(palette: palette))
            .disabled(chat.phase != .ready)
            .accessibilityLabel("Replay message")
            .help("Speak this message on the trackpad")
        }
    }

    private var liveTranscript: some View {
        let gap = chat.live.confirmed.isEmpty || chat.live.partial.isEmpty ? "" : " "
        var result = AttributedString(chat.live.confirmed + gap)
        var partial = AttributedString(chat.live.text.isEmpty ? "…" : chat.live.partial)
        partial.foregroundColor = palette.muted
        result += partial
        return Text(result).font(.system(size: 16))
    }

    private func rendered(_ message: ChatMessage) -> Text {
        guard chat.activeMessage == message.id, let phrase = chat.activePhrase, phrase.end <= message.content.count else {
            return Text(message.content)
        }
        let words = message.content
        let start = words.index(words.startIndex, offsetBy: phrase.start)
        let end = words.index(start, offsetBy: phrase.text.count)
        var result = AttributedString(String(words[..<start]))
        var active = AttributedString(String(words[start..<end]))
        active.foregroundColor = Palette.display
        active.backgroundColor = Palette.signal
        result += active
        result += AttributedString(String(words[end...]))
        return Text(result)
    }

    private var composer: some View {
        HStack(spacing: 10) {
            if chat.phase == .ready {
                TextField("Type or edit transcript", text: $chat.draft, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(palette.surface, in: .rect(cornerRadius: 8))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8).strokeBorder(composerFocused ? palette.accent : palette.rule)
                            .allowsHitTesting(false)
                    }
                    .focused($composerFocused)
                    .accessibilityLabel("Message")
                    .onSubmit(chat.send)
                Button(action: chat.listen) {
                    Label("Talk", systemImage: "mic").frame(height: 40)
                }
                .buttonStyle(InstrumentButton(palette: palette))
                .help("Dictate a draft on this Mac. The first download is about 275 MB.")
                Button("Send", action: chat.send)
                    .buttonStyle(InstrumentButton(palette: palette, primary: true))
                    .keyboardShortcut(.return, modifiers: [.command])
                    .disabled(!chat.canSend)
            } else {
                if chat.phase == .preparing || chat.phase == .finalizing || chat.phase == .replying && chat.activePhrase == nil {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: chat.phase == .listening ? "mic.fill" : "waveform").foregroundStyle(palette.accent)
                }
                caption(chat.status)
                Spacer()
                Button("Stop", action: chat.stop).buttonStyle(InstrumentButton(palette: palette))
                if chat.phase == .listening {
                    Button("Done", action: chat.stopListening)
                        .buttonStyle(InstrumentButton(palette: palette, primary: true))
                        .keyboardShortcut(.return, modifiers: [.command])
                }
            }
        }
        .frame(minHeight: 40)
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.system(size: 11, weight: .semibold, design: .monospaced))
            .foregroundStyle(palette.muted)
    }
}

struct ChatSettingsView: View {
    @AppStorage(ChatReply.useEndpointKey) private var useEndpoint = false
    @AppStorage(ChatReply.endpointKey) private var endpoint = ""
    @AppStorage(ChatReply.modelKey) private var model = ""
    @AppStorage("voiceSpeed") private var speed = VoiceSpeed.normal

    var body: some View {
        Form {
            Picker("Speech speed", selection: $speed) {
                ForEach(VoiceSpeed.allCases, id: \.self) { value in Text(value.rawValue).tag(value) }
            }
            .pickerStyle(.segmented)
            Section("Voice Chat") {
                Toggle("Use a chat endpoint", isOn: $useEndpoint)
                if useEndpoint {
                    TextField("Chat completions URL", text: $endpoint, prompt: Text("http://localhost:11434/v1/chat/completions"))
                    TextField("Model name", text: $model)
                    if ChatReply.endpointURL(endpoint) == nil || model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text("Enter an HTTPS or localhost URL and a model name.").foregroundStyle(.secondary)
                    }
                    Text("Sending a message shares the transcript and recent chat with this endpoint. Microphone audio and text from Speak stay on this Mac.")
                        .foregroundStyle(.secondary)
                } else {
                    Text(ChatReply.appleAvailable
                         ? "Chat uses Apple Intelligence on this Mac."
                         : "Apple Intelligence is unavailable. Enable it on a supported Mac running macOS 26 or later, or connect a chat endpoint.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 510, height: useEndpoint ? 370 : 240)
    }
}
