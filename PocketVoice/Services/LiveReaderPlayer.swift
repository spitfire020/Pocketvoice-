import AVFoundation
import Foundation
import MediaPlayer
import Observation
import UIKit

/// Settings that shape *generation*. Any change (voice, second voice,
/// speed, pitch, expressiveness, dialogue) rebuilds every ready
/// sentence after the current one, so the new settings apply from the
/// next unplayed sentence — including lookahead already generated.
/// Played sentences and the sentence currently playing are never cut.
struct LiveReaderSettings: Equatable {
    var voice: VoiceProfile
    var secondVoice: VoiceProfile
    var controls: VoiceControls
    var expressiveness: TTSEngine.Expressiveness
    var dialogue: Bool

    /// Identity of everything that changes generated sentence audio.
    /// Persisted reader cache is only restored when this matches.
    @MainActor
    func cacheFingerprint(engine: TTSEngine?) -> String {
        // Content-hash voice identity (same key as the synthesis
        // cache): size+mtime tags served stale saved sentences
        // after a same-size/same-mtime sample replacement, and the
        // pronunciation tag missed voice-tunings edits entirely.
        let prosody = ReaderProsodySettings.preferred
        let parts = [
            TTSEngine.voiceFingerprintKey(for: voice),
            TTSEngine.voiceFingerprintKey(for: secondVoice),
            dialogue ? "dialogue" : "single",
            "speed=\(controls.speed)",
            "pitch=\(controls.pitchSemitones)",
            "exp=\(expressiveness.rawValue)",
            "lang=\(engine?.language.rawValue ?? "unknown")",
            "precision=\(engine?.precision.rawValue ?? "unknown")",
            "compat=\(engine?.useCompatibilityComputeUnits == true)",
            "prosody=\(prosody.sentenceGapSeconds)/\(prosody.paragraphGapSeconds)",
            "spoken=\(TTSEngine.spokenTextSettingsTag())",
            "model=\(TTSEngine.modelVersionTag)",
        ]
        return GenerationStorage.textHash(parts.joined(separator: "|"))
    }
}

/// Sentence-level live reader: generation queue + player in one.
///
/// - Text is split into sentences; each sentence is synthesized separately
///   (priority: current sentence, then forward, seek target jumps the queue),
///   so highlighting/seeking/settings all operate on real sentence bounds.
/// - Playback position comes from the player node's sample time, never a
///   wall-clock estimate, so sentence + word highlighting track the audio.
/// - Only the current sentence buffer is scheduled at a time, which makes
///   seek and settings invalidation exact (no stale buffered audio can play).
/// - Generation is bounded for long articles: at most
///   `maxLookaheadSentences` ahead of the playhead, each sentence cached as
///   a WAV file on disk (never all samples in RAM). Playback loads one
///   sentence at a time; Save streams the cached files into one WAV.
/// - Generated sentences persist under Documents/Library/live-reader so
///   switching items or relaunching replays finished audio instead of
///   synthesizing it again.
@Observable
@MainActor
final class LiveReaderPlayer {
    struct Sentence: Identifiable, Equatable {
        let id: Int
        let text: String
        var paragraphIndex: Int = 0
        var blockKind: BlockKind = .paragraph
        /// Rough duration before generation (chars / speaking rate).
        let estimatedDuration: Double
    }

    enum SentenceState: Equatable {
        case pending
        case generating
        case ready(duration: Double)
        case failed
    }

    private(set) var sentences: [Sentence] = [] {
        didSet {
            derivedCacheVersion &+= 1
            // Keep the incremental ready index sized to the session
            // and rebuilt from the authoritative dictionaries, so a
            // session swap (even to the same sentence count) can
            // never carry counts across documents. O(N) once per
            // session assignment; per-sentence updates are O(log N)
            // through the update helpers below.
            rebuildReadyIndex()
        }
    }
    private(set) var states: [Int: SentenceState] = [:] {
        didSet { derivedCacheVersion &+= 1 }
    }
    private(set) var currentIndex = 0 {
        didSet {
            if currentIndex != oldValue {
                lastPublishedPositionBucket = nil
                // Every sentence advance/seek durably records the
                // resume position here, in the player — not only
                // from the reader view's onChange, which stops
                // firing once the reader is minimised/backgrounded
                // (the force-close resume bug). Callers that also
                // move the intra-sentence offset persist again once
                // the offset has settled.
                persistResumeState()
            }
        }
    }
    /// Seconds played inside the current sentence (sample-accurate).
    private(set) var positionInSentence: Double = 0
    private(set) var isPlaying = false
    private(set) var isBuffering = false
    private(set) var isFinished = false
    struct ChapterContext: Equatable {
        var clipID: UUID
        /// Chapter identity (`BookChapter.index`), not array position:
        /// indices can be sparse, so advance resolves through
        /// `chapterIndices` (reading order) instead of `+ 1`.
        var chapterIndex: Int
        var chapterCount: Int
        var chapterIndices: [Int] = []
    }

    /// Next chapter identity after `identity` in reading order, or
    /// nil at the last chapter. Pure for sparse-index tests.
    nonisolated static func nextChapterIdentity(after identity: Int, in indices: [Int]) -> Int? {
        guard let position = indices.firstIndex(of: identity),
              position + 1 < indices.count else { return nil }
        return indices[position + 1]
    }

    nonisolated static func previousChapterIdentity(before identity: Int, in indices: [Int]) -> Int? {
        guard let position = indices.firstIndex(of: identity),
              position > 0 else { return nil }
        return indices[position - 1]
    }

    private(set) var title = "Pocket Reader"
    private(set) var sessionText = "" {
        didSet {
            // Hash the whole session text once per session, not per
            // sentence: persistResumeState (every advance + 5 s tick)
            // and generateSentence (every save) both need this exact
            // fingerprint, and re-hashing a chapter each time was
            // pure overhead on the sentence boundary. The value is
            // byte-identical to GenerationStorage.textHash(sessionText)
            // by construction; every assignment rehashes, so a new
            // session/chapter can never inherit a stale fingerprint.
            cachedSessionTextHash = GenerationStorage.textHash(sessionText)
        }
    }
    @ObservationIgnored private var cachedSessionTextHash =
        GenerationStorage.textHash("")
    private(set) var chapterContext: ChapterContext?
    /// True while this session is playing a saved WAV/M4A instead of live TTS.
    private(set) var isOfflinePlayback = false
    /// Peak amplitudes (0...1) sampled from the offline file for the waveform.
    private(set) var waveformAmplitudes: [Float] = []
    var nowPlayingArtwork: UIImage?
    var nowPlayingAuthor: String?
    /// Remote chapter jumps preserve play state like next/previous:
    /// the Bool is the reader's current play intent (buffering counts
    /// as playing), so a paused reader stays paused in the new chapter.
    @ObservationIgnored var onRemoteNextChapter: ((Bool) -> Void)?
    @ObservationIgnored var onRemotePreviousChapter: ((Bool) -> Void)?
    @ObservationIgnored var onChapterFinished: (() -> Void)?

    /// A chapter finished and the next chapter is being loaded
    /// (chapter-gap sleep and/or lazy OCR). This state lives on the
    /// player, not the view: minimising dismisses the view (which
    /// cancels its gap/OCR tasks), so view-owned state stranded the
    /// reader at the end of the finished chapter with play intent
    /// already cleared. While pending, play intent is preserved
    /// exactly like buffering: an explicit pause flips `autoplay`
    /// off (the next chapter still loads, paused), resume flips it
    /// back on, and toggle/remote pause can never fall through to
    /// replaying the finished chapter's last sentence.
    struct PendingChapterAdvance: Equatable {
        var clipID: UUID
        var fromChapterIndex: Int
        var toChapterIndex: Int
        var autoplay: Bool
    }
    private(set) var pendingChapterAdvance: PendingChapterAdvance?
    var isAwaitingChapterAdvance: Bool { pendingChapterAdvance != nil }

    /// Records the pending advance and preserves play intent across
    /// the gap/OCR wait. Returns false when there is no next chapter
    /// (caller then finishes normally).
    @discardableResult
    func beginPendingChapterAdvance() -> Bool {
        guard let ctx = chapterContext else { return false }
        let nextIdentity = ctx.chapterIndices.isEmpty
            ? (ctx.chapterIndex + 1 < ctx.chapterCount ? ctx.chapterIndex + 1 : nil)
            : Self.nextChapterIdentity(after: ctx.chapterIndex, in: ctx.chapterIndices)
        guard let nextIdentity else { return false }
        pendingChapterAdvance = PendingChapterAdvance(
            clipID: ctx.clipID,
            fromChapterIndex: ctx.chapterIndex,
            toChapterIndex: nextIdentity,
            autoplay: wantsPlayback)
        isPlaying = false
        // Buffering, not paused/finished (I2): intent survives the
        // chapter gap and OCR load, Now Playing stays playing, and
        // the pause affordance remains available to cancel autoplay.
        isBuffering = wantsPlayback
        isFinished = false
        return true
    }

    /// The next chapter's session is starting (or the advance was
    /// superseded): the pending state has been consumed.
    func clearPendingChapterAdvance() {
        pendingChapterAdvance = nil
    }

    func setChapterContext(_ context: ChapterContext?) {
        chapterContext = context
    }
    var errorMessage: String?
    /// Sleep timer: wall-clock end (nil = off). Volume fades over the
    /// last `ReaderSleepFade.fadeDuration` seconds, then playback pauses.
    private(set) var sleepTimerEndsAt: Date?
    /// Sleep at a sentence boundary instead of a time: pause when
    /// playback would advance to (or past) this sentence index.
    private(set) var sleepStopAtSentence: Int?
    var isSleepTimerActive: Bool { sleepTimerEndsAt != nil || sleepStopAtSentence != nil }
    /// Seconds of *playing* time left before sleep; frozen while
    /// paused instead of counting down on the wall clock.
    var sleepRemainingSeconds: TimeInterval? {
        if let sleepRemainingWhenPaused { return sleepRemainingWhenPaused }
        return sleepTimerEndsAt.map { max(0, $0.timeIntervalSinceNow) }
    }

    /// Playback rate applies immediately (time-pitch node), unlike
    /// generation settings which apply from the next unplayed sentence.
    var playbackRate: Float = 1.0 {
        didSet {
            let clamped = playbackRate.isFinite ? min(4.0, max(0.5, playbackRate)) : 1.0
            if clamped != playbackRate { playbackRate = clamped; return }
            updatePositionFromNode()
            positionAnchorSeconds = positionInSentence
            positionAnchorDate = isPlaying ? Date() : nil
            applyEffectivePlaybackRate()
            updateNowPlaying()
            persistResumeState()
        }
    }

    private var effectivePlaybackRate: Float {
        let base = ReaderSleepFade.effectiveRate(
            baseRate: playbackRate,
            endsAt: sleepTimerEndsAt,
            enabled: ReaderProsodySettings.isSleepSpeedRampEnabled()
        )
        return isOfflinePlayback ? min(max(0.5, base), 2.0) : base
    }

    private func applyEffectivePlaybackRate() {
        let rate = effectivePlaybackRate
        timePitchNode?.rate = rate
        offlinePlayer?.rate = min(max(0.5, rate), 2.0)
    }

    private(set) var settings: LiveReaderSettings?
    /// First sentence index that will use the latest settings. Honest
    /// because `applySettings` invalidates ready lookahead past the
    /// current sentence instead of letting it play in the old voice.
    var appliesFromIndex: Int {
        // Mid-generated current sentence discarded for a settings
        // change (buffering, not yet audible): new settings apply
        // from the current sentence itself.
        if settingsApplyFromCurrentSentence { return currentIndex }
        return min(sentences.count, currentIndex + 1)
    }
    @ObservationIgnored private var settingsApplyFromCurrentSentence = false
    /// Sleep time left when playback paused; the wall-clock deadline
    /// is rebuilt from this on resume so a timer never expires
    /// while paused (parity with AudioPlayer, PR #106).
    @ObservationIgnored private var sleepRemainingWhenPaused: TimeInterval?
    var isGenerationPausedForBackgroundForTesting: Bool { isGenerationPausedForBackground }
    /// True when playback is running or buffering toward playing.
    /// Jumps that must preserve play state use this, not `isPlaying`
    /// (a buffering reader is not paused).
    var isPlaybackRequested: Bool { wantsPlayback }
    /// A transport session exists with sentences, or with an
    /// offline file even when its text produced no sentences
    /// (empty-text saved audio still plays, so pause/resume/remote
    /// must key off the offline player, not the sentence list).
    private var hasTransportSession: Bool {
        !sentences.isEmpty || (isOfflinePlayback && offlinePlayer != nil)
    }
    /// Bumped by every explicit transport action (pause/resume/seek/
    /// stop, including remote). Async completions that captured an
    /// autoplay decision (lazy-OCR chapter load) compare it so an
    /// explicit pause during the wait wins, while a natural chapter
    /// finish (no bump) still auto-advances.
    private(set) var playIntentVersion = 0
    /// Distinct transport state: generation lag is `.buffering`, never
    /// `.paused`. Play intent (`wantsPlayback`) survives buffering, so
    /// playback auto-resumes the moment the next sentence is ready and
    /// the pause affordance / Now Playing stay in the playing state.
    enum PlaybackState: Equatable { case playing, buffering, paused, finished }
    var playbackState: PlaybackState {
        if isFinished { return .finished }
        if pendingChapterAdvance != nil {
            return wantsPlayback ? .buffering : .paused
        }
        if isBuffering && wantsPlayback { return .buffering }
        return wantsPlayback ? .playing : .paused
    }
    /// True when the transport should offer Pause (playing or
    /// buffering toward playing), false only for a real pause.
    var showsPauseAffordance: Bool { wantsPlayback && (!isFinished || pendingChapterAdvance != nil) }
    /// Generation intent is separate from play intent: pausing
    /// playback never pauses generation. Only stop/cancelGeneration
    /// (or finishing) clears this.
    private(set) var isGenerationRequested = false

    /// Paused prebuffer policy: while playback is paused, generation
    /// keeps banking saved audio ahead, bounded by thermal state,
    /// Low Power Mode and free storage. Returns target seconds of
    /// consecutive saved audio from the playhead, nil = do not
    /// generate ahead while paused (current sentence still allowed).
    nonisolated static func pausedGenerationTargetSeconds(
        thermalState: ProcessInfo.ThermalState,
        lowPowerMode: Bool,
        freeBytes: Int64?
    ) -> Double? {
        if let freeBytes, freeBytes < 500_000_000 { return nil }
        let base: Double
        switch thermalState {
        case .nominal: base = lowPowerMode ? 45 : 180
        case .fair: base = lowPowerMode ? 30 : 90
        case .serious, .critical: return nil
        @unknown default: base = 60
        }
        if let freeBytes, freeBytes < 2_000_000_000 { return min(base, 60) }
        return base
    }
    static let pausedPrebufferMaxSentences = 32

    /// Sentences generated ahead of (and including) the playhead.
    static let maxLookaheadSentences = 8

    /// Segments text into sentences using the same `SentenceTiming` spans as playback.
    nonisolated static func sentences(for text: String) -> [Sentence] {
        SentenceTiming.spans(for: text).map {
            Sentence(
                id: $0.id,
                text: $0.text,
                paragraphIndex: $0.paragraphIndex,
                blockKind: $0.blockKind,
                estimatedDuration: max(0.6, Double($0.text.count) / 14.0)
            )
        }
    }

    /// Maps a normalized audio playback fraction (`0...1`) to the exact sentence
    /// index, using measured `ParagraphTiming` bounds when available and
    /// character-length proportions otherwise.
    nonisolated static func sentenceIndex(
        forAudioFraction fraction: Double,
        in sentences: [Sentence],
        paragraphTimings: [ParagraphTiming]?
    ) -> Int {
        guard !sentences.isEmpty else { return 0 }
        let clamped = min(max(fraction, 0.0), 1.0)
        if clamped <= 0 { return 0 }
        if clamped >= 1 { return sentences.count - 1 }

        if let timings = paragraphTimings, !timings.isEmpty {
            let timing = timings.first(where: { clamped >= $0.startFraction && clamped <= $0.endFraction })
                ?? timings.min(by: { abs($0.startFraction - clamped) < abs($1.startFraction - clamped) })
            if let timing {
                let matchingIndices = sentences.indices.filter { sentences[$0].paragraphIndex == timing.paragraphIndex }
                if !matchingIndices.isEmpty {
                    let span = max(0.0001, timing.endFraction - timing.startFraction)
                    let localFraction = min(max((clamped - timing.startFraction) / span, 0.0), 1.0)
                    let weights = matchingIndices.map { max(1, sentences[$0].text.count) }
                    let totalWeight = Double(weights.reduce(0, +))
                    var cumulative = 0.0
                    for (offset, idx) in matchingIndices.enumerated() {
                        cumulative += Double(weights[offset]) / totalWeight
                        if localFraction <= cumulative {
                            return idx
                        }
                    }
                    return matchingIndices.last ?? 0
                }
            }
        }

        let totalChars = Double(sentences.reduce(0) { $0 + max(1, $1.text.count) })
        var cumulative = 0.0
        for (idx, sentence) in sentences.enumerated() {
            cumulative += Double(max(1, sentence.text.count)) / totalChars
            if clamped <= cumulative {
                return idx
            }
        }
        return sentences.count - 1
    }

    /// Inverse of `sentenceIndex(forAudioFraction:in:paragraphTimings:)`: maps a
    /// sentence index to a normalized audio fraction (`0...1`).
    nonisolated static func audioFraction(
        forSentenceIndex index: Int,
        in sentences: [Sentence],
        paragraphTimings: [ParagraphTiming]?
    ) -> Double {
        guard !sentences.isEmpty else { return 0 }
        let clampedIdx = min(max(index, 0), sentences.count - 1)
        if clampedIdx == 0 { return 0 }

        if let timings = paragraphTimings, !timings.isEmpty {
            let paragraphIdx = sentences[clampedIdx].paragraphIndex
            if let timing = timings.first(where: { $0.paragraphIndex == paragraphIdx }) {
                let matchingIndices = sentences.indices.filter { sentences[$0].paragraphIndex == paragraphIdx }
                let totalWeight = Double(matchingIndices.reduce(0) { $0 + max(1, sentences[$1].text.count) })
                let beforeWeight = Double(
                    matchingIndices
                        .prefix(while: { $0 < clampedIdx })
                        .reduce(0) { $0 + max(1, sentences[$1].text.count) }
                )
                let localFraction = totalWeight > 0 ? beforeWeight / totalWeight : 0
                return min(max(timing.startFraction + localFraction * (timing.endFraction - timing.startFraction), 0.0), 1.0)
            }
        }

        let totalChars = Double(sentences.reduce(0) { $0 + max(1, $1.text.count) })
        let beforeChars = Double(sentences.prefix(clampedIdx).reduce(0) { $0 + max(1, $1.text.count) })
        return totalChars > 0 ? min(max(beforeChars / totalChars, 0.0), 1.0) : 0
    }

    /// Batch form of `audioFraction(forSentenceIndex:in:paragraphTimings:)`
    /// for every sentence, in O(sentences + timings) instead of
    /// O(sentences^2): the single form filters and re-reduces the
    /// whole sentence list per call, and offline start called it
    /// once per sentence. Results are identical to calling the
    /// single form per index (assuming sentence ids are their
    /// positions, as `SentenceTiming.spans` produces): character
    /// weights are integers, so prefix sums are exact in Double
    /// and every division/clamp below mirrors the single form,
    /// including index 0 mapping to 0 and the first timing per
    /// paragraph winning.
    nonisolated static func audioFractions(
        in sentences: [Sentence],
        paragraphTimings: [ParagraphTiming]?
    ) -> [Double] {
        guard !sentences.isEmpty else { return [] }
        if let timings = paragraphTimings, !timings.isEmpty {
            var timingByParagraph: [Int: ParagraphTiming] = [:]
            for timing in timings where timingByParagraph[timing.paragraphIndex] == nil {
                timingByParagraph[timing.paragraphIndex] = timing
            }
            var totalWeightByParagraph: [Int: Double] = [:]
            for sentence in sentences
            where timingByParagraph[sentence.paragraphIndex] != nil {
                totalWeightByParagraph[sentence.paragraphIndex, default: 0]
                    += Double(max(1, sentence.text.count))
            }
            var beforeWeightByParagraph: [Int: Double] = [:]
            var fractions: [Double] = []
            fractions.reserveCapacity(sentences.count)
            // Fallback totals for paragraphs without a timing,
            // matching the single form's whole-text proportion.
            let totalChars = Double(
                sentences.reduce(0) { $0 + max(1, $1.text.count) })
            var beforeChars = 0.0
            for (index, sentence) in sentences.enumerated() {
                let weight = Double(max(1, sentence.text.count))
                if index == 0 {
                    fractions.append(0)
                } else if let timing = timingByParagraph[sentence.paragraphIndex] {
                    let totalWeight = totalWeightByParagraph[sentence.paragraphIndex] ?? 0
                    let beforeWeight = beforeWeightByParagraph[sentence.paragraphIndex] ?? 0
                    let localFraction = totalWeight > 0
                        ? beforeWeight / totalWeight : 0
                    fractions.append(min(max(
                        timing.startFraction
                            + localFraction
                                * (timing.endFraction - timing.startFraction),
                        0.0), 1.0))
                } else {
                    fractions.append(totalChars > 0
                        ? min(max(beforeChars / totalChars, 0.0), 1.0) : 0)
                }
                beforeWeightByParagraph[sentence.paragraphIndex, default: 0] += weight
                beforeChars += weight
            }
            return fractions
        }
        let totalChars = Double(
            sentences.reduce(0) { $0 + max(1, $1.text.count) })
        var fractions: [Double] = []
        fractions.reserveCapacity(sentences.count)
        var beforeChars = 0.0
        for (index, sentence) in sentences.enumerated() {
            if index == 0 {
                fractions.append(0)
            } else {
                fractions.append(totalChars > 0
                    ? min(max(beforeChars / totalChars, 0.0), 1.0) : 0)
            }
            beforeChars += Double(max(1, sentence.text.count))
        }
        return fractions
    }

    /// Window of sentence indices generation may work on for a playhead.
    static func generationWindow(
        currentIndex: Int, sentenceCount: Int,
        lookahead: Int = maxLookaheadSentences
    ) -> Range<Int> {
        let start = min(max(0, currentIndex), max(0, sentenceCount))
        let end = min(max(0, sentenceCount), start + max(1, lookahead))
        return start..<end
    }

