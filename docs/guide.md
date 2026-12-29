# Haptic Audio guide

[Back to the README](../README.md) · [Download the app](https://github.com/watermelon-elite/HapticAudio/releases/latest)

## Check a download

Download the macOS ZIP and its matching `.sha256` file into the same folder. For version 1.4.1, run the following there before unzipping.

```sh
shasum -a 256 -c Haptic-Audio-1.4.1-macOS.zip.sha256
```

An `OK` result means the ZIP matches the published checksum. If the check fails, discard it and download both files again. The release uses an ad-hoc signature and has no Apple notarization. If macOS blocks it, you can [build from the same source](../README.md#build-from-source) using the release tag.

## Tune the output

1. Pick **Built-in trackpad** or **Magic Trackpad**. For an external device, connect a Force Touch model such as Magic Trackpad 2.
2. Choose **Speak → Heartbeat**. Start at low intensity and raise it gradually. At 0%, playback still advances but the motor stays silent.
3. Choose **Tune**. Compare 440, 1050, and 2900 Hz. If one tone dominates, lower that band a few decibels and try again. **Reset** restores the three bands for the selected output.

The Mac’s speaker volume has no effect on the motor. Switching outputs stops playback and loads the tuning for the new output.

## Connect a chat model

For local replies, turn on Apple Intelligence on a supported Mac running macOS 26 or later. To use your own server instead, open **Haptic Audio → Settings** and enable **Use a chat endpoint**.

| Field | What to enter |
| --- | --- |
| Chat completions URL | The final OpenAI-compatible chat completions URL, for example `http://localhost:11434/v1/chat/completions` for a local Ollama server |
| Model name | The exact identifier of a model your server has installed |

The endpoint must stream chat completions as server-sent events. Remote endpoints require HTTPS. Plain HTTP works on loopback addresses only. Redirects are rejected. The app has no API key field and stores the URL in preferences, so keep credentials out of the URL. Servers requiring a bearer token need a separate, trusted local adapter.

**Talk** is optional. It uses an English microphone transcription model on Apple silicon with macOS 15 or later. Choose **Done** to edit the transcript, then **Send** to submit it. Use **⌘.** to interrupt a turn. If you switch servers, choose **Clear chat** before sending to keep earlier messages out of the new request.

## Compare a passage

1. Open a track with **⌘O**. The original mix is playable while vocal analysis continues.
2. Drag to a familiar verse or chorus. Press **⌘L** to loop up to 12 seconds. Near the end of a song the loop moves back to fit.
3. Compare **Clarity** (⌘1), **Vocal stem** (⌘2), and **Original mix** (⌘3). Use **⌘R** to hear the passage from its start. Seeking outside the shaded range clears the loop.

### Synced lyrics

Select **Lyrics**. The app tries to generate timed lines automatically when a suitable on-device recognizer is already installed. Open the ellipsis menu to choose a language, then select **Generate Lyrics** or **Transcribe Again**. macOS may request Speech Recognition permission or download a model. Lyric analysis uses the open file and does not need microphone access.

Singing, overlapping voices, and dense mixes can reduce accuracy. For known timings, drag an LRC file onto the loaded track or choose **Lyrics options → Import Timed Lyrics…**. The reader accepts UTF-8 or UTF-16 files under 2 MB. Use a timestamp at the start of each line, such as `[00:12.50]First line`.

### Vocal separation

The built-in estimate suppresses sounds that repeat across the track or sit away from the stereo center. Mono recordings and centered backing instruments can leave accompaniment in the result. To use an existing isolated voice track, choose **Vocal source → Import Vocal Stem…**. Export it from the same start point as the song, preserving leading and trailing silence. The durations must match within 125 ms.

For optional HT Demucs separation on Apple silicon, install a native Python 3.10 or later and run the following in Terminal.

```sh
separator="$HOME/Library/Application Support/Haptic Audio/Separator"
python3 -m venv "$separator"
"$separator/bin/python" -m pip install mlx-demucs
```

Choose **Vocal source → Analyze Song Again**. The player labels the source it used. The first Demucs run may download weights. The app automatically looks for `mlx-demucs` and `demucs` in the environment above, `~/.local/bin`, Homebrew’s bin directories, and the inherited `PATH`. Only install tools you trust there. The selected command runs locally and receives the song’s path.

## Local data and downloads

| Feature | What happens |
| --- | --- |
| Preferences | macOS stores appearance, speech speed, trackpad selection and tuning, intensity, lyric preferences, and chat settings in user defaults. |
| Speech and chat | The app holds text, drafts, and messages in memory. Speak text never enters chat. An enabled endpoint receives the system instructions and up to nine messages including the current one. Its own retention policy applies. |
| Moonshine | On first use, Talk fetches the [pinned macOS ARM64 runtime](https://pypi.org/project/moonshine-voice/0.1.6/) and checks its SHA-256 before extraction. The [English Medium Streaming model](https://github.com/moonshine-ai/moonshine) downloads separately. Both live under `~/Library/Application Support/Haptic Audio/Moonshine/`. After setup, dictation runs offline. |
| Music | Built-in analysis and lyric recognition run locally. Optional Demucs tools manage their own model caches. The app uses a temporary directory for the separated stem and removes it after analysis. |

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| No pulse | Try Heartbeat, check the chosen device and intensity, and reconnect an external trackpad. A Mac or macOS release without the private motor interface cannot drive it. |
| Speak fails | Check that macOS has a US English system voice installed. |
| No chat reply | Try **Test voice** to isolate playback. Then check model availability or verify the endpoint URL, model name, and streaming support. |
| Talk cannot start | Check the Mac model, macOS version, microphone permission, and internet access for the first download. |
| Lyrics are missing | Check the selected language and on-device model availability. You can always import an aligned LRC file. |

If a problem persists, [open an issue](https://github.com/watermelon-elite/HapticAudio/issues/new/choose) with your macOS version, Mac model, trackpad type, and steps to reproduce. Leave out private transcripts, credentials, local file paths, and personal recordings.
