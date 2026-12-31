# Task C — Library / Import / Voices / Settings action audit (2026-12-31)

Base: `main` `18a9a5c`. Open PRs inspected: #103–#108 (all based on
`18a9a5c`). Method: code-path inspection of every action on the screens
below against main **and** the PR #104/#107/#108 diffs, so rows already
fixed there are not re-fixed here. No device/simulator run was available;
`VERIFY` rows need CI + physical iPhone confirmation. This PR is
file-disjoint from #103–#108 (see Conflicts).

Status key: `OK` sound on main · `104/107/108/106/105/103` fixed in that
PR · `HERE` fixed in this PR · `EXC` exception (owned elsewhere or a
product decision, named explicitly) · `VERIFY` needs CI/device proof.

## Import (Add sheet, paste, URL, files, EPUB/PDF/OCR, share, deep link, clipboard)

| # | Action | Status | Notes |
|---|--------|--------|-------|
| I1 | Add sheet: Import Book/File, Paste Clipboard, Web Article URL, Scan, Podcast/RSS, Write Studio, Close | 104 | Copy corrected (MD/VTT/image, scan wording); routing via ImportCoordinator staging |
| I2 | Paste clipboard (text/URL/transcript) | 104+108 | Confirmation staging, expiry required, header/marker/caps; 108 app-level alert may double-confirm (see Conflicts) |
| I3 | Create paste button / clear / undo / starters | 105+HERE | SpeakView owned by #105; starter chips raised to 44 pt here |
| I4 | URL extract (Add sheet + Create URL card + link suggestion) | 104+HERE | SSRF fail-closed in 104; Create URL field now trims newlines too here; suggestion banner has no dismiss (EXC, caller in #105) |
| I5 | File picker (EPUB/PDF/DOCX/TXT/MD/SRT/VTT/image) | 104 | Magic-byte sniffing, empty guard, encodings, caps during parse |
| I6 | EPUB import (spine/chapters/cover) | 104 | Spine dedupe, 2,000-chapter cap, ZIP bounds/CRC, cover pixel cap |
| I7 | PDF import + lazy OCR chapters | 104 | 20M-char budget during extraction, OCR caps/cache |
| I8 | DOCX import | 104 | Hidden runs dropped, headers/footers/endnotes labelled; comments/true numbering EXC |
| I9 | SRT/VTT subtitle import, YouTube help alert (paste transcript / import file / cancel) | 104 | Single-cue, >99 h, min/sec validation |
| I10 | Scan printed pages (camera, cancel, OCR progress, swipe-dismiss) | 104 | Recognised text kept on swipe-dismiss; OCR ordering EXC |
| I11 | Feed/RSS/Apple Podcasts import (load, cancel, episode import) | 104 | Bounded loader, transcript score order, duplicate episode IDs, stale-feed clear |
| I12 | Share extension (text/URL/HTML/file, auto-copy, notification) | 104 | Inbox queue ID/TTL/cap, privacy stripping, generic notification |
| I13 | Deep links `extract`/`speak` | 104+108 | Staged confirmation before fetch/import; single-gate reconciliation needed |
| I14 | Deep links `play`/`continue`/`tab/*` (widget) | 108+104 | Open paused in 108; widget stale-state fixes in 104; tab-route dismissal EXC in 104 body |
| I15 | Clipboard payload consume (changeCount, expiry, duplicate headers) | 108+104 | Fresh expiry required both; changeCount marked only after confirm/cancel in 108 |
| I16 | Shortcuts/App Intents (Read Text etc.) | 104 | Capped/sanitised/queued into confirmation |
| I17 | Import progress / cancel extraction / error banner | 104 | Presentation generation token, cancel clears deferred queue |
| I18 | Onboarding-deferred import flush | 104 | Cancel clears onboarding queue |

## Library (search, sort, filter, collections, bookmarks, highlights, delete, download, export)

| # | Action | Status | Notes |
|---|--------|--------|-------|
| L1 | Search toggle, text field, clear | 107 | Metadata/chapter-title render search; no full-text scan per render |
| L2 | Body/chapter/article search (run, cancel, no-results, open hit) | 107+108 | Explicit, cancellable, generation-tokened; search index caps in 108 |
| L3 | Sort (newest/oldest/title/longest) | OK/107 | Picker in library menu; render-path cost fixed in 107 |
| L4 | Filters (all/books/articles/offline/in-progress/unplayed/finished/favourites) | 107 | Pending-filter consume; offline readiness cached by revision |
| L5 | Editorial vs compact list toggle; See-all books/articles | 107 | Dead code removed |
| L6 | Collections: select/all shelves, new, edit (name/icon/domains/voice/rate), delete, manage | 107+108 | Named destructive confirmations in 107; two-file commit + rollback in 108; no undo EXC |
| L7 | Move clip to collection / none | 108 | Collections+clips commit ordering; caller ignores Bool result EXC (LibraryView owned by 107) |
| L8 | Open clip/book/article, Continue card, hero | 107+108 | Chapter identity by index in 108; recency derivation in 107; no last-opened timestamp EXC |
| L9 | Play all / queue all / play next / add to Up Next | 107 | Idle starts reader, skipped items reported, live-stream rejected with notice |
| L10 | Favourite toggle (row, menu, VoiceOver action) | 108 | Favourite key = UUID for clones, no preset collision |
| L11 | Rename clip (alert save/cancel) | 107+108 | Trim/blank validation 107; persistence rollback 108 |
| L12 | Edit text | 105 | SpeakView edit routing owned by #105 |
| L13 | Download/generate offline (clip, book, chapter, all), queue sheet pause/resume/retry/clear/clear-completed | 107+108+106 | Truthful counts 107; queue persistence/dedupe/caps 108; breaker/pause semantics 106 |
| L14 | Delete downloaded copy | 107+108 | Confirmation 107; stale-delete acts only on stored clip 108 |
| L15 | Delete clip/book | 107+108 | Named confirmation 107; orphan/queue/annotation pruning 108; no undo EXC |
| L16 | Share audio, Save to Files, Convert to M4A, export audiobook, export notes Markdown | 107+106 | Share-existence check + menu deferral 107; M4A/M4B disclosure + silent-skip throws 106 |
| L17 | Regenerate with voice | 107 | Busy gating; downloaded edit/regenerate handling |
| L18 | Bookmarks (add/list/delete/jump) | 108+105 | documentID = clip/book UUID in 108; LiveReaderView hash-key overlap with #105 (Conflicts) |
| L19 | Highlights (add/list/delete/export notes) | 108+105 | Rollback mutators 108; reader surface 105 |
| L20 | Draft continue banner | 108 | SpeakDraft recovery, title-only draft kept |
| L21 | Cover display / apply cover metadata | 104+108 | Pixel-bomb cap + thumbnail cache 104; rollback on save failure 108 |
| L22 | Import progress + notice/error banners | 104+107 | See I17 |

## Voices (picker, clone, designed, studio, delete)

| # | Action | Status | Notes |
|---|--------|--------|-------|
| V1 | Voice picker search, tone filters, clear-on-close, layout menu | 107 | Search fields/filters incl. clones |
| V2 | Tap preview / tap again select (picker, Voices, Studio, Settings, PhraseBoard) | 107 | Armed freshness predicate + 10 s expiry; ownership-based preview stop |
| V3 | Compare mode A/B, tap-to-deselect, clear compare, VoiceOver actions | 107 | Cap, cancel, rate save/restore, revert in Studio |
| V4 | Favourite voice, context menu (preview/select/delete) | 107+108 | See L10 |
| V5 | Designed voices: audition reference, save, use, delete | 107 | Reference-audition labelling, per-recipe busy, bounded cache, save-error surfacing; picker duplicate labelling partial EXC; store-rollback verification missing (same pattern fixed for clone HERE; VoicesView owned by 107) EXC |
| V6 | Voice Studio: rename, replace sample, pace slider, test sentence, pronunciations add/delete | 107+108 | Pronunciation caps/single-pass 108; replace-sample entry opens CloneView (V8+) |
| V7 | Delete cloned voice (voice only / with clips) | 107+108 | Confirmations 107; tunings+metadata commit, files last, rollback 108 |
| V8 | Clone: record start/stop, auto-stop, mic level/route warnings | HERE+106 | Recorder session/HFP in 106; auto-stop ignored during clone/import here |
| V9 | Clone: upload audio/video file | HERE | Cap enforced during copy (was copy-then-check), extension whitelist, picker-cancel no longer an error, concurrent-import guard |
| V10 | Clone: pending/deep-link upload arrival | HERE | No longer silently discards an existing sample; routes via discard confirmation; blocked while recording with message |
| V11 | Clone: trim scrub/slider, 5/8/10 s lengths, pick clearest, jump to cleaner stretch | HERE | Quality report bound to exact sample+start+length (stale report could previously pass Continue/Save); pick-clearest no longer overwrites a scrub made during search; 44 pt targets |
| V12 | Clone: preview window start/stop | HERE | Stop now cancels a still-preparing preview (previously playback started after stop); scrub/resize stops stale preview; generation-tokened |
| V13 | Clone: name, default-narrator toggle, consent toggle | HERE | Name normalised/capped at 60, control chars stripped; replacing a non-default voice no longer defaults the toggle on |
| V14 | Clone: create/update voice save | HERE+108 | Stored state verified after add/rename/replace (silent rollback in 108 previously still showed success + selected a missing voice); rename-before-replace keeps old sample intact on failure; referenced files never deleted in catch; header/trim/name gated while cloning |
| V15 | Clone: success test-sentence preview, Done/Open Voices | HERE | Stop works during synthesis (was disabled); leaving via Done/Open Voices stops own preview; temp file tracked and removed |
| V16 | Clone: cancel/back/replace/discard confirmations, tab-leave/sheet-dismiss | HERE+107 | 107 destroys Clone on tab leave; disappearance now cancels work, stops only own previews, removes sample/preview temps and clears activeCloneURL (previously orphaned). Back at trim step still routes to discard confirmation — relabelling is a UI-copy decision EXC |
| V17 | Clone: short sample (<3 s) recovery | HERE | Explicit guidance + Replace path; Continue/Save remain gated |
| V18 | PhraseBoard: play, add, delete, category | 107 | Hoisted store, corrupt recovery + export, stop-on-leave |
| V19 | Duplicate voice name on clone/designed save | EXC | Allowed by ID; blocking/warning is a product decision |

## Settings (AboutView, appearance, iCloud, notifications, model, storage)

| # | Action | Status | Notes |
|---|--------|--------|-------|
| S1 | Settings entry (tab vs sheet), Done | 107 | Tab-only; legacy presentSettings selects tab |
| S2 | Appearance mode + page texture swatches | 107 | DesignSystem palette/texture items EXC in 107 body |
| S3 | Speech model precision picker, language packs download/use/delete, load/download/cancel/retry | 107+106 | Active pack undeletable 107; corrupt-pack repair + canonical containment 106 |
| S4 | Voice tone / studio polish / pacing menus | 107 | Preview ownership stop |
| S5 | Auto-play next unread, skip boilerplate, keep-awake, compatibility toggles | OK+108 | Pace/rate clamps, dangling selected-voice reset in 108 |
| S6 | Pronunciation dictionary add/delete/preview, keyboard Done | 107+108 | Lazy lists 107; caps 108 |
| S7 | Safari Share & Shortcuts: auto-copy toggle, instructions | 104 | localOnly + expiry auto-copy; pref fallback; AboutView auto-copy pref noted EXC in 108 body |
| S8 | iCloud backup toggle, back up now, restore | 107+108 | Honestly labelled one-way backup/restore-missing, confirmations, zero-copy never success 107; same-size-newer copy, no clobber of newer destination 108; true merge/tombstones/versioning EXC (needs store ownership) |
| S9 | Storage summary, clear preview cache, clear temporary cache | 107 | Estimates marked ~, clear recheck + partial reporting; full lease coordination EXC |
| S10 | Listening stats entry/sheet | 107 | Locale week/labels, streak caption; day recorded on playback not open (108) |
| S11 | Diagnostics share, attribution/licences rows | 107 | Per-preset/per-seed licences |
| S12 | Notifications: onboarding Notify me / notify-when-complete | 107 | Real authorization status; no Settings notifications row exists — adding one is a product decision EXC |
| S13 | Onboarding sample download/play, skip, model choice | 107 | Error surfacing, derived model size, truthful duration |

## Conflicts and merge coordination

File overlap among #104/#107/#108: only `ClipboardShare.swift`
(#104 ∩ #108). #107 is file-disjoint from both. This PR touches only
`CloneView.swift`, `SpeakEditorCard.swift`,
`RobustnessPhase2Tests.swift` and this doc — none appear in #103–#108,
so it is file-disjoint from all six.

Semantic conflicts to reconcile at merge (not file conflicts):

1. **Double confirmation**: #104 stages external imports in
   ImportCoordinator; #108 adds an app-level confirmation alert for the
   same deep-link/clipboard payloads. Land one gate, not both.
2. **Clipboard expiry**: #104 and #108 both reject legacy no-expiry
   payloads — consistent, but the ClipboardShare.swift textual conflict
   must keep the stricter duplicate/unknown-header rules from #104.
3. **Bookmark identity**: #108 keys bookmarks by clip/book UUID;
   #105's LiveReaderView still hash-keys. Reader must adopt UUID keys
   or bookmarks split across stores.
4. **Silent store rollback**: #108 mutators roll back on save failure;
   #107 callers (Library delete/collection, designed-voice save) ignore
   results and can still show success. Clone save verifies stored state
   here; apply the same pattern in #107 surfaces.
5. **Clone tab destruction**: #107 destroys Clone on tab leave; without
   this PR's disappearance cleanup the sample temp + activeCloneURL
   orphan. Merge both, in either order.
6. **iCloud**: #107's honest one-way labelling + #108's newer-wins copy
   still do not provide merge/tombstones. Do not market as sync.
7. **Preview ownership**: #107 ownership-based stop + this PR's
   clone-preview/test keys are complementary; there is still no global
   preview coordinator (EXC in #107).

Suggested merge order: #108 → #104 (reconcile ClipboardShare + single
confirmation gate) → #107 → this PR. #103 (CI) should land before any
of them is trusted, since #104–#108 currently show only Revyl checks
(no unit-tests check run) and #103's unit-tests/screenshots checks
are failing on its head.

## Exceptions (explicit, not silently skipped)

- Designed-voice save and Library destructive actions ignoring #108
  rollback results (owned by #107) — pattern to copy is in CloneView.
- True iCloud merge/tombstones/versioning; notifications Settings row;
  duplicate voice-name policy; clone Back-vs-discard labelling;
  extract-suggestion dismiss (caller in #105); DOCX comments/numbering;
  OCR reading order; SSRF DNS-rebinding TOCTOU residual (#104).
- No compile/device verification locally (no Mac): CI unit-tests on
  head + physical iPhone clone record/upload/preview/save, tab-leave
  cleanup, and replace-sample flows are VERIFY before merge.


---

## Matrix verify addendum — PR #109 clone (2026-12-31)

Head before verify `a10aae8`. Precedence applied: delete/discard > lifecycle >
explicit pause/audio ownership > storage rollback > settings/quality identity >
play intent > confirmation-gated import (last, never discarding a sample).

### Fixes in this verify pass
- Discard/reset now cancels in-flight import (generation + detached-copy
  cancellation flag): import-after-discard can no longer resurrect a sample.
- Pending/deep-link upload defers while recording/cloning/extracting instead
  of being silently dropped; retries when the blocker clears; discard
  confirmation keeps the request until the user decides.
- Quality identity binds file fingerprint (size+mtime), not path alone;
  auto-pick/pick-clearest reports only bless their exact start — clamped
  windows re-analyse; pick cancelling analysis reschedules it.
- Analysis generation token (same-path sample replacement); replace/reset
  stop created-voice preview; created preview does not play a deleted voice.
- Save: rename compensated (renamed back) if replace-sample rolls back;
  cached-voice-data copy failure surfaced honestly, voice still saved.
- Import: unknown extension rejected (never relabelled .mov), busy import
  surfaces an error, copy refuses existing destination/same-file (no
  truncate-then-delete), honours cancellation and removes partials.
- Name strips bidi/zero-width spoofing scalars; window math NaN/inf-safe;
  preview stops do not persist a playback position.

### Missed clone actions/states added
| Row | Action/state | Verdict |
|---|---|---|
| CX1 | Header/back, source-mode record/upload switch | OK; tab-leave destruction + disappearance cleanup (V16) |
| CX2 | Waveform scrub + VoiceOver adjustable, 5/8/10s chips, Jump to cleaner stretch | FIXED identity/re-analyse above |
| CX3 | Consent toggle, default-narrator toggle, name field/keyboard | OK; consent resets on new sample; duplicate-name policy EXC (V19) |
| CX4 | Success Done/Open Voices/test preview, replace/discard confirmations | FIXED deleted-voice preview guard |
| CX5 | Recording auto-stop, mic route/level, permission failure | EXC-106/device; auto-stop during clone/import deletes take silently — device/product check owed |
| CX6 | States: background/inactive mid-record/clone, interruption, low storage, model not ready, double-tap save/import, rapid tab switch | Partial: generation/cancel guards; lifecycle/device EXC-106 |
| CX7 | File picker cancel, unsupported type, oversized/lying-size source, security-scoped access end | FIXED rejection/cap/cancel above |

### Tests added
RobustnessPhase2Tests: bidi/zero-width name, non-finite window math,
fingerprint identity, pending-upload decision, copy destination/same-file
guards, copy cancellation. Extension test updated to rejection semantics.
Not compiled locally (no Mac); CI + physical iPhone clone flows are the gate.
No merge.
