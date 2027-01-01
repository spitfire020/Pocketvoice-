# Performance — measurement, baselines and gates

Date: 2027-01-01. Companion to the snappy/responsive plan
(`PocketVoice-Snappy-Responsive-Plan-2027-01-01.md`) and the
measurement/gates design (`performance-measurement-gates-2027-01-01.md`).
This file is the in-repo procedure: how performance is measured,
where baselines live, and which gates block a regression.

## The no-feature-impact contract

Performance work changes how fast the app does things, never what
it does: identical screens, text, audio bytes/quality, cache keys
(byte-identical), saved files, queue order, error and
waiting-reason messages, and accessibility labels. Invariants are
preserved exactly — buffering ≠ paused (play intent survives lag,
auto-resume), pause playback ≠ pause generation (bounded
pre-buffer continues, cancel-generation is the explicit stop),
voice/settings apply only to succeeding unplayed sentences,
background = saved audio + CPU-only refill (never GPU), exact
sentence/offset/voice resume after force-close, all generated
audio saved durably before it is called ready, delete never
resurrects, import confirmation gate, offline-queue
single-running/refund-once/terminal semantics, 30 voices with
preloaded previews and permanent designed voices.

No policy trades disguised as speed: pre-buffer seconds, paused
bounds, background watermarks, cache caps, OCR accuracy, model
precision/compute units and idle-unload timing change only with
explicit approval and measurements, separately. No parallel
inference, no warm-up inference. No debounced durability:
exact-resume and manifest commits stay synchronous-atomic.

Every performance change ships with a before/after measurement on
the same dataset, a parity test (golden output / matrix rows
touched), and a named rollback. If it cannot be measured, it does
not ship.

## What each environment can prove

| Environment | Authority for | Never claim |
|---|---|---|
| GitHub Actions `macos-26` simulator | PR smoke: deterministic CPU work (parse/segment/search), storage writes, IPA size, coarse launch/scroll trend | Absolute ms; TTS speed; thermal; background audio |
| Codemagic `mac_mini_m2`, Xcode 26.4 pinned | Canonical simulator baseline + nightly trend | Same simulator limits |
| Limrun simulator | Tap/visual QA, matrix P0 tap-through, log/signpost capture, screenshots | Any timing number |
| iPhone 16 Pro (device) | Only authority for time-to-first-audio, realtime factor, model load, memory footprint, thermal, background/lock-screen, underruns | Fleet generality (n=1); label every device number with model + iOS + build |

Simulator numbers are relative-only. Limrun is tap/visual/log
evidence, never timing.

## Instrumentation

One facade, no scattered timers: `PocketVoice/Services/PerfSignpost.swift`.

- `OSSignposter` per category (Launch, TTS, Reader, Import,
  Storage, UI, Queue) under subsystem `com.vignesh.pocketvoice`.
  Signposts ship in Release; when nothing is recording they are
  near-zero-cost no-ops, and they are what Instruments and
  MetricKit signpost histograms read on device.
- Interval, event and counter names are closed enums
  (`PerfSignpost.Interval` / `.Event` / `.Counter`). Names are
  stable: baselines key on them, so rename = new metric.
- Metadata is counts, buckets and durations only. There is no
  `String` parameter in the API, so text, titles, file names and
  URLs cannot be attached by construction. `check_config.py`
  pins this (see Gates).
- Local-only: no analytics, no network path, nothing leaves the
  device. The optional in-memory aggregation
  (`setAggregationEnabled`, off by default) exists for a future
  user-shared Diagnostics export and for tests; it stores only
  per-name counts/durations. MetricKit, when added, follows the
  same rule: stored on device, exported only when the user shares
  diagnostics.
- Call sites wrap the work, they do not change it:
  `PerfSignpost.measure(.docxParse, count: data.count) { … }`,
  `begin`/`end` tokens for intervals spanning functions
  (generation request → first audible sample), `event(...)` for
  point events (cache hit/miss, buffering, underrun), and
  `counter(...)` for bytes hashed / entries scanned / bytes
  written.

## Baselines procedure

Provisional targets (iPhone 16 Pro, Release, model pack present)
are calibrated in the baseline week, not asserted from estimates:
cold launch p50 ≤ 800 ms, tab switch < 100 ms with no hitches
≥ 250 ms, cache-hit time-to-first-audio ≤ 150 ms (model load on a
hit is a failure), warm-model TTFA ≤ 1.5 s, synthesis realtime
factor ≥ 2.0× provisional, zero audible sentence-boundary gaps,
no main-thread block > 50 ms in normal use, memory regression
≤ +5% / 10 MB, IPA size ≤ +2% / 1 MB, deterministic CPU
≤ +10% regression.

1. **Harness.** Release, coverage-off perf scheme; deterministic
   scenarios emit raw samples as JSON (test attachment + `PERFJSON`
   stdout lines). No Xcode-GUI `xcbaselines` — unusable without a
   Mac and opaque in review. A Python comparator diffs JSON
   against committed baselines.
2. **Datasets.** Versioned, checksummed synthetic/public-domain
   sets (S/M/L/XL text, import fixtures, library sizes
   0/100/500/1,000 clips, 0/100/1,000/5,000 ready sentences, cache
   0/50/100% full, pronunciation empty/populated, preset/clone/
   designed voices). No user text, ever. Every result carries an
   environment fingerprint (commit, config, runner/device, Xcode,
   simulator runtime or iOS, FluidAudio pin, model-pack hash,
   dataset version); results without a fingerprint are discarded.
