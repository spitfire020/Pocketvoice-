# PocketVoice

English text-to-speech and voice cloning for iPhone, running **entirely
on-device** with Kyutai's **Pocket TTS** via the **FluidAudio** CoreML SDK.
No backend, no account, no API keys, no analytics. Voice samples and
generated audio never leave the phone.

## Features

- **Speak** — type or paste English text, pick a preset or cloned voice,
  generate, play, save offline, share/export the WAV.
- **Extract text from a URL** — paste an article link (or paste it into the
  editor and accept the prompt); the page is fetched on-device with
  URLSession and readable text is extracted locally (scripts/nav/header/
  footer/forms stripped, `<article>`/`<main>` preferred, entities decoded).
  Review/edit the title + text before generating; the source domain is
  shown and saved with the clip. Long articles are synthesised in
  sentence-based chunks with per-chunk progress and stitched into one WAV.
- **Import text** from `.txt` / `.md` files, with word count and estimated
  listening time before generating.
- **Clone** — record 5–30 s with a suggested script (animated level meter,
  timer) or import an audio file; preview the sample, name the voice, and
  tick the consent checkbox ("This is my voice or I have permission to
  clone it") before saving. Cloning runs on-device.
- **Voices** — preset + cloned voice cards with gradient avatars, one-tap
  preview of each voice, active-voice selection, delete cloned voices.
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
- **Design** — gradient design system, material cards, animated waveform,
  haptics, polished empty states, first-launch onboarding with model
  download state. Dark-mode friendly, Dynamic Type, VoiceOver labels.

Once the model is downloaded, the whole app works offline (URL extraction
obviously needs the network for the page itself).

## Requirements

- A **Mac with Xcode 16 or later** (Swift 6.0+ toolchain; FluidAudio is a
  Swift 6.0 package). This project was authored on Linux and has **not**
  been compiled — see "Verification status" below.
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
   `https://github.com/FluidInference/FluidAudio.git` (from 0.17.7)
   automatically.
2. Select the **PocketVoice** target → **Signing & Capabilities** → choose
   your **Team**. If the bundle identifier `com.example.PocketVoice`
   clashes, change it to something unique (e.g. `com.yourname.PocketVoice`).
3. Connect your iPhone, select it as the run destination, and press **Run**.
   On the phone, trust the developer certificate if prompted
   (Settings → General → VPN & Device Management).
4. First launch shows onboarding while the English Pocket TTS model pack
   downloads. FluidAudio's docs put the English pack at roughly
   **550 MB (int8) to 766 MB (fp16 default)** on disk, and a fresh download
   may pull both FlowLM variants before pruning; the voice-cloning encoder
   downloads separately on first clone. There is no documented progress
   callback, so the app shows an indeterminate preparing state with retry
   on failure. After that, everything is offline.

`project.yml` is an XcodeGen fallback (`brew install xcodegen &&
xcodegen generate`) if the `.xcodeproj` ever needs regenerating; the
committed project is primary. Note XcodeGen would generate
`PocketVoice/Info.plist` from the properties in `project.yml`, whereas the
committed project uses a generated Info.plist via `INFOPLIST_KEY_*` build
settings (including the microphone usage description and the `audio`
background mode).

## How cloning works

Record or import 5–30 seconds of clean, single-speaker English. On save,
PocketVoice copies the reference audio into `Documents/Voices/`, calls
FluidAudio's `cloneVoice(from:)` (Mimi encoder → voice conditioning
embeddings), and persists the result with `saveClonedVoice(_:to:)`.
Later synthesis loads it with `loadClonedVoice(from:)` and
`synthesize(text:voiceData:)`. Reference audio, voice data, and metadata
(`voices.json`) all stay in the app sandbox.

## FluidAudio API used

Verified against the FluidAudio README and `Documentation/TTS/PocketTTS.md`
(github.com/FluidInference/FluidAudio, checked 22 Dec 2026), and isolated
in `PocketVoice/Services/TTSEngine.swift` — the only file importing
FluidAudio:

- `PocketTtsManager(language: .english)` (an actor; language immutable)
- `try await manager.initialize()` — downloads + loads the English pack
- `try await manager.synthesize(text:)` → 24 kHz WAV `Data`
- `try await manager.synthesize(text:voiceData:)` for cloned voices
- `try await manager.cloneVoice(from: URL)` → `PocketTtsVoiceData`
  (1–30 s sample; encoder auto-downloads on first clone)
- `saveClonedVoice(_:to:)` / `loadClonedVoice(from:)`

Two details are less certain and marked in `TTSEngine.swift`: the
`synthesize(text:voice:)` preset-voice label (docs show default-voice
synthesis and `makeSession(voice:)`; manager source resolves
`voice ?? defaultVoice`), and whether `saveClonedVoice`/`loadClonedVoice`
need `await` (shown without in docs, but the manager is an actor; awaiting
a non-async call is only a warning). If the resolved package version
differs, fix those call sites in that one file. Minimum platform:
FluidAudio requires iOS 17+; this app targets iOS 18.

## Known limitations

- **English only** in v1 (Pocket TTS has other language packs; Hindi is
  not among them).
- Quality is good for an on-device 100M model but below cloud services
  like ElevenLabs, especially for emotion and very long scripts.
- URL extraction is a lightweight local extractor, not a full readability
  engine: JavaScript-rendered, paywalled, or login-walled pages often
  yield little text and produce a clear error with manual-paste fallback.
  Only `https` URLs are fetched (App Transport Security).
- No download-progress percentage for the model (not exposed by the API).
- App icon is a placeholder asset catalog (empty slots) — add artwork
  before distributing.
- **Not yet compiled or run on device** — see below.

## Verification status

Authored on Linux, where Xcode is unavailable, so this project has **not
been compiled, run in the simulator, or tested on an iPhone**. What was
verified: the FluidAudio API against its official docs (above); file-tree
completeness; a script cross-checking that `project.pbxproj` references
every source file exactly once and that every referenced file exists;
balanced-brace/parenthesis sanity on all Swift files; no TODO/placeholder
code outside the documented API uncertainty; and the zip contents list.
Expect possible small compile fixes on first build in Xcode (most likely
around the two API details flagged in `TTSEngine.swift`).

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

- Compile on a Mac, fix any API drift in `TTSEngine.swift`, test on device
  (model download, clone quality, background playback, lock-screen
  controls).
- App icon artwork; consider the int8 precision variant to halve the
  download if the manager init exposes it in your resolved version.
- A **share extension** ("Read with PocketVoice" from Safari) — deliberately
  out of v1 scope.
- Additional Pocket TTS language packs, streaming playback during
  generation, and reading-progress highlighting.