    /// Called at the end of every `stop()` (including the one `start()`
    /// runs first). AppState wires this to clear
    /// `AudioPlayer.readerRemoteHandler`, so no stop path can leave
    /// lock-screen commands routed to a dead reader session.
    @ObservationIgnored var onStop: (() -> Void)?
    @ObservationIgnored var onListeningSeconds: ((Double) -> Void)?
    /// Fired once when every sentence is ready, so the host can promote
    /// the durable cache to saved offline audio.
    @ObservationIgnored var onAllGenerated: (() -> Void)?
    @ObservationIgnored var onGenerationIdle: (() -> Void)?
    var isGenerating: Bool { generationTask != nil }
    @ObservationIgnored private var listeningAnchorDate: Date?
    @ObservationIgnored private weak var engine: TTSEngine?
    /// Per-sentence WAV files on disk; samples live in RAM only for the
    /// sentence being generated or played.
    @ObservationIgnored private var sentenceFiles: [Int: URL] = [:]
    @ObservationIgnored private var sampleCounts: [Int: Int] = [:]
    @ObservationIgnored private var cacheDirectory: URL?
    @ObservationIgnored private var persistenceIdentity: String?
    /// Canonical #108 durable resume store
    /// (reader-resume-state.json): exact sentence/offset/chapter/
    /// voice+settings, written on every sentence change, seek,
    /// pause, settings/rate change and backgrounding so a
    /// force-close/relaunch resumes exactly. Injectable for tests.
    /// PR #105's duplicate reader-resume.json store is not used.
    @ObservationIgnored var resumeStore = ReaderResumeStore()
    /// Suppresses resume writes while a session is being set up or
    /// torn down: `start` resets the playhead to sentence 0 before
    /// the caller seeks to the resume target, and that transient 0
    /// must never overwrite the saved position.
    @ObservationIgnored private var suppressResumePersist = false
    @ObservationIgnored private var isPersistingResume = false
    /// Mirror sentence + exact voice key into the AppState
    /// last-document UserDefaults keys, so its launch/continue
    /// resume (which reads those keys) also sees the true last
    /// played sentence/voice instead of the stale values written
    /// when the document was opened. Disabled in unit tests.
    @ObservationIgnored var mirrorsToLastDocumentDefaults = true
    @ObservationIgnored private var diskStore = LiveReaderDiskStore()
    @ObservationIgnored private var didAnnounceAllGenerated = false
    /// Sentences that have actually started playing this session.
    /// A ready current sentence outside this set is unplayed, so a
    /// voice/pronunciation change regenerates it instead of letting
    /// a never-heard sentence play in the old voice (F4).
    @ObservationIgnored private var heardSentenceIndices: Set<Int> = []
    /// Fired when play intent ends (pause/stop/finish) so the host
    /// can restart work deferred behind this session (offline queue
    /// language switch, F5).
    @ObservationIgnored var onPlaybackIntentEnded: (() -> Void)?
    @ObservationIgnored private var lastPeriodicResumePersist: Date?
    @ObservationIgnored private var settingsVersion = 0
    @ObservationIgnored private var sentenceVersions: [Int: Int] = [:]

    /// Incremental index over sentence readiness, replacing the
    /// O(N) scans (with a file stat per ready sentence) that
    /// `bufferedAheadSeconds` and `allGeneratedWithCurrentSettings`
    /// used to run on every sentence boundary / render.
    ///
    /// Semantics are exactly the old scans, over in-memory state:
    /// - `readyCount` = sentences whose state is `.ready`
    ///   (the old derived-cache count);
    /// - `currentSettingsReadyCount` = ready sentences whose
    ///   recorded version equals `settingsVersion` (so
    ///   all-generated-with-current-settings is
    ///   `readyCount == count && currentSettingsReadyCount == count`);
    /// - `bufferedSeconds(from:position:)` = sum of ready durations
    ///   for the consecutive run starting at the playhead where each
    ///   sentence is ready *and* has a recorded cache file, minus
    ///   the intra-sentence position, floored at 0.
    ///
    /// The one deliberate difference from the old scan: file
    /// *existence* is trusted from memory instead of stat-ing every
    /// ready file (plan P1-9: trust in-memory ready, validate on
    /// play/restore/error). A cache file purged externally is still
    /// caught by the generation-window repair in
    /// `nextGenerationTarget()` (bounded to the lookahead window,
    /// run before the buffered guards) and by `playCurrentIfReady`
    /// before anything audible, so stale audio can never play; at
    /// worst generation of the replacement starts when the window
    /// reaches the purged sentence instead of immediately.
    ///
    /// Durations are summed with a Fenwick tree, so the buffered
    /// total can differ from the old left-to-right sum by floating
    /// -point reassociation (~1e-13 relative) — inaudible, and only
    /// ever compared against pre-buffer targets. Counts are exact.
    ///
    /// Every mutation of `states` / `sentenceFiles` /
    /// `sentenceVersions` / `settingsVersion` in this file goes
    /// through the `updateSentence*` / `replaceSentence*` /
    /// `bumpSettingsVersion` helpers so the index cannot drift;
    /// bulk/session changes rebuild it from the dictionaries.
    struct ReadySentenceIndex: Equatable {
        private(set) var count = 0
        private(set) var settingsVersion = 0
        private(set) var readyCount = 0
        private(set) var currentSettingsReadyCount = 0
        /// Ready duration per index, nil when not ready.
        private var readyDurations: [Double?] = []
        private var hasFile: [Bool] = []
        private var versions: [Int?] = []
        /// Fenwick trees (1-based) over buffered contribution:
        /// duration where ready+file, presence where ready+file.
        private var durationTree: [Double] = [0]
        private var presenceTree: [Int] = [0]

        init() {}

        /// Full rebuild from authoritative state. O(N); used for
        /// session/bulk changes only.
        mutating func rebuild(
            count: Int,
            states: [Int: SentenceState],
            fileIndices: Set<Int>,
            versions: [Int: Int],
            settingsVersion: Int
        ) {
            self.count = max(0, count)
            self.settingsVersion = settingsVersion
            readyDurations = Array(repeating: nil, count: self.count)
            hasFile = Array(repeating: false, count: self.count)
            self.versions = Array(repeating: nil, count: self.count)
            readyCount = 0
            currentSettingsReadyCount = 0
            for index in 0..<self.count {
                if case .ready(let duration) = states[index] {
                    readyDurations[index] = duration
                    readyCount += 1
                    if versions[index] == settingsVersion {
                        currentSettingsReadyCount += 1
                    }
                }
                hasFile[index] = fileIndices.contains(index)
                self.versions[index] = versions[index]
            }
            durationTree = Array(repeating: 0, count: self.count + 1)
            presenceTree = Array(repeating: 0, count: self.count + 1)
            for index in 0..<self.count where isBuffered(index) {
                addToTrees(index: index, duration: readyDurations[index] ?? 0, presence: 1)
            }
        }

        private func isBuffered(_ index: Int) -> Bool {
            readyDurations[index] != nil && hasFile[index]
        }

        private mutating func addToTrees(index: Int, duration: Double, presence: Int) {
            var i = index + 1
            while i < durationTree.count {
                durationTree[i] += duration
                presenceTree[i] += presence
                i += i & -i
            }
        }

        /// Sum over `0..<end`.
        private func prefixDuration(upTo end: Int) -> Double {
            var i = min(max(0, end), count)
            var total = 0.0
            while i > 0 {
                total += durationTree[i]
                i -= i & -i
            }
            return total
        }

        private func prefixPresence(upTo end: Int) -> Int {
            var i = min(max(0, end), count)
            var total = 0
            while i > 0 {
                total += presenceTree[i]
                i -= i & -i
            }
            return total
        }

        /// Reconcile one index's contribution after any of its
        /// inputs changed. `mutate` edits the stored inputs; the
        /// before/after contributions drive exact counter/tree
        /// deltas, so repeated or no-op updates cannot drift.
        private mutating func reconcile(index: Int, mutate: (inout ReadySentenceIndex) -> Void) {
            guard readyDurations.indices.contains(index) else {
                // Out-of-session index: dictionaries remain
                // authoritative and the next rebuild (sentences
                // assignment) picks it up if it comes into range.
                return
            }
            let wasReady = readyDurations[index] != nil
            let wasCurrent = wasReady && versions[index] == settingsVersion
            let wasBuffered = isBuffered(index)
            let oldDuration = wasBuffered ? (readyDurations[index] ?? 0) : 0
            mutate(&self)
            let isReady = readyDurations[index] != nil
            let isCurrent = isReady && versions[index] == settingsVersion
            let nowBuffered = isBuffered(index)
            let newDuration = nowBuffered ? (readyDurations[index] ?? 0) : 0
            readyCount += (isReady ? 1 : 0) - (wasReady ? 1 : 0)
            currentSettingsReadyCount += (isCurrent ? 1 : 0) - (wasCurrent ? 1 : 0)
            if wasBuffered || nowBuffered {
                addToTrees(
                    index: index,
                    duration: newDuration - oldDuration,
                    presence: (nowBuffered ? 1 : 0) - (wasBuffered ? 1 : 0))
            }
        }

        mutating func setState(_ state: SentenceState?, for index: Int) {
            reconcile(index: index) { index_ in
                if case .ready(let duration) = state {
                    index_.readyDurations[index] = duration
                } else {
                    index_.readyDurations[index] = nil
                }
            }
        }

        mutating func setHasFile(_ present: Bool, for index: Int) {
            reconcile(index: index) { $0.hasFile[index] = present }
        }

        mutating func setVersion(_ version: Int?, for index: Int) {
            reconcile(index: index) { $0.versions[index] = version }
        }

        /// Settings version changed: every ready sentence's
        /// current-settings contribution is re-derived. O(N), but
        /// only on a user settings/voice change, which already
        /// invalidates unplayed sentences in O(N).
        mutating func setSettingsVersion(_ version: Int) {
            settingsVersion = version
            currentSettingsReadyCount = 0
            for index in 0..<count
            where readyDurations[index] != nil && versions[index] == version {
                currentSettingsReadyCount += 1
            }
        }

        /// Consecutive buffered seconds from `start`, exactly the
        /// old scan's run definition. O(log^2 N).
        func bufferedSeconds(from start: Int, position: Double) -> Double {
            guard start >= 0, start < count, isBuffered(start) else { return 0 }
            // First index >= start that is not buffered: binary
            // search the run end using presence prefix counts.
            var low = start + 1
            var high = count
            let presentBefore = prefixPresence(upTo: start)
            while low < high {
                let mid = (low + high + 1) / 2
                if prefixPresence(upTo: mid) - presentBefore == mid - start {
                    low = mid
                } else {
                    high = mid - 1
                }
            }
            let total = prefixDuration(upTo: low) - prefixDuration(upTo: start)
            return max(0, total - position)
        }
    }

    @ObservationIgnored private var readyIndex = ReadySentenceIndex()

    private func rebuildReadyIndex() {
        readyIndex.rebuild(
            count: sentences.count,
            states: states,
            fileIndices: Set(sentenceFiles.keys),
            versions: sentenceVersions,
            settingsVersion: settingsVersion)
    }

    /// Single write path for sentence state: dictionary (observed,
    /// drives the UI) and incremental index stay in step, and a
    /// preloaded decode of this sentence is dropped because its
    /// audio may no longer be the sentence's audio.
    private func updateSentenceState(_ state: SentenceState, for index: Int) {
        states[index] = state
        readyIndex.setState(state, for: index)
        invalidatePreload(ifIndex: index)
    }

    private func updateSentenceFile(_ url: URL?, for index: Int) {
        sentenceFiles[index] = url
        readyIndex.setHasFile(url != nil, for: index)
        invalidatePreload(ifIndex: index)
    }

    private func updateSentenceVersion(_ version: Int?, for index: Int) {
        sentenceVersions[index] = version
        readyIndex.setVersion(version, for: index)
        invalidatePreload(ifIndex: index)
    }

    private func replaceSentenceStates(_ newStates: [Int: SentenceState]) {
        states = newStates
        rebuildReadyIndex()
        invalidatePreload()
    }

    private func replaceSentenceVersions(_ newVersions: [Int: Int]) {
        sentenceVersions = newVersions
        rebuildReadyIndex()
        invalidatePreload()
    }

    private func clearSentenceFiles() {
        sentenceFiles.removeAll()
        rebuildReadyIndex()
        invalidatePreload()
    }

    private func clearSentenceVersions() {
        sentenceVersions.removeAll()
        rebuildReadyIndex()
        invalidatePreload()
    }

    private func bumpSettingsVersion() {
        settingsVersion += 1
        readyIndex.setSettingsVersion(settingsVersion)
        invalidatePreload()
    }

    private func resetSettingsVersion() {
        settingsVersion = 0
        readyIndex.setSettingsVersion(0)
        invalidatePreload()
    }

    /// Snapshot of generation inputs that live outside
    /// `LiveReaderSettings`: speech language plus the
    /// pronunciation/voice-tunings tag. Captured when a session
    /// starts and refreshed only by reconciliation (below), so
    /// every ready sentence was generated under one consistent
    /// snapshot. An external edit (Settings/Voices pronunciation,
    /// per-voice pronunciation, language switch) made while the
    /// reader is minimised previously applied only to sentences
    /// generated after it, while ready lookahead kept the old
    /// pronunciation/language indefinitely.
    struct GenerationInputSnapshot: Equatable {
        var languageRaw: String
        var spokenTextTag: String
    }
    @ObservationIgnored private var generationInputSnapshot: GenerationInputSnapshot?
    /// Test seam: overrides the live snapshot source so external
    /// pronunciation/language changes can be simulated without
    /// touching the real stores/files.
    @ObservationIgnored var generationInputSnapshotOverrideForTesting: GenerationInputSnapshot?
    private func currentGenerationInputSnapshot() -> GenerationInputSnapshot {
        if let generationInputSnapshotOverrideForTesting {
            return generationInputSnapshotOverrideForTesting
        }
        return GenerationInputSnapshot(
            languageRaw: engine?.language.rawValue ?? "unknown",
            spokenTextTag: TTSEngine.spokenTextSettingsTag())
    }
    var generationInputSnapshotForTesting: GenerationInputSnapshot? {
        generationInputSnapshot
    }
    @ObservationIgnored private var generationTask: Task<Void, Never>?
    @ObservationIgnored private var generationID = 0
    @ObservationIgnored private var generatingIndex: Int?
    @ObservationIgnored private var priorityIndex: Int?
    @ObservationIgnored private var sessionToken = 0
    @ObservationIgnored private var clonedVoiceNameUsed: String?
    @ObservationIgnored private var autoRetriedSentences: Set<Int> = []
    @ObservationIgnored private var isGenerationPausedForBackground = false
    /// Named hold on the engine's CPU-only background manager, held
    /// only while this reader's background refill owns it. Tracked
    /// explicitly so foreground resume releases only the reader's
    /// hold (never the BG queue drain's) and a duplicated refill
    /// start cannot acquire twice.
    @ObservationIgnored private var holdsBackgroundCPUMode = false
    @ObservationIgnored private var backgroundRefillSwapInFlight = false
    /// Bumped whenever refill ownership is superseded (stop,
    /// foreground resume, new session). An acquire that completes
    /// after its generation was superseded releases its hold
    /// instead of pinning CPU mode for a dead session.
    @ObservationIgnored private var backgroundRefillGeneration = 0
    var holdsBackgroundCPUModeForTesting: Bool { holdsBackgroundCPUMode }
    static let backgroundCPUModeOwner = "live-reader-refill"

    @ObservationIgnored private let sampleRate: Double = 24_000
    @ObservationIgnored private var audioEngine: AVAudioEngine?
    @ObservationIgnored private var playerNode: AVAudioPlayerNode?
    @ObservationIgnored private var timePitchNode: AVAudioUnitTimePitch?
    @ObservationIgnored private var format: AVAudioFormat?
    @ObservationIgnored private var scheduledIndex: Int?
    /// Next-sentence decode preload (plan P1-10): the whole-WAV
    /// read + scalar decode + clamp used to run on the main actor
    /// in `playCurrentIfReady`, exactly at the sentence boundary.
    /// While the current sentence plays, the next ready sentence is
    /// decoded off-main into this single slot (current + next only,
    /// never the whole lookahead).
    ///
    /// Stale audio can never play from the slot: samples are used
    /// only when the token captured at decode time still equals the
    /// token derived from live state at play time. The token pins
    /// the session (seek/stop/new session bump it), the sentence
    /// index, its cache file URL, the settings version, the
    /// sentence's recorded version, its pronunciation-invalidation
    /// token, and its ready duration. Every state/file/version
    /// write for that index also clears the slot through the
    /// `updateSentence*` helpers, and settings-version bumps clear
    /// it unconditionally — so voice/settings/pronunciation/seek/
    /// delete/regeneration all invalidate, while pause/resume and
    /// playback-rate changes (which do not change the audio) keep
    /// it. Anything that does not match falls back to the exact
    /// synchronous decode this replaced.
    struct PreloadedSentenceToken: Equatable {
        var sessionToken: Int
        var index: Int
        var fileURL: URL
        var settingsVersion: Int
        var sentenceVersion: Int?
        var sentenceGenerationToken: Int
        var readyDuration: Double
    }
    @ObservationIgnored private var preloadedSentence:
        (token: PreloadedSentenceToken, samples: [Float])?
    @ObservationIgnored private var preloadTask: Task<Void, Never>?
    @ObservationIgnored private var preloadTaskToken: PreloadedSentenceToken?
    @ObservationIgnored private var baseOffsetSeconds: Double = 0
    /// Intra-sentence start offset for the current sentence, set by an
    /// offset seek / offline-to-live transition and consumed when the
    /// sentence buffer is scheduled. Survives generation waits so a
    /// skip into an ungenerated sentence still lands mid-sentence.
    @ObservationIgnored private var pendingStartOffset: Double = 0
    /// Wall-clock anchor for position-in-sentence. The player node's
    /// sampleTime is cumulative across buffers, so deriving position from
    /// it directly clamps at the sentence end and the word highlight
    /// sticks; anchoring at play/resume/rate-change keeps it exact.
    @ObservationIgnored private var positionAnchorDate: Date?
    @ObservationIgnored private var positionAnchorSeconds: Double = 0
    @ObservationIgnored private var positionTimer: Timer?
    @ObservationIgnored private var sleepTimer: Timer?
    @ObservationIgnored private var gapTask: Task<Void, Never>?
    /// True only in the silence between sentences: `currentIndex`
    /// has advanced but the current sentence has not started, so it
    /// is still unplayed even though `isPlaying` remains true.
    /// Voice/pronunciation changes discard a mid-generated current
    /// sentence in this window exactly as while buffering.
    @ObservationIgnored private var isInSentenceGap = false
    @ObservationIgnored private var wantsPlayback = false
    @ObservationIgnored private var wantsGeneration = false
    /// Per-sentence generation token, bumped by selective invalidation
    /// (pronunciation edits) so stale in-flight audio is discarded only
    /// for the sentences that actually contain the changed word.
    @ObservationIgnored private var sentenceGenerationTokens: [Int: Int] = [:]
    @ObservationIgnored private var sessionObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var wasPlayingBeforeInterruption = false
    @ObservationIgnored private var offlinePlayer: AVAudioPlayer?
    @ObservationIgnored private var offlineTimer: Timer?
    @ObservationIgnored private var offlineParagraphTimings: [ParagraphTiming]?
    @ObservationIgnored private var offlineSentenceStarts: [Double] = []
    /// Bumped whenever the offline session changes, so a detached
    /// waveform computation for a superseded file never publishes
    /// over the current session's bars.
    @ObservationIgnored private var waveformGeneration = 0
    @ObservationIgnored private var pausedAt: Date?
    /// Versioned cache for derived progress (prefix sums of sentence
    /// durations, generated frontier/count). totalDuration /
    /// elapsedDuration / generatedFraction / generatedCount were O(n)
    /// reductions evaluated on every position-timer tick (12.5 Hz) and
    /// every reader/mini-player render; they are now O(1) between
    /// sentence/state changes, which bump `derivedCacheVersion`.
    @ObservationIgnored private var derivedCacheVersion = 0
    @ObservationIgnored private var cachedDerivedVersion = -1
    @ObservationIgnored private var cachedPrefixSums: [Double] = [0]
    @ObservationIgnored private var cachedGeneratedFrontier = 0
    @ObservationIgnored private var cachedGeneratedCount = 0
    @ObservationIgnored private var cachedStartFractions: [Double] = []
    @ObservationIgnored private var cachedStartFractionsVersion = -1
    /// Throttle + chapter-list cache for Now Playing updates (see
    /// updateNowPlaying).
    @ObservationIgnored private var lastNowPlayingUpdate: Date?
    @ObservationIgnored private var cachedNowPlayingChapterText: String?
    @ObservationIgnored private var cachedNowPlayingChapters: [ChapterMarker] = []
    /// Last word-highlight bucket published via positionInSentence.
    @ObservationIgnored private var lastPublishedPositionBucket: Int?

    var activeCacheDirectoryURL: URL? {
        sentences.isEmpty ? nil : cacheDirectory
    }

    init() {
        observeAudioSession()
    }