3. **Baseline week.** 10 Codemagic runs + 5 device runs per
   scenario on unchanged main → median/p90/MAD per metric per
   environment → commit `perf/baselines/{codemagic-sim,github-sim,iphone16pro}.json`
   and confirm or revise the provisional targets in the same PR,
   with the numbers shown.
4. **Gate thresholds.** Fail only when a regression exceeds both
   the percentage threshold and an absolute floor (no failing on
   3 ms → 4 ms): deterministic CPU/storage +10%, launch/scroll/
   hitch +15%, memory +5%/10 MB, size +2%/1 MB, device TTFA +20%,
   RTF −15%. If MAD/median > 15% the run is *inconclusive*, not a
   pass. Counts are zero-tolerance: underruns, hangs ≥ 250 ms,
   matrix orphans, model load on a cache hit fail at 1.
5. **Flake protocol.** One automatic rerun of the failing perf
   test only; fail-then-pass = warning + flake issue, never
   silent; fail-twice = block.
6. **Updating baselines.** Only in a labelled PR
   (`perf-baseline:` + reason + before/after table), never
   auto-committed by CI, never in the same PR as the change that
   regressed. A deliberately regressed PR must fail the gate
   before the gate becomes required, and branch protection must
   actually require it.

## Feature-parity matrix gate (679 / 111 / 70)

The every-button matrix — 679 controls, 111 generation/conflict
checks, 70 features — becomes machine-readable data
(`docs/matrix/matrix.yaml`, counts only grow) so CI can fail on a
parity loss instead of a human re-reading prose:

- Counts: controls ≥ 679, conflicts ≥ 111, features ≥ 70. A drop
  fails unless the PR carries a `matrix-removal:` justification
  naming the removed ids.
- No duplicate ids; every control maps to ≥ 1 feature; every
  conflict maps to ≥ 1 control/feature or an explicit `system`
  owner; every feature has ≥ 1 smoke scenario. Orphans fail.
- Every conflict has automated evidence (a unit/state-machine test
  id that exists in source) or a device-checklist id verified
  within 30 days for release builds. Exceptions require a reason
  and an expiry date; an expired exception is red.
- Diff tripwire: a PR touching `PocketVoice/Views/**` or
  `PocketVoice/Services/**` must touch `matrix.yaml` or carry
  `matrix: no-control-change` in the PR body, citing the matrix
  rows it touches.
- Accessibility identifiers equal matrix ids on P0 surfaces first
  (play/pause/seek/voice/settings/import/clone), enabling UI tests
  to tap by id. Never claim "679 tapped in CI" — claim exactly the
  evidence column: unit, UI, Limrun tour, or device.
- Hot features (live reader, speak, preview, clone, import, OCR,
  library search, reader scroll/highlight, queue drain,
  background refill) name a performance scenario; a regression
  report lists the affected matrix ids.

Any performance PR touching Views/Services must pass the matrix
check, unit tests, screenshots, and a Limrun tap-through of the
touched flows.

## Static gates in `scripts/ci/check_config.py`

Cheap, simulator-free checks that run in both CIs on every PR.
Only provable classes are gated; anything needing judgement stays
in review.

1. **No synchronous file IO directly in a view body**
   (`Data(contentsOf:)`, `String(contentsOf:)`,
   `UIImage(contentsOfFile:)`, `FileHandle(forReadingFrom:)`,
   `contentsOfDirectory`, `fileExists`, `attributesOfItem`,
   `resourceValues` inside a `var body` region in
   `PocketVoice/Views/**` or `ContentView.swift`). IO inside
   `.task`/actions/helpers is out of scope for the static check.
   A deliberate exception needs
   `// perf-gate: allow-sync-io <reason>` on the same or previous
   line so it is visible in review.
2. **PerfSignpost privacy.** The facade exists and is wired into
   the target; subsystem is exact; no network path; every string
   interpolation in the facade is a count, a counter value, or a
   bucket; names are unique; no `OSSignposter`/`os_signpost`
   outside the facade; call sites pass counts/buckets only, never
   text/titles/URLs.
3. **DOCX aggregate budget + regex reuse.** The 50 MB aggregate
   decompressed-XML budget is present, every DOCX part goes
   through the single budgeted entry point, DOCX regexes compile
   once in the cache (never per call), DOCX import runs detached,
   and image read+decode runs detached before OCR.

## Importer budgets (current state)

- DOCX: 25 MB compressed cap; each XML part ≤ 25 MB decompressed
  **and** all parts together ≤ 50 MB decompressed
  (`AdvancedImporter.maxDOCXAggregateXMLBytes`). `document.xml`
  is read first, so the aggregate can never newly reject the main
  document; an optional part that no longer fits is skipped
  exactly as an over-cap part was skipped before (same output
  shape, same warnings, no new error). Read + parse run detached
  from async callers; compiled regexes are reused with
  byte-identical patterns (golden-output tests pin extraction).
- Image OCR: read + bounded decode (40 MP cap, 4,096 px thumbnail)
  run detached; OCR accuracy settings are unchanged.
- EPUB/article/feed/PDF bounds are unchanged (see plan §1).
  Extraction and OCR fidelity are never traded for speed without
  explicit approval.

## Deferred, explicitly

- Queue persistence/bulk O(N²) batching is Phase 3 structural
  work; running/completed transitions stay synchronous until then.
- Resume/manifest journal redesign is Phase 3; durability is
  never debounced in the meantime.
- MetricKit subscriber, Diagnostics export, perf-seed mode, the
  UI-test target and `matrix.yaml` land as their own PRs in the
  rollout sequence; this document describes their gates so the
  procedure is fixed before the code arrives.
