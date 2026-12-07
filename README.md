English | [Русский](README.ru.md)

# Cheapukvitsa

A Mac app that turns long audio and video recordings into text: meetings, interviews, lectures, podcasts. Recognition runs on cloud services (Deepgram, AssemblyAI, Groq), so an hour of recording takes 1–4 minutes.

The services' free tiers are generous: hundreds of hours of transcription without paying and without adding a card.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/main-dark-en.png">
    <img src="docs/screenshots/main-en.png" alt="Main window with a queue of files" width="640">
  </picture>
</p>

## Features

- Several files at a time: they are transcribed one after another, with a notification when each is done.
- Three services: Deepgram, AssemblyAI, Groq.
- Optional timestamps (`[00:12:34]`) and speaker labels ("Speaker A", "Speaker B").
- A list of frequent names and terms, so the service spells them right.
- Balance, limits and spending for each service.

## Install

Requires macOS 14 or later on an Apple Silicon Mac (M1 or newer).

1. Download `Cheapukvitsa-<version>-macOS-arm64.dmg` from [Releases](../../releases/latest), open it and drag the app to the Applications folder.
2. The app is not notarized by Apple, so macOS blocks the first launch. Double-click the app and click **Done**. Then open System Settings → Privacy & Security, click **Open Anyway**, enter your password and click **Open**. This is needed only once.

   <img src="docs/screenshots/open-anyway-en.png" alt="System Settings, Privacy & Security: Open Anyway" width="544">

   Or run this command in Terminal once, after moving the app to Applications:
   ```
   xattr -dr com.apple.quarantine /Applications/Cheapukvitsa.app
   ```
3. After an update, macOS may ask for your password so the new version can read the API keys saved by the previous one. Choose **Always Allow**. The app only reads its own keys.

To update, replace the app in Applications. Settings and keys are kept.

## Choose a service and get a key

The app sends audio to a speech recognition service using your own key (an API key). One service is enough.

| Service | Free | Price per audio hour | Speaker labels | Notes |
|---|---|---|---|---|
| **Deepgram** (recommended) | $200 credit | $0.26, +$0.08 with frequent words | yes | Top accuracy and the fastest. The credit lasts about 600–750 hours |
| **AssemblyAI** | $50 credit | $0.21–0.28 depending on options | yes | As accurate as Deepgram. The credit lasts about 180–240 hours |
| **Groq** | free | — | no | Slightly less accurate. Limit: about 2 hours of audio per hour, 8 per day; the app waits and continues by itself |

No card is needed to sign up. Prices as of December 2026: [Deepgram](https://deepgram.com/pricing), [AssemblyAI](https://www.assemblyai.com/pricing), [Groq](https://console.groq.com/docs/rate-limits).

- **Deepgram:** sign up at [console.deepgram.com](https://console.deepgram.com) → Settings → API Keys → Create a New API Key. The key is shown once, so copy it right away. The Member role is enough. To see the balance in the app, pick Admin instead, but keep such a key private: it can also manage your account.
- **AssemblyAI:** sign up at [assemblyai.com](https://www.assemblyai.com/dashboard/signup). The key is on the dashboard home page.
- **Groq:** [console.groq.com/keys](https://console.groq.com/keys) → Create API Key.

Paste the key in the app: Settings (⌘,) → the service's tab.

## How to use

1. Choose the service and the recording language.
2. Turn on timestamps and speaker labels if you need them.
3. Drag files into the window or press ⌘O. Audio: mp3, m4a, aac, wav, aiff, flac, ogg/opus (voice messages). Video: mp4, mov, m4v, mpg, ts. Not supported: mkv, webm, avi, wmv, wma, flv. Convert them to one of the supported formats first.
4. The transcript is saved as a `.txt` file next to the original. Copies of all transcripts are in File → Open Transcripts Folder.

<table>
  <tr>
    <td align="center"><img src="docs/screenshots/settings-deepgram-en.png" alt="Service tab with key and balance" width="360"><br><sub>Key and balance</sub></td>
    <td align="center"><img src="docs/screenshots/settings-general-en.png" alt="General settings" width="360"><br><sub>Language and frequent words</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/stats-en.png" alt="Statistics" width="360"><br><sub>Statistics</sub></td>
    <td align="center"><img src="docs/screenshots/language-picker.png" alt="Language choice on first launch" width="300"><br><sub>First launch</sub></td>
  </tr>
</table>

## Privacy

Files go straight from your Mac to the chosen service, and keys are stored in the macOS Keychain. The app has no server of its own and collects nothing. What the services do with your audio:

- **Deepgram:** processed on EU servers. By default Deepgram may use audio to improve its models ([details](https://developers.deepgram.com/docs/the-deepgram-model-improvement-partnership-program)).
- **AssemblyAI:** on free accounts files may be used to train models.
- **Groq:** stores nothing by default. Zero Data Retention can be turned on in Settings → Data Controls.

## For developers

Architecture, build and tests: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## License

[MIT](LICENSE). Not affiliated with Deepgram, AssemblyAI or Groq; their names and trademarks belong to their owners.