    deinit {
        positionTimer?.invalidate()
        sleepTimer?.invalidate()
        offlineTimer?.invalidate()
        offlinePlayer?.stop()
        generationTask?.cancel()
        gapTask?.cancel()
        playerNode?.stop()
        audioEngine?.stop()
        for observer in sessionObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - Derived progress (three-zone scrubber)

    func duration(of index: Int) -> Double {
        if case .ready(let d) = states[index] { return d }
        return sentences.indices.contains(index) ? sentences[index].estimatedDuration : 0
    }

    private func refreshDerivedCacheIfNeeded() {
        guard cachedDerivedVersion != derivedCacheVersion else { return }
        cachedDerivedVersion = derivedCacheVersion
        var prefix: [Double] = [0]
        prefix.reserveCapacity(sentences.count + 1)
        var frontier = 0
        var frontierOpen = true
        var readyCount = 0
        for i in sentences.indices {
            prefix.append(prefix[i] + duration(of: i))
            if case .ready = states[i] {
                readyCount += 1
                if frontierOpen { frontier += 1 }
            } else {
                frontierOpen = false
            }
        }
        cachedPrefixSums = prefix
        cachedGeneratedFrontier = frontier
        cachedGeneratedCount = readyCount
    }

    var totalDuration: Double {
        refreshDerivedCacheIfNeeded()
        return cachedPrefixSums.last ?? 0
    }

    var elapsedDuration: Double {
        refreshDerivedCacheIfNeeded()
        let base = cachedPrefixSums.indices.contains(currentIndex)
            ? cachedPrefixSums[currentIndex] : 0
        return base + positionInSentence
    }

    /// Contiguous generated frontier from the start, as a 0...1 fraction.
    var generatedFraction: Double {
        refreshDerivedCacheIfNeeded()
        let total = cachedPrefixSums.last ?? 0
        guard total > 0 else { return 0 }
        return min(1, cachedPrefixSums[cachedGeneratedFrontier] / total)
    }

    /// Sentence start fractions for the scrubber, from the cached
    /// duration prefix sums. The reader view used to recompute
    /// these with an O(N) duration scan on every generated-count
    /// change (O(N^2) over a chapter); now the array is built once
    /// per derived-cache version and shared. Values are identical:
    /// prefix sums are the same left-to-right additions, divided
    /// by the same total, clamped the same way.
    func sentenceStartFractions() -> [Double] {
        refreshDerivedCacheIfNeeded()
        if cachedStartFractionsVersion == derivedCacheVersion,
           cachedStartFractions.count == sentences.count {
            return cachedStartFractions
        }
        let total = cachedPrefixSums.last ?? 0
        let fractions: [Double]
        if sentences.isEmpty {
            fractions = []
        } else if total > 0 {
            fractions = sentences.indices.map {
                min(1, cachedPrefixSums[$0] / total)
            }
        } else {
            fractions = Array(repeating: 0, count: sentences.count)
        }
        cachedStartFractions = fractions
        cachedStartFractionsVersion = derivedCacheVersion
        return fractions
    }

    var playedFraction: Double {
        guard totalDuration > 0 else { return 0 }
        return min(1, max(0, elapsedDuration / totalDuration))
    }

    var generatedCount: Int {
        // Incremental counter (ReadySentenceIndex); identical to
        // the derived cache's ready count without forcing an O(N)
        // prefix-sum refresh on every render.
        readyIndex.readyCount
    }

    var allGenerated: Bool { !sentences.isEmpty && generatedCount == sentences.count }

    /// Every sentence ready AND generated under the current
    /// settings version. Promote/save-audio must use this, never
    /// `allGenerated`: after a mid-book voice change the assembly
    /// mixes old-voice played + new-voice unplayed sentences, and
    /// stamping it as the current voice certifies a mixed render
    /// as a single-voice download (F2).
    var allGeneratedWithCurrentSettings: Bool {
        // O(1) counter form of the old allSatisfy scan: every
        // sentence ready (allGenerated) and every ready sentence
        // recorded at the current settings version. Equivalence is
        // covered by PerformanceReaderTests against the scan.
        allGenerated
            && readyIndex.currentSettingsReadyCount == sentences.count
    }

    /// Test seam: incremental counters, for equivalence tests
    /// against the naive scans they replaced.
    var readyIndexForTesting: ReadySentenceIndex { readyIndex }

    /// Re-arm the all-generated announcement after a promote was
    /// suppressed or failed, so the next completion re-fires it
    /// instead of stranding saved audio in the old voice (F3).
    func resetAllGeneratedAnnouncement() {
        didAnnounceAllGenerated = false
        announceAllGeneratedIfNeeded()
    }

    /// Word-highlight fraction inside the current sentence.
    var currentSentenceFraction: Double {
        let d = duration(of: currentIndex)
        guard d > 0 else { return 0 }
        return min(1, max(0, positionInSentence / d))
    }

    func sentenceIndex(forFraction fraction: Double) -> Int {
        guard !sentences.isEmpty else { return 0 }
        refreshDerivedCacheIfNeeded()
        let target = min(1, max(0, fraction)) * (cachedPrefixSums.last ?? 0)
        // First sentence whose end (prefix[i + 1]) is past the target.
        var low = 0
        var high = sentences.count - 1
        while low < high {
            let mid = (low + high) / 2
            if target < cachedPrefixSums[mid + 1] {
                high = mid
            } else {
                low = mid + 1
            }
        }
        return low
    }

    // MARK: - Durable resume persistence

    /// Writes the exact resume state for the current session:
    /// sentence index, intra-sentence offset, chapter, and the
    /// full voice/settings/playback-rate snapshot (also promoted
    /// to the global last-used default). No-op without a live
    /// session identity, or while setup/teardown is resetting the
    /// playhead. Called on every sentence change (didSet), seek,
    /// pause, settings/rate change, finish and backgrounding —
    /// never only on exit, which a force-close skips entirely.
    func persistResumeState() {
        guard !suppressResumePersist, !isPersistingResume,
              !sentences.isEmpty,
              let settings,
              let identity = persistenceIdentity else { return }
        isPersistingResume = true
        defer { isPersistingResume = false }
        let perfToken = PerfSignpost.begin(.resumePersist, count: sentences.count)
        defer { PerfSignpost.end(perfToken) }
        if isOfflinePlayback {
            // Keep the sentence/offset in step with the file
            // playhead before snapshotting.
            if let player = offlinePlayer {
                applyOfflineTime(player.currentTime)
            }
        }
        // Canonical #108 store only (reader-resume-state.json via
        // AppDirectories.readerResumeState): PR #105's duplicate
        // reader-resume.json record/archive is rejected, so the
        // player writes ReaderResumeState + global settings here
        // and every reader (view, Speak, AppState) reads one file.
        let clipID = chapterContext?.clipID ?? UUID(uuidString: identity)
        let sentenceIndex = min(max(0, currentIndex), sentences.count - 1)
        let voiceKey = VoiceStore.favouriteKey(for: settings.voice)
        let secondVoiceKey = VoiceStore.favouriteKey(for: settings.secondVoice)
        // Preserve fields the player does not own (character/audio
        // offsets, language, session identity) instead of
        // clobbering a state the view/AppState recorded.
        _ = resumeStore.reload()
        let existing = resumeStore.state(forSessionKey: identity)
            ?? clipID.flatMap { resumeStore.state(forBook: $0) }
            ?? resumeStore.lastSession.flatMap {
                $0.sessionKey == identity
                    || (clipID != nil && $0.clipID == clipID) ? $0 : nil
            }
        let state = ReaderResumeState(
            sessionID: existing?.sessionID ?? UUID(),
            clipID: clipID,
            chapterIndex: chapterContext?.chapterIndex,
            title: title,
            sentenceIndex: sentenceIndex,
            sentenceOffsetSeconds: positionInSentence.isFinite
                ? max(0, positionInSentence) : 0,
            characterOffset: existing?.characterOffset ?? 0,
            audioPositionSeconds: elapsedDuration.isFinite ? max(0, elapsedDuration) : (existing?.audioPositionSeconds ?? 0),
            voiceKey: voiceKey,
            secondVoiceKey: secondVoiceKey,
            speed: settings.controls.speed,
            pitchSemitones: settings.controls.pitchSemitones,
            expressivenessRaw: settings.expressiveness.rawValue,
            dialogue: settings.dialogue,
            languageRaw: engine?.language.rawValue ?? existing?.languageRaw,
            textFingerprint: cachedSessionTextHash,
            isPaused: !wantsPlayback,
            sessionKey: identity,
            sentenceCount: sentences.count,
            isFinished: isFinished,
            playbackRate: Double(playbackRate)
        )
        resumeStore.recordSession(state)
        // Last voice/settings persist as the global default a
        // brand-new session starts from (PR #105), in the same
        // canonical envelope; written only when it changed so a
        // sentence advance stays one atomic write.
        let global = ReaderResumeGlobalSettings(
            voiceKey: voiceKey,
            secondVoiceKey: secondVoiceKey,
            speed: settings.controls.speed,
            pitchSemitones: settings.controls.pitchSemitones,
            expressivenessRaw: settings.expressiveness.rawValue,
            dialogue: settings.dialogue,
            playbackRate: Double(playbackRate),
            updatedAt: Date()
        )
        let recorded = resumeStore.globalSettings
        if recorded?.voiceKey != global.voiceKey
            || recorded?.secondVoiceKey != global.secondVoiceKey
            || recorded?.speed != global.speed
            || recorded?.pitchSemitones != global.pitchSemitones
            || recorded?.expressivenessRaw != global.expressivenessRaw
            || recorded?.dialogue != global.dialogue
            || recorded?.playbackRate != global.playbackRate {
            resumeStore.recordGlobalSettings(global)
        }
        if mirrorsToLastDocumentDefaults {
            // Keys owned by AppState (`lastDocSentenceKey` /
            // `lastDocVoiceKey`); identity keys stay AppState's.
            let defaults = UserDefaults.standard
            defaults.set(sentenceIndex, forKey: "lastReaderSentence")
            defaults.set(voiceKey, forKey: "lastReaderVoiceKey")
        }
    }

    /// Backgrounding / resigning active: snapshot the exact
    /// position (including intra-sentence offset) before iOS can
    /// suspend or kill the process.
    func persistResumeStateForBackground() {
        if isOfflinePlayback {
            syncOfflinePosition()
        } else {
            updatePositionFromNode()
        }
        persistResumeState()
    }

    // MARK: - Lifecycle

    func start(
        text: String,
        title: String,
        settings: LiveReaderSettings,
        engine: TTSEngine,
        persistenceIdentity: String? = nil,
        diskStore: LiveReaderDiskStore? = nil,
        autoplay: Bool = true,
        // Snapshot the caller already computed in this same
        // synchronous stack (invalidation paths): reusing it avoids
        // re-reading/re-hashing the pronunciation/tunings files
        // two or three times for one user action. Nil = compute.
        inputSnapshotOverride: GenerationInputSnapshot? = nil
    ) {
        let perfToken = PerfSignpost.begin(.readerOpen, count: text.utf8.count)
        defer { PerfSignpost.end(perfToken) }
        let preservedChapter = chapterContext
        stop(deactivateSession: false, releaseBackgroundCPUHold: false)
        suppressResumePersist = true
        defer { suppressResumePersist = false }
        chapterContext = preservedChapter
        // A new session consumes any pending chapter advance: the
        // caller is starting the chapter it chose (next chapter,
        // reopen, or a different document).
        pendingChapterAdvance = nil
        errorMessage = nil
        isOfflinePlayback = false
        self.engine = engine
        generationInputSnapshot = inputSnapshotOverride
            ?? currentGenerationInputSnapshot()
        self.sessionText = text
        self.title = title
        self.settings = settings
        if let diskStore {
            self.diskStore = diskStore
        }
        resetSettingsVersion()
        didAnnounceAllGenerated = false
        heardSentenceIndices = []
        clonedVoiceNameUsed = nil
        autoRetriedSentences = []
        isGenerationPausedForBackground = false
        let spans = SentenceTiming.spans(for: text)
        sentences = spans.map {
            Sentence(id: $0.id, text: $0.text, paragraphIndex: $0.paragraphIndex, blockKind: $0.blockKind,
                     estimatedDuration: max(0.6, Double($0.text.count) / 14.0))
        }
        replaceSentenceStates(Dictionary(uniqueKeysWithValues: sentences.map { ($0.id, SentenceState.pending) }))
        guard !sentences.isEmpty else {
            // Empty text is an error state, never "playing" silence:
            // no play/generation intent for the mini-player or
            // Now Playing to misreport.
            errorMessage = "Nothing to read: this document has no readable text."
            wantsPlayback = false
            wantsGeneration = false
            isGenerationRequested = false
            isPlaying = false
            isBuffering = false
            return
        }
        let identity = persistenceIdentity
            ?? GenerationStorage.liveReaderIdentity(clipID: nil, chapterIndex: nil, text: text)
        self.persistenceIdentity = identity
        let textHash = cachedSessionTextHash
        // Computed once and shared with restore: cacheFingerprint
        // hashes voice/settings files, and prepare + restore used
        // to each pay for it in the same synchronous session start.
        let settingsFingerprint = settings.cacheFingerprint(engine: engine)
        do {
            _ = try self.diskStore.prepare(
                identity: identity,
                textHash: textHash,
                sentenceCount: sentences.count,
                settingsFingerprint: settingsFingerprint
            )
        } catch {
            errorMessage = "Could not open the reader audio cache: \(error.localizedDescription)"
        }
        cacheDirectory = self.diskStore.directory(for: identity)
        restorePersistedSentences(
            identity: identity, textHash: textHash,
            settingsFingerprint: settingsFingerprint)
        currentIndex = 0
        positionInSentence = 0
        pendingStartOffset = 0
        isFinished = false
        // Empty text already returned above (the PR #105 guard
        // before the cache is opened subsumes main's second empty
        // guard); main's autoplay contract stands: a paused /
        // prefetch open must not acquire play intent. Generation
        // intent is separate and always requested here.
        wantsPlayback = autoplay
        wantsGeneration = true
        isGenerationRequested = true
        if autoplay {
            ensureAudioEngine()
        }
        // Generation (and durable per-sentence saving) starts either
        // way; only playback waits for the user's tap. The input
        // snapshot was captured above in this same synchronous
        // stack, so neither call needs to re-hash it to reconcile.
        kickGeneration(reconcileExternalInputs: false)
        if autoplay {
            playCurrentIfReady(reconcileExternalInputs: false)
        }
        announceAllGeneratedIfNeeded()
    }

    /// Generates and durably saves the lookahead window without
    /// starting playback, so opening a chapter (not only tapping
    /// play) makes the first sentences instant. Whole-chapter
    /// generation remains the offline queue's job; this is the
    /// bounded live window. Reader UI hook: call on chapter display
    /// with the same identity/settings a later `start` will use, so
    /// the saved sentences restore instead of regenerating.
    func prefetchAhead(
        text: String,
        title: String,
        settings: LiveReaderSettings,
        engine: TTSEngine,
        persistenceIdentity: String? = nil,
        diskStore: LiveReaderDiskStore? = nil
    ) {
        start(
            text: text, title: title, settings: settings, engine: engine,
            persistenceIdentity: persistenceIdentity, diskStore: diskStore,
            autoplay: false)
    }

    /// Reloads durable sentence WAVs written by a previous session.
    private func restorePersistedSentences(
        identity: String, textHash: String,
        settingsFingerprint: String? = nil
    ) {
        guard let manifest = diskStore.loadValidManifest(
            identity: identity,
            textHash: textHash,
            sentenceCount: sentences.count,
            settingsFingerprint: settingsFingerprint
                ?? settings?.cacheFingerprint(engine: engine)
        ) else { return }
        for record in manifest.sentences where sentences.indices.contains(record.index) {
            if let settings,
               record.voiceKey == GenerationStorage.voiceKey(for: settings.voice),
               settings.voice.isCloned {
                clonedVoiceNameUsed = settings.voice.name
            }
            guard let file = LibraryStore.containedFileURL(filename: record.filename, under: diskStore.directory(for: identity)),
                  FileManager.default.fileExists(atPath: file.path) else { continue }
            updateSentenceFile(file, for: record.index)
            sampleCounts[record.index] = record.sampleCount
            updateSentenceVersion(settingsVersion, for: record.index)
            updateSentenceState(.ready(duration: record.duration), for: record.index)
        }
    }

    /// Play a saved clip or chapter file inside the reader, with sentence
    /// highlighting driven by measured paragraph timings when available.
    func startOffline(
        url: URL,
        text: String,
        title: String,
        settings: LiveReaderSettings,
        paragraphTimings: [ParagraphTiming]? = nil,
        startAt: Double = 0,
        autoplay: Bool = true,
        engine: TTSEngine? = nil,
        persistenceIdentity: String? = nil
    ) {
        let perfToken = PerfSignpost.begin(.readerOpen, count: text.utf8.count)
        defer { PerfSignpost.end(perfToken) }
        let preservedChapter = chapterContext
        stop(deactivateSession: false, releaseBackgroundCPUHold: false)
        suppressResumePersist = true
        defer { suppressResumePersist = false }
        chapterContext = preservedChapter
        pendingChapterAdvance = nil
        self.engine = engine
        generationInputSnapshot = currentGenerationInputSnapshot()
        self.sessionText = text
        self.title = title
        self.settings = settings
        self.persistenceIdentity = persistenceIdentity
        isOfflinePlayback = true
        offlineParagraphTimings = paragraphTimings
        let spans = SentenceTiming.spans(for: text)
        sentences = spans.map {
            Sentence(id: $0.id, text: $0.text, paragraphIndex: $0.paragraphIndex, blockKind: $0.blockKind,
                     estimatedDuration: max(0.6, Double($0.text.count) / 14.0))
        }
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.enableRate = true
            player.rate = effectivePlaybackRate
            player.prepareToPlay()
            offlinePlayer = player
            let duration = max(player.duration, 0.1)
            applyOfflineDurations(total: duration)
            // Waveform peaks read the whole file; compute them
            // off-main and publish when ready instead of blocking
            // offline start on main. Bars show the view's synthetic
            // fallback until the real peaks land (same values as
            // the synchronous computation, just not instant).
            waveformAmplitudes = []
            waveformGeneration += 1
            let generation = waveformGeneration
            Task { [weak self] in
                let amplitudes = await Task.detached(priority: .utility) {
                    Self.waveformAmplitudes(from: url, barCount: 48)
                }.value
                guard let self, self.waveformGeneration == generation,
                      self.isOfflinePlayback else { return }
                self.waveformAmplitudes = amplitudes
            }
            errorMessage = nil
            isFinished = false
            wantsPlayback = autoplay
            let clampedStart = min(max(0, startAt), max(0, duration - 0.05))
            seekOffline(toTime: clampedStart, autoplay: autoplay)
        } catch {
            isOfflinePlayback = false
            sentences = []
            replaceSentenceStates([:])
            errorMessage = "Couldn't play saved audio: \(error.localizedDescription)"
        }
    }

    func stop(deactivateSession: Bool = true, releaseBackgroundCPUHold: Bool = true) {
        // Snapshot before teardown clears the session, so stopping
        // (or a fresh session replacing this one) never loses the
        // last played sentence/voice. The record is kept, not
        // cleared: reopening the book resumes where it stopped.
        persistResumeState()
        suppressResumePersist = true
        defer { suppressResumePersist = false }
        pausedAt = nil
        playIntentVersion += 1
        pendingChapterAdvance = nil
        generationInputSnapshot = nil
        // Release the reader's CPU-refill hold: a stopped session
        // must not pin the CPU-only manager (previously nothing
        // released it, stranding CPU mode until a later foreground
        // resume of some other session). Superseding the refill
        // generation also makes an in-flight acquire release on
        // completion instead of re-pinning it.
        if releaseBackgroundCPUHold {
            backgroundRefillGeneration += 1
        }
        if releaseBackgroundCPUHold, holdsBackgroundCPUMode, let engine {
            holdsBackgroundCPUMode = false
            Task { @MainActor in
                await engine.releaseBackgroundCPUMode(
                    owner: Self.backgroundCPUModeOwner)
            }
        }
        flushListeningClock(keepRunning: false)
        let wasGenerating = generationTask != nil
        sessionToken += 1
        generationID += 1
        generationTask?.cancel()
        generationTask = nil
        gapTask?.cancel()
        gapTask = nil
        isInSentenceGap = false
        generatingIndex = nil
        priorityIndex = nil
        wantsPlayback = false
        wantsGeneration = false
        isGenerationRequested = false
        wasPlayingBeforeInterruption = false
        isPlaying = false
        isBuffering = false
        scheduledIndex = nil
        positionTimer?.invalidate()
        positionTimer = nil
        playerNode?.stop()
        audioEngine?.stop()
        offlineTimer?.invalidate()
        offlineTimer = nil
        offlinePlayer?.stop()
        offlinePlayer = nil
        isOfflinePlayback = false
        waveformGeneration += 1
        waveformAmplitudes = []
        offlineParagraphTimings = nil
        offlineSentenceStarts = []
        playerNode = nil
        timePitchNode = nil
        audioEngine = nil
        format = nil
        clearSentenceFiles()
        sampleCounts.removeAll()
        // Durable live-reader audio stays on disk so returning to the
        // same item can play already-generated sentences.
        cacheDirectory = nil
        persistenceIdentity = nil
        didAnnounceAllGenerated = false
        heardSentenceIndices = []
        clearSentenceVersions()
        sentenceGenerationTokens.removeAll()
        isGenerationPausedForBackground = false
        clonedVoiceNameUsed = nil
        autoRetriedSentences = []
        clearSleepTimer(restoreVolume: false)
        settingsApplyFromCurrentSentence = false
        // A stopped reader has no session: the mini-player hides and the
        // next open starts fresh. (Minimising never calls stop().)
        sentences = []
        replaceSentenceStates([:])
        sessionText = ""
        settings = nil
        chapterContext = nil
        currentIndex = 0
        positionInSentence = 0
        pendingStartOffset = 0
        isFinished = false
        // Release is owner-guarded (I1: release by a non-owner is a
        // no-op), so always attempt it: a buffering session that
        // claimed ownership before any audio was scheduled must not
        // leave a stale liveReader owner behind, and stopping while
        // a clip/preview owns audio must not clear its Now Playing.
        _ = AudioOwnership.shared.release(
            .liveReader,
            deactivateSession: deactivateSession,
            clearNowPlaying: true
        )
        if wasGenerating {
            BackgroundGeneration.shared.endKeepalive(key: "live-reader")
            onGenerationIdle?()
        }
        onStop?()
        onPlaybackIntentEnded?()
    }

    // MARK: - Transport

    func togglePlayPause() {
        // Chapter gap / OCR wait: toggle pauses or resumes the
        // pending advance, never restarts the finished chapter.
        if pendingChapterAdvance != nil {
            if wantsPlayback { pause() } else { resume() }
            return
        }
        if isFinished {
            // Empty-text offline has no sentence to seek to;
            // resume() restarts the file itself.
            if sentences.isEmpty, isOfflinePlayback, offlinePlayer != nil {
                resume()
            } else {
                seek(toSentence: 0)
            }
            return
        }
        // Intent, not audibility: tapping during buffering pauses
        // (cancels auto-resume); it must not re-issue resume.
        if wantsPlayback { pause() } else { resume() }
    }

    func pause() {
        pause(clearingInterruptionResume: true)
    }

