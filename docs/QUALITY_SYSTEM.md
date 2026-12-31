# PocketVoice quality system

Why bugs kept shipping, and the gates that stop the same classes recurring.
Companion files: [`REVIEW_CHECKLIST.md`](REVIEW_CHECKLIST.md) (per-risk-area
checks), [`.github/pull_request_template.md`](../.github/pull_request_template.md)
(evidence required on every PR), [`ci/build-ios.yml`](ci/build-ios.yml)
(the exact workflow replacement — see §4 before applying).

## 1. Root-cause analysis

No single bug was the problem; the *verification* was weaker than the change
rate. Eight causes, each mapped to the gate that now covers it:

| # | Cause | How it produced bugs | Gate (§) |
|---|-------|----------------------|----------|
| 1 | Parallel agents on overlapping files | Many PRs touching the same views/services; merge conflicts resolved by eye; one agent's fix silently reverted or half-applied by another's merge; nobody held the whole picture | Batch limits (§5) |
| 2 | Compile-only verification | "It builds" was reported as "it works". SwiftUI layout, audio behaviour and highlight sync are runtime properties a compiler cannot see | Definition of done (§2), screenshots (§4) |
| 3 | Red unit tests merged | PRs merged while the `unit-tests` check was failing, so the suite stopped being a signal — a red check became background noise and real regressions hid in it | Tests gate (§3) |
| 4 | No simulator minutes | Revyl free minutes exhausted (reset 2027-01-22); screens shipped with no light/dark screenshots, so clipping and skeleton drift reached the phone | Screenshot job (§4) |
| 5 | Regex parsers for HTML/feeds/markdown | `ArticleExtractor`, `AdvancedImporter`, `FeedImporter`, `SpeechTextNormalizer`, `VoiceControls` parse structured text with `NSRegularExpression`. Regexes pass the happy-path sample they were written against and break on nested tags, entities, CDATA, attribute order, unicode — silently, as mangled text | Parser fixtures (checklist) |
| 6 | Multiple audio owners | `AudioPlayer`, `LiveReaderPlayer`, `LiveStreamPlayer`, `AudioRecorder`, `VoiceControls` preview each touch `AVAudioSession` / engines / remote commands. Two owners = double audio, dead lock-screen controls, session left active, interruptions mishandled | Audio ownership (checklist) |
| 7 | Duplicated state | The same fact stored in view `@State`, `AppState`, `UserDefaults`/`@AppStorage` and files (draft, selected voice, appearance, playback position). Copies drift; a fix updates one copy and the bug survives in another | Single-source rule (checklist) |
| 8 | Mockup drift | UI implemented approximately, then "fixed" screen-by-screen; bottom bars/skeleton varied per screen because no single skeleton contract was checked against | Mockup contract (§2, §4) |

Pattern underneath all eight: **a claim was accepted at a weaker state than
the claim implied** — written ≠ merged ≠ compiled ≠ tested ≠ seen ≠ working
on the phone. §2 exists to make that gap impossible to hide.

## 2. Definition of done — states, not vibes

Every status report names the *highest state actually reached*, with evidence.
Never round up.

| State | Means | Evidence required |
|-------|-------|-------------------|
| **Written** | Code exists in a branch/PR | PR link, files changed |
| **Compiled** | CI `build` job green on that commit | Run link |
| **Unit-tested** | CI `unit-tests` job green on that commit | Run link (same commit as compiled) |
| **Seen** | Screenshots of every affected screen, light **and** dark, compared against the agreed mockup/skeleton | Screenshot artifact + named deviations (or "none") |
| **Merged** | On `main`, with all required checks green *before* merge | Merge commit |
| **Built (IPA)** | Unsigned IPA artifact from the merged commit | Artifact name/size |
| **On device** | Installed on Vignesh's iPhone | His confirmation |
| **Verified on device** | The specific behaviour exercised on the phone (audio, mic, share sheet, background/lock screen, model load) | What was tapped/heard, not "looks fine" |

Rules:

- A PR is mergeable only at **Compiled + Unit-tested + Seen** (Seen may be
  "no visual change" stated explicitly for pure-logic PRs).
- "Done" to Vignesh means stating the state reached and the next state
  outstanding, e.g. "Merged + IPA built; not yet installed/tested on your
  phone." Simulator success never implies device success: model load, mic
  cloning, share-extension handoff, background audio and CarPlay are
  device-only.
- UI work: mockups approved **before** code; skeleton (mini-player + pill tab
  bar positions, margins, radii) is a contract. Screenshots are diffed against
  the mockup; every deviation is named in the PR, not discovered by Vignesh.
- If verification is unavailable (CI down, no screenshots), say so in the same
  sentence as the result. Shipping compile-only is a disclosed exception (§6),
  never the silent default.

## 3. Tests gate — red means stop

Current state (verified against main `43b1982` on GitHub, 2026-12-31):
`.github/workflows/build-ios.yml` is `workflow_dispatch`-only, so PRs get
no checks at all; its `screenshots` job photographs stale tabs
(today/capture/voice/insights/settings) with no seed and no assertions.
Codemagic publishes an IPA on every main push with tests manual-only and
no dependency. Phase 1 fixes are prepared in `docs/ci/build-ios.yml`
(PR/push triggers, `build` needs `unit-tests` + `screenshots`, seeded
light/dark screenshots with PNG-difference assertions, pinned actions)
and in `codemagic.yaml` (IPA workflow runs the unit tests first). The
workflow file itself must be applied via the GitHub web editor (§4);
until then, and until branch protection below is set, nothing *requires*
the checks. A check nobody must pass is decoration.

