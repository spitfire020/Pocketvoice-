# Storage / import / trust critical verify — 2026-12-31

Base main `18a9a5c`. PR #104 `0523e15` (importers/trust), PR #108
`b792bc5` (core/storage). Scope: invariants I5, I8, I9, I10, I12,
Appendix C import rows I1-I18 plus every storage/import action,
state and conflict found by exhaustive code sweep that the matrix
did not name. No merge. Neither head compiled locally (no Mac);
CI unit-tests on the new heads is the compile/test gate, physical
iPhone verification remains owed for device rows.

Status: `FIXED-104` / `FIXED-108` fixed in this verify batch on
that PR · `OK` verified in code, no change · `EXC` explicit
exception / owned by another PR · `VERIFY` needs CI/device proof.

## Invariant verdicts

| ID | Invariant | Verdict |
|---|---|---|
| I5 | ≤1 running; drain ⇒ ¬paused ∧ pending ∧ ¬backoff; enqueue never clears pause | Was caller-enforced only. `markRunning` now refuses while paused or another job runs; `retryFailed` resumes paused jobs alongside failures (PR #106 semantics, no stranded `.paused`). Tests: `testMarkRunningEnforcesPauseAndSingleRunning`, `testRetryFailedResumesPausedJobsToo`, existing pause>enqueue/yield/terminal tests. |
| I8 | Delete(clip) ⇒ no jobs/playing/resume/annotation/last-doc | Pruning happened before the library delete committed, so a rolled-back delete still destroyed queue/resume/annotations. `deleteClip`/`deleteClipDownload` now commit first, prune only on success; deleted-voice jobs removed in every status incl. running. Tests: stale delete, unknown download, resume clearBook/per-session. AppState-level delete still VERIFY (no AppState test harness). |
| I9 | Persisted mutation: disk==memory or rollback+error | Library/Voice/tunings/Pronunciation saves on a failed load backed up then overwrote the primary with in-memory state. Now refuse + mutators roll back (collections/bookmarks already did). Test: `testLoadFailedStoresRefuseOverwrite`. |
| I10 | Future/corrupt: preserve bytes, refuse overwrite | Holes closed: future envelope without sidecar (save + bookmark recovery), corrupt schema sidecar = unknown version (queue + resilient store), future SpeakDraft that cannot decode (load/write/clear), resume `clearAll`. Tests: future envelope, future draft, corrupt queue sidecar. |
| I12 | Concurrent same import ⇒ one clip; external ⇒ confirmation first | `addBookAsync` waiter re-imported if the leader's clip was deleted while waiting (resurrection); outcome registry now returns the clip or fails. Double confirmation reconciled (below). Tests: concurrent duplicate book, gate one-shot/expiry, already-confirmed does not restage. |

## Double confirmation reconciliation (#104 × #108)

Before: deep-link/clipboard payload confirmed at the #108 app alert,
then `extractURL(shared:)` / `acceptSharedText` staged it again in
#104's `ImportCoordinator` queue — two confirmations for one payload.
Merge simulation confirms the only textual conflict is
`ClipboardShare.swift`.

Fix, identical in both PRs: `ExternalImportConfirmationGate`, a
one-shot in-memory (never persisted) 120 s record keyed by the exact
payload. #108 marks it on confirm; #104's `stageExternalImport`
consumes it and executes immediately instead of staging. Standalone
#104: nothing marks the gate, staging is the one confirmation.
Standalone #108: coordinator ignores the gate, the app alert is the
one confirmation. Merged: exactly one. Clipboard rules aligned to
the stricter #104 set in #108 pre-merge (whole-line marker,
duplicate/unknown header rejection, expiry required, body cap;
legacy no-expiry payloads rejected — tests updated in both).
At merge keep one copy of the gate type and the #104
`ClipboardShare.swift` body (SharedInboxQueue, stored-URL
sanitisation) plus #108's stricter parse if it is not already there.

## Duplicate ReaderResumeStore reconciliation (#105 × #108)

