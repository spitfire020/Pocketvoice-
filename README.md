# PocketVoice

English text-to-speech and voice cloning for iPhone, running **entirely
on-device** with Kyutai's **Pocket TTS** via the **FluidAudio** CoreML SDK.
No backend, no account, no API keys, no analytics. Voice samples and
generated audio never leave the phone.

## Screenshots

Pocket Reader screens (historical: main `63566f7`, Limrun iOS simulator, 27 Dec 2026 — the UI has moved on since; current seeded light/dark screenshots are produced by the CI `screenshots` job, see `docs/QUALITY_SYSTEM.md`):

| Onboarding | Home | Library | Create |
|---|---|---|---|
| ![Onboarding](docs/screenshots/onboarding.jpg) | ![Home](docs/screenshots/today.jpg) | ![Library](docs/screenshots/library.jpg) | ![Create](docs/screenshots/create.jpg) |

| Voices | Clone a voice | Settings |
|---|---|---|
| ![Voices](docs/screenshots/voices.jpg) | ![Clone](docs/screenshots/clone.jpg) | ![Settings](docs/screenshots/settings.jpg) |

## Features

- **Speak** — type or paste English text, pick a preset or cloned voice,
  generate, play, save offline, share/export the WAV. Optional **Play audio
  live while generating** toggle streams 24 kHz audio through
  `AVAudioEngine` as frames arrive while still capturing the full
  normalized WAV for replay, saving, and sharing.
- **Extract text from a URL** — paste an article link (or paste it into the
  editor and accept the prompt); the page is fetched on-device with
  URLSession and readable text is extracted locally (scripts/nav/header/
  footer/forms stripped, `<article>`/`<main>` preferred, entities decoded).
  Review/edit the title + text before generating; the source domain is
  shown and saved with the clip. Long articles stream in one continuous
  pass with per-chunk progress, cancellation, and uniform loudness.
- **Safari Share Extension & deep links** — share a web page link or text
  from Safari using **Read with PocketVoice** (`PocketVoiceShare` target).
  Shared items are handed off through the `group.com.vignesh.pocketvoice`
  App Group container when you open PocketVoice (with an automatic
  clipboard fallback if the entitlement is unavailable). Shortcuts and
  bookmarks can also open `pocketvoice://extract?url=<https-url>` or
  `pocketvoice://speak?text=<text>`.
- **Import text** from `.txt` / `.md` files, with word count and estimated
  listening time before generating.
- **Clone** — record 5–10 s with a suggested script (live microphone level
  meter, timer) or import an audio file (longer clips use the first 10 s);
  preview the sample, name the voice, and tick the consent checkbox
  ("This is my voice or I have permission to clone it") before saving.
  Cloning runs on-device.
- **Voices** — 22 licence-cleared preset voices (see
  `docs/VOICE_LICENCES.md`) + 8 designed Voice Studio voices + cloned
  voices, one-tap preview, active-voice selection, delete cloned voices.
- **Books, feeds & reader** — EPUB/PDF/DOCX book import with chapters,
  RSS/feed import, and a live reader with rounded sentence highlighting
  that tracks the spoken section in the original paragraph structure.
- **Library / offline listening** — every saved clip is a WAV in the app's
  Documents folder, badged **Offline**, with per-clip size. Filters
  (All / Offline / Favourites), search, sort (date/title/duration),
  favourites, rename, Play Next / queue, share sheet, Save to Files,
  delete-downloaded-copy vs delete-clip (a deleted download can be
  regenerated from the stored text). Storage usage is shown in Library
  and in About → Storage & offline (model, library, voices, temp files,
  clear-temp).
- **Player** — background playback with lock-screen / Control Centre
  controls (`MPNowPlayingInfoCenter` + `MPRemoteCommandCenter`, `audio`
  background mode), mini now-playing bar, expanded player with scrubber,
  ±15 s skips, 0.75×–2× speed, sleep timer, AirPlay route picker, queue,
  and per-clip resume positions.
