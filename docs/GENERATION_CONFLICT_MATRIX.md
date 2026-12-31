# Generation / offline / background conflict matrix (PR #106)

Base main `18a9a5c`, PR #106 head audited `2151928`. Invariants:
I4 checkpoint identity+textHash+count+fingerprint; I5 ≤1 running queue
job, drain only unpaused/backoff-ready, enqueue never unpauses;
I6 attempt refunded exactly once on pause/yield/background, never on
real failure; I7 terminal jobs never resurrect except explicit
retry/re-enqueue; I11 generation result applied only if
generationID+session identity still current. Lifecycle rule above
all: no GPU-eligible inference submission while inactive/background
unless the resident manager is CPU-only; saved audio keeps playing.

## Actions × states

| # | Action | Conflict / state | Winner / behaviour | Evidence |
|---|---|---|---|---|
| G1 | Reader play/start | current sentence saved | play saved, generate lookahead bank 180s/32 | LiveReaderPlayer.start/kickGeneration, BackgroundSynthesisPolicy |
| G2 | Reader play | current not saved, foreground | buffering intent kept, priority generation | playCurrentIfReady, nextGenerationTarget |
| G3 | Reader play | background, bank ≥ watermark | saved audio plays, no synthesis | pauseGenerationIfNotPlaying |
| G4 | Reader play | background, bank < watermark, thermal ok | CPU-only refill to bank | maybeStartBackgroundCPURefill |
| G5 | Reader play | background, serious/critical thermal or low-power watermark | no refill, explicit paused notice, no silent buffering | shouldRefillInBackground, pauseGenerationIfNotPlaying |
| G6 | Prefetch chapter display | no playback intent | generate/save lookahead only, no autoplay | prefetchAhead (UI hook owed, reader owner) |
| G7 | Seek/tap sentence | generation in flight | session token++, old result discarded (I11), target priority | seek, generateSentence guards |
| G8 | Scrub/skip/next/prev | background paused generation | saved sentences play; refill rechecked on advance | advanceAfterSentence |
| G9 | Pause playback | generation running | playback pause ≠ generation pause; bank continues bounded | pause, generationLoop window |
| G10 | Resume playback | failed current sentence | one auto-retry, then skip/finish | playCurrentIfReady |
| G11 | Retry failed sentence | background paused | pending + priority; kick refuses while paused, foreground/refill resumes | retryFailedSentence, kickGeneration |
| G12 | Voice-only settings change | ready unplayed sentences | finished kept (106) vs invalidate lookahead (105) — merge reconciliation owed | applySettings |
| G13 | Speed/pitch/expressiveness/dialogue change | ready/generating unplayed | ready >current invalidated, in-flight >current cancelled/discarded | applySettings, generateSentence version guard |
| G14 | Settings change | mid-generated current sentence | regenerates or finishes; never marked failed for staleness | generateSentence catch |
| G15 | Settings change | during detached sentence save | stale saved sentence removed, regenerated (I11) | generateSentence post-save recheck |
| G16 | Pronunciation edit | generating affected sentence | token mismatch discards, loop regenerates | invalidateUnplayedSentences |
| G17 | Pronunciation/tuning edit | saved reader/synthesis cache | content-hash fingerprint busts cache | cacheFingerprint, spokenTextSettingsTag |
| G18 | Stop reader | generation/refill in flight | token+ID++, task cancelled, durable sentences kept | stop |
| G19 | Chapter finishes | next chapter / promote saved audio | promote only if clip/text unchanged, no running queue job, no saved audio yet | promoteLiveReaderAudioIfNeeded |
| G20 | Save reader audio | navigated to another chapter since open | saved under captured chapter, never live index | openLibraryBook onSave |
| G21 | Save/promote | clip deleted or text edited during async save | no resurrection; stale chapter file removed | onSave/promote identity guards |
| G22 | Speak generate | cache hit | durable cache replay, no model load, no GPU | synthesizeLong/synthesizeControlled cache-first |
| G23 | Speak generate | controlled/dialogue/mixed voice | assembled render cached under full ordered voice key | synthesizeControlled, mixed-v1 key |
| G24 | Speak cancel / regenerate | old run finishing late | runID guard; old result deleted, checkpoint kept | SpeakView generate (105-owned) |
| G25 | Speak background | keepalive expires | paragraph boundary throws backgroundPaused; checkpoint resumes foreground | ensureInferenceAllowed per paragraph |
| G26 | Preview/audition/phrase | repeated tap | short-render durable cache, namespaced from long | synthesize short-v1 |
| G27 | Preview | queue job running | foreground gate preempts queue, attempt refunded, queue deferred | withInferenceGate, drain cancellation |
| G28 | Clone encode / re-encode | background/inactive | submission rechecked, backgroundPaused, no GPU | cloneVoiceLocked, resolveClonedVoiceData |
| G29 | Clone sample replaced | saved audio/cache | content-hash voice key busts cache/checkpoint/reader fingerprint | voiceFingerprintKey |
| G30 | Enqueue clip/chapter/book | already pending same voice | dedupe no-op, truthful added count | upsertJob |
| G31 | Enqueue | pending job, voice/language/settings changed | pending snapshot updated, still one job | upsertJob pending branch |
| G32 | Enqueue | running job | snapshot unchanged, dedupe | upsertJob running branch |
| G33 | Enqueue | queue user/breaker paused | job paused, global pause + reason kept (I5) | enqueue, testEnqueueDoesNotClearQueuePause |
| G34 | Enqueue | completed/failed job | explicit re-enqueue resurrects, attempts reset (I7 exception) | upsertJob |
| G35 | Enqueue | saved chapter audio exists | skipped — voice/settings of saved file unverifiable (no metadata; Stores/108 exception) | enqueueChapterDownload, missingOfflineChapters |
| G36 | Enqueue | OCR chapter / empty text / no chapters | refused with error, no job | enqueueChapter/Clip/BookDownload |
| G37 | Enqueue | storage estimate > free | refused before queueing | GenerationStorage estimates |
| G38 | Skip-front-matter on | front-matter jobs pending/paused/running | pending/paused removed; running finishes | setOfflineQueueSkipFrontMatter, removePendingJobs |
| G39 | Skip-front-matter off | no active jobs for book | nothing enqueued (UI/state exception) | setOfflineQueueSkipFrontMatter |
| G40 | Queue drain | foreground synthesis busy | deferred, resumes on foreground idle | startOfflineQueueIfNeeded, onForegroundIdle |
| G41 | Queue drain | backoff-only jobs | drain exits, wakeup timer at next backoff | nextBackoffDate, queueBackoffTask |
| G42 | Queue drain | language pack missing | job failed (no attempt burned loop), explicit retry after download | drain language guard |
| G43 | Queue drain | language switch, job deleted/paused during switch | revalidated before synthesis (I11 queue form) | drain post-switch guard |
| G44 | Queue drain | queued cloned voice deleted | job failed with message, never fallback voice | drain voice guard, removeJobs(forVoiceID) |
| G45 | Queue drain | expressiveness changed since enqueue | enqueue snapshot consumed | drain jobExpressiveness |
| G46 | Queue drain | pronunciation/prosody changed since enqueue | current files used; checkpoint fingerprint invalidates old chunks (snapshot exception) | generationFingerprint |
| G47 | Queue pause (user) | job running, synthesis ignores cancel and finishes | attempt refunded once; audio cached/checkpointed, not saved/completed through pause; resume completes from cache | pauseAll, drain isPaused guard |
| G48 | Queue resume | breaker/user/background pause | explicit resume clears all; background-only resume never clears user/breaker | resumeOfflineQueue, resumeOfflineQueueIfBackgroundPaused |
| G49 | Retry failed | paused jobs stranded | explicit retry resumes paused alongside failed (I7 exception) | retryFailed |
| G50 | Clear failed/completed | running/pending jobs | terminal history only removed | clearFailed/clearCompleted |
| G51 | Cancel job / delete clip / delete download / delete voice | job running foreground or BG drain | both drain handles cancelled; save-time identity guard prevents resurrection | cancelOfflineJob(s), handleDeletedClonedVoice, containsJob guards |
| G52 | Text edited mid-generation | chapter/clip job | yield + checkpoint discard, capped yields then backoff failure | yieldForTextEdit |
| G53 | Text edited during M4A save | saved stale audio | removed, job requeued | drain post-save text guard |
| G54 | Model-level failure | every queued job would fail | breaker stages recreate→compat→int8→pause queue, attempts refunded | handleOfflineJobError, ModelRecoveryPolicy |
| G55 | Timeout / poisoned gate | hung CoreML | model-level breaker, not per-job attempt burn | ModelLevelFailure |
| G56 | Thermal critical | paragraph boundary | checkpoint + thermal pause, resume retries | synthesizeLongLocked |
| G57 | Thermal serious | BG drain mid-window | stop starting new chapters, reschedule BG | canContinueBackgroundQueue |
| G58 | Storage full mid-generation | checkpoint/cache save fails | checkpoint kept, temp returned, error surfaced | storeInSynthesisCache failure path |
| G59 | Scene inactive | reader + queue generating | both pause synthesis; saved audio plays; active resumes | PocketVoiceApp scenePhase |
| G60 | Scene background | queue drain foreground | cancel + yield refund + BG task scheduled | pauseOfflineQueue(forBackground) |
| G61 | Scene background | reader bank low | CPU refill single-flight, named owner hold | maybeStartBackgroundCPURefill |
| G62 | Scene background twice / keepalive expiry | CPU refill running | refill not stranded; already-CPU resume, expiry does not pause CPU refill | maybeStartBackgroundCPURefill, generationLoop expiration |
| G63 | Foreground return | CPU refill + BG queue both hold CPU mode | reader releases only its hold; queue drain not swapped under | BackgroundCPUModeOwners |
| G64 | Foreground return | user/breaker queue pause | not auto-resumed | resumeOfflineQueueIfBackgroundPaused |
| G65 | BGProcessingTask launch | no cached-language pending job / queue paused / thermal serious | completes without synthesis, reschedules where appropriate | runBackgroundProcessingTask |
| G66 | BGProcessingTask expiration | drain stuck in CoreML | cancel + prompt completion gate, job yields/refunds | expirationHandler, BGTaskCompletionGate |
| G67 | BGProcessingTask | model pack incomplete | never downloads in background; modelUnavailable pause | prepare bgCPUMode guard |
| G68 | Force-close | job running | running→pending/paused, attempt refunded once, checkpoint prefix resumes | OfflineGenerationQueue.load |
| G69 | Force-close | torn queue state/jobs writes | both directions reconciled, paused jobs never stranded unpaused | load reconciliation |
| G70 | Force-close | reader sentences / checkpoint chunks saved | fingerprint-gated restore; mismatch wipes, never stitches wrong voice (I4) | loadValidManifest, restorePersistedSentences |
| G71 | Checkpoint legacy/corrupt | chunks without fingerprint, corrupt manifest, truncated chunk | never adopts fingerprint, corrupt throws, truncated dropped (I4) | saveChunk, loadValidManifest |
| G72 | Cache corrupt/legacy | purgeable Caches entry, truncated WAV, large disclosure LIST | adopt valid legacy, delete corrupt, chunk-walk validation | adoptAndValidateCachedWAV, isValidCachedWAV |
| G73 | Cache eviction | >500 MB, protected/newest/orphan timings | LRU by last use, protected+newest kept, timings follow WAV | pruneSynthesisCache |
| G74 | Clear cache | playing/generating/referenced files | protected set kept incl. timings; AboutView caller hook owed (107) | clearSynthesisCache, AppState.clearSynthesisCache |
| G75 | Precision/language/compat switch | generation running | bounded drain wait, old settings kept if tail busy, commit only after drain | setPrecision/setLanguage/setCompatibilityComputeUnits |
| G76 | Delete language pack | active pack, concurrent generation | drain + switch gate through deletion, no resurrection download | deleteLanguage |
| G77 | Memory warning / idle unload | generation queued/running | unload only when truly idle | unloadIfIdle, activeOperations |
| G78 | Interruption/route loss | playback + generation | playback owner pauses/resumes; generation bank/checkpoint unaffected (105 playback rows) | LiveReaderPlayer observers |

## Exceptions / unverified

- No compile/device proof on latest head locally (no Mac); CI
  unit-tests on head is the gate. PR #106 head `2151928` had no
  status checks reported at audit time.
- Saved chapter/clip audio has no voice/settings/text fingerprint
  metadata (Stores, PR #108): enqueue/drain/promote existence
  shortcuts cannot prove the saved file matches the job snapshot.
- Reader voice-only change keeps finished unplayed sentences
  (PR #106) vs PR #105 lookahead invalidation: merge reconciliation.
- Pronunciation/prosody queue snapshot, battery/Wi-Fi BG gates,
  AboutView clear-cache protected hook, LibraryView regenerate
  identity rechecks, SpeakView background error surfacing:
  owned outside PR #106 files.
- Queue save-failure rollback (disk==memory) is PR #108
  performMutation merge work; PR #106 surfaces lastRecoveryNotice.
- Device-only: background GPU denial, BGProcessingTask scheduling,
  force-close, thermal, AirPlay/interruption, clone HFP.