Merge simulation: duplicate `ReaderResumeStore` in
`ReaderSupport.swift`. Canonical: #108 persistence (atomic envelope,
`.bak`, schema sidecar, rollback, reload-before-write); #105 player/
view adapt to it and delete `ReaderResumeRecord/Archive/Backing`.
To make adoption lossless #108 now also holds the #105 fields:
`sessionKey` + bounded `perSession`, `sentenceCount`, `isFinished`,
`playbackRate`, and `globalSettings` (voice/second/speed/pitch/
expressiveness/dialogue/rate + updatedAt, voice keys not profiles).
Envelope decode is tolerant of pre-existing files without the new
keys. `recordPosition` no longer inherits another clip's
voice/settings/fingerprint via `lastSession`. Remaining #105 work:
map record/settings to state/globalSettings, sessionKey identity,
validated-position logic stays reader-side. Test:
`testResumeCanonicalStoreHoldsReaderFields`,
`testResumePositionDoesNotInheritOtherClip`.

## Missed actions / states / conflicts (exhaustive sweep)

### Import entry points and states

| # | Action/state | Status | Notes |
|---|---|---|---|
| V1 | Drag-and-drop / `onDrop`, `NSUserActivity` continuation | OK | No such entry point exists; only `onOpenURL`, share inbox, clipboard, intents. Nothing to gate. |
| V2 | Widget `continue` / `tab/home|library|add` links | OK/EXC | `continue` opens paused (#108); tab routes dismiss presentations except create/write which presents via coordinator. Widget-tap-to-play expectation is a product call. |
| V3 | ContinueListening intent / notification | EXC | User-invoked shortcut autoplays by design; not confirmation-gated. Distinct from deep-link `continue` (paused). |
| V4 | Deep links `inbox`, `paste-share`, `screenshot`, `play?id=` | OK | Inbox/paste-share consume through the same gates; screenshot route seed-only; play opens paused, unknown ID goes Home. |
| V5 | Deep-link `extract` oversized URL | FIXED-108 | 8,192-char cap added (speak text was already capped). |
| V6 | Second external import while one awaits confirmation | OK | #104 FIFO queue (cap 10); #108 single alert slot overwritten — merged behaviour is the FIFO because staging owns it; gate payloads execute immediately. |
| V7 | Staging queue overflow | FIXED-104 | Oldest dropped with notice + terminal callback; was silent. Test `testStagingCapDropsOldestWithNotice`. |
| V8 | Persisted staging / inbox queue crafted or restored defaults | FIXED-104 | Decode bypassed init caps/sanitisation; load now re-caps, re-sanitises URLs, dedupes, bounds count. Tests: crafted inbox records. |
| V9 | Share file attachment / HTML / auto-copy / notification tap | OK/VERIFY | #104 bounds + generic notification; tap routes through inbox gate. Device VERIFY. |
| V10 | Feed sheet episode accept, scan accept, paste starters | OK | User-initiated in-app actions; no external confirmation needed; dedupe via addOrFind/addBook. |
| V11 | Clone upload/record, designed-voice save | EXC | PR #109 / #107 surfaces; store rollback pattern verified here, callers must check results (voice `delete` now returns Bool for the #107 caller to order correctly). |
| V12 | Import completing after delete (H×I) | FIXED-108 | Book waiter resurrection fixed (I12). Explicit file re-import after delete recreates by user intent — not resurrection. |
| V13 | Clipboard pill (probable URL) tap | OK | Content read only after tap; extract is user-initiated, no staging. |
| V14 | Onboarding-deferred import + cancel | OK | #104 cancel clears deferred queue; paste captured at request time. |

### Storage actions and states

| # | Action/state | Status | Notes |
|---|---|---|---|
| V15 | Favourites / selected voice / polish / listening-mode prefs (UserDefaults) | OK/EXC | Small prefs, no rollback contract; dangling selected voice resets (#108). Force-close flush loss accepted for prefs, not for resume (file-backed). |
| V16 | Listening stats days/seconds, ETA, recent errors | OK | Bounded by day keys; recorded on playback not open (#108). |
| V17 | Phrase store, appearance store | EXC | Not owned by #104/#108; corrupt-recovery pattern exists in #107 area. |
| V18 | Designed voices inside voices.json, tunings, per-voice pronunciations | FIXED-108 | Load-failed overwrite refusal now covers voices + tunings; pronunciation caps/single-pass already #108. |
| V19 | Collections retroactive auto-assign, delete, move clip | OK | Two-file commit + rollback both directions (#108); caller ignoring Bool is #107 EXC. |
| V20 | Cover apply/delete, chapter timings save/remove, chapter audio save/remove | OK | Rollback + files-last ordering (#108); cover pixel bounds #104. |
| V21 | Convert to M4A, restore/attach download, updateText stale audio | OK/VERIFY | Staged commit + identity checks (#108); device VERIFY for conversion. |
| V22 | Clip rename/favourite/rate/voice/language/position/bookmark | OK | `update` rollback; position debounced + synchronous resume mirror. |
| V23 | Search cache, orphan prune, cache-budget eviction, checkpoint quarantine | OK | Age floor + protected resume identities (#108); future manifest preserved. |
| V24 | iCloud backup/restore books/texts/covers | FIXED-108 | Same-size same-mtime edits now byte-compared; symlinks not followed/written through; staged replace instead of remove-then-copy. Tombstones/merge remain EXC — do not market as sync. Test `testICloudCopyTreeSameSizeEditAndSymlink`. |
| V25 | Screenshot seed vs corrupt/real/future library | OK | Seed no-op unless missing/empty/seeded (#108). |
| V26 | Draft clear/undo, title-only draft, future draft | FIXED-108 | Future draft preserved incl. clear (V/I10). |
| V27 | Resume clearAll/clearBook/clearSession/global voice+settings | FIXED-108 | clearAll refuses future; clearBook prunes per-session too. |
| V28 | Queue clearFailed/clearCompleted/removeJob/skip-front-matter pref | OK | Persist-or-rollback via performMutation; completed cap 50. |
| V29 | Widget now-playing defaults, last-document file, clipboard changeCount/dismissed | OK | Timestamped widget state (#104); changeCount marked only after confirm/cancel (#108). |
| V30 | Voice delete with running job / selected voice / tunings+favourites | FIXED-108 | Running job removed; selection reset; two-file commit. Caller ordering EXC (#107 must check Bool before pruning). |
| V31 | Delete download vs queue/playback on rollback | FIXED-108 | Commit-first ordering, same as deleteClip. |
| V32 | Queue state file corrupt (pause unknown) | EXC | Pause inferred from job statuses (paused-only ⇒ paused); state rewritten on next save. Corrupt bytes not preserved — accepted, jobs file is authoritative. |
| V33 | Background/inactive flush, force-close torn writes | OK/VERIFY | `.inactive` no library flush; state-before-jobs queue commit; sidecar staging. Device VERIFY. |

## Exceptions (explicit, not silently skipped)

- SSRF DNS-rebinding TOCTOU residual (#104): URLSession re-resolves;
  needs IP-pinning transport to fully close.
- iCloud true merge/tombstones/versioning; notifications Settings
  row; duplicate voice-name policy; DOCX comments/true numbering;
  OCR reading order.
- #107 callers ignoring rollback results (Library delete/collection,
  designed-voice save, voice-delete ordering): Bool returns now
  exist on the store side; caller fixes belong to #107.
- Confirmation gate: an identical payload arriving within 120 s of
  a confirm executes without re-asking (user just confirmed that
  exact content); gate is in-memory only, relaunch re-asks.
- `addBookAsync` waiter retries as leader if the leader failed;
  if the leader imported and the clip was deleted, the waiter
  fails instead of resurrecting.
- No compile/simulator/device proof for either new head locally
  (no Mac). CI unit-tests + screenshots on each head, then merge
  sequentially with rebase + CI each (#103 first), then physical
  iPhone: share/clipboard/deep-link confirm once, delete while
  generating, force-close resume, iCloud backup/restore.
