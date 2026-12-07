# Cheapukvitsa: developer notes

This page is for people who want to build, test or change the app. If you just want to use it, see the [main README](../README.md).

Cheapukvitsa (Russian name «Чипуквица») is a native macOS app that turns audio and video files into plain-text transcripts. You drop a file onto the window, pick a cloud speech-to-text service, and get a `.txt` file next to the original. Audio is prepared locally with AVFoundation, so no external tools such as ffmpeg are needed. The interface is available in English and Russian; the language is chosen on first launch and can be switched at any time in Settings → General.

## Features at a glance

- Drag and drop queue: several files at once, processed one after another, with per-job progress, cancellation and notifications.
- Local audio preparation: audio and video files macOS can read, plus Opus voice messages in Ogg (`.ogg`, `.oga`, `.opus`), are converted to mono 16 kHz AAC (about 14 MB per hour of audio). No ffmpeg and no bundled libraries. The original file is never uploaded.
- Three providers: Deepgram (nova-3), AssemblyAI and Groq (Whisper large-v3 and large-v3-turbo). Optional timestamps, speaker labels (Deepgram, AssemblyAI) and a list of frequent words and names passed to the service as hints.
- Groq empty-segment repair pass: Groq sometimes returns long segments with empty text although speech is present. The affected stretches are cut out, re-sent and merged back into the transcript. Whisper hallucinations on silence are filtered out.
- Progress estimation learned from history: the progress bar and the "time left" text use per-stage timings measured on previous jobs of the same provider.
- Limits and balance display: Groq rate limits, the Deepgram account balance (when the key may read it) and a local cost ledger for Deepgram and AssemblyAI (including the surcharge for frequent words).
- Statistics: totals per month and all time, a per-service table, processing speed and errors.
- Keychain storage: API keys are kept in the macOS Keychain; only the last four characters are stored in preferences, to show which key is saved.

## Architecture

The project is a Swift package with one library target per concern. `Core` holds the shared types and protocols; every other library depends on it, and `AppUI` depends on nothing else.

| Module | Responsibility | Depends on |
|---|---|---|
| `Core` | Shared types and protocols: options, `PreparedAudio`, `Transcript`, `TranscriptionProvider`, `AudioPreparing`, errors, interface language (`AppLanguage`, `loc`) | none |
| `AudioPrep` | `AVAudioPreparer`: any supported file to mono 16 kHz AAC 32 kbit/s `.m4a` plus a loudness envelope; splits long recordings at pauses; reads Ogg Opus itself | Core |
| `Providers` | `DeepgramProvider`, `AssemblyAIProvider`, `GroqProvider`, transcript cleanup, paragraph splitting, `TranscriptFormatter` | Core |
| `AppUI` | SwiftUI window, job queue, settings, Keychain, statistics, notifications. Exports `RootScenes` and `AppUIDelegate` | Core |
| `Transcriber` | The app executable: `@main` and wiring of the concrete implementations | all |
| `transcribe-cli` | Command-line harness that runs the pipeline without the UI | Core, AudioPrep, Providers |

### Audio preparation

`AudioTranscodeJob` pulls mono 16 kHz Float32 PCM from a `PCMSource`, measures the loudness envelope and encodes AAC with `AVAssetWriter`. There are two sources:

- `AssetPCMSource`: an audio track read through `AVAssetReader`; AVFoundation does the downmix and resampling. Used for everything macOS can open.
- `OggOpusReader`: used when the file starts with `OggS` (whatever its extension), because AVFoundation cannot open Ogg. `OggDemuxer` parses Ogg pages and rebuilds packets from the lacing values (first logical stream only). `OpusHead` gives the channel count, pre-skip and gain; only channel mapping family 0 (mono or stereo) is accepted. Packets are decoded to 48 kHz Float32 by Apple's own Opus decoder (`AVAudioConverter` with `kAudioFormatOpus`, one packet description per packet; the sample count of each packet is taken from its TOC byte, RFC 6716 §3.1). The pre-skip is dropped and the end is trimmed to the final page's granule position, so the length is exact. Apple's decoder swallows the first 120 samples on its own; the reader measures that on the first batch and subtracts it from the pre-skip. Channels are averaged to mono and resampled 48 to 16 kHz with a linear-phase FIR (`OpusResampler`).

Splitting and cutting clips (`split`, `extract`) work on the prepared `.m4a`, so they behave the same for every input. Ogg Vorbis (and other codecs in Ogg) cannot be decoded by Apple frameworks and fail with `unsupportedFormat`.

### Formats that are rejected up front

mkv, webm, avi, wmv, wma and flv cannot be opened by AVFoundation, and neither can Ogg Vorbis. `JobQueue.add` does not queue such files: `MediaFilter.isUnopenable` checks the extension (and, for `.ogg`/`.oga`/`.opus`, the first 64 bytes for a Vorbis header), and one combined notice lists the files and the supported formats (`SupportedFormats.list` in Core, shared with the `unsupportedFormat` error text). The "Choose files" panel still shows them (the system types for movies include them), but they are rejected the same way.

### Job flow