- **Design** — Paper Reader editorial design system (warm paper / ink /
  amber), animated waveform, haptics, polished empty states, first-launch
  onboarding with model download state. Light + dark, Dynamic Type,
  VoiceOver labels.

Once the model is downloaded, the whole app works offline (URL extraction
obviously needs the network for the page itself).

## Requirements

- A **Mac with a current Xcode** (CI: GitHub `macos-26` runners, Xcode
  version printed per run; Codemagic pinned Xcode 26.4 — the two are not
  claimed identical) — or no Mac at all via cloud CI (see
  `NO-MAC-GUIDE.md`).
- An **iPhone running iOS 18 or later** for real use. The iOS Simulator has
  no Neural Engine; CoreML falls back to CPU/GPU there and may be slow or
  behave differently, so test on a physical device (developed with an
  iPhone 16 Pro in mind).
- An Apple ID for signing (a free personal team is enough to run on your
  own phone; a paid Apple Developer account is needed for App Store /
  TestFlight distribution).
- Network on first launch for the model download (below), ideally Wi-Fi.

## How to open and run

1. Unzip and open `PocketVoice.xcodeproj` in Xcode. Swift Package Manager
   will resolve **FluidAudio** from
   `https://github.com/FluidInference/FluidAudio.git` at the exact pin
   **0.18.8** (pbxproj + `Package.resolved` + `project.yml` +
   `codemagic.yaml` must always agree; CI asserts it) automatically.
2. Select the **PocketVoice** target → **Signing & Capabilities** → choose
   your **Team**. If the bundle identifier `com.vignesh.pocketvoice`
   clashes, change it to something unique (e.g. `com.yourname.PocketVoice`).
3. Connect your iPhone, select it as the run destination, and press **Run**.
   On the phone, trust the developer certificate if prompted
   (Settings → General → VPN & Device Management).
4. First launch shows onboarding while the English Pocket TTS model pack
   downloads. FluidAudio's docs put the English pack at roughly
   **550 MB (int8) to 767 MB (fp16 default)** on disk, and a fresh download
   may pull both FlowLM variants before pruning; the voice-cloning encoder
   downloads separately on first clone. A determinate progress bar is shown
   during download via `PocketTtsResourceDownloader.ensureModels`, switching
   to a loading indicator while CoreML compiles and loads models. After that,
   everything is offline.

`project.yml` is an XcodeGen fallback (`brew install xcodegen &&
xcodegen generate`) if the `.xcodeproj` ever needs regenerating; the
committed project is primary and the only project CI builds. All four
targets (app, share extension, widgets, unit tests) use
`GENERATE_INFOPLIST_FILE = YES` merged with partial Info.plist files
(`PocketVoice/Info.plist` for the `pocketvoice://` URL scheme,
`PocketVoiceShare/Info.plist` for the Share Extension activation rule,
`PocketVoiceWidgets/Info.plist` for the widget extension point), plus
matching `.entitlements` files for `group.com.vignesh.pocketvoice`.
If you change the bundle identifier, update the extension bundle IDs
(`<bundle-id>.ShareExtension`, `<bundle-id>.Widgets`) and the App Group
ID in all three `.entitlements` files and the app/extension sources.

## How cloning works

Record or import 5–10 seconds of clean, single-speaker English (FluidAudio's
`mimi_encoderv2` has a fixed 10 s input window and truncates longer audio).
On save, PocketVoice copies the reference audio into `Documents/Voices/`,
calls FluidAudio's `cloneVoice(from:)` (Mimi encoder → voice conditioning
embeddings), and persists the result with `saveClonedVoice(_:to:)`.
Later synthesis loads it with `loadClonedVoice(from:)` and
`synthesize(text:voiceData:)` / `synthesizeStreaming(text:voiceData:)`.
Reference audio, voice data, and metadata (`voices.json`) all stay in the
app sandbox.

## FluidAudio API used

Verified against FluidAudio `v0.18.8` source
(github.com/FluidInference/FluidAudio), and isolated in
`PocketVoice/Services/TTSEngine.swift` — the only file importing
FluidAudio:

