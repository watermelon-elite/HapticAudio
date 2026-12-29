import AppKit
import SwiftUI

enum AppMode: String, CaseIterable {
    case speak = "Speak"
    case chat = "Voice Chat"
    case music = "Music"

    var symbol: String {
        switch self {
        case .speak: "waveform"
        case .chat: "bubble.left.and.bubble.right"
        case .music: "music.note"
        }
    }
}

@main
struct HapticAudioApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var player: PlayerModel
    @State private var chat: ChatModel
    @State private var mode = AppMode.speak
    @State private var isTuning = false

    init() {
        let player = PlayerModel()
        _player = State(initialValue: player)
        _chat = State(initialValue: ChatModel(player: player))
    }

    var body: some Scene {
        Window("Haptic Audio", id: "player") {
            Instrument(player: player, chat: chat, mode: selection, isTuning: $isTuning)
                .onOpenURL { url in
                    guard url.isFileURL else { return }
                    isTuning = false
                    selection.wrappedValue = .music
                    player.importFile(url)
                }
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
                    suspend()
                }
                .onDisappear(perform: suspend)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 710, height: 620)
        .commands {
            HapticCommands(mode: selection, player: player, chat: chat, isTuning: isTuning)
        }

        Settings { ChatSettingsView() }
    }

    // All modes share one motor. Stop its owner before changing screens.
    private var selection: Binding<AppMode> {
        Binding(get: { mode }, set: { next in
            guard mode != next else { return }
            suspend()
            chat.dismissError()
            mode = next
        })
    }

    private func suspend() {
        chat.stop()
        player.pause()
    }
}

private struct HapticCommands: Commands {
    @Binding var mode: AppMode
    let player: PlayerModel
    let chat: ChatModel
    let isTuning: Bool

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Open Audio…") {
                player.chooseFile { mode = .music }
            }
            .keyboardShortcut("o")
            .disabled(isTuning)
        }
        CommandMenu("Mode") {
            ForEach(Array(AppMode.allCases.enumerated()), id: \.element) { index, choice in
                Button(choice == .music ? "Music Player" : choice.rawValue) { mode = choice }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: [.command, .option])
                    .disabled(choice == mode || isTuning)
            }
        }
        CommandMenu("Playback") {
            Button(player.isPlaying || player.isConnecting ? "Pause" : "Play", action: player.togglePlayback)
                .keyboardShortcut(.space, modifiers: [])
                .disabled(!musicEnabled)
            ForEach(Array(PlaybackMode.allCases.enumerated()), id: \.element) { index, choice in
                Button(choice.rawValue) { player.changeMode(choice) }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
                    .disabled(!musicEnabled || (choice != .mix && player.enhanced == nil))
            }
            Divider()
            Button(player.loop == nil ? "Loop 12 Seconds" : "End Loop", action: player.toggleLoop)
                .keyboardShortcut("l")
                .disabled(!musicEnabled)
            Button("Replay Loop", action: player.replayPassage)
                .keyboardShortcut("r")
                .disabled(!musicEnabled || player.loop == nil)
            Divider()
            Button("Stop") {
                if mode == .music { player.stop() } else { chat.stop() }
            }
            .keyboardShortcut(".", modifiers: [.command])
            .disabled(mode == .music ? !musicEnabled : chat.phase == .ready)
        }
    }

    private var musicEnabled: Bool { mode == .music && player.canPlay && !isTuning }
}

private final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
