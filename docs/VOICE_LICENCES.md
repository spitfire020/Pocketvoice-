# Preset voice licence manifest

Pocket Reader preset voices are Pocket TTS (Kyutai) voice states shipped in
the FluidAudio CoreML pack (`FluidInference/pocket-tts-coreml`, English pack
`constants_bin/`, 27 voice KV snapshots). Model weights are CC BY 4.0
(Kyutai attribution required); each voice additionally keeps the licence of
its source recording, per Kyutai's `kyutai/tts-voices` README.

Only voices with a clear commercial licence (CC0 or CC BY 4.0) ship.
CC BY voices require attribution to the source dataset/speaker, given below.

## Shipped upstream presets (22)

| ID | Name | Source | Recording licence |
|---|---|---|---|
| alba | Alba | Alba MacKenna recordings | CC BY 4.0 |
| anna | Anna | VCTK | CC BY 4.0 |
| azelma | Azelma | VCTK | CC BY 4.0 |
| bill_boerst | Bill Boerst | Voice-Zero (LibriVox) | CC0 |
| caro_davy | Caro Davy | Voice-Zero (LibriVox) | CC0 |
| charles | Charles | VCTK | CC BY 4.0 |
| eponine | Eponine | VCTK | CC BY 4.0 |
| estelle | Estelle | Kyutai recording (unmute-prod-website) | CC0 |
| eve | Eve | VCTK | CC BY 4.0 |
| fantine | Fantine | VCTK | CC BY 4.0 |
| george | George | VCTK | CC BY 4.0 |
| giovanni | Giovanni | Common Voice | CC0 |
| jane | Jane | VCTK | CC BY 4.0 |
| javert | Javert | Unmute Voice Donation Project | CC0 |
| lola | Lola | Common Voice | CC0 |
| marius | Marius | Unmute Voice Donation Project | CC0 |
| mary | Mary | VCTK | CC BY 4.0 |
| michael | Michael | VCTK | CC BY 4.0 |
| paul | Paul | VCTK | CC BY 4.0 |
| peter_yearsley | Peter Yearsley | Voice-Zero (LibriVox) | CC0 |
| stuart_bell | Stuart Bell | Voice-Zero (LibriVox) | CC0 |
| vera | Vera | VCTK | CC BY 4.0 |

Estelle, Giovanni, and Lola are the French, Italian, and Spanish default
narrators in their language packs; they are included in the English pack and
speak English text with their native accent. Their bundled previews are not
yet rendered — the voice picker synthesises the preview on first tap
(`PresetVoices.bundledPreviewIDs` tracks which presets have bundled previews).
Area 6: the Codemagic `generate-voice-previews` workflow now renders all
22 presets (estelle/giovanni/lola added); the debt closes only when that
run's M4As are committed and `bundledPreviewIDs` grows — a unit test pins
the missing set to exactly {estelle, giovanni, lola} until then.

## Excluded upstream voices (never ship)

| ID | Source | Why excluded |
|---|---|---|
| cosette | Expresso | CC BY-NC 4.0 — non-commercial |
| jean | EARS | CC BY-NC 4.0 — non-commercial |
| daan | CML-TTS | Recording licence not stated by Kyutai |
| juergen | Kyutai pack | Recording licence not stated by Kyutai |
| rafael | Kyutai pack | Recording licence not stated by Kyutai |

`PresetVoices.excludedIDs` encodes this list and a unit test asserts no
excluded ID can appear in `PresetVoices.all`.

## Next pack plan (not in this PR — explicit exception)

Larger curated packs exist but need external voice-state download/hosting,
per-voice curation, and preview rendering, so they are deliberately not
bundled here:

1. **Kyutai donor pool** — 228 CC0 donated voices (`kyutai/tts-voices`) plus
   Voice-Zero CC0 and VCTK CC BY. Needs: select ~20–40 by quality/accent,
   encode Pocket voice states, host as an optional in-app download pack,
   render previews, extend this manifest per voice.
2. **VCTK Pocket embeddings** — 101 community Pocket embeddings, CC BY.
   Needs verification of encoding compatibility with the FluidAudio pack
   version and per-speaker attribution.
3. **Kokoro-derived Pocket states** — 37 voices, Apache-2.0. Needs the same
   compatibility/hosting work; Kokoro itself is not bundled.

Until a download-pack mechanism exists, the shipped set is every
commercially clear voice already present in the FluidAudio English pack:
22 of 27, with the 5 above excluded on licence grounds.

## Designed voices (permanent bundled presets, 8)

The 8 designed voices ship permanently in the app like the default
voices — selectable directly in the narrator picker, bundled preview
(`VoicePreviews/preview_designed-*.m4a`), no audition/generate/save
step in the app. At design time a licence-clean preset seed spoke a
fixed passage and the reference was pitch/pace/EQ transformed; that
recording ships in the bundle and doubles as preview and conditioning
reference. No cloud-TTS-derived audio is used.

| ID | Name | Character | Seed | Recording licence |
|---|---|---|---|---|
| designed-warm-storyteller | Rowan | Warm Storyteller | caro_davy | CC0 |
| designed-calm-historian | Ellis | Calm Historian | paul | CC BY 4.0 |
| designed-deep-documentarian | Marcus | Deep Documentarian | charles | CC BY 4.0 |
| designed-bright-companion | Mira | Bright Companion | jane | CC BY 4.0 |
| designed-serene-guide | Noor | Serene Guide | mary | CC BY 4.0 |
| designed-bold-adventurer | Diego | Bold Adventurer | marius | CC0 |
| designed-gentle-poet | Wren | Gentle Poet | anna | CC BY 4.0 |
| designed-youthful-spark | Kiko | Youthful Spark | eve | CC BY 4.0 |

Excluded voices above are never seeds; a unit test pins this. Pocket
conditioning-frame/KV blending is not exposed as a supported
FluidAudio API, so designed voices are DSP variants, not embedding
blends. Previously saved designed clones are migrated away on load —
the same voice is now the bundled preset.
