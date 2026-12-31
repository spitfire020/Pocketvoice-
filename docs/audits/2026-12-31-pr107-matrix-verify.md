# PR #107 matrix verify — UI/library/voices/settings (2026-12-31)

Base main `18a9a5c`, head before verify `4e0f188`. Precedence: delete/identity > lifecycle > explicit pause/audio ownership > storage integrity/rollback > settings version (unplayed) > play intent > live generation > queue pause > confirmation-gated import. Store mutators roll back silently, so #107 callers now verify stored state before claiming success/selecting/dismissing. No merge.

## 72 rows

| Row | Verdict | Evidence |
|---|---|---|
| I1 | EXC-104/105/108 | Not in #107 diff; confirmation/SSRF/import gate owned by #104/#108, Speak by #105. Not verified here. |
| I2 | EXC-104/105/108 | Not in #107 diff; confirmation/SSRF/import gate owned by #104/#108, Speak by #105. Not verified here. |
| I3 | EXC-104/105/108 | Not in #107 diff; confirmation/SSRF/import gate owned by #104/#108, Speak by #105. Not verified here. |
| I4 | EXC-104/105/108 | Not in #107 diff; confirmation/SSRF/import gate owned by #104/#108, Speak by #105. Not verified here. |
| I5 | EXC-104/105/108 | Not in #107 diff; confirmation/SSRF/import gate owned by #104/#108, Speak by #105. Not verified here. |
| I6 | EXC-104/105/108 | Not in #107 diff; confirmation/SSRF/import gate owned by #104/#108, Speak by #105. Not verified here. |
| I7 | EXC-104/105/108 | Not in #107 diff; confirmation/SSRF/import gate owned by #104/#108, Speak by #105. Not verified here. |
| I8 | EXC-104/105/108 | Not in #107 diff; confirmation/SSRF/import gate owned by #104/#108, Speak by #105. Not verified here. |
| I9 | EXC-104/105/108 | Not in #107 diff; confirmation/SSRF/import gate owned by #104/#108, Speak by #105. Not verified here. |
| I10 | EXC-104/105/108 | Not in #107 diff; confirmation/SSRF/import gate owned by #104/#108, Speak by #105. Not verified here. |
| I11 | EXC-104/105/108 | Not in #107 diff; confirmation/SSRF/import gate owned by #104/#108, Speak by #105. Not verified here. |
| I12 | EXC-104/105/108 | Not in #107 diff; confirmation/SSRF/import gate owned by #104/#108, Speak by #105. Not verified here. |
| I13 | EXC-104/105/108 | Not in #107 diff; confirmation/SSRF/import gate owned by #104/#108, Speak by #105. Not verified here. |
| I14 | EXC-104/105/108 | Not in #107 diff; confirmation/SSRF/import gate owned by #104/#108, Speak by #105. Not verified here. |
| I15 | EXC-104/105/108 | Not in #107 diff; confirmation/SSRF/import gate owned by #104/#108, Speak by #105. Not verified here. |
| I16 | EXC-104/105/108 | Not in #107 diff; confirmation/SSRF/import gate owned by #104/#108, Speak by #105. Not verified here. |
| I17 | EXC-104/105/108 | Not in #107 diff; confirmation/SSRF/import gate owned by #104/#108, Speak by #105. Not verified here. |
| I18 | EXC-104/105/108 | Not in #107 diff; confirmation/SSRF/import gate owned by #104/#108, Speak by #105. Not verified here. |
| L1 | OK-107 | Metadata-only render search; LibraryView.matchesMetadataSearch + existing test. |
| L2 | OK-107/EXC-108 | Explicit cancellable chapter/article search in #107; index caps #108. |
| L3 | OK-107 | Sort picker; render cost fixed in #107. |
| L4 | OK-107 | Filters incl. pending-filter consume; offline readiness cached. |
| L5 | OK-107 | Editorial/compact + See-all; dead code removed. |
| L6 | FIXED-verify | Collection save nil now keeps editor+draft open with error; delete verified before clearing selection. |
| L7 | FIXED-verify | Move-to-collection verified (collectionMoveVerified); failure surfaces, no false success. |
| L8 | OK-107/EXC | Open/Continue/hero resolve by ID; no last-opened timestamp (model exception). |
| L9 | OK-107 | Play/queue-all: idle starts reader, skips reported, live-stream rejected. |
| L10 | FIXED-verify | Clip favourite toggle verified; rollback surfaces error. |
| L11 | FIXED-verify | Rename verified against stored title; rollback surfaces error. |
| L12 | EXC-105 | Edit text routing owned by #105. |
| L13 | OK-107/FIXED | Queue sheet pause/resume/retry/clear; remove-job re-checks running at tap time. Breaker #106, persistence #108. |
| L14 | FIXED-verify | Delete-download verified (non-book flag); stale-delete guard #108. |
| L15 | FIXED-verify | Delete clip verified; rollback keeps clip and surfaces error. No undo (product EXC). |
| L16 | OK-107/EXC-106 | Share existence/menu deferral #107; M4A disclosure #106. |
| L17 | OK-107 | Regenerate busy-gated. |
| L18 | EXC-105/108 | Bookmark UUID #108 vs reader hash-key #105 — merge reconciliation owed. |
| L19 | EXC-105/108 | Highlights rollback #108, reader surface #105. |
| L20 | EXC-108 | Draft recovery #108. |
| L21 | EXC-104/108 | Cover caps #104, rollback #108. |
| L22 | OK-107/104 | Import/notice/error banners. |
| V1 | OK-107 | Picker search/tone/layout; clear-on-close. |
| V2 | FIXED-gen | Tap preview/tap-again select; armed freshness incl. future-clock guard; preview generation token (same-key restart). |
| V3 | FIXED | Compare A/B; clear/mode-off now stops own preview. |
| V4 | FIXED-verify | Voice favourite verified; context menu preview/select/delete. |
| V5 | FIXED-verify | Designed save verified before copy/select; rollback deletes orphan files, no dangling selection. |
| V6 | FIXED-verify | Studio rename/tuning/pronunciations verified; local state adopts stored, fields kept on failure. Replace-sample -> #109. |
| V7 | FIXED-order | Voice+clips: voice deleted+verified first, then clips verified; selection/queue reset only after verified delete. |
| V8 | EXC-109/106 | Clone record owned #109/#106. |
| V9 | EXC-109 | Clone upload owned #109. |
| V10 | EXC-109 | Pending upload owned #109. |
| V11 | EXC-109 | Clone trim/quality owned #109. |
| V12 | EXC-109 | Clone preview owned #109. |
| V13 | EXC-109 | Clone name/consent owned #109. |
| V14 | EXC-109 | Clone save owned #109. |
| V15 | EXC-109 | Clone success preview owned #109. |
| V16 | OK-107/109 | Clone destroyed on tab leave (#107) + disappearance cleanup (#109). |
| V17 | EXC-109 | Short-sample recovery #109. |
| V18 | FIXED-gen | PhraseBoard generation token, delete verified, stop-on-leave own key only. |
| V19 | EXC-product | Duplicate voice names allowed by ID; policy decision owed. |
| S1 | FIXED | Settings tab-only; presentSettings consumed on appear + after onboarding, not only onChange. |
| S2 | OK-107 | Appearance/texture swatches. |
| S3 | FIXED-guard | Language-pack delete re-checks active pack at confirm time; precision/download #106. |
| S4 | FIXED-protected | Tone/studio/pacing preview-cache clear now keeps playing/protected previews. |
| S5 | OK/EXC-108 | Toggles; dangling selected-voice reset #108. |
| S6 | FIXED-verify | Pronunciation add/delete verified, fields kept on rollback, preview generation token. |
| S7 | EXC-104 | Safari auto-copy #104. |
| S8 | FIXED-order | iCloud backup payload-before-metadata, atomic replace, empty-metadata never overwrites, up-to-date truthful. Merge/tombstones EXC. |
| S9 | FIXED-protected | Cache clear per-file protected check; partial reporting. Full lease coordination EXC. |
| S10 | OK-107 | Stats entry/sheet; day recorded on playback #108. |
| S11 | OK-107 | Diagnostics/attribution. |
| S12 | EXC-product | No Settings notifications row; onboarding status real. |
| S13 | FIXED-gen | Onboarding sample/voice preview generation + selected-voice guard. |

## Missed actions/states/conflicts added (X rows)

| Row | Action/state | Verdict | Evidence |
|---|---|---|---|
| X1 | Home Continue/shelf/recent/hero open | OK-107 | Resolve by clip ID; stale IDs pruned (Up Next fresh-resolve FIXED). |
| X2 | Home Up Next clear/remove/tap (reader+player queues) | FIXED | Clear confirmed, current playback continues; reader tap resolves fresh clip before open. |
| X3 | Home clipboard-link pill import/dismiss; Safari tip dismiss | EXC-104/108 | Import confirmation gate owned #104/#108; dismiss local. |
| X4 | Home offline-studio card, stats card, greeting/date | OK-107 | Derived in one pass; TimelineView refresh. |
| X5 | Mini-player open/±15/stop/toggle/context menu | OK-107/EXC-105/106 | Single-owner dispatch by source; reader/live semantics #105/#106. |
| X6 | Now Playing expand/speed/queue jump | EXC-105 | Reader/player owned elsewhere; queue jump from Home. |
| X7 | Stats daily-goal stepper, close/back, week/streak display | FIXED | DailyGoalLogic clamps stale stored goal; fraction NaN-safe. |
| X8 | Onboarding back/skip/next/page indicator | OK-107 | Page state local; completion flushes deferred import (#104). |
| X9 | Onboarding narrator select/show-all, sample play/pause/retry, download confirm | FIXED-gen | Generation token + selected-voice guard; bundled-preview fallback. |
| X10 | Onboarding Notify-me + model download/retry/precision | OK-107/EXC-106 | Real authorization status polled; model engine #106. |
| X11 | iPad sidebar selection/Add/Offline/Stats/Settings; keyboard chrome hide | OK-107 | Same tab state as phone; no second Settings instance. |
| X12 | Library offline-queue sheet: skip-front-matter toggle, pause/resume, retry/clear failed, remove job, clear completed, Done | FIXED-race | Remove re-checks running at tap; pause> enqueue semantics #106/#108. |
| X13 | Library collection editor icon/domains/voice/rate/cancel; shelf select/manage | FIXED-verify | Save failure keeps draft (L6). |
| X14 | Library notes/highlights search hits open; draft banner Continue | OK-107/EXC-108 | Hit resolves fresh clip, stale hit notices. |
| X15 | Voices language menu, layout, search/compare toggles, clone hero, active-narrator preview | OK-107/FIXED | Compare-off stops preview; active preview own-key stop. |
| X16 | Designed audition play/stop, save/use; Studio A/B menu, sample text, revert, replace sample | FIXED-gen/verify | Studio preview generation, deleted-voice guard, unique temp; tuning verified. |
| X17 | Phrase add sheet (text/category/save/cancel), segment switch, delete confirm | FIXED-verify | Delete verified; store hoisted across segment switch. |
| X18 | Picker layout/favourites/tone filters, add-custom, context menu use/studio/delete/favourite, compare play/use/clear | FIXED | Favourite verified; compare clear stops preview. |
| X19 | Settings expandable sections, precision/language download/use, tone/polish/pacing menus, toggles, auto-copy, iCloud toggle/backup/restore, stats sheet, diagnostics share | FIXED/EXC | See S3/S4/S6/S8/S9; true sync EXC. |
| X20 | States: empty/loading/error/corrupt-store banners, recovery notices, double-tap, rapid tab switch, sheet+alert stacking, stale entity in menu/sheet | FIXED-partial | Verified-state errors; generation tokens; fresh-resolve taps. XCUITest/device EXC. |
| X21 | States: background/inactive, interruption, route loss, thermal, Low Power, low storage, offline/no-model, iCloud unavailable | EXC-106/device | Lifecycle/GPU/background owned #106; device verification owed. |
| X22 | Accessibility: VoiceOver actions/labels, Dynamic Type, Reduce Motion, dark/light, 44pt targets | OK-107/VERIFY | Labels/actions in #107; screenshot/device proof owed (CI red #103). |

## Tests added
AuditImprovementsTests: library verification helpers (rename/delete/move/collection), About protected-path + atomic-replace (failure preserves destination, no temp litter), DailyGoalLogic clamp/step/fraction, armed-freshness future-clock. Not compiled locally (no Mac); CI unit-tests on head is the gate. Existing #107 tests unchanged otherwise.

## Exceptions (explicit)
Import rows I1-I18 and reader/TTS/background/storage rows owned by #104/#105/#106/#108 are not verified by this PR and must not be read as green. True iCloud merge/tombstones, notifications Settings row, duplicate voice-name policy, no-undo deletes, bookmark identity merge (#105/#108), global preview coordinator, XCUITest/device (background, interruption, AirPlay, thermal, clone) remain owed. Merge reconciliation: #107 callers now verify rollback; #106 clearSynthesisCache/cancelOfflineJob hooks do not exist on this base — cache clear uses protectedTempURLs + TTSEngine.clearSynthesisCache already present.
