# PocketVoice review checklist

Per-risk-area checks for whoever reviews a PR (human or agent). Work through
the sections the PR touches; the PR template asks you to confirm them.
Background and gates: [`QUALITY_SYSTEM.md`](QUALITY_SYSTEM.md).

## Every PR

- [ ] One surface, files listed up front, no other open PR touches them (§5).
- [ ] Required checks green on the *current* head: `unit-tests` and
      `screenshots` (the only required PR checks; `build` is skipped on
      PRs by design and must not be required). Not pending, not "green
      before the last push". Screenshot artifact actually viewed,
      light and dark.
- [ ] Bug fix ⇒ regression test (or named manual/device check + why).
- [ ] No drive-by edits outside the surface; diff is readable end to end.
- [ ] Status stated as a §2 state with evidence; deviations/exceptions named.

## Audio ownership (highest-risk area)

Current owners that must not multiply: `AudioPlayer` (library playback,
queue, lock-screen/remote commands, `AVAudioSession`), `LiveReaderPlayer`
(streaming reader), `LiveStreamPlayer`, `AudioRecorder` (clone capture),
voice-preview playback in `VoiceControls`.

- [ ] Exactly one owner is audible at a time. Starting any playback/recording
      stops or suspends the others through the existing owner — no new
      `AVAudioPlayer`/`AVAudioEngine`/`AVAudioPlayerNode` created in a view.
- [ ] `AVAudioSession` category/mode set by the owner only; activation and
      `setActive(false, options: .notifyOthersOnDeactivation)` paired on every
      exit path (finish, stop, error, dismiss, interruption).
- [ ] Remote commands / Now Playing have a single registrant (`AudioPlayer`);
      reader/stream actions route through its handler, never register twice.
- [ ] Interruptions (call, Siri, alarm) and route changes (headphones out)
      handled: pause + state consistent + resume only if the system says so.
- [ ] Background/lock-screen: playback continues, controls act on the thing
      actually playing, highlight/position still correct on return.
- [ ] Scrub/seek/rate changes apply to the live player; voice/settings changes
      apply to succeeding sentences only, not retroactively or not at all.
- [ ] Timers/observers/tasks cancelled on stop/dismiss — no zombie progress
      updates, no retain cycle keeping a player alive.
- [ ] Anything audio claimed "working" was heard, or is explicitly listed as
      awaiting device verification. Compile/screenshot proof ≠ audio proof.

## Parsers & importers (regex risk)

Applies to `ArticleExtractor`, `AdvancedImporter`, `FeedImporter`,
`DocumentImporter`, `ClipboardShare`, `SpeechTextNormalizer`,
`VoiceControls`, reader structure parsing (`ReaderSupport`, `Stores`).

- [ ] Every parser change ships fixtures: the real failing input (trimmed,
      anonymised) as a test, plus the expected output asserted exactly —
      structure preserved (paragraphs, headings, lists, quotes), not just
      "non-empty".
- [ ] Malformed-input cases covered: nested/unclosed tags, entities
      (`&amp;`, numeric/hex), CDATA, attribute order/quoting, `<script>`/
      `<style>`/nav boilerplate, unicode/emoji, CRLF, very long input,
      empty/whitespace-only input.
- [ ] No new regex for a job a real parser does (XML/HTML/JSON): prefer
      `XMLParser`/structured decoding; if regex stays, the PR says why and the
      fixture set above is the price.
- [ ] Failure mode is graceful: unparseable input yields a clear error or a
      faithful plain-text fallback — never silently mangled/truncated text,
      never a crash, never an infinite loop (bounded matches/iterations).
- [ ] Round-trip sanity: extracted text reads in original order with original
      paragraph structure; spoken normalisation doesn't eat numbers, dates,
      currency, abbreviations or emphasis markers it shouldn't.

## State — one source of truth

- [ ] Each fact has exactly one owner (e.g. `AppState`, a store, or a file);
      views read/derive, they don't keep a second mutable copy in `@State`.
- [ ] `@AppStorage`/`UserDefaults` keys are defined once (no stringly-typed
      duplicates); a key rename ships a migration or reads the old key.
