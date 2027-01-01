# Pocket Reader — Action/Conflict Matrix critical verification vs main `eb0369f`
Date: 2027-01-01. Main verified live: `eb0369fd3fa7646bd18944177e320b5eefd4420f` (merge PR #114), no open PRs at start. Method: 4 disjoint code audits at exact SHA via GitHub connector (playback/reader; generation/queue/background; storage/import/delete; UI/library/voices/settings), then fix batches integrated into one PR. Code-level only; CI on PR head is compile/test proof; device behaviours listed unverified.

## Verdict
NOT fully true on `eb0369f`. Core state machines strong (buffering≠paused, pause≠generation, settings invalidate unplayed, queue single-running/refund-once/terminal, checkpoint fingerprint, delete commit-first, one import gate, single resume store, rollback stores, single Settings, clone cleanup), but boundary violations found in all 4 areas. Serious: preview hijacks reader/queue with no restore; single-item Up Next dead-ends behind clip playback; ownership bypasses (Speak stream, recorder over buffering reader, preview remote); chapter-gap explicit pause ignored; saved-audio has no fingerprint (wrong-voice/stale-text counts downloaded); background queue restart + inactive CPU refill; CPU-mode swap races; language-pack missing fails every job; import-after-delete production path bypass; delete prune failures ignored; iCloud restore overwrites despite missing-only promise; cache-clear snapshot race.

## Evidence by invariant
- I1 ownership: token correct, claim doesn't pause previous; bypasses SpeakView stream, CloneView recorder buffering, preview remote/quick-preview, preview-end Now Playing cleared. VIOLATION.
- I2 buffering: core PASS + tests; chapter-gap/OCR intent cleared, explicit pause no-op, minimise stalls. VIOLATION boundary.
- I3 settings version: main PASS; sentence-gap mid-generated, external pronunciation/language, in-use voice delete, share stale. VIOLATION.
- I4 checkpoint PASS; saved chapter/clip audio existence-only no fingerprint. VIOLATION.
- I5 queue PASS; markRunning no backoff check (drain discipline only).
- I6 refund core PASS; text-edit yield cap burns attempt; error handler acts through user pause.
- I7 terminal PASS mostly; resumeAll resumes individually-paused/unknown-status.
- I8 delete commit-first PASS; files deleted before prune/cancel, prune failures ignored, book download always-true.
- I9 rollback PASS stores+most callers; reader pronunciation caller, PhraseStore, two-file compensation.
- I10 future/corrupt PASS mostly; queue future envelope overwritten, seed ignores .bak.
- I11 generation identity PASS mostly; detached-save clobber, Library regenerate no recheck, promote race.
- I12 import gate PASS staging; production addBook bypasses addBookAsync H×I, stale delayed open, double-gate duplicate, App single-slot FIFO loss, gate key excludes title/source.

## UI rows
Import routing PASS; Library VIOLATION (UpNext dead-end, book download delete unreachable, partial offline filter); Voices VIOLATION (preview hijack, compare orphan, designed double-tap); Clone PASS except preview/44pt; Settings minor (iCloud toggle-cancel stays On, cache-clear hook); Home/Create PASS except above. Rollback callers PASS (old exception closed), destructive confirmations PASS, single Settings PASS, merge-union regressions none structural.

## Fixes / PR
See final report / PR body for integrated fix list, tests, and explicit remaining exceptions (preview restore coordinator, chapter-gap state, CPU swap serialisation, saved-audio fingerprint sidecar, pronunciation snapshot, delete files-last/prune tombstone, import-after-delete tombstone, SSRF TOCTOU, iCloud merge/tombstones, XCUITest, device: background GPU/CPU refill, force-close, interruption/AirPlay, clone mic, thermal).
