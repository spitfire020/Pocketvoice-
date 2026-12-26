# PocketVoice quality system

Why bugs kept shipping, and the gates that stop the same classes recurring.
Companion files: [`REVIEW_CHECKLIST.md`](REVIEW_CHECKLIST.md) (per-risk-area
checks), [`.github/pull_request_template.md`](../.github/pull_request_template.md)
(evidence required on every PR), [`screenshots-job.yml`](screenshots-job.yml)
(the exact CI screenshot job, ready to append — see §4 before appending).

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

Current state (verified against main `8ac7a75` on GitHub, 2026-12-26):
`.github/workflows/build-ios.yml` has two jobs — `build` (unsigned IPA) and
`unit-tests` (`PocketVoiceTests` on a simulator). The `screenshots` job
exists only as the prepared draft in `docs/screenshots-job.yml`; it has not
landed on main yet (§4). What was missing is that nothing *required* the
checks that do exist. A check nobody must pass is decoration.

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
`pocketvoice://tab/<speak|library|add|stats|about|clone|voices>` deep links
(`AppState.handleIncomingURL`), `hasSeenOnboarding` and `appearanceMode`
seeding. The job in [`screenshots-job.yml`](screenshots-job.yml) builds Debug
for the simulator, boots it, seeds onboarding/appearance, screenshots all
7 tabs in light and dark (14 PNGs), asserts the count, and uploads them as the
`pocketvoice-screenshots` artifact.

> ⚠️ **Status.** Verified 2026-12-26: main's workflow does **not** contain
> a `screenshots` job yet (a local snapshot had it appended but never
> pushed). Append `docs/screenshots-job.yml` to
> `.github/workflows/build-ios.yml` via the GitHub web editor, confirm a
> green run + 14-PNG artifact on a real PR, then make it a required check
> (§3). Check for an existing `screenshots:` key first so it is never
> appended twice.

Workflow files cannot be pushed through the GitHub connector (403); workflow
edits go through the GitHub web editor in the browser. That is a routing fact,
not a reason to skip the gate — batch workflow edits into one browser session.

Honest limits of the screenshot job (state them, don't oversell):

- Fresh simulator = empty Library/Stats states. Seeding demo data behind a
  DEBUG launch argument is phase 2.
- No reader/highlight shot yet (needs a seeded reader session) — phase 2.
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