- [ ] Persisted models decode old data (new fields optional/defaulted);
      a decode failure doesn't wipe the library/draft/voices.
- [ ] Draft/clip/voice identity is stable across save → kill → relaunch;
      undo/clear/regenerate can't resurrect or orphan files.
- [ ] Async completions check they're still current (generation/import IDs)
      before writing state — a late result never overwrites a newer action.

## Destructive actions

Delete clip/voice/download, clear draft/text, reset, cache/model purge,
overwrite on regenerate/import.

- [ ] Irreversible actions confirm first, naming the item and consequence
      ("Delete 'Chapter 3' and its audio?"), with a destructive-styled button
      and an easy cancel. Undo offered where feasible (draft clear).
- [ ] Deleting what's playing/selected/queued stops playback and clears
      selection/queue references — no dangling player or crash.
- [ ] File + metadata deleted together (or failure surfaced); no orphaned
      audio, no metadata pointing at a missing file.
- [ ] Bulk/cascade deletes (voice → its clips, model pack purge) state the
      full scope in the confirmation and are tested at the store level.
- [ ] Nothing destructive runs on launch, migration, or error recovery
      without the user's explicit action in that moment.

## UI — mockup contract, contrast, targets

Paper Reader tokens (`DesignSystem.swift`): light cream `#FAF6EF` / ink
`#1C1917` / amber `#D97706` / highlight `#FDE68A`; dark charcoal `#171512` /
cream `#F5EFE6` / amber `#F59E0B` / highlight `#92400E`.

- [ ] Mockup approved before code; screenshots (light + dark) diffed against
      it; every deviation named in the PR.
- [ ] Skeleton identical across screens: floating mini-player above floating
      pill tab bar in the same positions; reader hides tab bar, transport dock
      in the same position family; 20pt margins / 20pt card radius / hairlines.
- [ ] Colours come from theme tokens only — no hard-coded hex/white/black in
      views; both modes checked, including sheets, empty states, disabled
      states and the highlight (readable text on `#FDE68A` / `#92400E`).
- [ ] Contrast: body text ≥ 4.5:1, large text/icons ≥ 3:1 against their
      actual background in *both* modes (muted text and amber-on-cream are
      the usual failures — check, don't eyeball).
- [ ] Touch targets ≥ 44×44pt (pad small icons; don't shrink the hit area to
      the glyph), spacing prevents adjacent-target mis-taps, primary action
      reachable one-thumb.
- [ ] Dynamic Type: largest sizes don't clip/overlap; fixed heights and
      single-line truncation justified. VoiceOver labels on icon-only
      controls; selected/playing state not conveyed by colour alone.
- [ ] Long/empty/error/loading states screenshotted or explicitly reasoned:
      long titles, zero clips, no network, model not downloaded, generation
      in progress. Keyboard dismissible; content not hidden behind bars.
- [ ] Highlighting: rounded, tracks the currently spoken sentence/word,
      original paragraph structure intact, auto-scroll doesn't fight the user.

## Concurrency & performance

- [ ] Main-actor isolation respected; heavy work (extraction, synthesis,
      mastering) off the main thread; UI updates back on main.
- [ ] Tasks are cancellable and cancelled (view disappear, new generation,
      tab switch); no duplicate generation/import from double-taps.
- [ ] Memory: model/audio buffers released after use; no whole-library loads
      for a single clip; large imports streamed or bounded.
- [ ] No polling loops where a callback/observation exists; timers invalidated.

## Release/IPA

- [ ] IPA built from the merged commit after `unit-tests` + `screenshots`
      passed; stamped name (`PocketVoice-unsigned-<sha>-b<n>.ipa`), size
      and SHA-256 reported; delivered as an attachment, not a
      login-and-fetch link. Unsigned = no entitlements: App Group +
      share/widget App IDs are recreated (or lost) at sideload re-sign;
      free Apple ID = 3 App IDs, 7-day expiry.
- [ ] Device-only list stated (install, int8 model load, mic clone, share
      sheet/App Group, background/lock screen, camera OCR, CarPlay) with what
      is confirmed vs still outstanding.
