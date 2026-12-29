# Haptic Audio

**Hear your Mac’s trackpad speak.** Haptic Audio turns text and music into pulses you can feel under your fingers and hear from the trackpad itself. The first thing to try is the orange heart. Give it a click and you’ll feel a double beat.

[Download for Mac](https://github.com/watermelon-elite/HapticAudio/releases/latest) · [Setup and troubleshooting](docs/guide.md) · [Build from source](#build-from-source) · [Report a problem](https://github.com/watermelon-elite/HapticAudio/issues/new/choose)

<p align="center">
  <img src="docs/speak.png" width="710" alt="Haptic Audio’s Speak view with a pixel heart, four tactile patterns, an editable phrase, speech speed, and trackpad intensity controls.">
</p>

## What does it sound like?

Expect a small, buzzy voice. The motor that makes a Force Touch click can also vibrate at different frequencies. Haptic Audio changes those frequencies many times a second to approximate the resonances of speech or the strongest tones in a song. Rhythm and pitch often come through more clearly than individual words.

This is an experimental use of Apple’s private MultitouchSupport framework. The sound depends on the trackpad and macOS version. A system update can change how it works.

## Install

You’ll need **macOS 14 or later** and a built-in Force Touch trackpad or a Force Touch Magic Trackpad. The universal app runs on Apple silicon and Intel Macs. Some voice features have additional requirements.

1. Open the [latest release](https://github.com/watermelon-elite/HapticAudio/releases/latest) and download the asset ending in `-macOS.zip`.
2. Unzip it and move **Haptic Audio.app** to Applications.
3. Open the app, choose your trackpad at the bottom left, and start with a low **Intensity**. Try **Heartbeat** or **Rain**, then press **⌘Return** to speak the sample.

The download is ad-hoc signed and has no Apple notarization. macOS may block the downloaded app. You can [build it locally in Xcode](#build-from-source). Each release includes a SHA-256 checksum for the ZIP.

## Three ways to use it

### Speak

Type or paste a phrase, choose a speed, and press **Speak**. The display follows the current phrase and restores the full text when playback ends. Speak uses a US English voice on your Mac. It works without a microphone, account, or chat model.

For something shorter, try **Heartbeat**, **Ripple**, **Rain**, and **Purr**. Open **Tune** to compare three reference tones and turn down any band that buzzes too much. Each output remembers its own tuning.

### Voice Chat

Type a message or choose **Talk** to dictate one. Press **Done** to edit the transcript before you send it. Each phrase lights up as the trackpad speaks the reply. The replay arrow lets you hear a message again without sending another request.

- **Replies** use Apple Intelligence on supported Macs with macOS 26 or later. You can also [connect a streaming chat endpoint](docs/guide.md#connect-a-chat-model).
- **Dictation** uses Moonshine on Apple silicon with macOS 15 or later. The first use downloads about 275 MB and asks for microphone access.
- **Test voice** works even when no chat model is available.

### Music

Drop in an MP3, WAV, M4A, AIFF, or FLAC file. Press **Space** to play, then drag on the waveform to seek. Try looping a chorus and switching between the three ways of rendering it.

| Mode | What to listen for |
| --- | --- |
| **Original mix** | The strongest tones from the entire recording. Available as soon as the file loads. |
| **Vocal stem** | The same rendering applied to the isolated voice. Useful for hearing what separation removed. |
| **Clarity** | Vocal pitch, resonances, and consonants, with melody and rhythm accents in gaps. |

**Lyrics** follows the same playhead. Generate timed lines locally or drop a synced `.lrc` file on the loaded track. See the [guide to lyrics and vocal separation](docs/guide.md#compare-a-passage) for language selection, optional Demucs setup, and importing your own vocal stem.

## Privacy and downloads

- **Speak and patterns** run locally. Speak text stays out of chat history.
- **Talk** transcribes microphone audio on your Mac after setup. You decide when to send the draft.
- **Custom chat endpoints** receive the new message and up to eight preceding messages when you press Send. This can include earlier turns from before you switched models. **Clear chat** removes the conversation from the window and keeps your unsent draft.
- **Music and lyrics** are analyzed locally. macOS may need to download a language model. If the app finds an installed Demucs command, it passes that tool the audio file path. The tool may download model weights.

See [what gets stored and downloaded](docs/guide.md#local-data-and-downloads) for exact locations and settings.

## Keyboard shortcuts

| Action | Shortcut |
| --- | --- |
| Switch to Speak, Voice Chat, or Music | ⌥⌘1, ⌥⌘2, ⌥⌘3 |
| Speak text, send a message, or finish dictation | ⌘Return |
| Stop the current operation | ⌘. |
| Open an audio file | ⌘O |
| Play or pause music | Space |
| Start or end a 12-second loop | ⌘L |
| Replay the loop | ⌘R |
| Choose Clarity, Vocal stem, or Original mix | ⌘1, ⌘2, ⌘3 |

## Build from source

Use Xcode 26 or newer with the macOS SDK. No third-party packages or model downloads are required to build. Open `HapticAudio.xcodeproj`, select **HapticAudio** and **My Mac**, and press **⌘R**. For a Terminal build, run the following from a checkout.

```sh
xcodebuild -project HapticAudio.xcodeproj -scheme HapticAudio \
  -configuration Release -derivedDataPath Build/DerivedData build
open "Build/DerivedData/Build/Products/Release/Haptic Audio.app"
```

Run the tests with **⌘U** in Xcode or from Terminal.

```sh
xcodebuild -project HapticAudio.xcodeproj -scheme HapticAudio \
  -destination 'platform=macOS' test
```

The tests exercise playback state, speech segmentation, preferences, lyrics, and audio analysis without driving the trackpad. To build and check a universal release archive, run [`./scripts/package-release.sh`](scripts/package-release.sh). It writes the ZIP and checksum to `Build/releases/`.

## Credits

Haptic Audio builds on [NoSpeaker](https://github.com/os6/nospeaker) by Cody Collier for the motor interface and [Moonshine](https://github.com/moonshine-ai/moonshine) for local voice input. Their notices ship with the app and are included here for [NoSpeaker](HapticAudio/LICENSE-NoSpeaker.txt) and [Moonshine](HapticAudio/LICENSE-Moonshine.txt).

The built-in vocal estimate draws on [REPET-SIM](https://interactiveaudiolab.github.io/assets/papers/Rafii-Pardo%20-%20Music-Voice%20Separation%20using%20the%20Similarity%20Matrix%20-%20ISMIR%202012.pdf). Optional separation uses [MLX Demucs](https://github.com/lextoumbourou/mlx-demucs) or [Demucs](https://github.com/facebookresearch/demucs).
