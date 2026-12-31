<!-- PocketVoice PR template. Gates and states: docs/QUALITY_SYSTEM.md
     Per-risk-area checks: docs/REVIEW_CHECKLIST.md
     Rule zero: never merge red, never merge pending. -->

## CI evidence (required — no CI link, no merge)

<!-- Robustness Phase 1 gate: paste the GitHub Actions run link for the
     CURRENT head commit. A PR without a CI link, with a link to an older
     commit, or with red/pending required checks is not mergeable
     (docs/QUALITY_SYSTEM.md section 3). If CI did not run, say why here
     and under Exceptions — silently missing CI is the bug. -->

CI run (current head): <!-- https://github.com/spitfire020/Pocketvoice-/actions/runs/... -->
Head commit:
- [ ] `unit-tests` green on head commit
- [ ] `screenshots` green on head commit (14 seeded PNGs, light + dark),
      artifact viewed — or "no visual change" stated under Mockup below
- [ ] `build` skipped because this is a PR (expected; it is NOT a
      required PR check — IPA builds on push to main / dispatch only,
      after unit-tests + screenshots), or green on push/dispatch
- [ ] Codemagic: IPA claimed only from a green `ios-unsigned-ipa` run
      (config checks + tests run first in that workflow) — run link,
      or "no IPA claimed". PR status check present, or webhook gap
      stated under Exceptions:

## What & why

<!-- One surface only (reader/player, Speak/generation, Library/stores,
     importers/parsers, Clone/voices, design system/skeleton, CI/docs).
     What changed, what bug/feature it addresses, link the issue/report. -->

Surface:
Files touched:

## Definition-of-done state reached

<!-- Tick only states with evidence linked. Written ≠ compiled ≠ tested ≠
     seen ≠ merged ≠ IPA ≠ on device ≠ verified on device. Do not round up. -->

- [ ] Written (this PR)
- [ ] Compiled — `unit-tests`/`screenshots` jobs compiled the head
      commit (PR), or `build` green on push/dispatch: <!-- run link -->
- [ ] Unit-tested — `unit-tests` check green on head commit: <!-- run link -->
- [ ] Seen — `screenshots` artifact viewed, light **and** dark, diffed
      against the agreed mockup/skeleton: <!-- artifact link, or
      "no visual change" for pure-logic PRs -->
- [ ] Merged / IPA built / on device / verified on device — only if true,
      with evidence; otherwise list as outstanding below.

Outstanding / not yet verified (incl. device-only behaviour):

## Mockup & visual deviations

<!-- UI PRs: link the approved mockup. Name EVERY deviation from it, or
     write "none". Skeleton (mini-player + pill tab bar positions) unchanged?
     Contrast checked in both modes? Targets ≥ 44pt? -->

Mockup:
Deviations:

## Tests

<!-- Bug fix ⇒ regression test in this PR. Parser fix ⇒ failing input as a
     fixture with exact expected output. If untestable here, say why and name
     the manual/device check instead. -->

- [ ] New/updated tests:
- [ ] Manual checks performed (tap flows, not just scripted):

## Risk areas touched — checklist confirmed

<!-- Tick each area this PR touches and confirm docs/REVIEW_CHECKLIST.md
     was worked through for it. -->

- [ ] Audio ownership (single owner, session lifecycle, remote commands,
      interruptions, background/lock screen)
- [ ] Parsers/importers (fixtures, malformed input, structure preserved)
- [ ] State (one source of truth, persistence/migration, stale-async guards)
- [ ] Destructive actions (confirmation, undo, playing/selected item,
      file + metadata together)
- [ ] UI (mockup contract, contrast both modes, 44pt targets, Dynamic Type,
      empty/long/error states)
- [ ] Concurrency/performance (cancellation, main actor, memory)
- [ ] None of the above (docs/CI only)

## Exceptions

<!-- Any gate skipped (red/pending check, no screenshots, oversized batch)?
     State which, why, what substituted, and the follow-up that restores it.
     Or write "none". Silent exceptions are the bug this template exists for. -->

Exceptions: none