    /// `clearingInterruptionResume` is false only for the pause an
    /// interruption itself causes. Every explicit pause (transport,
    /// remote, sleep, route change, another audio owner starting)
    /// clears the interruption-resume flag, including a pause
    /// tapped while already paused by the interruption, so playback
    /// never auto-resumes after the user said pause.
    private func pause(clearingInterruptionResume: Bool) {
        if clearingInterruptionResume {
            wasPlayingBeforeInterruption = false
        }
        // Explicit pause during the chapter gap / lazy-OCR load:
        // cancel autoplay for the pending advance (the next
        // chapter still loads, paused). Previously play intent had
        // already been cleared at chapter finish, so this pause
        // hit the idempotent guard below, was ignored, and the
        // next chapter auto-played anyway.
        if pendingChapterAdvance != nil {
            // Idempotent: already paused pending advance.
            guard wantsPlayback || pendingChapterAdvance?.autoplay == true else { return }
            playIntentVersion += 1
            pendingChapterAdvance?.autoplay = false
            if let ends = sleepTimerEndsAt, sleepRemainingWhenPaused == nil {
                sleepRemainingWhenPaused = max(0, ends.timeIntervalSinceNow)
            }
            pausedAt = Date()
            wantsPlayback = false
            isPlaying = false
            isBuffering = false
            updateNowPlaying()
            persistResumeState()
            onPlaybackIntentEnded?()
            return
        }
        // No session / already finished: pausing must not resurrect
        // generation intent or stamp pausedAt (which would trigger
        // a smart-rewind on the next unrelated resume). Empty-text
        // offline still has a transport session (its player).
        guard hasTransportSession, !isFinished else { return }
        // Idempotent: a second pause must not re-bank sleep time
        // from a stale wall-clock deadline or restamp pausedAt.
        guard wantsPlayback || isPlaying || isBuffering else { return }
        playIntentVersion += 1
        if let ends = sleepTimerEndsAt, sleepRemainingWhenPaused == nil {
            sleepRemainingWhenPaused = max(0, ends.timeIntervalSinceNow)
        }
        gapTask?.cancel()
        gapTask = nil
        isInSentenceGap = false
        pausedAt = Date()
        if isOfflinePlayback {
            syncOfflinePosition()
            flushListeningClock(keepRunning: false)
            wantsPlayback = false
            isPlaying = false
            isBuffering = false
            offlinePlayer?.pause()
            offlineTimer?.invalidate()
            offlineTimer = nil
            updateNowPlaying()
            persistResumeState()
            onPlaybackIntentEnded?()
            return
        }
        updatePositionFromNode()
        flushListeningClock(keepRunning: false)
        wantsPlayback = false
        isPlaying = false
        isBuffering = false
        // Pause is playback-only: generation keeps prebuffering and
        // saving ahead (bounded by pausedGenerationTargetSeconds)
        // when it was already requested. Pause must not resurrect
        // generation after an explicit cancelGeneration(); only
        // resume/seek/voice-change re-request it.
        if wantsGeneration {
            isGenerationRequested = true
            kickGeneration()
        }
        positionTimer?.invalidate()
        positionTimer = nil
        playerNode?.pause()
        positionAnchorSeconds = positionInSentence
        positionAnchorDate = nil
        updateNowPlaying()
        persistResumeState()
        onPlaybackIntentEnded?()
    }

    /// Preview-end restore for a paused reader session: reclaim
    /// ownership and republish Now Playing (the preview overwrote
    /// it) without changing play intent.
    /// Preview-end restore when another owner (live stream) is
    /// audible again: keep this reader's play intent as buffering
    /// (generation continues, nothing audible) instead of losing
    /// it; the host resumes the reader when that owner ends (F14).
    func restoreBufferingIntentAfterPreview() {
        guard hasTransportSession, !isFinished else { return }
        wantsPlayback = true
        wantsGeneration = true
        isGenerationRequested = true
        isPlaying = false
        isBuffering = true
        kickGeneration()
    }

    func refreshNowPlayingForRestore() {
        guard hasTransportSession else { return }
        AudioOwnership.shared.claim(.liveReader)
        updateNowPlaying()
    }

    /// The owner this reader was deferred behind (live stream after
    /// a preview restore, F14) ended naturally: become audible.
    /// Unlike `resume()`, no smart-rewind — the reader was not
    /// user-paused, it was buffering behind another owner — and
    /// ownership/Now Playing are claimed up front so the lock
    /// screen republishes reader metadata even while the current
    /// sentence is still generating.
    func resumeDeferredAfterStreamEnd() {
        guard hasTransportSession, !isFinished else { return }
        let owner = AudioOwnership.shared.activeOwner
        guard owner == .none || owner == .liveReader else { return }
        pausedAt = nil
        wantsPlayback = true
        wantsGeneration = true
        isGenerationRequested = true
        // Rebuild a sleep deadline banked when the preview paused
        // this reader, exactly as resume() does.
        if let sleepRemaining = sleepRemainingWhenPaused {
            sleepRemainingWhenPaused = nil
            setSleepTimer(remainingSeconds: sleepRemaining)
        }
        AudioOwnership.shared.claim(.liveReader)
        kickGeneration()
        if pendingChapterAdvance != nil {
            pendingChapterAdvance?.autoplay = true
            isBuffering = true
            isPlaying = false
            updateNowPlaying()
            persistResumeState()
            return
        }
        if isOfflinePlayback {
            guard activateOfflineSession() else {
                // Activation failure cleared play intent (honest
                // pause + error); buffering without intent breaks I2.
                isBuffering = false
                isPlaying = false
                updateNowPlaying()
                return
            }
            offlinePlayer?.play()
            isPlaying = true
            isBuffering = false
            listeningAnchorDate = Date()
            startOfflineTimer()
            updateNowPlaying()
            return
        }
        if scheduledIndex == currentIndex, let playerNode {
            guard activateSession() else {
                isBuffering = false
                isPlaying = false
                updateNowPlaying()
                return
            }
            playerNode.play()
            isPlaying = true
            isBuffering = false
            listeningAnchorDate = Date()
            positionAnchorSeconds = positionInSentence
            positionAnchorDate = Date()
            startPositionTimer()
            updateNowPlaying()
            preloadSentenceIfReady(currentIndex + 1)
            return
        }
        isBuffering = true
        isPlaying = false
        updateNowPlaying()
        playCurrentIfReady(startingAt: max(pendingStartOffset, positionInSentence))
    }

    /// Explicit stream stop/pause (or a system stop) wins over
    /// deferred intent (F14): park this reader paused — session,
    /// position and generation prebuffer survive, but
    /// `wantsPlayback` clears so a sentence finishing generation
    /// after ownership frees cannot auto-play over the user's
    /// action. Deliberately not `pause()`: no sleep banking, no
    /// `onPlaybackIntentEnded` queue restart under the stream.
    /// Now Playing republishes only when ownership is free
    /// (explicit stop); while the stream is merely paused its
    /// metadata stays.
    func parkDeferredIntentAfterStreamEnd() {
        guard hasTransportSession, !isFinished else { return }
        wantsPlayback = false
        isBuffering = false
        isPlaying = false
        pausedAt = Date()
        persistResumeState()
        updateNowPlaying()
    }

    func resume() {
        // A preview owns playback until it ends and restores this
        // session; resuming over it would double-play.
        guard AudioOwnership.shared.activeOwner != .preview else { return }
        guard hasTransportSession else { return }
        playIntentVersion += 1
        // Resume during the chapter gap / OCR wait re-arms autoplay
        // for the pending advance; it must not replay the finished
        // chapter's last sentence.
        if pendingChapterAdvance != nil {
            pendingChapterAdvance?.autoplay = true
            wantsPlayback = true
            isBuffering = true
            pausedAt = nil
            updateNowPlaying()
            persistResumeState()
            return
        }
        if isFinished {
            if sentences.isEmpty, isOfflinePlayback, offlinePlayer != nil {
                seekOffline(toTime: 0, autoplay: true)
            } else {
                seek(toSentence: 0)
            }
            return
        }
        let sleepRemaining = sleepRemainingWhenPaused
        sleepRemainingWhenPaused = nil
        wantsGeneration = true
        isGenerationRequested = true
        kickGeneration()
        let pausedDuration = pausedAt.map { Date().timeIntervalSince($0) } ?? 0
        pausedAt = nil
        wantsPlayback = true
        if let sleepRemaining {
            // Rebuild the deadline from the paused remainder now
            // that play intent is on (setSleepTimer banks instead
            // of arming while paused).
            setSleepTimer(remainingSeconds: sleepRemaining)
        }
        if !isOfflinePlayback, sentences.indices.contains(currentIndex),
           states[currentIndex] == .failed {
            retryFailedSentence(at: currentIndex)
            return
        }
        if isOfflinePlayback {
            let currentPos = offlinePlayer?.currentTime ?? 0
            let rewind = SmartRewindPolicy.rewindSeconds(pausedDuration: pausedDuration, currentPosition: currentPos)
            if rewind > 0 {
                seekOffline(toTime: max(0, currentPos - rewind), autoplay: true)
                return
            }
            guard activateOfflineSession() else { return }
            offlinePlayer?.play()
            isPlaying = true
            listeningAnchorDate = Date()
            startOfflineTimer()
            updateNowPlaying()
            return
        }
        let rewind = SmartRewindPolicy.rewindSeconds(pausedDuration: pausedDuration, currentPosition: elapsedDuration)
        if rewind > 0, totalDuration > 0 {
            // Land at the exact rewound position, not the start of
            // whichever sentence contains it (which could rewind far
            // more than the smart-resume amount).
            let target = skipTargetFromPrefixSums(
                elapsed: elapsedDuration, bySeconds: -rewind)
            seek(toSentence: target.index, offset: target.offset, autoplay: true)
            return
        }
        if scheduledIndex == currentIndex, let playerNode {
            guard activateSession() else { return }
            playerNode.play()
            isPlaying = true
            listeningAnchorDate = Date()
            positionAnchorSeconds = positionInSentence
            positionAnchorDate = Date()
            startPositionTimer()
            updateNowPlaying()
            preloadSentenceIfReady(currentIndex + 1)
        } else {
            // Resume mid-sentence when a paused seek / skip / offline
            // transition left the playhead inside the sentence.
            playCurrentIfReady(startingAt: max(pendingStartOffset, positionInSentence))
        }
    }

    /// Tap-a-sentence target: plays from that sentence (spec).
    /// Scrub / next / previous use the preserving variants below so a
    /// paused reader stays paused.
    func seek(toSentence index: Int, autoplay: Bool = true) {
        seek(toSentence: index, offset: 0, autoplay: autoplay)
    }

    /// Seek to a sentence, optionally starting `offset` seconds into
    /// it. The offset is honoured when the sentence is ready, while it
    /// is still generating (via `pendingStartOffset`), and on a later
    /// resume from a paused seek.
    func seek(toSentence index: Int, offset: Double, autoplay: Bool) {
        guard sentences.indices.contains(index) else { return }
        playIntentVersion += 1
        // An explicit paused seek during an interruption is a
        // pause: the interruption must not auto-resume over it.
        if !autoplay { wasPlayingBeforeInterruption = false }
        // The seek target will be replayed, so it is unplayed for
        // settings-change purposes even if heard earlier (F4).
        heardSentenceIndices.remove(index)
        // Seeking back into this chapter supersedes the pending
        // advance; the view's gap/OCR completion checks the pending
        // state and will not yank playback into the next chapter.
        pendingChapterAdvance = nil
        let clampedOffset = offset.isFinite
            ? min(max(0, offset), max(0, duration(of: index) - 0.05))
            : 0
        gapTask?.cancel()
        gapTask = nil
        isInSentenceGap = false
        if isOfflinePlayback {
            let start = offlineSentenceStarts.indices.contains(index)
                ? offlineSentenceStarts[index]
                : 0
            seekOffline(toTime: start + clampedOffset, autoplay: autoplay)
            return
        }
        flushListeningClock(keepRunning: false)
        // Seek-back/previous/scrub after a voice/settings change
        // must not replay ready sentences in the old voice (F1/I3):
        // invalidate every ready sentence from the target onward
        // whose version is stale; generation refills in the
        // current voice and playback buffers until ready.
        invalidateStaleVersionSentences(from: index)
        if autoplay, states[index] == .failed {
            // Explicit tap/seek-to-play on a failed sentence retries
            // it (like resume does) instead of clearing play intent
            // in playCurrentIfReady and sitting paused on the error.
            updateSentenceState(.pending, for: index)
            sentenceGenerationTokens[index, default: 0] += 1
            errorMessage = nil
        }
        sessionToken += 1
        invalidatePreload()
        generationTask?.cancel()
        generationTask = nil
        generatingIndex = nil
        if let g = states.first(where: { $0.value == .generating })?.key {
            updateSentenceState(.pending, for: g)
        }
        playerNode?.stop()
        scheduledIndex = nil
        currentIndex = index
        settingsApplyFromCurrentSentence = false
        positionInSentence = clampedOffset
        pendingStartOffset = clampedOffset
        baseOffsetSeconds = clampedOffset
        positionTimer?.invalidate()
        positionTimer = nil
        positionAnchorDate = nil
        positionAnchorSeconds = clampedOffset
        isFinished = false
        isPlaying = false
        wantsPlayback = autoplay
        // Sleep stop-at-sentence: seeking to/past the stop index
        // parks paused there immediately instead of playing one
        // more sentence before stopping (M5, offline parity).
        if let stopAt = sleepStopAtSentence, index >= stopAt {
            sleepStopAtSentence = nil
            wantsPlayback = false
            isBuffering = false
            pausedAt = Date()
        }
        if autoplay, let remaining = sleepRemainingWhenPaused {
            sleepRemainingWhenPaused = nil
            setSleepTimer(remainingSeconds: remaining)
        }
        if !wantsPlayback { isBuffering = false }
        priorityIndex = index
        wantsGeneration = true
        isGenerationRequested = true
        kickGeneration()
        // kickGeneration just reconciled in this synchronous stack.
        playCurrentIfReady(reconcileExternalInputs: false)
        updateNowPlaying()
        persistResumeState()
    }

    /// Next sentence without changing play state; a no-op on the last
    /// sentence instead of restarting it.
    func next() {
        guard currentIndex + 1 < sentences.count else { return }
        seekPreservingPlayState(toSentence: currentIndex + 1)
    }

    /// Previous sentence without changing play state; a no-op on the
    /// first sentence instead of restarting it.
    func previous() {
        guard currentIndex > 0, !sentences.isEmpty else { return }
        seekPreservingPlayState(toSentence: currentIndex - 1)
    }

    /// Jump (search match, bookmark, chapter, scrub, next/previous)
    /// without changing whether playback is running: a paused reader
    /// stays paused at the target, a playing/buffering reader keeps
    /// playing from there.
    func seekPreservingPlayState(toSentence index: Int) {
        seek(toSentence: index, autoplay: wantsPlayback)
    }

    func seekPreservingPlayState(toSentence index: Int, offset: Double) {
        seek(toSentence: index, offset: offset, autoplay: wantsPlayback)
    }

    /// Maps an elapsed-time skip to the sentence + intra-sentence
    /// offset containing the target time. Pure so the ±15 s landing
    /// maths is unit-testable without audio hardware.
    nonisolated static func skipTarget(
        elapsed: Double,
        bySeconds seconds: Double,
        durations: [Double]
    ) -> (index: Int, offset: Double) {
        guard !durations.isEmpty else { return (0, 0) }
        let total = durations.reduce(0) { $0 + max(0, $1) }
        guard total > 0 else { return (0, 0) }
        let rawTarget = (elapsed.isFinite ? elapsed : 0)
            + (seconds.isFinite ? seconds : 0)
        // Never land exactly on the end (that would finish playback)
        // and never before the start.
        let target = min(max(0, rawTarget), max(0, total - 0.05))
        var cursor = 0.0
        for (index, duration) in durations.enumerated() {
            let clampedDuration = max(0, duration)
            if target <= cursor + clampedDuration || index == durations.count - 1 {
                return (index, min(max(0, target - cursor),
                                    max(0, clampedDuration - 0.05)))
            }
            cursor += clampedDuration
        }
        return (durations.count - 1, 0)
    }

    /// `skipTarget` over the cached duration prefix sums:
    /// O(log N) instead of mapping every sentence duration per
    /// skip/rewind/remote-position. Landing maths mirror the
    /// static form exactly for the non-negative durations this
    /// player produces (estimated >= 0.6 s, ready > 0): prefix
    /// sums are the same left-to-right additions the static form
    /// accumulates, and the search finds the first sentence whose
    /// end is at or past the target, as its linear scan does.
    private func skipTargetFromPrefixSums(
        elapsed: Double, bySeconds seconds: Double
    ) -> (index: Int, offset: Double) {
        guard !sentences.isEmpty else { return (0, 0) }
        refreshDerivedCacheIfNeeded()
        let total = cachedPrefixSums.last ?? 0
        guard total > 0 else { return (0, 0) }
        let rawTarget = (elapsed.isFinite ? elapsed : 0)
            + (seconds.isFinite ? seconds : 0)
        let target = min(max(0, rawTarget), max(0, total - 0.05))
        var low = 0
        var high = sentences.count - 1
        while low < high {
            let mid = (low + high) / 2
            if target <= cachedPrefixSums[mid + 1] {
                high = mid
            } else {
                low = mid + 1
            }
        }
        let cursor = cachedPrefixSums[low]
        let clampedDuration = max(0, duration(of: low))
        return (low, min(max(0, target - cursor),
                         max(0, clampedDuration - 0.05)))
    }

    /// Skip by seconds, landing at the exact target position inside
    /// whichever sentence contains it. A +15 s skip inside a long
    /// sentence moves forward within it instead of restarting it, and
    /// play state is preserved in both live and offline modes.
    func skip(bySeconds seconds: Double) {
        guard seconds.isFinite else { return }
        // Empty-text saved audio is still a transport session:
        // +/-15s and remote skip must work on the file player.
        if isOfflinePlayback, let player = offlinePlayer {
            let target = min(player.duration, max(0, player.currentTime + seconds))
            seekOffline(toTime: target, autoplay: wantsPlayback)
            return
        }
        guard !sentences.isEmpty, totalDuration > 0 else { return }
        let target = skipTargetFromPrefixSums(
            elapsed: elapsedDuration, bySeconds: seconds)
        seekPreservingPlayState(toSentence: target.index, offset: target.offset)
    }

    // MARK: - Sleep timer

    /// Minutes-based sleep timer with a volume fade. `nil` cancels and
    /// restores full volume immediately.
    func setSleepTimer(minutes: Int?) {
        guard let minutes, minutes > 0, minutes <= 24 * 60 else {
            clearSleepTimer(restoreVolume: true)
            return
        }
        setSleepTimer(remainingSeconds: TimeInterval(minutes * 60))
    }

