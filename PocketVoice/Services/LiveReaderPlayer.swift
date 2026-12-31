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
        func voiceKey(_ voice: VoiceProfile) -> String {
            voice.presetID
                ?? "\(voice.id.uuidString)|\(voice.referenceFilename ?? "")|\(voice.voiceDataFilename ?? "")|\(voice.designedRecipe?.cacheKey ?? "")"
        }
        let parts = [
            voiceKey(voice),
            voiceKey(secondVoice),
            dialogue ? "dialogue" : "single",
            "speed=\(controls.speed)",
            "pitch=\(controls.pitchSemitones)",
            "exp=\(expressiveness.rawValue)",
            "lang=\(engine?.language.rawValue ?? "unknown")",
            "precision=\(engine?.precision.rawValue ?? "unknown")",
            "compat=\(engine?.useCompatibilityComputeUnits == true)",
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
        didSet { derivedCacheVersion &+= 1 }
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
        var chapterIndex: Int
        var chapterCount: Int
    }

    private(set) var title = "Pocket Reader"
    private(set) var sessionText = ""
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
        if isBuffering && wantsPlayback { return .buffering }
        return wantsPlayback ? .playing : .paused
    }
    /// True when the transport should offer Pause (playing or
    /// buffering toward playing), false only for a real pause.
    var showsPauseAffordance: Bool { wantsPlayback && !isFinished }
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
    /// Durable per-session resume (sentence/offset/chapter/exact
    /// voice+settings), written on every sentence change, seek,
    /// pause, settings/rate change and backgrounding so a
    /// force-close/relaunch resumes exactly. Injectable for tests.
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
    @ObservationIgnored private var settingsVersion = 0
    @ObservationIgnored private var sentenceVersions: [Int: Int] = [:]
    @ObservationIgnored private var generationTask: Task<Void, Never>?
    @ObservationIgnored private var generationID = 0
    @ObservationIgnored private var generatingIndex: Int?
    @ObservationIgnored private var priorityIndex: Int?
    @ObservationIgnored private var sessionToken = 0
    @ObservationIgnored private var isGenerationPausedForBackground = false

    @ObservationIgnored private let sampleRate: Double = 24_000
    @ObservationIgnored private var audioEngine: AVAudioEngine?
    @ObservationIgnored private var playerNode: AVAudioPlayerNode?
    @ObservationIgnored private var timePitchNode: AVAudioUnitTimePitch?
    @ObservationIgnored private var format: AVAudioFormat?
    @ObservationIgnored private var scheduledIndex: Int?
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

    var playedFraction: Double {
        guard totalDuration > 0 else { return 0 }
        return min(1, max(0, elapsedDuration / totalDuration))
    }

    var generatedCount: Int {
        refreshDerivedCacheIfNeeded()
        return cachedGeneratedCount
    }

    var allGenerated: Bool { !sentences.isEmpty && generatedCount == sentences.count }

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
        if isOfflinePlayback {
            // Keep the sentence/offset in step with the file
            // playhead before snapshotting.
            if let player = offlinePlayer {
                applyOfflineTime(player.currentTime)
            }
        }
        let record = ReaderResumeRecord(
            sessionKey: identity,
            clipID: chapterContext?.clipID ?? UUID(uuidString: identity),
            chapterIndex: chapterContext?.chapterIndex,
            title: title,
            textHash: GenerationStorage.textHash(sessionText),
            sentenceCount: sentences.count,
            sentenceIndex: min(max(0, currentIndex), sentences.count - 1),
            offsetSeconds: positionInSentence.isFinite
                ? max(0, positionInSentence) : 0,
            finished: isFinished,
            settings: ReaderResumeSettings(
                settings: settings, playbackRate: playbackRate)
        )
        resumeStore.save(record)
        if mirrorsToLastDocumentDefaults {
            // Keys owned by AppState (`lastDocSentenceKey` /
            // `lastDocVoiceKey`); identity keys stay AppState's.
            let defaults = UserDefaults.standard
            defaults.set(record.sentenceIndex, forKey: "lastReaderSentence")
            defaults.set(
                settings.voice.presetID ?? settings.voice.id.uuidString,
                forKey: "lastReaderVoiceKey")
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
        diskStore: LiveReaderDiskStore? = nil
    ) {
        let preservedChapter = chapterContext
        stop(deactivateSession: false)
        suppressResumePersist = true
        defer { suppressResumePersist = false }
        chapterContext = preservedChapter
        errorMessage = nil
        isOfflinePlayback = false
        self.engine = engine
        self.sessionText = text
        self.title = title
        self.settings = settings
        if let diskStore {
            self.diskStore = diskStore
        }
        settingsVersion = 0
        didAnnounceAllGenerated = false
        let spans = SentenceTiming.spans(for: text)
        sentences = spans.map {
            Sentence(id: $0.id, text: $0.text, paragraphIndex: $0.paragraphIndex, blockKind: $0.blockKind,
                     estimatedDuration: max(0.6, Double($0.text.count) / 14.0))
        }
        states = Dictionary(uniqueKeysWithValues: sentences.map { ($0.id, SentenceState.pending) })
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
        let textHash = GenerationStorage.textHash(text)
        do {
            _ = try self.diskStore.prepare(
                identity: identity,
                textHash: textHash,
                sentenceCount: sentences.count,
                settingsFingerprint: settings.cacheFingerprint(engine: engine)
            )
        } catch {
            errorMessage = "Could not open the reader audio cache: \(error.localizedDescription)"
        }
        cacheDirectory = self.diskStore.directory(for: identity)
        restorePersistedSentences(identity: identity, textHash: textHash)
        currentIndex = 0
        positionInSentence = 0
        pendingStartOffset = 0
        isFinished = false
        wantsPlayback = true
        wantsGeneration = true
        isGenerationRequested = true
        ensureAudioEngine()
        kickGeneration()
        playCurrentIfReady()
        announceAllGeneratedIfNeeded()
    }

    /// Reloads durable sentence WAVs written by a previous session.
    private func restorePersistedSentences(identity: String, textHash: String) {
        guard let manifest = diskStore.loadValidManifest(
            identity: identity,
            textHash: textHash,
            sentenceCount: sentences.count,
            settingsFingerprint: settings?.cacheFingerprint(engine: engine)
        ) else { return }
        for record in manifest.sentences where sentences.indices.contains(record.index) {
            if let settings {
                let expectedVoice = (settings.dialogue && record.index % 2 == 1)
                    ? settings.secondVoice : settings.voice
                guard record.voiceKey == GenerationStorage.voiceKey(for: expectedVoice) else { continue }
            }
            guard let file = LibraryStore.containedFileURL(filename: record.filename, under: diskStore.directory(for: identity)),
                  FileManager.default.fileExists(atPath: file.path) else { continue }
            sentenceFiles[record.index] = file
            sampleCounts[record.index] = record.sampleCount
            sentenceVersions[record.index] = settingsVersion
            states[record.index] = .ready(duration: record.duration)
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
        let preservedChapter = chapterContext
        stop(deactivateSession: false)
        suppressResumePersist = true
        defer { suppressResumePersist = false }
        chapterContext = preservedChapter
        self.engine = engine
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
            waveformAmplitudes = Self.waveformAmplitudes(from: url, barCount: 48)
            errorMessage = nil
            isFinished = false
            wantsPlayback = autoplay
            let clampedStart = min(max(0, startAt), max(0, duration - 0.05))
            seekOffline(toTime: clampedStart, autoplay: autoplay)
        } catch {
            isOfflinePlayback = false
            sentences = []
            states = [:]
            errorMessage = "Couldn't play saved audio: \(error.localizedDescription)"
        }
    }

    func stop(deactivateSession: Bool = true) {
        // Snapshot before teardown clears the session, so stopping
        // (or a fresh session replacing this one) never loses the
        // last played sentence/voice. The record is kept, not
        // cleared: reopening the book resumes where it stopped.
        persistResumeState()
        suppressResumePersist = true
        defer { suppressResumePersist = false }
        pausedAt = nil
        playIntentVersion += 1
        flushListeningClock(keepRunning: false)
        let wasGenerating = generationTask != nil
        sessionToken += 1
        generationID += 1
        generationTask?.cancel()
        generationTask = nil
        gapTask?.cancel()
        gapTask = nil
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
        waveformAmplitudes = []
        offlineParagraphTimings = nil
        offlineSentenceStarts = []
        playerNode = nil
        timePitchNode = nil
        audioEngine = nil
        format = nil
        sentenceFiles.removeAll()
        sampleCounts.removeAll()
        // Durable live-reader audio stays on disk so returning to the
        // same item can play already-generated sentences.
        cacheDirectory = nil
        persistenceIdentity = nil
        didAnnounceAllGenerated = false
        sentenceVersions.removeAll()
        sentenceGenerationTokens.removeAll()
        clearSleepTimer(restoreVolume: false)
        settingsApplyFromCurrentSentence = false
        isGenerationPausedForBackground = false
        // A stopped reader has no session: the mini-player hides and the
        // next open starts fresh. (Minimising never calls stop().)
        sentences = []
        states = [:]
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
    }

    // MARK: - Transport

    func togglePlayPause() {
        if isFinished { seek(toSentence: 0); return }
        // Intent, not audibility: tapping during buffering pauses
        // (cancels auto-resume); it must not re-issue resume.
        if wantsPlayback { pause() } else { resume() }
    }

    func pause() {
        // No session / already finished: pausing must not resurrect
        // generation intent or stamp pausedAt (which would trigger
        // a smart-rewind on the next unrelated resume).
        guard !sentences.isEmpty, !isFinished else { return }
        // Idempotent: a second pause must not re-bank sleep time
        // from a stale wall-clock deadline or restamp pausedAt.
        guard wantsPlayback || isPlaying || isBuffering else { return }
        playIntentVersion += 1
        if let ends = sleepTimerEndsAt, sleepRemainingWhenPaused == nil {
            sleepRemainingWhenPaused = max(0, ends.timeIntervalSinceNow)
        }
        gapTask?.cancel()
        gapTask = nil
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
            return
        }
        updatePositionFromNode()
        flushListeningClock(keepRunning: false)
        wantsPlayback = false
        isPlaying = false
        isBuffering = false
        // Pause is playback-only: generation keeps prebuffering and
        // saving ahead (bounded by pausedGenerationTargetSeconds).
        wantsGeneration = true
        isGenerationRequested = true
        kickGeneration()
        positionTimer?.invalidate()
        positionTimer = nil
        playerNode?.pause()
        positionAnchorSeconds = positionInSentence
        positionAnchorDate = nil
        updateNowPlaying()
        persistResumeState()
    }

    func resume() {
        guard !sentences.isEmpty else { return }
        playIntentVersion += 1
        if isFinished { seek(toSentence: 0); return }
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
            let target = Self.skipTarget(
                elapsed: elapsedDuration, bySeconds: -rewind,
                durations: sentences.indices.map { duration(of: $0) })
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
        let clampedOffset = offset.isFinite
            ? min(max(0, offset), max(0, duration(of: index) - 0.05))
            : 0
        gapTask?.cancel()
        gapTask = nil
        if isOfflinePlayback {
            let start = offlineSentenceStarts.indices.contains(index)
                ? offlineSentenceStarts[index]
                : 0
            seekOffline(toTime: start + clampedOffset, autoplay: autoplay)
            return
        }
        flushListeningClock(keepRunning: false)
        if autoplay, states[index] == .failed {
            // Explicit tap/seek-to-play on a failed sentence retries
            // it (like resume does) instead of clearing play intent
            // in playCurrentIfReady and sitting paused on the error.
            states[index] = .pending
            sentenceGenerationTokens[index, default: 0] += 1
            errorMessage = nil
        }
        sessionToken += 1
        generationTask?.cancel()
        generationTask = nil
        generatingIndex = nil
        if let g = states.first(where: { $0.value == .generating })?.key {
            states[g] = .pending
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
        if autoplay, let remaining = sleepRemainingWhenPaused {
            sleepRemainingWhenPaused = nil
            setSleepTimer(remainingSeconds: remaining)
        }
        if !wantsPlayback { isBuffering = false }
        priorityIndex = index
        wantsGeneration = true
        isGenerationRequested = true
        kickGeneration()
        playCurrentIfReady()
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
            if target < cursor + clampedDuration || index == durations.count - 1 {
                return (index, min(max(0, target - cursor),
                                    max(0, clampedDuration - 0.05)))
            }
            cursor += clampedDuration
        }
        return (durations.count - 1, 0)
    }

    /// Skip by seconds, landing at the exact target position inside
    /// whichever sentence contains it. A +15 s skip inside a long
    /// sentence moves forward within it instead of restarting it, and
    /// play state is preserved in both live and offline modes.
    func skip(bySeconds seconds: Double) {
        guard !sentences.isEmpty, totalDuration > 0 else { return }
        if isOfflinePlayback, let player = offlinePlayer {
            let target = min(player.duration, max(0, player.currentTime + seconds))
            seekOffline(toTime: target, autoplay: wantsPlayback)
            return
        }
        let target = Self.skipTarget(
            elapsed: elapsedDuration, bySeconds: seconds,
            durations: sentences.indices.map { duration(of: $0) })
        seekPreservingPlayState(toSentence: target.index, offset: target.offset)
    }

    // MARK: - Sleep timer

    /// Minutes-based sleep timer with a volume fade. `nil` cancels and
    /// restores full volume immediately.
    func setSleepTimer(minutes: Int?) {
        guard let minutes, minutes > 0 else {
            clearSleepTimer(restoreVolume: true)
            return
        }
        setSleepTimer(remainingSeconds: TimeInterval(minutes * 60))
    }

    func setSleepTimer(remainingSeconds: TimeInterval) {
        clearSleepTimer(restoreVolume: true)
        guard remainingSeconds > 0 else { return }
        // Set while paused: bank the remainder; resume() rebuilds
        // the deadline so paused time never counts toward sleep.
        if !wantsPlayback, !sentences.isEmpty {
            sleepRemainingWhenPaused = remainingSeconds
            sleepTimerEndsAt = Date().addingTimeInterval(remainingSeconds)
            return
        }
        let ends = Date().addingTimeInterval(remainingSeconds)
        sleepTimerEndsAt = ends
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.sleepTimerEndsAt == ends else { return }
                // Pause-aware: never expire (or fade) while paused;
                // pause() banked the remainder for resume().
                guard self.wantsPlayback else { return }
                self.updateSleepFade()
                if Date() >= ends {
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
        guard !sentences.isEmpty else { return false }
        switch action {
        case .play:
            if isFinished { seek(toSentence: 0) } else { resume() }
        case .pause:
            pause()
        case .togglePlayPause:
            togglePlayPause()
        case .nextTrack:
            if chapterContext != nil, let onRemoteNextChapter {
                onRemoteNextChapter(wantsPlayback)
            } else {
                next()
            }
        case .previousTrack:
            if chapterContext != nil, let onRemotePreviousChapter {
                onRemotePreviousChapter(wantsPlayback)
            } else {
                previous()
            }
        case .skipForward(let seconds):
            skip(bySeconds: seconds)
        case .skipBackward(let seconds):
            skip(bySeconds: -seconds)
        case .changePosition(let seconds):
            guard totalDuration > 0 else { return false }
            let target = Self.skipTarget(
                elapsed: 0, bySeconds: seconds,
                durations: sentences.indices.map { duration(of: $0) })
            seekPreservingPlayState(toSentence: target.index, offset: target.offset)
        case .changeRate(let rate):
            playbackRate = rate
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
        guard !affected.isEmpty || currentAffected else { return [] }
        if currentAffected {
            sentenceGenerationTokens[currentIndex, default: 0] += 1
            discardMidGeneratedCurrentSentenceIfBuffering()
        }
        if isOfflinePlayback, let current = settings, engine != nil {
            _ = transitionOfflineToLive(newSettings: current, startHardware: true)
        }
        for index in affected {
            sentenceGenerationTokens[index, default: 0] += 1
            if isReady(index) || states[index] == .failed {
                states[index] = .pending
                if let identity = persistenceIdentity {
                    diskStore.removeSentence(identity: identity, index: index)
                } else if let file = sentenceFiles[index] {
                    try? FileManager.default.removeItem(at: file)
                }
                sentenceFiles[index] = nil
                sampleCounts[index] = nil
                sentenceVersions[index] = nil
            }
            // A sentence generating right now keeps its .generating state;
            // its token mismatch discards the stale result on completion.
        }
        kickGeneration()
        return settingsApplyFromCurrentSentence && currentAffected
            ? [currentIndex] + affected : affected
    }

    @discardableResult
    func transitionOfflineToLive(newSettings: LiveReaderSettings, startHardware: Bool = true) -> Bool {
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
                persistenceIdentity: savedIdentity
            )
            nowPlayingArtwork = artwork
            nowPlayingAuthor = author
            seek(toSentence: resumeIdx, offset: resumeOffset, autoplay: shouldPlay)
            return true
        }
        isOfflinePlayback = false
        settings = newSettings
        states = Dictionary(uniqueKeysWithValues: sentences.map { ($0.id, SentenceState.pending) })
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
        settingsVersion += 1
        discardMidGeneratedCurrentSentenceIfBuffering()
        // Every generation-shaping change — voice and second voice
        // included — invalidates ready/failed sentences after the
        // current one. Keeping old-voice lookahead (the previous
        // voice-only fast path) played up to `maxLookaheadSentences`
        // already-generated sentences in the old voice, violating
        // "applies only to succeeding sentences not yet played".
        invalidateReadyUnplayedSentences()
        if sentences.indices.contains(currentIndex), states[currentIndex] == .failed {
            states[currentIndex] = .pending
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
        if wantsPlayback && !isPlaying { playCurrentIfReady() }
        persistResumeState()
    }

    /// A generation input that lives outside `LiveReaderSettings`
    /// changed (speech language, skip-URLs/page-noise): regenerate
    /// every unplayed sentence so it applies from the next sentence,
    /// switching offline playback to live like a voice change does.
    /// Returns the invalidated sentence indices.
    @discardableResult
    func invalidateAllUnplayedSentences() -> [Int] {
        if isOfflinePlayback, let current = settings, engine != nil {
            _ = transitionOfflineToLive(newSettings: current, startHardware: true)
        }
        settingsVersion += 1
        discardMidGeneratedCurrentSentenceIfBuffering()
        let invalidated = invalidateReadyUnplayedSentences()
        kickGeneration()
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
    private func discardMidGeneratedCurrentSentenceIfBuffering() {
        guard !isPlaying, !isOfflinePlayback,
              generatingIndex == currentIndex,
              case .generating = states[currentIndex] else { return }
        generationTask?.cancel()
        generationTask = nil
        generationID += 1
        generatingIndex = nil
        states[currentIndex] = .pending
        settingsApplyFromCurrentSentence = true
        priorityIndex = currentIndex
        // Buffering only with play intent (I2): a paused reader
        // regenerates ahead and stays paused.
        isBuffering = wantsPlayback
    }

    /// Marks every ready/failed sentence after the current one
    /// pending and drops its cached audio; cancels in-flight
    /// generation of an unplayed sentence so it restarts with the
    /// latest inputs. Played/current audio is untouched.
    @discardableResult
    private func invalidateReadyUnplayedSentences() -> [Int] {
        var invalidated: [Int] = []
        // Finished: restart replays from sentence 0, so every ready
        // sentence is unplayed for the new settings. Otherwise a
        // voice change on the finished screen replayed the whole
        // document in the old voice.
        let lowerBound = isFinished ? -1 : currentIndex
        for i in sentences.indices where i > lowerBound {
            if isReady(i) || states[i] == .failed {
                states[i] = .pending
                if let identity = persistenceIdentity {
                    diskStore.removeSentence(identity: identity, index: i)
                } else if let file = sentenceFiles[i] {
                    try? FileManager.default.removeItem(at: file)
                }
                sentenceFiles[i] = nil
                sampleCounts[i] = nil
                sentenceVersions[i] = nil
                invalidated.append(i)
            }
        }
        if let generatingIndex, generatingIndex > lowerBound {
            generationTask?.cancel()
            generationTask = nil
            generationID += 1
            self.generatingIndex = nil
            if case .generating = states[generatingIndex] {
                states[generatingIndex] = .pending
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

    private func nextGenerationTarget() -> Int? {
        guard wantsGeneration else { return nil }
        // Paused: bank saved audio ahead up to the thermal/battery/
        // storage-bounded target, then idle. The current sentence
        // always generates so resume is instant.
        let paused = !wantsPlayback
        if paused, isReady(currentIndex) {
            guard let target = Self.pausedGenerationTargetSeconds(
                thermalState: ProcessInfo.processInfo.thermalState,
                lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
                freeBytes: freeStorageBytes),
                bufferedAheadSeconds < target
            else { return nil }
        }
        // Bounded lookahead only: current sentence plus the next few.
        // Earlier ungenerated sentences (skipped by a seek) wait until the
        // playhead returns to them; the window slides as playback advances.
        let window = Self.generationWindow(
            currentIndex: currentIndex, sentenceCount: sentences.count,
            lookahead: paused ? Self.pausedPrebufferMaxSentences
                              : Self.maxLookaheadSentences)
        // A sentence in the window marked ready whose cache file vanished
        // (temp purge) goes back to pending so it regenerates instead of
        // stalling. Scoped to the window so this stays O(lookahead).
        for i in window where isReady(i) && !hasCachedAudio(i) {
            states[i] = .pending
            sentenceFiles[i] = nil
            sampleCounts[i] = nil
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
        wantsGeneration = false
        isGenerationRequested = false
        generationID += 1
        generationTask?.cancel()
        generationTask = nil
        if let generatingIndex, case .generating = states[generatingIndex] {
            states[generatingIndex] = .pending
        }
        generatingIndex = nil
        if wantsPlayback, !isPlaying,
           sentences.indices.contains(currentIndex),
           !isReady(currentIndex) {
            // Buffering with generation explicitly stopped can never
            // auto-resume: convert to a real pause (I2) instead of
            // showing buffering forever. Resume/seek/voice-change
            // re-requests generation.
            wantsPlayback = false
            isBuffering = false
            updateNowPlaying()
        }
        BackgroundGeneration.shared.endKeepalive(key: "live-reader")
        onGenerationIdle?()
    }

    /// Seconds of consecutive saved audio from the playhead.
    var bufferedAheadSeconds: Double {
        var total = 0.0
        var index = currentIndex
        while sentences.indices.contains(index), isReady(index), hasCachedAudio(index) {
            total += duration(of: index)
            index += 1
        }
        return max(0, total - positionInSentence)
    }

    private var freeStorageBytes: Int64? {
        let url = cacheDirectory ?? FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask).first
        guard let url else { return nil }
        return try? url.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        ).volumeAvailableCapacityForImportantUsage
    }

    /// Entering background/inactive: pause synthesis whether or not
    /// playback is running, so no GPU work is submitted where iOS
    /// forbids it (lifecycle safety outranks play intent; PR #106
    /// adds CPU refill on top of this same pause). Saved audio
    /// keeps playing; a buffering reader keeps its intent and
    /// buffering state (I2) and auto-resumes on foreground refill
    /// instead of being silently converted to paused.
    func pauseGenerationIfNotPlaying() {
        guard !isOfflinePlayback else { return }
        pauseGenerationForBackground()
        if wantsPlayback, !isPlaying, !isFinished,
           sentences.indices.contains(currentIndex),
           !isReady(currentIndex) {
            isBuffering = true
            errorMessage = Self.backgroundPauseNotice
            updateNowPlaying()
        }
    }

    /// Cancels in-flight lookahead synthesis and marks it to resume on foreground.
    func pauseGenerationForBackground() {
        guard !isOfflinePlayback else { return }
        // Set the flag even with no task running, so a later
        // pause/seek/voice-change kick cannot restart synthesis
        // in the background (PR #106 P1-11, same semantics here).
        isGenerationPausedForBackground = true
        guard generationTask != nil else { return }
        generationID += 1
        generationTask?.cancel()
        generationTask = nil
        if let idx = generatingIndex, case .generating = states[idx] {
            states[idx] = .pending
        }
        generatingIndex = nil
        BackgroundGeneration.shared.endKeepalive(key: "live-reader")
        onGenerationIdle?()
    }

    private static let backgroundPauseNotice = "Unlock Pocket Reader to continue generating ahead."

    /// Resumes lookahead synthesis that was paused for backgrounding or expiration.
    func resumeGenerationIfNeeded() {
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

    private func kickGeneration() {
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
            self?.pauseGenerationForBackground()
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
        guard let settings, let engine, sentences.indices.contains(index) else { return }
        generatingIndex = index
        states[index] = .generating
        let versionAtStart = settingsVersion
        let tokenAtStart = sentenceGenerationTokens[index, default: 0]
        let sentence = sentences[index]
        let voice = (settings.dialogue && index % 2 == 1) ? settings.secondVoice : settings.voice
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
                   index > currentIndex || (index == currentIndex && !isPlaying) {
                    states[index] = .pending
                    return
                }
                // Pronunciation edit invalidated this sentence mid-generation.
                if tokenAtStart != sentenceGenerationTokens[index, default: 0],
                   index > currentIndex || (index == currentIndex && !isPlaying) {
                    states[index] = .pending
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
               index > currentIndex || (index == currentIndex && !isPlaying) {
                states[index] = .pending
                return
            }
            if tokenAtStart != sentenceGenerationTokens[index, default: 0],
               index > currentIndex || (index == currentIndex && !isPlaying) {
                states[index] = .pending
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
            let record = try await Task.detached(priority: .userInitiated) {
                let wav = VoiceAudioProcessor.encodeWAV(samples: sentenceSamples, sampleRate: rate)
                return try store.saveSentence(
                    identity: identity,
                    index: index,
                    wavData: wav,
                    sampleCount: sampleCount,
                    duration: duration,
                    voiceKey: voiceKey
                )
            }.value
            try Task.checkCancellation()
            // Re-validate after the detached save: an invalidation
            // that landed during decode/save must not apply its
            // stale result to live state (I11). The durable-write
            // race itself is closed at merge by PR #106's
            // expectedFingerprint saveSentence guard.
            guard isCurrentGeneration(sessionToken: token, generationID: id),
                  persistenceIdentity == identity,
                  sentences.indices.contains(index),
                  sentences[index].text == sentence.text else { return }
            let fileURL = diskStore.directory(for: identity).appendingPathComponent(record.filename)
            sentenceFiles[index] = fileURL
            sampleCounts[index] = sampleCount
            sentenceVersions[index] = versionAtStart
            states[index] = .ready(duration: duration)
            if priorityIndex == index { priorityIndex = nil }
            if index == currentIndex {
                playCurrentIfReady()
            }
            announceAllGeneratedIfNeeded()
        } catch is CancellationError {
            if isCurrentGeneration(sessionToken: token, generationID: id),
               case .generating = states[index] {
                states[index] = .pending
            }
        } catch {
            // A stale generation's failure must not fail the current
            // session's sentence or clear its play intent (I11).
            guard isCurrentGeneration(sessionToken: token, generationID: id) else { return }
            states[index] = .failed
            // A failed sentence must never stay the priority target:
            // nextGenerationTarget would retry it forever.
            if priorityIndex == index { priorityIndex = nil }
            errorMessage = TTSEngine.friendlyMessage(for: error)
            if index == currentIndex {
                isBuffering = false
                isPlaying = false
                wantsPlayback = false
                updateNowPlaying()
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
                pause += min(10, max(0, unit == "ms" ? value / 1000 : value))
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
        sentenceFiles[currentIndex]
    }

    /// Streams per-sentence cache files into one WAV on disk on a background task
    /// once every sentence is generated (for Save/Share). The caller owns the returned file.
    func assembledWAVFileURLAsync() async -> URL? {
        guard allGenerated else { return nil }
        var entries: [(file: URL, sampleCount: Int)] = []
        entries.reserveCapacity(sentences.count)
        var totalSamples = 0
        for i in sentences.indices {
            guard let file = sentenceFiles[i],
                  let count = sampleCounts[i],
                  hasCachedAudio(i) else { return nil }
            entries.append((file: file, sampleCount: count))
            totalSamples += count
        }
        let rate = Int(sampleRate)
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
                    try reader.seek(toOffset: 44)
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
                return destination
            } catch {
                try? writer.close()
                try? FileManager.default.removeItem(at: destination)
                return nil
            }
        }.value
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
                    guard !self.sentences.isEmpty else { return }
                    let wasPlaying = self.isPlaying || (self.wantsPlayback && self.isBuffering)
                    AudioOwnership.shared.beginInterruption(for: .liveReader, wasPlaying: wasPlaying)
                    if !self.wasPlayingBeforeInterruption {
                        self.wasPlayingBeforeInterruption = wasPlaying
                    }
                    if self.isPlaying || self.wantsPlayback {
                        self.pause()
                    }
                case .ended:
                    let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
                    let allowed = AudioOwnership.shared.consumeResumePermission(
                        for: .liveReader,
                        shouldResume: options.contains(.shouldResume)
                    )
                    if allowed && self.wasPlayingBeforeInterruption && !self.sentences.isEmpty {
                        self.resume()
                    }
                    self.wasPlayingBeforeInterruption = false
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
                if reason == .oldDeviceUnavailable && !self.sentences.isEmpty && (self.isPlaying || self.wantsPlayback) {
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

    private func playCurrentIfReady(startingAt: TimeInterval? = nil) {
        guard wantsPlayback, !sentences.isEmpty else { return }
        // A failed current sentence is terminal until invalidated:
        // don't re-prioritise it or sit in buffering (errorMessage
        // already explains; the user can seek past it).
        if states[currentIndex] == .failed {
            isBuffering = false
            isPlaying = false
            wantsPlayback = false
            updateNowPlaying()
            return
        }
        // Load only the current sentence from the disk cache.
        let sentenceSamples: [Float]?
        if isReady(currentIndex), let file = sentenceFiles[currentIndex],
           let data = try? Data(contentsOf: file) {
            sentenceSamples = VoiceAudioProcessor.decodeWAV(data)?.samples
        } else {
            sentenceSamples = nil
        }
        guard let sentenceSamples, !sentenceSamples.isEmpty else {
            if isReady(currentIndex) {
                // Cache file missing/corrupt: regenerate rather than stall.
                states[currentIndex] = .pending
                sentenceFiles[currentIndex] = nil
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
        guard scheduledIndex != currentIndex else { return }
        ensureAudioEngine()
        guard let format, let playerNode else { return }
        guard activateSession() else { return }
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
        for i in 0..<remainingCount {
            let s = sentenceSamples[startFrame + i]
            channel[i] = s.isFinite ? max(-1, min(1, s)) : 0
        }
        let token = sessionToken
        let index = currentIndex
        pendingStartOffset = 0
        baseOffsetSeconds = clampedStart
        positionInSentence = clampedStart
        scheduledIndex = index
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
                let hasMoreChapters = chapterContext.map { $0.chapterIndex + 1 < $0.chapterCount } ?? false
                isFinished = !hasMoreChapters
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
                  ctx.chapterIndex + 1 < ctx.chapterCount,
                  let onChapterFinished {
            isPlaying = false
            isBuffering = false
            wantsPlayback = false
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
        // fired before positionInSentence was reset).
        persistResumeState()
    }

    private func scheduleNextSentencePlay(after seconds: Double) {
        gapTask?.cancel()
        gapTask = nil
        guard seconds >= 0.01 else {
            playCurrentIfReady()
            return
        }
        let token = sessionToken
        kickGeneration()
        gapTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard let self, !Task.isCancelled, self.sessionToken == token, self.wantsPlayback else { return }
            self.gapTask = nil
            self.playCurrentIfReady()
        }
    }

    private func announceAllGeneratedIfNeeded() {
        guard allGenerated, !didAnnounceAllGenerated else { return }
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
        states = Dictionary(uniqueKeysWithValues: sentences.map { ($0.id, SentenceState.pending) })
        sentenceFiles.removeAll()
        sampleCounts.removeAll()
        restorePersistedSentences(identity: identity, textHash: GenerationStorage.textHash(text))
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
        states[index] = .generating
        wantsPlayback = true
        isPlaying = false
        isBuffering = true
        isFinished = false
    }

    /// Test seam: mark a sentence failed (terminal until retry).
    func simulateFailedForTesting(index: Int) {
        states[index] = .failed
    }

    /// Test seam: enter generation-lag buffering with play intent.
    func simulateBufferingForTesting() {
        wantsPlayback = true
        isPlaying = false
        isBuffering = true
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
        states = Dictionary(uniqueKeysWithValues: sentences.map { ($0.id, SentenceState.ready(duration: 1.0)) })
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
        chapterContext: ChapterContext? = nil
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
        states = Dictionary(uniqueKeysWithValues: sentences.map {
            ($0.id, ready.contains($0.id)
                ? SentenceState.ready(duration: 1.0)
                : SentenceState.pending)
        })
        isOfflinePlayback = false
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
        let sentenceLength = sentences.indices.contains(currentIndex)
            ? max(1, sentences[currentIndex].text.count) : 1
        let duration = duration(of: currentIndex)
        let bucket = duration > 0
            ? Int((position / duration) * Double(sentenceLength))
            : 0
        if bucket != lastPublishedPositionBucket || position >= duration {
            lastPublishedPositionBucket = bucket
            positionInSentence = position
        }
    }

    /// Retries synthesis for a single sentence that previously entered `.failed`.
    func retryFailedSentence(at index: Int) {
        guard sentences.indices.contains(index), states[index] == .failed else { return }
        states[index] = .pending
        sentenceFiles[index] = nil
        sampleCounts[index] = nil
        sentenceGenerationTokens[index, default: 0] += 1
        errorMessage = nil
        priorityIndex = index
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
        guard !sentences.isEmpty else { return }
        guard AudioOwnership.shared.activeOwner == .liveReader || AudioOwnership.shared.activeOwner == .none else {
            return
        }
        if throttled, let last = lastNowPlayingUpdate,
           Date().timeIntervalSince(last) < 1.0 {
            return
        }
        lastNowPlayingUpdate = Date()
        let total = totalDuration
        let elapsed = elapsedDuration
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
            for sentence in sentences {
                let frac = Self.audioFraction(
                    forSentenceIndex: sentence.id,
                    in: sentences,
                    paragraphTimings: timings
                )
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
        offlineSentenceStarts = starts
        var newStates: [Int: SentenceState] = [:]
        for i in sentences.indices {
            let start = starts[i]
            let end = i + 1 < starts.count ? starts[i + 1] : total
            newStates[i] = .ready(duration: max(0.2, end - start))
        }
        states = newStates
    }

    private func seekOffline(toTime time: Double, autoplay: Bool) {
        guard let player = offlinePlayer else { return }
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
            guard activateOfflineSession() else { return }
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
        flushListeningClock(keepRunning: isPlaying)
        if let stopAt = sleepStopAtSentence, currentIndex >= stopAt, wantsPlayback {
            sleepStopAtSentence = nil
            pause()
            return
        }
        if !player.isPlaying, wantsPlayback, player.currentTime >= player.duration - 0.08 {
            isPlaying = false
            isFinished = true
            wantsPlayback = false
            offlineTimer?.invalidate()
            offlineTimer = nil
            persistResumeState()
            updateNowPlaying()
            // Only a book chapter advances; a finished saved clip
            // must not fire the chapter-advance callback.
            if chapterContext != nil { onChapterFinished?() }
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
            // Offline reader owns the session/Now Playing like the
            // live reader (PR #106 P1-6, same semantics here).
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