- `PocketTtsManager(language: .english)` (an actor; language immutable;
  maps to `v2.1/english_2026-10`)
- `try await manager.initialize()` — downloads + loads the English pack
- `try await manager.synthesize(text:voice:)` → 24 kHz WAV `Data`
- `try await manager.synthesize(text:voiceData:)` for cloned voices
- `try await manager.synthesizeStreaming(text:voice:/voiceData:)` →
  `AsyncThrowingStream<PocketTtsSynthesizer.AudioFrame, Error>` (used for
  single-pass long-form generation with progress, cancellation, and one
  loudness-normalization pass via `AudioWAV.data`)
- `try await manager.cloneVoice(from: URL)` → `PocketTtsVoiceData`
  (1–10 s used; encoder auto-downloads on first clone)
- `nonisolated saveClonedVoice(_:to:)` / `nonisolated loadClonedVoice(from:)`

Minimum platform: FluidAudio requires iOS 17+; this app targets iOS 18.

## Known limitations

- **English only** in v1 (Pocket TTS has other language packs; Hindi is
  not among them).
- Quality is good for an on-device 100M model but below cloud services
  like ElevenLabs, especially for emotion and very long scripts.
- URL extraction is a lightweight local extractor, not a full readability
  engine: JavaScript-rendered, paywalled, or login-walled pages often
  yield little text and produce a clear error with manual-paste fallback.
  Only `https` URLs are fetched (App Transport Security).
- Determinate download progress bar is shown during model download
  (via `PocketTtsResourceDownloader.ensureModels`), switching to a loading
  indicator while CoreML compiles and loads models.
- Switch between **Full (fp16, ~767 MB)** and **Compact (int8, ~550 MB)**
  in **About → Storage & offline**.
- CI toolchains: GitHub `macos-26` (Xcode printed per run) and Codemagic
  Xcode 26.4, against FluidAudio `0.18.8`. Physical-iPhone verification
  is stated per build, never assumed from simulator/CI success.

## Verification status

The gated workflow (`docs/ci/build-ios.yml`, applied to
`.github/workflows/build-ios.yml` via the web editor — see
`docs/QUALITY_SYSTEM.md` §3/§4) runs `unit-tests` + seeded
`screenshots` on every PR and builds the unsigned Release `.ipa` on
push to `main`/dispatch only after both pass, on `macos-26` runners
(FluidAudio `0.18.8`). Until that workflow is applied and branch
protection requires those two checks, treat `main` as merged but not
CI-proven. Runtime behavior on a physical iPhone
(model download, voice cloning quality, background playback, lock-screen
controls, AirPlay) should still be smoke-tested on device after sideloading.

## Licences & attribution

- **Pocket TTS by Kyutai** — model weights **CC BY 4.0**; attribution is
  shown in the app's About tab. Preset voices included here are CC BY 4.0
  or CC0 recordings; the upstream non-commercial voices (`cosette`,
  `jean`, CC BY-NC 4.0) and voices with unstated recording licences are
  deliberately excluded.
- **FluidAudio** — Apache License 2.0.
- Only clone voices you own or have permission to use; don't present
  generated audio as a genuine recording of a real person.

## Next steps

- Smoke-test on a physical iPhone (model download, `int8` vs `fp16`, live
  streaming playback, Share Extension handoff, clone quality, background
  playback, lock-screen controls).
- Additional Pocket TTS language packs. (Reading-progress highlighting
  has shipped in the live reader.)

## Platform features

- iPad: sidebar layout on regular width, all orientations.
- Widget + Live Activity/Dynamic Island now-playing (App Group `group.com.vignesh.pocketvoice`; silently inactive if not provisioned on free sideload — app + share + widgets consume 3 App IDs, see `NO-MAC-GUIDE.md`).
- Shortcuts/Siri App Intents: Read Text, Read Web Page.
- Localisation: English-only in v1; `Localizable.xcstrings` String Catalog seeded with core strings, no other languages yet.
- Not present: iCloud sync, CarPlay and push have no entitlements today; do not expect them from a sideload.