Required, one-time, in GitHub → Settings → Branches → branch protection for
`main` (or Settings → Rules → Rulesets):

1. Require a pull request before merging.
2. Require status checks to pass before merging, and mark all three required:
   `build`, `unit-tests`, `screenshots` (exact check names as they appear on a
   PR). Require branches to be up to date before merging.
3. Do not allow bypassing / do not allow force pushes. (If an admin bypass is
   ever used, §6 applies and it is recorded in the PR.)
4. Block merge while a check is still running — "probably passing" is red.

Working rules that make the gate meaningful:

- **Never merge red, never merge pending.** If `unit-tests` is red on `main`,
  the next PR is the fix, not a feature. A permanently red suite trains
  everyone to ignore it (cause #3).
- **A bug fix ships with the test that would have caught it**, in the same PR.
  Parser fixes ship with the failing input as a fixture (checklist). If a bug
  truly cannot be unit-tested (device audio, share sheet), the PR says why and
  names the manual/device check instead.
- **Flaky test = bug.** Quarantining by deleting/skipping needs a linked issue
  and a date; silent `XCTSkip` is a red test in disguise.
- New logic in Services (parsers, timing, normalizers, stores) lands with
  tests in the same PR — not "tests later", which historically meant never.

## 4. Screenshot job — free simulator proof on every PR

Revyl minutes are not the bottleneck anymore: the repo is public, the
`macos-26` runners are free, and the app already supports
`pocketvoice://screenshot/<home|library|voices|clone|stats|about|reader>`
deep links (`AppState.handleIncomingURL`) and the
`--pocketvoice-screenshot-seed` launch flag (`ScreenshotSeed`: onboarding
bypass + seeded book/article/note/collection/stats, never overwriting a
non-empty library). The job in [`ci/build-ios.yml`](ci/build-ios.yml)
builds Debug for the simulator, boots it seeded, screenshots all 7
screens in light and dark (14 PNGs), asserts every PNG is real, distinct
within its mode and different between light/dark, and uploads them as
the `pocketvoice-screenshots` artifact.

> ⚠️ **Status.** Verified 2026-12-31 against main `43b1982`: main's
> workflow is dispatch-only with a stale, unseeded, unasserted
> screenshots job. Replace `.github/workflows/build-ios.yml` wholesale
> with `docs/ci/build-ios.yml` via the GitHub web editor (never append —
> a second `screenshots:` key breaks the workflow), confirm a green PR
> run + 14-PNG artifact, then make `unit-tests` and `screenshots`
> required checks (§3) and delete the docs copy.

Workflow files cannot be pushed through the GitHub connector (403); workflow
edits go through the GitHub web editor in the browser. That is a routing fact,
not a reason to skip the gate — batch workflow edits into one browser session.

Honest limits of the screenshot job (state them, don't oversell):

- Seeded Library/Stats/reader are demo data (`ScreenshotSeed`), not a
  real user library; seeded clips have no audio (`isDownloaded == false`)
  and the reader shot is paused, so no synthesis/highlight motion is proven.
- Screenshots prove layout/skeleton/colour/contrast, not taps or audio.
  Manual/physical QA (tap flows, scrubbing, highlight sync, interruptions)
  still applies; scripted checks alone are not enough.

Reviewer duty: download/open the artifact and actually look at both modes
against the mockup. A green `screenshots` check with unviewed PNGs is cause
#2 wearing a new hat.

## 5. Batch limits — one writer per surface

Cause #1 (parallel agents, overlapping files, conflict soup) is a process bug,
so it gets process limits:

- **One PR in flight per surface.** Surfaces: reader/player, Speak/generation,
  Library/stores, importers/parsers, Clone/voices, design system/skeleton,
  CI/docs. Parallel work only across surfaces with no shared files.
- **One writer per file at a time.** Before starting, list the files the PR
  will touch; if another open PR touches any of them, sequence — don't race.
- **Small batches:** aim ≤ ~400 changed lines of Swift per PR (tests/fixtures
  excluded); a PR that must exceed it says why and splits by surface if at all
  possible. "Implement all suggestions" still means all — delivered as a
  *sequence* of mergeable PRs with a visible done/pending/blocked list, not
  one giant PR or ten colliding ones.
- **Rebase/refresh before merge**, and re-run required checks on the merged
  result — green on a stale branch proves nothing about `main`.
- **No drive-by edits** outside the PR's surface (formatting sweeps, renames)
  — they manufacture conflicts and hide the real diff.
- Status while a batch runs: short unprompted updates as each PR lands
  (merged / running / blocked-on-what), so "Done?" never has to be asked.

## 6. Exceptions

Gates will occasionally need an exception (CI outage, urgent crash fix). An
exception is allowed; a silent one is not. The PR records: which gate was
skipped, why, what verification substituted, and the follow-up (issue/PR) that
restores the gate — e.g. "merged with screenshots unavailable (runner outage);
light/dark shots to be attached to #NN before next release". Exceptions do
not carry over to the next PR.

## 7. Where each cause is now covered

1. Parallel agents → §5 batch limits.
2. Compile-only verification → §2 states + evidence; PR template.
3. Red tests merged → §3 required checks; never merge red/pending.
4. No simulator minutes → §4 free screenshot job on every PR.
5. Regex parsers → checklist: fixtures first, malformed-input cases.
6. Multiple audio owners → checklist: single-owner rule, session lifecycle.
7. Duplicated state → checklist: one source of truth per fact.
8. Mockup drift → §2 mockup contract + §4 screenshot diff, deviations named.