    func setSleepTimer(remainingSeconds: TimeInterval) {
        clearSleepTimer(restoreVolume: true)
        guard remainingSeconds.isFinite, remainingSeconds > 0 else { return }
        // Set while paused: bank the remainder; resume() rebuilds
        // the deadline so paused time never counts toward sleep.
        if !wantsPlayback, hasTransportSession {
            sleepRemainingWhenPaused = remainingSeconds
            sleepTimerEndsAt = Date().addingTimeInterval(remainingSeconds)
            return
        }
        let ends = Date().addingTimeInterval(remainingSeconds)
        sleepTimerEndsAt = ends
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                // Main: re-read the deadline (the not-playing branch
                // below extends it; clearSleepTimer invalidates the
                // timer, so no stale closure can adopt a new one).
                // PR #105: never expire (or fade) while paused;
                // pause() banked the remainder for resume().
                guard let self, let ends = self.sleepTimerEndsAt else { return }
                guard self.wantsPlayback else { return }
                self.updateSleepFade()
                if Date() >= ends {
                    // Buffering (and the sentence gap) count toward
                    // sleep: play intent is on, only audibility is
                    // missing. Paused time still does not count:
                    // the wantsPlayback guard above returns and
                    // pause() banked the remainder for resume().
                    self.pause()
                    self.clearSleepTimer(restoreVolume: true)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        sleepTimer = timer
    }

    /// Pause when playback reaches `index` (end of chapter / document).
    func setSleepTimer(stopAtSentence index: Int) {
        clearSleepTimer(restoreVolume: true)
        guard sentences.indices.contains(index) || index == sentences.count else { return }
        sleepStopAtSentence = index
    }

    func cancelSleepTimer() { clearSleepTimer(restoreVolume: true) }

    private func clearSleepTimer(restoreVolume: Bool) {
        sleepTimer?.invalidate()
        sleepTimer = nil
        sleepTimerEndsAt = nil
        sleepStopAtSentence = nil
        sleepRemainingWhenPaused = nil
        if restoreVolume {
            audioEngine?.mainMixerNode.outputVolume = 1
            offlinePlayer?.volume = 1
            applyEffectivePlaybackRate()
        }
    }

    private func updateSleepFade() {
        let volume = ReaderSleepFade.volume(endsAt: sleepTimerEndsAt)
        if let mixer = audioEngine?.mainMixerNode, mixer.outputVolume != volume {
            mixer.outputVolume = volume
        }
        if let offlinePlayer, offlinePlayer.volume != volume {
            offlinePlayer.volume = volume
        }
        let targetRate = effectivePlaybackRate
        if let timePitchNode, abs(timePitchNode.rate - targetRate) > 0.002 {
            updatePositionFromNode()
            positionAnchorSeconds = positionInSentence
            positionAnchorDate = isPlaying ? Date() : nil
            timePitchNode.rate = targetRate
        }
        if let offlinePlayer, abs(offlinePlayer.rate - targetRate) > 0.002 {
            offlinePlayer.rate = targetRate
        }
    }

    // MARK: - Remote commands (MPRemoteCommandCenter via AudioPlayer)

    /// Handles a lock-screen / Control Centre / headset command routed
    /// here by `AudioPlayer` (the single owner of the remote-command
    /// targets). Returns true when the reader consumed the command.
    func handleRemoteCommand(_ action: AudioPlayer.ReaderRemoteAction) -> Bool {
        // While a preview owns playback, remote commands belong to
        // the preview (AudioPlayer routes them there first); never
        // let them pause/skip the reader behind the preview.
        guard AudioOwnership.shared.activeOwner != .preview else { return false }
        guard hasTransportSession else { return false }
        switch action {
        case .play:
            // resume() restarts a finished empty-text offline
            // file; seek(toSentence:) needs a sentence to land on.
            if isFinished, !sentences.isEmpty { seek(toSentence: 0) } else { resume() }
        case .pause:
            pause()
        case .togglePlayPause:
            togglePlayPause()
        case .nextTrack:
            if chapterContext != nil, let onRemoteNextChapter {
                // During a pending advance, next means the pending
                // chapter now, with its current autoplay intent.
                onRemoteNextChapter(pendingChapterAdvance?.autoplay ?? wantsPlayback)
            } else {
                next()
            }
        case .previousTrack:
            if chapterContext != nil, let onRemotePreviousChapter {
                pendingChapterAdvance = nil
                onRemotePreviousChapter(wantsPlayback)
            } else {
                previous()
            }
        case .skipForward(let seconds):
            skip(bySeconds: seconds)
        case .skipBackward(let seconds):
            skip(bySeconds: -seconds)
        case .changePosition(let seconds):
            if sentences.isEmpty, isOfflinePlayback, offlinePlayer != nil {
                guard seconds.isFinite else { return false }
                seekOffline(toTime: seconds, autoplay: wantsPlayback)
                return true
            }
            guard totalDuration > 0 else { return false }
            let target = skipTargetFromPrefixSums(
                elapsed: 0, bySeconds: seconds)
            seekPreservingPlayState(toSentence: target.index, offset: target.offset)
        case .changeRate(let rate):
            // Offline rate menus cap at 2x (AVAudioPlayer); a remote
            // rate above that must clamp the stored rate too, not
            // only the effective rate, so the UI/persisted rate
            // never claims a speed the file is not playing at.
            // Non-finite rates fall through to playbackRate's
            // didSet, which resets them to 1x.
            playbackRate = (isOfflinePlayback && rate.isFinite)
                ? min(rate, 2.0) : rate
        }
        return true
    }

    // MARK: - Pronunciation selective invalidation

    /// A pronunciation entry changed: regenerate only the unplayed
    /// sentences that contain the changed word(s). Played/current audio
    /// and unrelated buffered sentences are untouched. Returns the
    /// invalidated sentence indices.
    @discardableResult
    func invalidateUnplayedSentences(containingWords words: [String]) -> [Int] {
        let affected = ReaderPronunciation.unplayedIndices(
            containingAnyOf: words,
            sentences: sentences.map(\.text),
            currentIndex: currentIndex
        )
        // Current sentence still generating (buffering, unplayed)
        // and containing the word: regenerate it too.
        let currentAffected = sentences.indices.contains(currentIndex)
            && words.contains {
                ReaderPronunciation.sentence(sentences[currentIndex].text, containsWord: $0)
            }
        // One snapshot for the whole synchronous invalidation:
        // the offline->live restart and the final stamp below used
        // to each re-read/re-hash the pronunciation files.
        let liveSnapshot = currentGenerationInputSnapshot()
        guard !affected.isEmpty || currentAffected else {
            generationInputSnapshot = liveSnapshot
            return []
        }
        if currentAffected {
            sentenceGenerationTokens[currentIndex, default: 0] += 1
            discardMidGeneratedCurrentSentenceIfBuffering()
            _ = discardReadyNeverHeardCurrentSentence()
        }
        if isOfflinePlayback, let current = settings, engine != nil {
            _ = transitionOfflineToLive(
                newSettings: current, startHardware: true,
                inputSnapshotOverride: liveSnapshot)
        }
        var removedIndexes: [Int] = []
        for index in affected {
            sentenceGenerationTokens[index, default: 0] += 1
            if isReady(index) || states[index] == .failed {
                updateSentenceState(.pending, for: index)
                if persistenceIdentity != nil {
                    removedIndexes.append(index)
                } else if let file = sentenceFiles[index] {
                    try? FileManager.default.removeItem(at: file)
                }
                updateSentenceFile(nil, for: index)
                sampleCounts[index] = nil
                updateSentenceVersion(nil, for: index)
            }
            // A sentence generating right now keeps its .generating state;
            // its token mismatch discards the stale result on completion.
        }
        generationInputSnapshot = liveSnapshot
        didAnnounceAllGenerated = false
        // One manifest decode/write for the whole set, with the
        // post-invalidation fingerprint stamped in the same commit
        // (previously one rewrite per sentence plus a separate
        // fingerprint rewrite). Same final manifest; a crash before
        // the batch leaves the old manifest/fingerprint, which the
        // changed pronunciation tag then mismatches on relaunch.
        if let identity = persistenceIdentity {
            diskStore.removeSentences(
                identity: identity,
                indexes: removedIndexes,
                settingsFingerprint: settings?.cacheFingerprint(engine: engine))
        } else {
            updateManifestFingerprintAfterInvalidation()
        }
        kickGeneration(reconcileExternalInputs: false)
        return settingsApplyFromCurrentSentence && currentAffected
            ? [currentIndex] + affected : affected
    }

    /// After selective invalidation, stamp the manifest with the
    /// current fingerprint so relaunch keeps the surviving
    /// (played/unaffected) sentences instead of wiping the whole
    /// cache on a fingerprint mismatch (F21).
    private func updateManifestFingerprintAfterInvalidation() {
        guard let identity = persistenceIdentity, let settings else { return }
        diskStore.updateSettingsFingerprint(
            identity: identity,
            fingerprint: settings.cacheFingerprint(engine: engine))
    }

    @discardableResult
    func transitionOfflineToLive(
        newSettings: LiveReaderSettings, startHardware: Bool = true,
        inputSnapshotOverride: GenerationInputSnapshot? = nil
    ) -> Bool {
        guard isOfflinePlayback else { return false }
        let resumeIdx = min(max(0, currentIndex), max(0, sentences.count - 1))
        // Carry the intra-sentence position across: the current
        // sentence continues from where the offline audio left off
        // instead of restarting (settings-sheet copy promises the
        // current sentence keeps playing uninterrupted).
        let resumeOffset = positionInSentence
        let shouldPlay = wantsPlayback
        let artwork = nowPlayingArtwork
        let author = nowPlayingAuthor
        let savedEngine = engine
        let savedIdentity = persistenceIdentity
        let savedText = sessionText
        let savedTitle = title
        if startHardware {
            guard let savedEngine else { return false }
            start(
                text: savedText,
                title: savedTitle,
                settings: newSettings,
                engine: savedEngine,
                persistenceIdentity: savedIdentity,
                inputSnapshotOverride: inputSnapshotOverride
            )
            nowPlayingArtwork = artwork
            nowPlayingAuthor = author
            seek(toSentence: resumeIdx, offset: resumeOffset, autoplay: shouldPlay)
            return true
        }
        offlineTimer?.invalidate()
        offlineTimer = nil
        offlinePlayer?.stop()
        offlinePlayer = nil
        waveformAmplitudes = []
        offlineParagraphTimings = nil
        offlineSentenceStarts = []
        clearSentenceFiles()
        sampleCounts.removeAll()
        clearSentenceVersions()
        heardSentenceIndices = []
        scheduledIndex = nil
        isOfflinePlayback = false
        settings = newSettings
        wantsGeneration = true
        isGenerationRequested = true
        replaceSentenceStates(Dictionary(uniqueKeysWithValues: sentences.map { ($0.id, SentenceState.pending) }))
        currentIndex = resumeIdx
        positionInSentence = resumeOffset
        pendingStartOffset = resumeOffset
        // No sentence is ready yet: preserved play intent is
        // buffering (I2), never audible playing.
        isPlaying = false
        isBuffering = shouldPlay
        isFinished = false
        wantsPlayback = shouldPlay
        persistResumeState()
        return true
    }

    // MARK: - Settings (apply to unplayed sentences only)

    func applySettings(_ newSettings: LiveReaderSettings) {
        guard let current = settings else { return }
        if newSettings == current {
            // Still record it: choosing this voice/settings is the
            // last-used state a relaunch must restore.
            persistResumeState()
            return
        }
        if isOfflinePlayback {
            if engine != nil {
                _ = transitionOfflineToLive(newSettings: newSettings, startHardware: true)
            } else {
                settings = newSettings
            }
            persistResumeState()
            return
        }
        settings = newSettings
        bumpSettingsVersion()
        didAnnounceAllGenerated = false
        discardMidGeneratedCurrentSentenceIfBuffering()
        _ = discardReadyNeverHeardCurrentSentence()
        // Every generation-shaping change — voice and second voice
        // included — invalidates ready/failed sentences after the
        // current one. Keeping old-voice lookahead (the previous
        // voice-only fast path) played up to `maxLookaheadSentences`
        // already-generated sentences in the old voice, violating
        // "applies only to succeeding sentences not yet played".
        // Fingerprint in the same manifest commit as the removals
        // (F20): updating it before invalidation let a force-close
        // in the window restore stale unplayed sentences under the
        // new fingerprint; the batched commit has no such window.
        invalidateReadyUnplayedSentences(
            manifestFingerprint: persistenceIdentity == nil
                ? nil
                : newSettings.cacheFingerprint(engine: engine))
        if sentences.indices.contains(currentIndex), states[currentIndex] == .failed {
            updateSentenceState(.pending, for: currentIndex)
            errorMessage = nil
        }
        // Voice change while paused: unplayed lookahead was just
        // invalidated above; regenerate it ahead in the new voice
        // without resuming playback.
        wantsGeneration = true
        isGenerationRequested = true
        kickGeneration()
        // Voice/settings change mid-buffer: intent unchanged; if the
        // current sentence is not audible, stay buffering and
        // auto-resume with the new voice when ready.
        // kickGeneration above just reconciled external inputs in
        // this same synchronous stack; do not re-hash to re-check.
        if wantsPlayback && !isPlaying {
            playCurrentIfReady(reconcileExternalInputs: false)
        }
        persistResumeState()
    }

    /// External pronunciation / per-voice pronunciation / language
    /// change made outside this reader (Settings, Voices, another
    /// tab, while minimised): if the live inputs no longer match
    /// the session snapshot, invalidate every unplayed sentence so
    /// the change applies consistently from the next unplayed
    /// sentence — ready lookahead and mid-generated sentences
    /// included — instead of only to sentences generated later.
    /// Played sentences and a ready/audible current sentence finish
    /// under the old snapshot, exactly like a voice change.
    /// Called at every generation/playback boundary, so no caller
    /// has to remember to notify the reader. Returns true when a
    /// change was reconciled.
    @discardableResult
    func reconcileExternalGenerationInputsIfNeeded(
        liveSnapshot: GenerationInputSnapshot? = nil
    ) -> Bool {
        guard !sentences.isEmpty, settings != nil else { return false }
        // Callers that just computed the live snapshot in this same
        // synchronous stack pass it in instead of paying a second
        // pronunciation-file hash for the identical value.
        let live = liveSnapshot ?? currentGenerationInputSnapshot()
        guard let snapshot = generationInputSnapshot else {
            generationInputSnapshot = live
            return false
        }
        guard live != snapshot else { return false }
        // Offline saved audio cannot be regenerated without an
        // engine; keep the old snapshot so reconciliation retries
        // once live generation is possible instead of silently
        // adopting inputs the saved audio does not reflect.
        if isOfflinePlayback, engine == nil { return false }
        generationInputSnapshot = live
        _ = invalidateAllUnplayedSentences(liveSnapshot: live)
        generationInputSnapshot = live
        return true
    }

    /// A generation input that lives outside `LiveReaderSettings`
    /// changed (speech language, skip-URLs/page-noise): regenerate
    /// every unplayed sentence so it applies from the next sentence,
    /// switching offline playback to live like a voice change does.
    /// Returns the invalidated sentence indices.
    @discardableResult
    func invalidateAllUnplayedSentences(
        liveSnapshot: GenerationInputSnapshot? = nil
    ) -> [Int] {
        let live = liveSnapshot ?? currentGenerationInputSnapshot()
        generationInputSnapshot = live
        if isOfflinePlayback, let current = settings, engine != nil {
            _ = transitionOfflineToLive(
                newSettings: current, startHardware: true,
                inputSnapshotOverride: live)
        }
        bumpSettingsVersion()
        didAnnounceAllGenerated = false
        discardMidGeneratedCurrentSentenceIfBuffering()
        _ = discardReadyNeverHeardCurrentSentence()
        let invalidated = invalidateReadyUnplayedSentences(
            manifestFingerprint: persistenceIdentity == nil
                ? nil
                : settings?.cacheFingerprint(engine: engine))
        // Snapshot was just stamped from `live` above.
        kickGeneration(reconcileExternalInputs: false)
        return invalidated
    }

    /// Voice/settings/pronunciation change while the current
    /// sentence is still generating and not yet audible: that
    /// sentence is unplayed, so discard its in-flight old-voice
    /// audio and regenerate it with the new inputs instead of
    /// playing one stale sentence (I3). This holds while paused
    /// too — paused prebuffering of the current sentence must not
    /// bank old-voice audio that resume then plays. A ready or
    /// already-playing current sentence is never cut.
    /// Drops ready sentences at/after `start` generated under a
    /// stale settings version (seek-back replay, F1).
    @discardableResult
    func invalidateStaleVersionSentences(from start: Int) -> [Int] {
        var invalidated: [Int] = []
        for i in sentences.indices where i >= start {
            guard isReady(i), sentenceVersions[i] != settingsVersion else { continue }
            updateSentenceState(.pending, for: i)
            sentenceGenerationTokens[i, default: 0] += 1
            if persistenceIdentity == nil, let file = sentenceFiles[i] {
                try? FileManager.default.removeItem(at: file)
            }
            updateSentenceFile(nil, for: i)
            sampleCounts[i] = nil
            updateSentenceVersion(nil, for: i)
            invalidated.append(i)
        }
        // Batched manifest removal: one decode/write for the set
        // instead of one per sentence; same final manifest.
        if let identity = persistenceIdentity, !invalidated.isEmpty {
            diskStore.removeSentences(identity: identity, indexes: invalidated)
        }
        if !invalidated.isEmpty {
            didAnnounceAllGenerated = false
        }
        return invalidated
    }

    /// Ready-but-never-heard current sentence is unplayed (F4):
    /// discard it on a settings/pronunciation change so it
    /// regenerates in the new voice instead of playing stale.
    /// A heard/paused-mid-sentence or audible current is kept.
    @discardableResult
    private func discardReadyNeverHeardCurrentSentence() -> Bool {
        guard !isOfflinePlayback, !isPlaying, !isInSentenceGap,
              sentences.indices.contains(currentIndex),
              isReady(currentIndex),
              scheduledIndex != currentIndex,
              !heardSentenceIndices.contains(currentIndex)
        else { return false }
        updateSentenceState(.pending, for: currentIndex)
        sentenceGenerationTokens[currentIndex, default: 0] += 1
        if let identity = persistenceIdentity {
            diskStore.removeSentence(identity: identity, index: currentIndex)
        } else if let file = sentenceFiles[currentIndex] {
            try? FileManager.default.removeItem(at: file)
        }
        updateSentenceFile(nil, for: currentIndex)
        sampleCounts[currentIndex] = nil
        updateSentenceVersion(nil, for: currentIndex)
        settingsApplyFromCurrentSentence = true
        priorityIndex = currentIndex
        isBuffering = wantsPlayback
        didAnnounceAllGenerated = false
        return true
    }

    private func discardMidGeneratedCurrentSentenceIfBuffering() {
        // Not yet audible means buffering/paused, or the sentence
        // gap: currentIndex has advanced and isPlaying is still
        // true, but the current sentence has not started, so it is
        // unplayed and must not play in the old voice/pronunciation.
        guard (!isPlaying || isInSentenceGap), !isOfflinePlayback,
              generatingIndex == currentIndex,
              case .generating = states[currentIndex] else { return }
        generationTask?.cancel()
        generationTask = nil
        generationID += 1
        generatingIndex = nil
        updateSentenceState(.pending, for: currentIndex)
        // Drop any stale cached audio for the discarded sentence:
        // share/export must never offer the old-voice file while
        // the sentence regenerates (currentSentenceAudioURL also
        // guards on ready state).
        if let identity = persistenceIdentity {
            diskStore.removeSentence(identity: identity, index: currentIndex)
        } else if let file = sentenceFiles[currentIndex] {
            try? FileManager.default.removeItem(at: file)
        }
        updateSentenceFile(nil, for: currentIndex)
        sampleCounts[currentIndex] = nil
        updateSentenceVersion(nil, for: currentIndex)
        settingsApplyFromCurrentSentence = true
        priorityIndex = currentIndex
        if isInSentenceGap {
            // Nothing is audible in the gap; the pending gap task
            // still gates the regenerated sentence's start.
            isPlaying = false
        }
        // Buffering only with play intent (I2): a paused reader
        // regenerates ahead and stays paused.
        isBuffering = wantsPlayback
    }

    /// Marks every ready/failed sentence after the current one
    /// pending and drops its cached audio; cancels in-flight
    /// generation of an unplayed sentence so it restarts with the
    /// latest inputs. Played/current audio is untouched.
    @discardableResult
    private func invalidateReadyUnplayedSentences(
        manifestFingerprint: String? = nil
    ) -> [Int] {
        var invalidated: [Int] = []
        // Finished: restart replays from sentence 0, so every ready
        // sentence is unplayed for the new settings. Otherwise a
        // voice change on the finished screen replayed the whole
        // document in the old voice.
        let lowerBound = isFinished ? -1 : currentIndex
        for i in sentences.indices where i > lowerBound {
            if isReady(i) || states[i] == .failed {
                updateSentenceState(.pending, for: i)
                if persistenceIdentity == nil, let file = sentenceFiles[i] {
                    try? FileManager.default.removeItem(at: file)
                }
                updateSentenceFile(nil, for: i)
                sampleCounts[i] = nil
                updateSentenceVersion(nil, for: i)
                invalidated.append(i)
            }
        }
        // Batched manifest removal (one decode/write for the set),
        // with the caller's post-invalidation fingerprint stamped
        // in the same commit when supplied: no crash window where
        // stale records sit under the new fingerprint (F20), and
        // no per-sentence manifest rewrites. An empty set with a
        // fingerprint still stamps, as the separate call did.
        if let identity = persistenceIdentity,
           !invalidated.isEmpty || manifestFingerprint != nil {
            diskStore.removeSentences(
                identity: identity,
                indexes: invalidated,
                settingsFingerprint: manifestFingerprint)
        }
        if !invalidated.isEmpty {
            didAnnounceAllGenerated = false
        }
        if let generatingIndex, generatingIndex > lowerBound {
            generationTask?.cancel()
            generationTask = nil
            generationID += 1
            self.generatingIndex = nil
            if case .generating = states[generatingIndex] {
                updateSentenceState(.pending, for: generatingIndex)
            }
            if !invalidated.contains(generatingIndex) {
                invalidated.append(generatingIndex)
            }
        }
        return invalidated.sorted()
    }

    nonisolated static func isVoiceOnlyChange(from current: LiveReaderSettings, to updated: LiveReaderSettings) -> Bool {
        var normalized = current
        normalized.voice = updated.voice
        normalized.secondVoice = updated.secondVoice
        return normalized == updated
            && (current.voice != updated.voice || current.secondVoice != updated.secondVoice)
    }

    // MARK: - Generation queue

    static func silenceDurationIfUnspeakable(
        sentenceText: String,
        pronunciationTransform: ((String) -> String)? = nil
    ) -> Double? {
        let (spokenText, pauseSeconds) = stripMarkup(sentenceText)
        let normalized = SpeechTextNormalizer.normalize(spokenText)
        let prepared = (pronunciationTransform?(normalized) ?? normalized)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSpeakable = prepared.unicodeScalars.contains {
            CharacterSet.alphanumerics.contains($0)
        }
        guard !hasSpeakable else { return nil }
        return pauseSeconds > 0 ? pauseSeconds : 0.25
    }

    /// Seconds of consecutive saved audio from the playhead. This is
    /// what keeps playing after an app switch while generation is
    /// paused, so foreground generation prebuffers minutes, not the
    /// old 8-sentence window that ran dry and then hit the GPU ban.
    var bufferedAheadSeconds: Double {
        // Incremental consecutive-run sum (ReadySentenceIndex):
        // same run definition as the old scan, without stat-ing
        // every ready file on every call. See the index's doc
        // comment for the in-memory-trust contract and where
        // purged files are still caught.
        readyIndex.bufferedSeconds(
            from: currentIndex, position: positionInSentence)
    }

    private func nextGenerationTarget() -> Int? {
        guard wantsGeneration else { return nil }
        let paused = !wantsPlayback
        let window = Self.generationWindow(
            currentIndex: currentIndex, sentenceCount: sentences.count,
            // Window is only the search range; the seconds-based
            // guards below are the caps. Take the widest window
            // either branch needs so neither the 180 s playing
            // prebuffer nor the paused bank is window-starved.
            lookahead: max(
                BackgroundSynthesisPolicy.prebufferMaxSentences,
                paused ? Self.pausedPrebufferMaxSentences
                       : Self.maxLookaheadSentences))
        // A sentence in the window marked ready whose cache file vanished
        // (temp purge) goes back to pending so it regenerates instead of
        // stalling. Scoped to the window so this stays O(lookahead).
        // This repair now runs BEFORE the buffered guards:
        // bufferedAheadSeconds trusts in-memory readiness (no stat
        // per ready file), so the window repair is what keeps the
        // guard honest about purged files near the playhead. A
        // purged file beyond the window can only overstate the
        // buffer until the window slides onto it — still a full
        // lookahead before it could become audible — and
        // playCurrentIfReady validates the current file before
        // playing regardless.
        for i in window where isReady(i) && !hasCachedAudio(i) {
            updateSentenceState(.pending, for: i)
            updateSentenceFile(nil, for: i)
            sampleCounts[i] = nil
        }
        if paused {
            // PR #105 paused prebuffer: bank saved audio ahead up
            // to the thermal/battery/storage-bounded target, then
            // idle. The current sentence always generates so
            // resume is instant.
            if isReady(currentIndex) {
                guard let target = Self.pausedGenerationTargetSeconds(
                    thermalState: ProcessInfo.processInfo.thermalState,
                    lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
                    freeBytes: freeStorageBytes),
                    bufferedAheadSeconds < target
                else { return nil }
            }
        } else if priorityIndex == nil,
                  !BackgroundSynthesisPolicy.shouldGenerateAhead(
                      bufferedAheadSeconds: bufferedAheadSeconds,
                      isCurrentReady: isReady(currentIndex)) {
            // Main (#103/#106) playing prebuffer: up to
            // prebufferMaxSentences ahead, stopping once
            // prebufferTargetSeconds (180 s) of saved audio is
            // banked; the current sentence always generates and a
            // seek priority target bypasses the cap. Earlier
            // ungenerated sentences (skipped by a seek) wait until
            // the playhead returns to them; the window slides as
            // playback advances.
            return nil
        }
        if let priorityIndex, states[priorityIndex] != nil,
           states[priorityIndex] != .failed,
           !isReady(priorityIndex) {
            return priorityIndex
        }
        for i in window where !isReady(i) && states[i] != .failed {
            return i
        }
        return nil
    }

    private func hasCachedAudio(_ index: Int) -> Bool {
        guard let file = sentenceFiles[index] else { return false }
        return FileManager.default.fileExists(atPath: file.path)
    }

    private func isReady(_ index: Int) -> Bool {
        if case .ready = states[index] { return true }
        return false
    }

    /// Explicit user stop of generation, distinct from pause():
    /// cancels in-flight synthesis and does not restart it until
    /// play/resume/seek/voice-change asks again. Saved audio stays.
    func cancelGeneration() {
        wasPlayingBeforeInterruption = false
        wantsGeneration = false
        isGenerationRequested = false
        generationID += 1
        generationTask?.cancel()
        generationTask = nil
        if let generatingIndex, case .generating = states[generatingIndex] {
            updateSentenceState(.pending, for: generatingIndex)
        }
        generatingIndex = nil
        if pendingChapterAdvance != nil, wantsPlayback {
            // Cancelling generation during the chapter gap/OCR wait
            // pauses the pending advance like an explicit pause.
            pendingChapterAdvance?.autoplay = false
            wantsPlayback = false
            isBuffering = false
            pausedAt = Date()
            updateNowPlaying()
            persistResumeState()
        } else if wantsPlayback, isBuffering, !isPlaying, !isFinished {
            // Buffering with generation explicitly stopped can never
            // auto-resume: no generation completion remains to call
            // playCurrentIfReady, whatever the current sentence's
            // ready flag says (a ready-but-unscheduled current is
            // still only buffering). Convert to a real pause (I2)
            // instead of showing buffering forever, with pause()'s
            // bookkeeping so intent is fully cleared. Audible
            // playback is untouched: banked audio plays out and
            // playCurrentIfReady pauses honestly at the first
            // ungenerated sentence. Resume/seek/voice-change
            // re-requests generation.
            playIntentVersion += 1
            if let ends = sleepTimerEndsAt, sleepRemainingWhenPaused == nil {
                sleepRemainingWhenPaused = max(0, ends.timeIntervalSinceNow)
            }
            gapTask?.cancel()
            gapTask = nil
            isInSentenceGap = false
            pausedAt = Date()
            wantsPlayback = false
            isBuffering = false
            updateNowPlaying()
            persistResumeState()
        }
        BackgroundGeneration.shared.endKeepalive(key: "live-reader")
        onGenerationIdle?()
    }

    // `bufferedAheadSeconds` is defined once, above
    // `nextGenerationTarget()` (main's copy); PR #105's identical
    // second definition is dropped.

    private var freeStorageBytes: Int64? {
        let url = cacheDirectory ?? FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask).first
        guard let url else { return nil }
        return try? url.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        ).volumeAvailableCapacityForImportantUsage
    }

    /// Entering background/inactive: always pause synthesis,
    /// playing or not. The old `!isPlaying` guard was the device
    /// bug (main): while playing, lookahead kept submitting GPU
    /// work, iOS denied it (kIOGPU...BackgroundExecutionNotPermitted),
    /// the sentence was marked failed and playback stalled.
    /// Lifecycle safety outranks play intent, and main's CPU refill
    /// runs on top of this same pause. Playback itself is not
    /// touched: saved/prebuffered audio keeps playing under the
    /// .playback session + Now Playing, and a buffering reader
    /// keeps its intent and buffering state (I2), auto-resuming
    /// on refill/foreground instead of being silently paused.
    func pauseGenerationIfNotPlaying() {
        guard !isOfflinePlayback else { return }
        pauseGenerationForBackground()
        updateNowPlaying()
        maybeStartBackgroundCPURefill()
        // Buffering is not paused (PR #105 I2): play intent the
        // bank cannot yet serve stays buffering in the background
        // and auto-resumes on refill/foreground — main's
        // `isBuffering = false` here is rejected. The notice is
        // main's: only when refill cannot run (serious/critical
        // thermal, or low-power watermark) say so instead of
        // buffering silently until foreground; refill/foreground
        // resume clears it.
        if wantsPlayback, !isPlaying, !isFinished,
           sentences.indices.contains(currentIndex),
           !isReady(currentIndex) {
            isBuffering = true
            if !BackgroundSynthesisPolicy.shouldRefillInBackground(
                bufferedAheadSeconds: bufferedAheadSeconds,
                wantsPlayback: wantsPlayback,
                thermalState: ProcessInfo.processInfo.thermalState,
                lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled) {
                errorMessage = Self.backgroundPauseNotice
            }
            updateNowPlaying()
        }
    }

    /// Clever refill: saved audio plays first; only when the banked
    /// buffer drops below the thermal/battery watermark do we swap
    /// the GPU manager for the CPU-only one and generate ahead in
    /// the background (no GPU submission, checkpointed per sentence
    /// to disk, same voice/settings fingerprint). Playback is never
    /// touched by the swap. Foreground swaps back (see
    /// resumeGenerationIfNeeded).
    private func maybeStartBackgroundCPURefill() {
        guard !isOfflinePlayback, isGenerationPausedForBackground,
              let engine,
              BackgroundSynthesisPolicy.shouldRefillInBackground(
                  bufferedAheadSeconds: bufferedAheadSeconds,
                  wantsPlayback: wantsPlayback,
                  thermalState: ProcessInfo.processInfo.thermalState,
                  lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled)
        else { return }
        // Already on the CPU-only manager (refill was paused by a
        // second .background transition or keepalive expiration):
        // just resume generation. The old guard required
        // !isBackgroundCPUMode, so that pause stranded refill until
        // foreground even though no GPU work was involved.
        if engine.isBackgroundCPUMode {
            if holdsBackgroundCPUMode {
                isGenerationPausedForBackground = false
                if errorMessage == Self.backgroundPauseNotice {
                    errorMessage = nil
                }
                kickGeneration()
                if wantsPlayback && !isPlaying && !isFinished {
                    playCurrentIfReady()
                }
                return
            }
            // CPU mode is another owner's (BG queue drain): take
            // our own hold BEFORE kicking generation. Kicking first
            // let that owner's release swap the GPU manager back
            // under refill generation already submitted.
            guard !backgroundRefillSwapInFlight else { return }
            backgroundRefillSwapInFlight = true
            let refillGeneration = backgroundRefillGeneration
            let token = sessionToken
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.backgroundRefillSwapInFlight = false }
                let acquired = await engine.acquireBackgroundCPUMode(
                    owner: Self.backgroundCPUModeOwner)
                self.holdsBackgroundCPUMode = engine.backgroundCPUModeIsHeld(
                    by: Self.backgroundCPUModeOwner)
                guard acquired, engine.isBackgroundCPUMode,
                      self.backgroundRefillGeneration == refillGeneration,
                      self.sessionToken == token,
                      UIApplication.shared.applicationState != .active else {
                    // Superseded (stop/foreground/new session) or
                    // swap failed: never pin CPU mode for a refill
                    // that will not run.
                    if self.holdsBackgroundCPUMode {
                        await engine.releaseBackgroundCPUMode(
                            owner: Self.backgroundCPUModeOwner)
                        self.holdsBackgroundCPUMode = engine.backgroundCPUModeIsHeld(
                            by: Self.backgroundCPUModeOwner)
                    }
                    return
                }
                self.isGenerationPausedForBackground = false
                if self.errorMessage == Self.backgroundPauseNotice {
                    self.errorMessage = nil
                }
                self.kickGeneration()
                if self.wantsPlayback && !self.isPlaying && !self.isFinished {
                    self.playCurrentIfReady()
                }
            }
            return
        }
        // Single-flight the manager swap: sentence advance and
        // scene transitions can both call here while a swap is in
        // flight, and each extra acquisition pinned CPU mode for
        // another foreground cycle.
        guard !backgroundRefillSwapInFlight else { return }
        backgroundRefillSwapInFlight = true
        let token = sessionToken
        let refillGeneration = backgroundRefillGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.backgroundRefillSwapInFlight = false }
            guard self.sessionToken == token,
                  self.backgroundRefillGeneration == refillGeneration,
                  UIApplication.shared.applicationState != .active
            else { return }
            let acquired = await engine.acquireBackgroundCPUMode(
                owner: Self.backgroundCPUModeOwner)
            self.holdsBackgroundCPUMode = engine.backgroundCPUModeIsHeld(
                by: Self.backgroundCPUModeOwner)
            guard acquired, engine.isBackgroundCPUMode else {
                // Swap could not drain, or another owner's swap is
                // still in flight: drop our hold so CPU mode is not
                // pinned by a refill that never started. A later
                // sentence advance retries.
                if self.holdsBackgroundCPUMode {
                    await engine.releaseBackgroundCPUMode(
                        owner: Self.backgroundCPUModeOwner)
                    self.holdsBackgroundCPUMode = engine.backgroundCPUModeIsHeld(
                        by: Self.backgroundCPUModeOwner)
                }
                return
            }
            guard self.sessionToken == token,
                  self.backgroundRefillGeneration == refillGeneration,
                  UIApplication.shared.applicationState != .active else {
                // Superseded while swapping (stop/foreground): the
                // superseding path owns the hold only if it saw it;
                // if it ran before the acquire landed, release here
                // so CPU mode is never pinned ownerless.
                if self.backgroundRefillGeneration != refillGeneration,
                   self.holdsBackgroundCPUMode {
                    await engine.releaseBackgroundCPUMode(
                        owner: Self.backgroundCPUModeOwner)
                    self.holdsBackgroundCPUMode = engine.backgroundCPUModeIsHeld(
                        by: Self.backgroundCPUModeOwner)
                    return
                }
                // Foregrounded / session replaced during the swap:
                // foreground resume owns releasing the hold; if the
                // app is active it has already run or will run on
                // the scene transition. Never kick GPU-manager
                // generation from here.
                if UIApplication.shared.applicationState == .active {
                    self.resumeGenerationIfNeeded()
                }
                return
            }
            self.isGenerationPausedForBackground = false
            if self.errorMessage == Self.backgroundPauseNotice {
                self.errorMessage = nil
            }
            self.kickGeneration()
            if self.wantsPlayback && !self.isPlaying && !self.isFinished {
                self.playCurrentIfReady()
            }
        }
    }

    /// Cancels in-flight lookahead synthesis and marks it to resume on foreground.
    func pauseGenerationForBackground() {
        guard !isOfflinePlayback else { return }
        // Set the flag even with no task running, so seek/settings/
        // retry/pause/voice-change kicks cannot restart lookahead
        // synthesis in the background (main + PR #105, same rule).
        isGenerationPausedForBackground = true
        // Stop a GPU manager still loading; CPU-only background
        // preparation (BGProcessingTask) is allowed to continue.
        if let engine, !engine.isBackgroundCPUMode {
            engine.cancelPrepare()
        }
        guard generationTask != nil else { return }
        generationID += 1
        generationTask?.cancel()
        generationTask = nil
        if let idx = generatingIndex, case .generating = states[idx] {
            updateSentenceState(.pending, for: idx)
        }
        generatingIndex = nil
        BackgroundGeneration.shared.endKeepalive(key: "live-reader")
        onGenerationIdle?()
    }

    private static let backgroundPauseNotice = BackgroundSynthesisPolicy.pausedMessage

    /// Foreground: swap CPU refill manager back to the fast
    /// GPU/ANE manager (saved audio keeps playing through the swap),
    /// then resume generation. Also plain resume when generation was
    /// simply paused with enough buffer banked.
    func resumeGenerationIfNeeded() {
        // Foreground supersedes any in-flight refill acquire: when
        // it lands it releases its hold instead of pinning CPU mode
        // into the foreground session.
        backgroundRefillGeneration += 1
        if let engine, holdsBackgroundCPUMode {
            pauseGenerationForBackground()
            let token = sessionToken
            Task { @MainActor [weak self] in
                await engine.releaseBackgroundCPUMode(
                    owner: Self.backgroundCPUModeOwner)
                guard let self else { return }
                self.holdsBackgroundCPUMode = engine.backgroundCPUModeIsHeld(
                    by: Self.backgroundCPUModeOwner)
                guard self.sessionToken == token,
                      UIApplication.shared.applicationState == .active
                else { return }
                self.isGenerationPausedForBackground = false
                if self.errorMessage == Self.backgroundPauseNotice {
                    self.errorMessage = nil
                }
                self.kickGeneration()
                if self.wantsPlayback && !self.isPlaying && !self.isFinished {
                    self.playCurrentIfReady()
                }
            }
            return
        }
        // CPU mode held only by the BG queue drain is not ours to
        // swap back; plain foreground resume below still applies.
        guard isGenerationPausedForBackground else { return }
        isGenerationPausedForBackground = false
        if errorMessage == Self.backgroundPauseNotice {
            errorMessage = nil
        }
        kickGeneration()
        if wantsPlayback && !isPlaying && !isFinished {
            playCurrentIfReady()
        }
    }

    /// I11: a generation result may only be applied while the
    /// session and generation that produced it are still current.
    /// `generationID` is bumped by every cancel/invalidate/background
    /// pause, so a result that ignored cancellation (detached
    /// decode/save) is discarded instead of resurrecting stale audio.
    func isCurrentGeneration(sessionToken token: Int, generationID id: Int) -> Bool {
        sessionToken == token && generationID == id
    }
    var currentSessionTokenForTesting: Int { sessionToken }
    var currentGenerationIDForTesting: Int { generationID }

    private func kickGeneration(reconcileExternalInputs: Bool = true) {
        // External pronunciation/language edits reconcile before
        // any new sentence is generated under mixed inputs.
        // Callers that captured/stamped the snapshot in this same
        // synchronous stack pass false to avoid a duplicate hash;
        // every other boundary still reconciles.
        if reconcileExternalInputs {
            _ = reconcileExternalGenerationInputsIfNeeded()
        }
        guard !isOfflinePlayback, !isGenerationPausedForBackground,
              wantsGeneration, generationTask == nil, settings != nil, engine != nil else { return }
        let token = sessionToken
        generationID += 1
        let id = generationID
        generationTask = Task { [weak self] in
            await self?.generationLoop(token: token, id: id)
        }
    }

    private func generationLoop(token: Int, id: Int) async {
        BackgroundGeneration.shared.beginKeepalive(title: title, key: "live-reader") { [weak self] in
            // Keepalive expiration must not pause CPU-only refill:
            // audio background mode keeps the app alive while saved
            // audio plays, and pausing refill here stranded it
            // (buffer drained with no resume trigger).
            guard let self, self.engine?.isBackgroundCPUMode != true else { return }
            self.pauseGenerationForBackground()
        }
        defer {
            if generationID == id {
                generationTask = nil
                generatingIndex = nil
                BackgroundGeneration.shared.endKeepalive(key: "live-reader")
                onGenerationIdle?()
            }
        }
        while !Task.isCancelled, isCurrentGeneration(sessionToken: token, generationID: id) {
            guard let target = nextGenerationTarget() else { return }
            await generateSentence(target, token: token, generationID: id)
        }
    }

    private func generateSentence(_ index: Int, token: Int, generationID id: Int) async {
        // I11: a result is applied only if this generation is still
        // the current one. Session token alone was not enough:
        // pause/resume and settings changes restart generation in
        // the same session, and the superseded task's completion /
        // error / cancellation handlers could clobber the new
        guard let settings, let engine, sentences.indices.contains(index) else { return }
        generatingIndex = index
        updateSentenceState(.generating, for: index)
        let snapshotAtStart = generationInputSnapshot
        let versionAtStart = settingsVersion
        let tokenAtStart = sentenceGenerationTokens[index, default: 0]
        let sentence = sentences[index]
        let voice = (settings.dialogue && index % 2 == 1) ? settings.secondVoice : settings.voice
        if voice.isCloned {
            clonedVoiceNameUsed = voice.name
        }
        let (spokenText, pauseSeconds) = Self.stripMarkup(sentence.text)
        do {
            let sentenceSamples: [Float]
            if let silenceDuration = Self.silenceDurationIfUnspeakable(
                sentenceText: sentence.text,
                pronunciationTransform: engine.pronunciationTransform
            ) {
                sentenceSamples = [Float](repeating: 0, count: max(1, Int(silenceDuration * sampleRate)))
            } else {
                let wav: Data
                if spokenText.count > 400 {
                    let result = try await engine.synthesizeLong(
                        text: spokenText,
                        voice: voice,
                        progress: { _, _ in },
                        expressivenessOverride: settings.expressiveness
                    )
                    wav = try Data(contentsOf: result.url)
                    if !result.fromCache { try? FileManager.default.removeItem(at: result.url) }
                } else {
                    wav = try await engine.synthesize(
                        text: spokenText,
                        voice: voice,
                        expressivenessOverride: settings.expressiveness
                    )
                }
                try Task.checkCancellation()
                guard isCurrentGeneration(sessionToken: token, generationID: id) else { return }
                // Settings changed while generating an unplayed sentence: discard
                // stale audio; the loop will regenerate it with new settings.
                if versionAtStart != settingsVersion,
                   index > currentIndex || (index == currentIndex && (!isPlaying || isInSentenceGap)) {
                    updateSentenceState(.pending, for: index)
                    return
                }
                // External pronunciation/language changed while this
                // unplayed sentence was generating: its audio mixes
                // snapshots, so discard and let reconciliation
                // regenerate it (and the lookahead) consistently.
                let liveSnapshot = currentGenerationInputSnapshot()
                if snapshotAtStart != liveSnapshot,
                   index > currentIndex || (index == currentIndex && (!isPlaying || isInSentenceGap)) {
                    updateSentenceState(.pending, for: index)
                    _ = reconcileExternalGenerationInputsIfNeeded(
                        liveSnapshot: liveSnapshot)
                    return
                }
                // Pronunciation edit invalidated this sentence mid-generation.
                if tokenAtStart != sentenceGenerationTokens[index, default: 0],
                   index > currentIndex || (index == currentIndex && (!isPlaying || isInSentenceGap)) {
                    updateSentenceState(.pending, for: index)
                    return
                }
                let targetRate = Int(sampleRate)
                let targetRateDouble = sampleRate
                let applyControls = !settings.controls.isDefault
                let speed = settings.controls.speed
                let pitch = settings.controls.pitchSemitones
                let processedOrNil: [Float]? = await Task.detached(priority: .userInitiated) {
                    guard let decoded = VoiceAudioProcessor.decodeWAV(wav) else { return nil }
                    var samples = decoded.samples
                    if decoded.sampleRate != targetRate, decoded.sampleRate > 0 {
                        samples = VoiceAudioProcessor.resample(
                            samples, factor: Double(decoded.sampleRate) / targetRateDouble
                        )
                    }
                    if applyControls {
                        samples = VoiceAudioProcessor.apply(
                            VoiceControls(speed: speed, pitchSemitones: pitch),
                            to: samples, sampleRate: 24_000
                        )
                    }
                    return samples
                }.value
                guard var processedSamples = processedOrNil else {
                    throw TTSEngine.EngineError.generationFailed("Could not decode generated audio.")
                }
                if pauseSeconds > 0 {
                    processedSamples += [Float](repeating: 0, count: Int(pauseSeconds * sampleRate))
                }
                // Minimal anti-click tail; configurable sentence/paragraph gaps are scheduled dynamically at playback time.
                processedSamples += [Float](repeating: 0, count: Int(0.05 * sampleRate))
                sentenceSamples = processedSamples
            }
            try Task.checkCancellation()
            guard isCurrentGeneration(sessionToken: token, generationID: id) else { return }
            if versionAtStart != settingsVersion,
               index > currentIndex || (index == currentIndex && (!isPlaying || isInSentenceGap)) {
                updateSentenceState(.pending, for: index)
                return
            }
            let liveSnapshot = currentGenerationInputSnapshot()
            if snapshotAtStart != liveSnapshot,
               index > currentIndex || (index == currentIndex && (!isPlaying || isInSentenceGap)) {
                updateSentenceState(.pending, for: index)
                _ = reconcileExternalGenerationInputsIfNeeded(
                    liveSnapshot: liveSnapshot)
                return
            }
            if tokenAtStart != sentenceGenerationTokens[index, default: 0],
               index > currentIndex || (index == currentIndex && (!isPlaying || isInSentenceGap)) {
                updateSentenceState(.pending, for: index)
                return
            }
            // Disk-backed cache: write this sentence off the main actor and drop its samples.
            guard let identity = persistenceIdentity else {
                throw TTSEngine.EngineError.generationFailed("Audio cache unavailable.")
            }
            let duration = Double(sentenceSamples.count) / sampleRate
            let voiceKey = GenerationStorage.voiceKey(for: voice)
            let sampleCount = sentenceSamples.count
            let rate = Int(sampleRate)
            let store = diskStore
            let expectedTextHash = cachedSessionTextHash
            let expectedSentenceCount = sentences.count
            let expectedFingerprint = (self.settings ?? settings).cacheFingerprint(engine: engine)
            let record = try await Task.detached(priority: .userInitiated) {
                let wav = VoiceAudioProcessor.encodeWAV(samples: sentenceSamples, sampleRate: rate)
                return try store.saveSentence(
                    identity: identity,
                    index: index,
                    wavData: wav,
                    sampleCount: sampleCount,
                    duration: duration,
                    voiceKey: voiceKey,
                    expectedTextHash: expectedTextHash,
                    expectedSentenceCount: expectedSentenceCount,
                    expectedFingerprint: expectedFingerprint
                )
            }.value
            try Task.checkCancellation()
            // Re-validate after the detached save (PR #105): an
            // invalidation that landed during decode/save must not
            // apply its stale result to live state (I11).
            guard persistenceIdentity == identity,
                  sentences.indices.contains(index),
                  sentences[index].text == sentence.text else { return }
            // Settings/pronunciation changed during the detached
            // save (main): the sentence just written is stale-voice
            // audio under the new manifest fingerprint. Remove it
            // and regenerate instead of marking it ready (the
            // pre-save recheck cannot close the save-duration
            // race). Checked before the generation guard so a
            // superseded generation still cleans up its durable
            // write; the current sentence counts as unplayed while
            // it is not audible (PR #105), matching the pre-save
            // rechecks above.
            if (versionAtStart != settingsVersion
                    || snapshotAtStart != currentGenerationInputSnapshot()
                    || tokenAtStart != sentenceGenerationTokens[index, default: 0]),
               index > currentIndex || (index == currentIndex && (!isPlaying || isInSentenceGap)) {
                diskStore.removeSentence(identity: identity, index: index)
                updateSentenceState(.pending, for: index)
                updateSentenceFile(nil, for: index)
                sampleCounts[index] = nil
                updateSentenceVersion(nil, for: index)
                return
            }
            guard isCurrentGeneration(sessionToken: token, generationID: id) else { return }
            let fileURL = diskStore.directory(for: identity).appendingPathComponent(record.filename)
            updateSentenceFile(fileURL, for: index)
            sampleCounts[index] = sampleCount
            updateSentenceVersion(versionAtStart, for: index)
            updateSentenceState(.ready(duration: duration), for: index)
            if priorityIndex == index { priorityIndex = nil }
            if index == currentIndex {
                if isInSentenceGap {
                    // Regenerated during the prosody gap: decode
                    // off-main during the remaining gap instead of
                    // synchronously when the gap task fires.
                    preloadSentenceIfReady(index)
                }
                playCurrentIfReady()
            } else if index == currentIndex + 1,
                      isPlaying, scheduledIndex == currentIndex {
                // Became ready during the current sentence: decode
                // it off-main now instead of at the boundary.
                preloadSentenceIfReady(index)
            }
            announceAllGeneratedIfNeeded()
        } catch is CancellationError {
            if isCurrentGeneration(sessionToken: token, generationID: id),
               case .generating = states[index] {
                updateSentenceState(.pending, for: index)
            }
        } catch {
            // A stale generation's failure must not fail the current
            // session's sentence or clear its play intent (I11).
            guard isCurrentGeneration(sessionToken: token, generationID: id) else { return }
            // A settings/pronunciation change during generation can
            // make the detached save throw fingerprint validation.
            // That is staleness, not failure: regenerate with the
            // new settings instead of marking the sentence failed.
            let liveSnapshot = versionAtStart == settingsVersion
                ? currentGenerationInputSnapshot() : nil
            if versionAtStart != settingsVersion
                || (liveSnapshot != nil && snapshotAtStart != liveSnapshot)
                || tokenAtStart != sentenceGenerationTokens[index, default: 0] {
                if case .generating = states[index] {
                    updateSentenceState(.pending, for: index)
                }
                _ = reconcileExternalGenerationInputsIfNeeded(
                    liveSnapshot: liveSnapshot)
                return
            }
            if BackgroundSynthesisPolicy.isBackgroundGPUError(error) {
                // App switched mid-inference: pause, never fail. The
                // sentence stays pending, playback of saved audio
                // continues, no raw CoreML card, and foreground
                // resume regenerates exactly this sentence.
                if case .generating = states[index] {
                    updateSentenceState(.pending, for: index)
                }
                if priorityIndex == index { priorityIndex = nil }
                pauseGenerationForBackground()
                if index == currentIndex, wantsPlayback, (!isPlaying || isInSentenceGap) {
                    // Intent kept: buffering (not paused) until
                    // refill/foreground regenerates this sentence.
                    // Main's `isBuffering = false` is rejected.
                    isBuffering = true
                    errorMessage = Self.backgroundPauseNotice
                }
                updateNowPlaying()
                return
            }
            updateSentenceState(.failed, for: index)
            // A failed sentence must never stay the priority target:
            // nextGenerationTarget would retry it forever.
            if priorityIndex == index { priorityIndex = nil }
            errorMessage = TTSEngine.friendlyMessage(for: error)
            if index == currentIndex {
                flushListeningClock(keepRunning: false)
                if let ends = sleepTimerEndsAt, sleepRemainingWhenPaused == nil {
                    sleepRemainingWhenPaused = max(0, ends.timeIntervalSinceNow)
                }
                pausedAt = Date()
                isBuffering = false
                isPlaying = false
                wantsPlayback = false
                updateNowPlaying()
                persistResumeState()
                onPlaybackIntentEnded?()
            }
        }
    }

    private static let markupRegex = try? NSRegularExpression(
        pattern: #"\[pause(?:\s+(\d+(?:\.\d+)?)\s*(ms|s)?)?\]"#,
        options: [.caseInsensitive]
    )

    private static func stripMarkup(_ text: String) -> (String, Double) {
        var pause = 0.0
        var result = text
        if let regex = Self.markupRegex {
            let range = NSRange(result.startIndex..., in: result)
            for match in regex.matches(in: result, range: range) {
                let value = Range(match.range(at: 1), in: result)
                    .flatMap { Double(result[$0]) } ?? 1
                let unit = Range(match.range(at: 2), in: result)
                    .map { result[$0].lowercased() } ?? "s"
                // Per-sentence total cap: unlimited tags summed into a
                // silence allocation was a jetsam vector.
                pause = min(30, pause + min(10, max(0, unit == "ms" ? value / 1000 : value)))
            }
            result = regex.stringByReplacingMatches(
                in: result, range: range, withTemplate: " "
            )
        }
        result = result.replacingOccurrences(of: "**", with: "")
        return (result.trimmingCharacters(in: .whitespacesAndNewlines), pause)
    }

    /// Generated audio for the current sentence, if ready (share export).
    func currentSentenceAudioURL() -> URL? {
        // Only ready audio is shareable: a pending/generating
        // current sentence (e.g. discarded for a voice or
        // pronunciation change) must not offer its stale file, and
        // a ready sentence whose cache file was evicted/deleted
        // must not offer a ShareLink to a missing file.
        guard SentenceShareSelection.isShareable(
            index: currentIndex,
            sentenceCount: sentences.count,
            isReady: sentences.indices.contains(currentIndex)
                && isReady(currentIndex),
            fileExists: sentences.indices.contains(currentIndex)
                && hasCachedAudio(currentIndex))
        else { return nil }
        return sentenceFiles[currentIndex]
    }

    /// Streams per-sentence cache files into one WAV on disk on a background task
    /// once every sentence is generated (for Save/Share). The caller owns the returned file.
    func assembledWAVFileURLAsync() async -> URL? {
        // Never assemble a mixed-voice render as one voice (F2):
        // every sentence must be ready under current settings.
        guard allGeneratedWithCurrentSettings else { return nil }
        var entries: [(file: URL, sampleCount: Int)] = []
        entries.reserveCapacity(sentences.count)
        var totalSamples = 0
        for i in sentences.indices {
            guard let file = sentenceFiles[i],
                  let count = sampleCounts[i], count > 0,
                  hasCachedAudio(i) else { return nil }
            entries.append((file: file, sampleCount: count))
            let (sum, overflow) = totalSamples.addingReportingOverflow(count)
            guard !overflow else { return nil }
            totalSamples = sum
        }
        let rate = Int(sampleRate)
        let disclosureVoiceName = clonedVoiceNameUsed
            ?? settings.flatMap { $0.voice.isCloned ? $0.voice.name : nil }
            ?? settings.flatMap { $0.secondVoice.isCloned ? $0.secondVoice.name : nil }
        return await Task.detached(priority: .userInitiated) {
            let destination = FileManager.default.temporaryDirectory
                .appendingPathComponent("LiveReaderSave-\(UUID().uuidString).wav")
            guard FileManager.default.createFile(atPath: destination.path, contents: nil),
                  let writer = try? FileHandle(forWritingTo: destination) else {
                return nil
            }
            do {
                guard let header = Self.wavHeader(sampleCount: totalSamples, sampleRate: rate) else {
                    try? writer.close()
                    try? FileManager.default.removeItem(at: destination)
                    return nil
                }
                try writer.write(contentsOf: header)
                for entry in entries {
                    let reader = try FileHandle(forReadingFrom: entry.file)
                    defer { try? reader.close() }
                    try reader.seek(toOffset: UInt64(Self.dataChunkOffset(of: entry.file) ?? 44))
                    var remaining = entry.sampleCount * 2
                    while remaining > 0 {
                        guard let chunk = try reader.read(
                            upToCount: min(256 * 1024, remaining)), !chunk.isEmpty else {
                            throw CocoaError(.fileReadCorruptFile)
                        }
                        try writer.write(contentsOf: chunk)
                        remaining -= chunk.count
                    }
                }
                try writer.close()
                // Disclose if *any* sentence used a cloned voice, not
                // only when the final/current voice is cloned.
                if let disclosureVoiceName {
                    CloneSafety.addingDisclosure(
                        toFileAt: destination, voiceName: disclosureVoiceName)
                }
                return destination
            } catch {
                try? writer.close()
                try? FileManager.default.removeItem(at: destination)
                return nil
            }
        }.value
    }

    /// Byte offset of the WAV `data` chunk payload (disclosed WAVs carry
    /// a LIST/INFO chunk before it, so 44 is not always correct).
    private nonisolated static func dataChunkOffset(of url: URL) -> Int? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 65_536), header.count >= 12 else {
            return nil
        }
        var offset = 12
        while offset + 8 <= header.count {
            let id = String(decoding: header[offset..<offset + 4], as: UTF8.self)
            let size = Int(header[offset + 4])
                | (Int(header[offset + 5]) << 8)
                | (Int(header[offset + 6]) << 16)
                | (Int(header[offset + 7]) << 24)
            if id == "data" {
                return offset + 8
            }
            let next = offset + 8 + size + (size % 2)
            guard next > offset else { return nil }
            offset = next
        }
        return nil
    }

    private nonisolated static func wavHeader(sampleCount: Int, sampleRate: Int) -> Data? {
        let (dataBytes, overflow) = sampleCount.multipliedReportingOverflow(by: 2)
        guard !overflow,
              sampleRate > 0,
              let riffSize = UInt32(exactly: 36 + dataBytes),
              let dataSize = UInt32(exactly: dataBytes),
              let rate32 = UInt32(exactly: sampleRate),
              let byteRate = UInt32(exactly: sampleRate * 2) else {
            return nil
        }
        var data = Data(capacity: 44)
        func append32(_ value: UInt32) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        func append16(_ value: UInt16) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        data.append(Data("RIFF".utf8))
        append32(riffSize)
        data.append(Data("WAVEfmt ".utf8))
        append32(16)
        append16(1) // PCM
        append16(1) // mono
        append32(rate32)
        append32(byteRate)
        append16(2)
        append16(16)
        data.append(Data("data".utf8))
        append32(dataSize)
        return data
    }

    // MARK: - Playback engine

    private func ensureAudioEngine() {
        guard audioEngine == nil else { return }
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
            channels: 1, interleaved: false
        ) else { return }
        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        let timePitch = AVAudioUnitTimePitch()
        timePitch.rate = effectivePlaybackRate
        engine.attach(node)
        engine.attach(timePitch)
        engine.connect(node, to: timePitch, format: format)
        engine.connect(timePitch, to: engine.mainMixerNode, format: format)
        self.format = format
        self.audioEngine = engine
        self.playerNode = node
        self.timePitchNode = timePitch
    }

    /// Interruption began: remember whether playback (audible,
    /// buffering, or in the sentence gap) should resume, then
    /// pause without clearing that memory. An explicit pause
    /// during the interruption clears it (see `pause()`), so the
    /// ended handler below will not resurrect playback.
    func handleAudioInterruptionBegan() {
        guard hasTransportSession else { return }
        let wasPlaying = isPlaying || (wantsPlayback && isBuffering)
        AudioOwnership.shared.beginInterruption(for: .liveReader, wasPlaying: wasPlaying)
        if !wasPlayingBeforeInterruption {
            wasPlayingBeforeInterruption = wasPlaying
        }
        if isPlaying || wantsPlayback {
            pause(clearingInterruptionResume: false)
        }
    }

    func handleAudioInterruptionEnded(shouldResume: Bool) {
        let allowed = AudioOwnership.shared.consumeResumePermission(
            for: .liveReader,
            shouldResume: shouldResume
        )
        if allowed && wasPlayingBeforeInterruption && hasTransportSession {
            resume()
        }
        wasPlayingBeforeInterruption = false
    }

    var wasPlayingBeforeInterruptionForTesting: Bool {
        wasPlayingBeforeInterruption
    }

    private func observeAudioSession() {
        let center = NotificationCenter.default
        let interruption = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let info = notification.userInfo
            let rawType = info?[AVAudioSessionInterruptionTypeKey] as? UInt
            let rawOptions = info?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor in
                guard let self, let rawType,
                      let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
                switch type {
                case .began:
                    self.handleAudioInterruptionBegan()
                case .ended:
                    let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
                    self.handleAudioInterruptionEnded(
                        shouldResume: options.contains(.shouldResume))
                @unknown default:
                    break
                }
            }
        }
        let routeChange = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor in
                guard let self, let rawReason,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason) else { return }
                if reason == .oldDeviceUnavailable && self.hasTransportSession && (self.isPlaying || self.wantsPlayback) {
                    self.pause()
                }
            }
        }
        let engineConfigChange = center.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let senderID = notification.object.map { ObjectIdentifier($0 as AnyObject) }
            Task { @MainActor in
                guard let self, let senderID, let engine = self.audioEngine,
                      senderID == ObjectIdentifier(engine) else { return }
                self.updatePositionFromNode()
                let wasPlaying = self.isPlaying || self.wantsPlayback
                let savedPosition = self.positionInSentence
                self.flushListeningClock(keepRunning: false)
                self.playerNode?.stop()
                self.audioEngine?.stop()
                self.playerNode = nil
                self.audioEngine = nil
                self.timePitchNode = nil
                self.format = nil
                self.scheduledIndex = nil
                self.isPlaying = false
                self.isBuffering = false
                self.positionInSentence = savedPosition
                self.positionAnchorSeconds = savedPosition
                self.positionAnchorDate = nil
                self.positionTimer?.invalidate()
                self.positionTimer = nil
                if wasPlaying && !self.sentences.isEmpty {
                    self.wantsPlayback = true
                    self.playCurrentIfReady(startingAt: savedPosition)
                } else {
                    self.wantsPlayback = false
                    self.updateNowPlaying()
                }
            }
        }
        // Force-close/background safety: snapshot the exact
        // sentence/offset/settings as soon as the app leaves the
        // foreground, not only on a clean exit.
        let background = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.persistResumeStateForBackground() }
        }
        let resignActive = center.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.persistResumeStateForBackground() }
        }
        sessionObservers = [interruption, routeChange, engineConfigChange,
                            background, resignActive]
    }

    @discardableResult
    private func activateSession() -> Bool {
        ensureAudioEngine()
        updateSleepFade()
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
            AudioOwnership.shared.claim(.liveReader)
            if audioEngine?.isRunning != true {
                try audioEngine?.start()
            }
            guard audioEngine?.isRunning == true else {
                throw TTSEngine.EngineError.generationFailed("Audio engine is not running.")
            }
            return true
        } catch {
            wantsPlayback = false
            isPlaying = false
            isBuffering = false
            positionTimer?.invalidate()
            positionTimer = nil
            errorMessage = "Audio playback could not start: \(error.localizedDescription)"
            return false
        }
    }

    /// Token for the sentence's currently recorded ready audio, or
    /// nil when it is not ready with a cache file.
    private func preloadToken(for index: Int) -> PreloadedSentenceToken? {
        guard sentences.indices.contains(index),
              case .ready(let duration) = states[index],
              let file = sentenceFiles[index] else { return nil }
        return PreloadedSentenceToken(
            sessionToken: sessionToken,
            index: index,
            fileURL: file,
            settingsVersion: settingsVersion,
            sentenceVersion: sentenceVersions[index],
            sentenceGenerationToken: sentenceGenerationTokens[index, default: 0],
            readyDuration: duration)
    }

    /// Drop the preloaded decode (and cancel an in-flight one).
    /// With `ifIndex`, only when it belongs to that sentence, so
    /// invalidating an unrelated sentence keeps a still-valid
    /// preload (e.g. pronunciation edit elsewhere).
    private func invalidatePreload(ifIndex index: Int? = nil) {
        if let index,
           preloadedSentence?.token.index != index,
           preloadTaskToken?.index != index {
            return
        }
        preloadedSentence = nil
        preloadTask?.cancel()
        preloadTask = nil
        preloadTaskToken = nil
    }

    /// Decode `index` off-main into the preload slot if it is
    /// ready. No-op when the same token is already decoded or in
    /// flight. Completion re-derives the token from live state and
    /// discards the result on any mismatch, so a decode that raced
    /// a seek/voice/settings/pronunciation change is never stored.
    private func preloadSentenceIfReady(_ index: Int) {
        guard !isOfflinePlayback,
              let token = preloadToken(for: index) else { return }
        if preloadedSentence?.token == token
            || preloadTaskToken == token { return }
        invalidatePreload()
        preloadTaskToken = token
        let file = token.fileURL
        preloadTask = Task { [weak self] in
            let samples: [Float]? = await Task.detached(
                priority: .userInitiated
            ) {
                guard let data = try? Data(contentsOf: file),
                      let decoded = VoiceAudioProcessor.decodeWAV(data),
                      !decoded.samples.isEmpty else { return nil }
                // Pre-clamp exactly as the boundary copy loop did,
                // so scheduling is a plain memcpy of identical
                // channel values.
                return decoded.samples.map {
                    $0.isFinite ? max(-1, min(1, $0)) : 0
                }
            }.value
            guard let self, !Task.isCancelled,
                  self.preloadTaskToken == token else { return }
            self.preloadTask = nil
            self.preloadTaskToken = nil
            guard let samples,
                  self.preloadToken(for: index) == token else { return }
            self.preloadedSentence = (token: token, samples: samples)
        }
    }

    /// Preloaded samples for `index` iff the token still matches
    /// live state exactly. Peeks without consuming: the caller
    /// consumes via `consumePreload` only once scheduling is
    /// certain, so an owner/gap early-return keeps the preload
    /// for the retry instead of forcing a synchronous re-decode.
    private func preloadedSamples(for index: Int) -> [Float]? {
        guard let preloaded = preloadedSentence,
              preloaded.token == preloadToken(for: index)
        else {
            if preloadedSentence?.token.index == index {
                invalidatePreload(ifIndex: index)
            }
            return nil
        }
        return preloaded.samples
    }

    private func consumePreload(for index: Int) {
        if preloadedSentence?.token.index == index {
            preloadedSentence = nil
        }
    }

    /// Test seam: current preload token for a sentence.
    func preloadTokenForTesting(index: Int) -> PreloadedSentenceToken? {
        preloadToken(for: index)
    }

    private func playCurrentIfReady(
        startingAt: TimeInterval? = nil,
        reconcileExternalInputs: Bool = true
    ) {
        guard wantsPlayback, !sentences.isEmpty else { return }
        // Never start a sentence generated under a stale external
        // snapshot when the change can still apply to it: reconcile
        // invalidates unplayed lookahead (and a mid-generated
        // current); a ready current sentence is the documented
        // finish-under-old-inputs case and plays as-is.
        // `reconcileExternalInputs: false` is only for callers that
        // reconciled/stamped the snapshot in this same synchronous
        // stack (start/seek/applySettings), where re-checking would
        // re-hash the pronunciation files for an identical result.
        if reconcileExternalInputs, pendingChapterAdvance == nil {
            _ = reconcileExternalGenerationInputsIfNeeded()
        }
        // Failed current sentence (main circuit breaker + PR #105
        // terminal intent): one auto-retry, then skip it, and only
        // at the end clear play intent — never sit in buffering
        // forever on a sentence that will not generate.
        if states[currentIndex] == .failed {
            if autoRetriedSentences.insert(currentIndex).inserted {
                retryFailedSentence(at: currentIndex)
            } else if currentIndex + 1 < sentences.count {
                // Advancing into a failed sentence must not stall
                // forever: one auto-retry, then skip it.
                seek(toSentence: currentIndex + 1, autoplay: wantsPlayback)
            } else {
                // Terminal (PR #105): clear intent, publish, and
                // persist the finished position for exact resume.
                isBuffering = false
                isPlaying = false
                isFinished = true
                wantsPlayback = false
                updateNowPlaying()
                persistResumeState()
            }
            return
        }
        // Already scheduled, or regenerated during the sentence
        // gap: nothing to start yet, and decoding now would be
        // discarded by the guards below. The gap task / completion
        // callback re-enters here when the sentence may start, and
        // missing/corrupt handling then runs exactly as before.
        guard scheduledIndex != currentIndex, !isInSentenceGap else { return }
        // Load only the current sentence from the disk cache.
        // Prefer the off-main preload when its token still matches
        // live state exactly; otherwise the original synchronous
        // read+decode, unchanged (including missing/corrupt-file
        // handling below).
        let sentenceSamples: [Float]?
        let samplesArePreClamped: Bool
        if let preloaded = preloadedSamples(for: currentIndex) {
            sentenceSamples = preloaded
            samplesArePreClamped = true
        } else if isReady(currentIndex), let file = sentenceFiles[currentIndex],
           let data = try? Data(contentsOf: file) {
            sentenceSamples = VoiceAudioProcessor.decodeWAV(data)?.samples
            samplesArePreClamped = false
        } else {
            sentenceSamples = nil
            samplesArePreClamped = false
        }
        guard let sentenceSamples, !sentenceSamples.isEmpty else {
            if isReady(currentIndex) {
                // Cache file missing/corrupt: regenerate rather than stall.
                updateSentenceState(.pending, for: currentIndex)
                updateSentenceFile(nil, for: currentIndex)
                sampleCounts[currentIndex] = nil
            }
            if !wantsGeneration {
                // Generation was explicitly stopped: reaching an
                // ungenerated sentence pauses honestly instead of
                // buffering forever with nothing generating.
                wantsPlayback = false
                isBuffering = false
                isPlaying = false
                errorMessage = "Generation stopped. Tap play to continue generating."
                updateNowPlaying()
                return
            }
            if isGenerationPausedForBackground {
                // Buffering, not paused: intent kept, saved audio /
                // foreground refill resumes without a user tap.
                if AudioOwnership.shared.activeOwner == .none
                    || AudioOwnership.shared.activeOwner == .liveReader {
                    AudioOwnership.shared.claim(.liveReader)
                }
                isBuffering = true
                isPlaying = false
                errorMessage = Self.backgroundPauseNotice
                updateNowPlaying()
                return
            }
            // Lag: keep play intent, enter buffering, auto-resume on
            // generation completion (generateSentence -> playCurrentIfReady).
            // Claim audio ownership while buffering (only when free
            // or already ours — never steal a playing clip/preview)
            // so Now Playing and interruption-resume belong to the
            // reader before the first sentence is audible.
            if AudioOwnership.shared.activeOwner == .none
                || AudioOwnership.shared.activeOwner == .liveReader {
                AudioOwnership.shared.claim(.liveReader)
            }
            isBuffering = true
            isPlaying = false
            priorityIndex = currentIndex
            kickGeneration()
            updateNowPlaying()
            return
        }
        // Another owner (live stream / clip) is audible while this
        // reader holds restored buffering intent (preview restore,
        // F14): stay buffering instead of double-playing over it.
        // The host resumes the reader when that owner ends.
        let owner = AudioOwnership.shared.activeOwner
        if owner != .none, owner != .liveReader {
            isBuffering = wantsPlayback
            isPlaying = false
            return
        }
        ensureAudioEngine()
        guard let format, let playerNode else { return }
        guard activateSession() else {
            isBuffering = false
            isPlaying = false
            return
        }
        let requested = startingAt ?? pendingStartOffset
        let requestedStart = requested.isFinite ? max(0, requested) : 0
        let rawStartFrame = Int(requestedStart * sampleRate)
        let startFrame = min(max(0, rawStartFrame), max(0, sentenceSamples.count - 1))
        let clampedStart = Double(startFrame) / sampleRate
        let remainingCount = sentenceSamples.count - startFrame
        let frameCount = AVAudioFrameCount(remainingCount)
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let channel = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = frameCount
        if samplesArePreClamped {
            // Identical channel values to the clamp loop below
            // (clamping happened off-main at decode time).
            sentenceSamples.withUnsafeBufferPointer { source in
                if let base = source.baseAddress {
                    channel.update(
                        from: base.advanced(by: startFrame),
                        count: remainingCount)
                }
            }
        } else {
            for i in 0..<remainingCount {
                let s = sentenceSamples[startFrame + i]
                channel[i] = s.isFinite ? max(-1, min(1, s)) : 0
            }
        }
        consumePreload(for: currentIndex)
        let token = sessionToken
        let index = currentIndex
        pendingStartOffset = 0
        baseOffsetSeconds = clampedStart
        positionInSentence = clampedStart
        scheduledIndex = index
        heardSentenceIndices.insert(index)
        isBuffering = false
        playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.sessionToken == token,
                      self.scheduledIndex == index else { return }
                self.scheduledIndex = nil
                self.advanceAfterSentence(index)
            }
        }
        playerNode.play()
        isPlaying = true
        listeningAnchorDate = Date()
        positionAnchorSeconds = clampedStart
        positionAnchorDate = Date()
        startPositionTimer()
        updateNowPlaying()
        // Keep generating ahead while this sentence plays.
        kickGeneration()
        // Decode the next sentence off-main during this one so the
        // boundary does no file IO or scalar decode on main.
        preloadSentenceIfReady(index + 1)
    }

    func advanceAfterSentence(_ index: Int) {
        settingsApplyFromCurrentSentence = false
        flushListeningClock(keepRunning: false)
        guard index == currentIndex else { return }
        if let stopAt = sleepStopAtSentence, index + 1 >= stopAt {
            // End-of-chapter sleep timer: pause on the boundary instead
            // of starting the next chapter.
            sleepStopAtSentence = nil
            if index + 1 < sentences.count {
                currentIndex = index + 1
                positionInSentence = 0
                pendingStartOffset = 0
            } else {
                // Park a paused pending advance so resume continues
                // into the next chapter instead of replaying this
                // chapter's last sentence.
                if beginPendingChapterAdvance() {
                    pendingChapterAdvance?.autoplay = false
                } else {
                    isFinished = true
                }
                positionInSentence = duration(of: index)
            }
            wantsPlayback = false
            isPlaying = false
            isBuffering = false
            positionTimer?.invalidate()
            positionTimer = nil
            updateNowPlaying()
            persistResumeState()
            return
        }
        if index + 1 < sentences.count {
            let isParagraphBreak = sentences[index + 1].paragraphIndex != sentences[index].paragraphIndex
            let prosody = ReaderProsodySettings.preferred
            let targetGap = isParagraphBreak ? prosody.paragraphGapSeconds : prosody.sentenceGapSeconds
            let extraDelay = max(0, targetGap - 0.05)
            currentIndex = index + 1
            positionInSentence = 0
            pendingStartOffset = 0
            if wantsPlayback && extraDelay >= 0.01 {
                scheduleNextSentencePlay(after: extraDelay)
            } else {
                playCurrentIfReady()
            }
        } else if let ctx = chapterContext,
                  (ctx.chapterIndices.isEmpty
                    ? ctx.chapterIndex + 1 < ctx.chapterCount
                    : Self.nextChapterIdentity(after: ctx.chapterIndex, in: ctx.chapterIndices) != nil),
                  let onChapterFinished {
            // Preserve play intent across the chapter gap / OCR
            // load as a pending advance (buffering). Clearing
            // wantsPlayback here made explicit pause a no-op and
            // toggle/remote-play replay the last sentence, and
            // minimising during the wait stranded the reader.
            _ = beginPendingChapterAdvance()
            positionInSentence = duration(of: index)
            positionTimer?.invalidate()
            positionTimer = nil
            updateNowPlaying()
            persistResumeState()
            onChapterFinished()
            return
        } else {
            isPlaying = false
            isBuffering = false
            wantsPlayback = false
            isFinished = true
            positionInSentence = duration(of: index)
            positionTimer?.invalidate()
            positionTimer = nil
        }
        updateNowPlaying()
        // Offset/finished have settled (the currentIndex didSet
        // fired before positionInSentence was reset): persist the
        // exact position (PR #105), then main's background refill
        // check for the sentence just advanced into.
        persistResumeState()
        if UIApplication.shared.applicationState != .active {
            maybeStartBackgroundCPURefill()
        }
    }

    private func scheduleNextSentencePlay(after seconds: Double) {
        gapTask?.cancel()
        gapTask = nil
        guard seconds >= 0.01 else {
            isInSentenceGap = false
            playCurrentIfReady()
            return
        }
        isInSentenceGap = true
        let token = sessionToken
        kickGeneration()
        // Use the prosody gap to decode the incoming sentence
        // off-main; token-checked again when it plays.
        preloadSentenceIfReady(currentIndex)
        gapTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard let self, !Task.isCancelled, self.sessionToken == token, self.wantsPlayback else { return }
            self.gapTask = nil
            self.isInSentenceGap = false
            self.playCurrentIfReady()
        }
    }

    private func announceAllGeneratedIfNeeded() {
        guard allGeneratedWithCurrentSettings, !didAnnounceAllGenerated else { return }
        didAnnounceAllGenerated = true
        onAllGenerated?()
    }

    /// Restores a persisted live-reader session without starting audio hardware.
    func restorePersistedSessionForTesting(
        text: String,
        identity: String,
        store: LiveReaderDiskStore
    ) {
        diskStore = store
        persistenceIdentity = identity
        sessionText = text
        let spans = SentenceTiming.spans(for: text)
        sentences = spans.map {
            Sentence(id: $0.id, text: $0.text, paragraphIndex: $0.paragraphIndex, blockKind: $0.blockKind,
                     estimatedDuration: max(0.6, Double($0.text.count) / 14.0))
        }
        replaceSentenceStates(Dictionary(uniqueKeysWithValues: sentences.map { ($0.id, SentenceState.pending) }))
        clearSentenceFiles()
        sampleCounts.removeAll()
        restorePersistedSentences(identity: identity, textHash: cachedSessionTextHash)
        cacheDirectory = store.directory(for: identity)
    }

    func persistedReadyCountForTesting() -> Int {
        generatedCount
    }

    /// Configures a lightweight sentence list for unit testing chapter-boundary
    /// advance and sleep-timer behavior without requiring AVAudioEngine hardware.
    func loadSentencesForTesting(_ rawSentences: [String], chapterContext: ChapterContext? = nil) {
        suppressResumePersist = true
        sentences = rawSentences.enumerated().map { idx, text in
            Sentence(id: idx, text: text, paragraphIndex: idx, estimatedDuration: 1.0)
        }
        self.chapterContext = chapterContext
        pendingChapterAdvance = nil
        currentIndex = 0
        positionInSentence = 0
        isFinished = false
        isPlaying = true
        isBuffering = false
        wantsPlayback = true
        suppressResumePersist = false
    }

    /// Test seam: mark a sentence mid-generation (buffering).
    func simulateGeneratingForTesting(index: Int) {
        generatingIndex = index
        updateSentenceState(.generating, for: index)
        wantsPlayback = true
        // Mid-generation implies generation was requested, as in a
        // real session (start/resume/seek set it before generating).
        wantsGeneration = true
        isGenerationRequested = true
        isPlaying = false
        isBuffering = true
        isFinished = false
    }

    /// Test seam: the silence between sentences, where the current
    /// sentence has not started but isPlaying is still true.
    func simulateSentenceGapForTesting() {
        isInSentenceGap = true
        wantsPlayback = true
        isPlaying = true
        isBuffering = false
        isFinished = false
    }

    /// Test seam: attach a cached sentence file (share export).
    func setSentenceFileForTesting(index: Int, url: URL) {
        updateSentenceFile(url, for: index)
    }

    /// Test seam: mark a sentence failed (terminal until retry).
    func simulateFailedForTesting(index: Int) {
        updateSentenceState(.failed, for: index)
    }

    /// Test seam: enter generation-lag buffering with play intent.
    func simulateBufferingForTesting() {
        wantsPlayback = true
        // Buffering toward playing implies generation was
        // requested, as in a real session.
        wantsGeneration = true
        isGenerationRequested = true
        isPlaying = false
        isBuffering = true
        isFinished = false
    }

    /// Test seam: saved audio whose text produced no sentences.
    /// The file player is the whole transport session.
    func configureEmptyOfflineSessionForTesting(
        url: URL, settings: LiveReaderSettings
    ) throws {
        suppressResumePersist = true
        defer { suppressResumePersist = false }
        let player = try AVAudioPlayer(contentsOf: url)
        player.enableRate = true
        player.prepareToPlay()
        offlinePlayer = player
        sessionText = ""
        self.settings = settings
        sentences = []
        replaceSentenceStates([:])
        isOfflinePlayback = true
        currentIndex = 0
        positionInSentence = 0
        pendingStartOffset = 0
        isPlaying = true
        isBuffering = false
        wantsPlayback = true
        isFinished = false
    }

    func configureOfflineSessionForTesting(text: String, settings: LiveReaderSettings, currentIndex: Int = 0, positionInSentence: Double = 0) {
        suppressResumePersist = true
        defer { suppressResumePersist = false }
        let spans = SentenceTiming.spans(for: text)
        sessionText = text
        self.settings = settings
        sentences = spans.map {
            Sentence(id: $0.id, text: $0.text, paragraphIndex: $0.paragraphIndex, blockKind: $0.blockKind,
                     estimatedDuration: 1.0)
        }
        replaceSentenceStates(Dictionary(uniqueKeysWithValues: sentences.map { ($0.id, SentenceState.ready(duration: 1.0)) }))
        isOfflinePlayback = true
        self.currentIndex = min(max(0, currentIndex), max(0, sentences.count - 1))
        self.positionInSentence = positionInSentence
        pendingStartOffset = 0
        isPlaying = false
        isBuffering = false
        wantsPlayback = false
        isFinished = false
    }

    /// Live (non-offline) session with ready sentences, for testing
    /// settings invalidation without TTS hardware.
    func configureLiveSessionForTesting(
        text: String,
        settings: LiveReaderSettings,
        currentIndex: Int = 0,
        readyIndices: [Int]? = nil,
        persistenceIdentity: String? = nil,
        resumeStore: ReaderResumeStore? = nil,
        chapterContext: ChapterContext? = nil,
        heardIndices: [Int]? = nil
    ) {
        suppressResumePersist = true
        defer { suppressResumePersist = false }
        if let resumeStore {
            self.resumeStore = resumeStore
            mirrorsToLastDocumentDefaults = false
        }
        self.persistenceIdentity = persistenceIdentity
        self.chapterContext = chapterContext
        let spans = SentenceTiming.spans(for: text)
        sessionText = text
        self.settings = settings
        sentences = spans.map {
            Sentence(id: $0.id, text: $0.text, paragraphIndex: $0.paragraphIndex, blockKind: $0.blockKind,
                     estimatedDuration: 1.0)
        }
        let ready = readyIndices ?? Array(sentences.indices)
        replaceSentenceStates(Dictionary(uniqueKeysWithValues: sentences.map {
            ($0.id, ready.contains($0.id)
                ? SentenceState.ready(duration: 1.0)
                : SentenceState.pending)
        }))
        isOfflinePlayback = false
        generationInputSnapshot = currentGenerationInputSnapshot()
        replaceSentenceVersions(Dictionary(uniqueKeysWithValues: ready.map { ($0, settingsVersion) }))
        // A session configured mid-book has heard up to the
        // playhead unless a test says otherwise (F4 seam).
        heardSentenceIndices = heardIndices.map(Set.init)
            ?? Set(sentences.indices.filter { $0 <= currentIndex })
        didAnnounceAllGenerated = false
        self.currentIndex = min(max(0, currentIndex), max(0, sentences.count - 1))
        positionInSentence = 0
        pendingStartOffset = 0
        isPlaying = false
        isBuffering = false
        wantsPlayback = false
        isFinished = false
    }

    private func startPositionTimer() {
        positionTimer?.invalidate()
        let timer = Timer(timeInterval: 0.08, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updatePositionFromNode()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        positionTimer = timer
    }

    /// Position inside the current sentence from the play/resume anchor,
    /// scaled by playback rate. Completion callbacks advance sentences,
    /// so this only drives word highlighting and must never clamp early.
    private func updatePositionFromNode() {
        guard isPlaying, scheduledIndex == currentIndex,
              let positionAnchorDate else { return }
        let elapsed = Date().timeIntervalSince(positionAnchorDate) * Double(effectivePlaybackRate)
        let position = min(duration(of: currentIndex),
                           max(0, positionAnchorSeconds + elapsed))
        // Publish only when the word-highlight character bucket moves.
        // Assigning positionInSentence invalidates every view reading
        // progress/highlight state; at 12.5 Hz most ticks land in the
        // same word and previously re-rendered the reader for nothing.
        publishPosition(position)
        flushListeningClock(keepRunning: true)
        // Crash/jetsam while playing must not lose the
        // intra-sentence offset (F23): persist at most every 5s.
        if lastPeriodicResumePersist.map({ Date().timeIntervalSince($0) >= 5 }) ?? true {
            lastPeriodicResumePersist = Date()
            persistResumeState()
        }
    }

    private func flushListeningClock(keepRunning: Bool) {
        guard let anchor = listeningAnchorDate else { return }
        let now = Date()
        let elapsed = now.timeIntervalSince(anchor)
        if keepRunning {
            guard elapsed >= 1.0 else { return }
            listeningAnchorDate = now
        } else {
            listeningAnchorDate = nil
        }
        if elapsed > 0 {
            onListeningSeconds?(elapsed)
        }
    }

    /// Assigns `positionInSentence` only when the highlighted
    /// character bucket changes (see updatePositionFromNode).
    private func publishPosition(_ position: Double) {
        guard position.isFinite else { return }
        let sentenceLength = sentences.indices.contains(currentIndex)
            ? max(1, sentences[currentIndex].text.count) : 1
        let sentenceDuration = duration(of: currentIndex)
        let bucket = sentenceDuration > 0
            ? Int((position / sentenceDuration) * Double(sentenceLength))
            : 0
        if bucket != lastPublishedPositionBucket || position >= sentenceDuration {
            lastPublishedPositionBucket = bucket
            positionInSentence = position
        }
    }

    /// Retries synthesis for a single sentence that previously entered `.failed`.
    func retryFailedSentence(at index: Int) {
        guard sentences.indices.contains(index), states[index] == .failed else { return }
        updateSentenceState(.pending, for: index)
        updateSentenceFile(nil, for: index)
        sampleCounts[index] = nil
        sentenceGenerationTokens[index, default: 0] += 1
        errorMessage = nil
        priorityIndex = index
        wantsGeneration = true
        isGenerationRequested = true
        kickGeneration()
        if currentIndex == index && wantsPlayback {
            playCurrentIfReady()
        }
    }

    /// Publishes lock-screen / Live Activity state. The offline
    /// position timer used to call this at ~8 Hz, and each call
    /// re-scanned the whole session text for chapter headings, wrote
    /// widget defaults, spawned a Live Activity update task, and
    /// replaced the MPNowPlayingInfo dictionary. Periodic callers now
    /// pass `throttled: true` (1 Hz; the system extrapolates elapsed
    /// time from the playback rate between updates), chapter markers
    /// are cached per session text, and state-change callers still
    /// publish immediately.
    private func updateNowPlaying(throttled: Bool = false) {
        guard hasTransportSession else { return }
        guard AudioOwnership.shared.activeOwner == .liveReader || AudioOwnership.shared.activeOwner == .none else {
            return
        }
        if throttled, let last = lastNowPlayingUpdate,
           Date().timeIntervalSince(last) < 1.0 {
            return
        }
        lastNowPlayingUpdate = Date()
        // Empty-text offline: durations come from the file player.
        let total = sentences.isEmpty ? (offlinePlayer?.duration ?? 0) : totalDuration
        let rawElapsed = sentences.isEmpty ? (offlinePlayer?.currentTime ?? 0) : elapsedDuration
        let elapsed = rawElapsed.isFinite
            ? min(max(0, rawElapsed), total.isFinite ? max(0, total) : rawElapsed)
            : 0
        let currentChapterTitle: String?
        if !sessionText.isEmpty, total.isFinite, total > 0 {
            if cachedNowPlayingChapterText != sessionText {
                cachedNowPlayingChapterText = sessionText
                cachedNowPlayingChapters = DocumentNavigation.chapters(in: sessionText)
            }
            let fraction = min(1.0, max(0.0, elapsed / total))
            currentChapterTitle = cachedNowPlayingChapters
                .last(where: { $0.fraction <= fraction })?.title
        } else {
            currentChapterTitle = nil
        }
        NowPlayingActivity.shared.update(
            title: title,
            isPlaying: wantsPlayback,
            elapsed: elapsed,
            duration: total,
            clipKey: "live-reader",
            subtitle: settings?.voice.name ?? "Pocket Reader",
            chapterTitle: currentChapterTitle
        )
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: nowPlayingAuthor ?? settings?.voice.name ?? "Pocket Reader",
            MPMediaItemPropertyPlaybackDuration: total,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            // Buffering: state .playing below, rate 0 so the system
            // does not extrapolate elapsed past the buffered point.
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(effectivePlaybackRate) : 0.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if let image = nowPlayingArtwork {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState =
            wantsPlayback ? .playing : .paused
    }

    // MARK: - Offline file playback

    private func applyOfflineDurations(total: Double) {
        let count = sentences.count
        guard count > 0 else { return }
        var starts: [Double] = []
        starts.reserveCapacity(count)
        if let timings = offlineParagraphTimings, !timings.isEmpty {
            // Prefix-sum batch form: identical fractions to the
            // per-sentence calls this replaced, without the
            // O(sentences^2) filter/reduce per sentence.
            for frac in Self.audioFractions(
                in: sentences, paragraphTimings: timings) {
                starts.append(frac * total)
            }
        } else {
            let chars = sentences.map { max(1, $0.text.count) }
            let sum = Double(chars.reduce(0, +))
            var cursor = 0.0
            for c in chars {
                starts.append(cursor)
                cursor += (Double(c) / sum) * total
            }
        }
        // Binary search assumes monotonic starts; enforce it.
        for i in starts.indices where i > 0 {
            starts[i] = max(starts[i], starts[i - 1])
        }
        offlineSentenceStarts = starts
        var newStates: [Int: SentenceState] = [:]
        for i in sentences.indices {
            let start = starts[i]
            let end = i + 1 < starts.count ? starts[i + 1] : total
            newStates[i] = .ready(duration: max(0.2, end - start))
        }
        replaceSentenceStates(newStates)
    }

    private func seekOffline(toTime time: Double, autoplay: Bool) {
        guard let player = offlinePlayer, time.isFinite else { return }
        let duration = max(player.duration, 0.1)
        // Land before the exact end (like live skipTarget) so a
        // +15 s skip to the end plays the tail and finishes
        // naturally instead of sitting finished-but-playing.
        let clamped = min(max(0, time), max(0, duration - 0.05))
        player.currentTime = clamped
        wantsPlayback = autoplay
        if autoplay, let remaining = sleepRemainingWhenPaused {
            sleepRemainingWhenPaused = nil
            setSleepTimer(remainingSeconds: remaining)
        }
        isBuffering = false
        isFinished = false
        applyOfflineTime(clamped)
        if autoplay {
            guard activateOfflineSession() else {
                player.pause()
                isPlaying = false
                offlineTimer?.invalidate()
                offlineTimer = nil
                updateNowPlaying()
                return
            }
            player.play()
            isPlaying = true
            listeningAnchorDate = Date()
            startOfflineTimer()
        } else {
            player.pause()
            isPlaying = false
        }
        updateNowPlaying()
        persistResumeState()
    }

    private func startOfflineTimer() {
        offlineTimer?.invalidate()
        let timer = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncOfflinePosition()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        offlineTimer = timer
    }

    private func syncOfflinePosition() {
        guard isOfflinePlayback, let player = offlinePlayer else { return }
        applyOfflineTime(player.currentTime)
        if let stopAt = sleepStopAtSentence, isPlaying, currentIndex >= stopAt {
            sleepStopAtSentence = nil
            pause()
            return
        }
        flushListeningClock(keepRunning: isPlaying)
        if let stopAt = sleepStopAtSentence, currentIndex >= stopAt, wantsPlayback {
            sleepStopAtSentence = nil
            pause()
            return
        }
        if !player.isPlaying, wantsPlayback, player.currentTime >= player.duration - 0.08 {
            isPlaying = false
            offlineTimer?.invalidate()
            offlineTimer = nil
            // Only a book chapter advances; a finished saved clip
            // must not fire the chapter-advance callback. A book
            // chapter parks a pending advance (intent preserved,
            // pause during gap/OCR honoured) instead of finishing.
            if chapterContext != nil, onChapterFinished != nil,
               beginPendingChapterAdvance() {
                persistResumeState()
                updateNowPlaying()
                onChapterFinished?()
            } else {
                isFinished = true
                wantsPlayback = false
                persistResumeState()
                updateNowPlaying()
            }
        }
        updateNowPlaying(throttled: true)
    }

    private func applyOfflineTime(_ time: Double) {
        guard !sentences.isEmpty else { return }
        // Binary search: last sentence start at or before `time`
        // (was a linear scan from sentence 0 on every 0.12 s tick).
        var low = 0
        var high = offlineSentenceStarts.count - 1
        var index = 0
        while low <= high {
            let mid = (low + high) / 2
            if offlineSentenceStarts[mid] <= time {
                index = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        if currentIndex != index { currentIndex = index }
        let start = offlineSentenceStarts.indices.contains(index) ? offlineSentenceStarts[index] : 0
        publishPosition(max(0, time - start))
    }

    @discardableResult
    private func activateOfflineSession() -> Bool {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
            // Offline playback owns the session/Now Playing too.
            AudioOwnership.shared.claim(.liveReader)
            return true
        } catch {
            wantsPlayback = false
            isPlaying = false
            isBuffering = false
            errorMessage = "Audio playback could not start: \(error.localizedDescription)"
            return false
        }
    }

    nonisolated static func waveformAmplitudes(from url: URL, barCount: Int) -> [Float] {
        guard barCount > 0, let file = try? AVAudioFile(forReading: url) else {
            return Array(repeating: 0.25, count: max(1, barCount))
        }
        let format = file.processingFormat
        let totalFrames = Int(file.length)
        guard totalFrames > 0 else { return Array(repeating: 0.2, count: barCount) }
        let framesPerBar = max(1, totalFrames / barCount)
        var peaks = Array(repeating: Float(0.12), count: barCount)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(min(framesPerBar, 4096))) else {
            return peaks
        }
        for bar in 0..<barCount {
            let start = AVAudioFramePosition(bar * framesPerBar)
            file.framePosition = min(start, file.length)
            let remaining = Int(file.length - file.framePosition)
            let toRead = min(framesPerBar, remaining, Int(buffer.frameCapacity))
            guard toRead > 0 else { continue }
            do {
                try file.read(into: buffer, frameCount: AVAudioFrameCount(toRead))
            } catch {
                continue
            }
            var peak: Float = 0
            if let channels = buffer.floatChannelData {
                let frames = Int(buffer.frameLength)
                for i in 0..<frames {
                    peak = max(peak, abs(channels[0][i]))
                }
            }
            peaks[bar] = min(1, max(0.08, peak))
        }
        return peaks
    }
}