1. `AVAudioPreparer.prepare` converts the input file to a `PreparedAudio` (about 14 MB per hour of audio, roughly 10 seconds per hour on an M1).
2. The selected provider transcribes it:
   - **Deepgram**: one synchronous request with the whole file; paragraphs come back ready, with speaker labels if requested.
   - **AssemblyAI**: upload the whole file, create a job, poll its status, then fetch paragraphs (or utterances when speaker labels are on).
   - **Groq**: `AVAudioPreparer.split` cuts the audio into chunks of at most 10 minutes at the quietest moments; up to 3 chunks are sent to Whisper in parallel; timestamps are shifted back to the full recording, hallucinations are removed, empty segments are repaired, and the result is merged into paragraphs. On a rate limit the provider waits and resumes by itself.
3. `TranscriptFormatter.render` produces the text, which is saved as `<input name>.txt` next to the source file. A copy is always kept in the app's own folder (see [Where data is stored](#where-data-is-stored)).

## Localization

Strings are written inline as `loc("English", "Русский")` (see `Sources/Core/Localization.swift`); there are no `.strings` resource bundles, which keeps the hand-assembled, ad-hoc-signed `.app` simple. The app name in Finder, the Dock and the menu bar comes from `en.lproj/InfoPlist.strings` and `ru.lproj/InfoPlist.strings`. Menu bar items provided by the system follow the chosen language after the next launch.

## Requirements

- macOS 14 or later
- Apple Silicon
- Xcode 16 (Swift 5 language mode)
- An API key for at least one of Deepgram, AssemblyAI or Groq

## Build

```sh
scripts/build_app.sh
```

The script builds a release binary for arm64 and produces two files in `dist/`:

- `Cheapukvitsa.app`, signed ad hoc (no Apple Developer account). Finder, the Dock and the menu bar show it as «Чипуквица» on Russian systems (`ru.lproj/InfoPlist.strings`).
- `Cheapukvitsa-<version>-macOS-arm64.dmg`, a disk image with the app, an `Applications` shortcut and a background with an arrow (the version comes from `Resources/Info.plist`). The image has a Latin name because GitHub renames non-ASCII release assets.

The disk image is built with [dmgbuild](https://github.com/dmgbuild/dmgbuild), which writes the Finder window layout without driving Finder. The script creates a Python virtual environment in `.build/dmg-venv` and installs `dmgbuild` there on the first run (needs Python 3 and network access). The layout is in `scripts/dmg_settings.py`; the background is `Resources/dmg-background.tiff` (Retina-ready), generated by `scripts/make_dmg_background.swift` (re-run it only when the design changes; see the header of that script).

For development you can also use `swift build` and `swift run Transcriber`; system notifications are disabled when the process is not a real `.app` bundle.

## Test

```sh
swift test
```

The tests cover the providers (against a stubbed URL protocol), transcript cleanup, paragraph splitting, the Groq repair planner, the Ogg/Opus parsing (built from tiny synthetic byte fixtures) and the file filter. They need no network access or API keys.

## Command-line tool

`transcribe-cli` runs the same pipeline without the UI:

```sh
swift run transcribe-cli prepare <input> <outdir> [--cancel-after <seconds>]
swift run transcribe-cli split <input> <outdir> [--max 600]
swift run transcribe-cli extract <input> <outdir> <start> <end>
swift run transcribe-cli transcribe <input> <out.txt> --provider deepgram|assemblyAI|groq \
    [--timestamps] [--speakers] [--speakers-count N] [--keyterms "Acme,ChatGPT"] \
    [--lang ru|en|auto] [--turbo] [--keys-file <path>]
swift run transcribe-cli balance --provider deepgram|groq
```

The recording language defaults to Russian (`--lang ru`); use `--lang en` or `--lang auto` to change it. API keys are read from `~/.config/transcriber/keys.env` (override with `--keys-file <path>`), falling back to environment variables of the same names:

```
DEEPGRAM_API_KEY=...
ASSEMBLYAI_API_KEY=...
GROQ_API_KEY=...
```

Set `TRANSCRIBER_DEBUG_DIR` to a directory to have the providers dump raw service responses there.

## Where data is stored

- Settings, progress history and usage ledgers: the app's `UserDefaults` plist, `~/Library/Preferences/local.transcriber.app.plist`.
- API keys: the macOS Keychain (service `local.transcriber.app`, one entry per provider).
- Statistics (`stats.json`) and a copy of every transcript: `~/Library/Application Support/Cheapukvitsa/` (transcripts in `Transcripts`). If an older `Чипуквица` folder already exists there, it keeps being used (with its `Расшифровки` subfolder); nothing is moved.
- Interface language: the `appLanguage` key in the same preferences plist.
- Temporary audio files are created per job and removed when it ends.

## Signing and Gatekeeper

The build is signed ad hoc, not notarized, so Gatekeeper blocks it on the first launch of a downloaded copy. For users the steps are in the [main README](../README.md#install). To open it:

1. Try to open the app once and dismiss the warning.
2. Open System Settings, then Privacy & Security.
3. Scroll to the Security section and click "Open Anyway" next to the app's name, then confirm.

Alternatively, remove the quarantine flag: `xattr -dr com.apple.quarantine /path/to/Cheapukvitsa.app`. Building from source on your own machine does not trigger the warning.
