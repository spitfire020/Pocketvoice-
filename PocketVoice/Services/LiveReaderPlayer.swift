import AVFoundation
import Foundation
import MediaPlayer
import Observation
import UIKit

/// Settings that shape *generation*. Voice changes keep every finished
/// sentence on disk and apply the new voice to remaining sentences.
/// Speed, pitch, expressiveness, and dialogue still rebuild unplayed
/// sentences. The sentence currently playing is never cut.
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
        didSet { derivedCacheVersion &+= 1 }
    }
    private(set) var states: [Int: SentenceState] = [:] {
        didSet { derivedCacheVersion &+= 1 }
    }
    private(set) var currentIndex = 0 {
        didSet { if currentIndex != oldValue { lastPublishedPositionBucket = nil } }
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
    @ObservationIgnored var onRemoteNextChapter: (() -> Void)?
    @ObservationIgnored var onRemotePreviousChapter: (() -> Void)?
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
    /// First sentence index that will use the latest settings.
    var appliesFromIndex: Int { min(sentences.count, currentIndex + 1) }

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
    @ObservationIgnored private var diskStore = LiveReaderDiskStore()
    @ObservationIgnored private var didAnnounceAllGenerated = false
    @ObservationIgnored private var settingsVersion = 0
    @ObservationIgnored private var sentenceVersions: [Int: Int] = [:]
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
    static let backgroundCPUModeOwner = "live-reader-refill"

    @ObservationIgnored private let sampleRate: Double = 24_000
    @ObservationIgnored private var audioEngine: AVAudioEngine?
    @ObservationIgnored private var playerNode: AVAudioPlayerNode?
    @ObservationIgnored private var timePitchNode: AVAudioUnitTimePitch?
    @ObservationIgnored private var format: AVAudioFormat?
    @ObservationIgnored private var scheduledIndex: Int?
    @ObservationIgnored private var baseOffsetSeconds: Double = 0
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

    // MARK: - Lifecycle

    func start(
        text: String,
        title: String,
        settings: LiveReaderSettings,
        engine: TTSEngine,
        persistenceIdentity: String? = nil,
        diskStore: LiveReaderDiskStore? = nil,
        autoplay: Bool = true
    ) {
        let preservedChapter = chapterContext
        stop(deactivateSession: false)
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
        clonedVoiceNameUsed = nil
        autoRetriedSentences = []
        isGenerationPausedForBackground = false
        let spans = SentenceTiming.spans(for: text)
        sentences = spans.map {
            Sentence(id: $0.id, text: $0.text, paragraphIndex: $0.paragraphIndex, blockKind: $0.blockKind,
                     estimatedDuration: max(0.6, Double($0.text.count) / 14.0))
        }
        states = Dictionary(uniqueKeysWithValues: sentences.map { ($0.id, SentenceState.pending) })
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
        isFinished = false
        guard !sentences.isEmpty else {
            wantsPlayback = false
            isBuffering = false
            errorMessage = "There is no readable text to play."
            return
        }
        wantsPlayback = autoplay
        if autoplay {
            ensureAudioEngine()
        }
        // Generation (and durable per-sentence saving) starts either
        // way; only playback waits for the user's tap.
        kickGeneration()
        if autoplay {
            playCurrentIfReady()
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
    private func restorePersistedSentences(identity: String, textHash: String) {
        guard let manifest = diskStore.loadValidManifest(
            identity: identity,
            textHash: textHash,
            sentenceCount: sentences.count,
            settingsFingerprint: settings?.cacheFingerprint(engine: engine)
        ) else { return }
        for record in manifest.sentences where sentences.indices.contains(record.index) {
            if let settings,
               record.voiceKey == GenerationStorage.voiceKey(for: settings.voice),
               settings.voice.isCloned {
                clonedVoiceNameUsed = settings.voice.name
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
        pausedAt = nil
        flushListeningClock(keepRunning: false)
        let hadActiveSession = !sentences.isEmpty || audioEngine != nil || offlinePlayer != nil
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
        isGenerationPausedForBackground = false
        clonedVoiceNameUsed = nil
        autoRetriedSentences = []
        clearSleepTimer(restoreVolume: false)
        // A stopped reader has no session: the mini-player hides and the
        // next open starts fresh. (Minimising never calls stop().)
        sentences = []
        states = [:]
        sessionText = ""
        settings = nil
        chapterContext = nil
        currentIndex = 0
        positionInSentence = 0
        isFinished = false
        if hadActiveSession {
            _ = AudioOwnership.shared.release(
                .liveReader,
                deactivateSession: deactivateSession,
                clearNowPlaying: true
            )
        }
        if wasGenerating {
            BackgroundGeneration.shared.endKeepalive(key: "live-reader")
            onGenerationIdle?()
        }
        onStop?()
    }

    // MARK: - Transport

    func togglePlayPause() {
        if isFinished { seek(toSentence: 0); return }
        if isPlaying { pause() } else { resume() }
    }

    func pause() {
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
            return
        }
        updatePositionFromNode()
        flushListeningClock(keepRunning: false)
        wantsPlayback = false
        isPlaying = false
        isBuffering = false
        positionTimer?.invalidate()
        positionTimer = nil
        playerNode?.pause()
        positionAnchorSeconds = positionInSentence
        positionAnchorDate = nil
        updateNowPlaying()
    }

    func resume() {
        let pausedDuration = pausedAt.map { Date().timeIntervalSince($0) } ?? 0
        pausedAt = nil
        wantsPlayback = true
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
            let target = max(0, elapsedDuration - rewind)
            seek(toSentence: sentenceIndex(forFraction: target / totalDuration), autoplay: true)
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
            playCurrentIfReady()
        }
    }

    /// Tap-a-sentence / scrub target. Seeking beyond the generated frontier
    /// prioritises generation at the target sentence.
    func seek(toSentence index: Int, autoplay: Bool = true) {
        guard sentences.indices.contains(index) else { return }
        gapTask?.cancel()
        gapTask = nil
        if isOfflinePlayback {
            let time = offlineSentenceStarts.indices.contains(index)
                ? offlineSentenceStarts[index]
                : 0
            seekOffline(toTime: time, autoplay: autoplay)
            return
        }
        flushListeningClock(keepRunning: false)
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
        positionInSentence = 0
        baseOffsetSeconds = 0
        positionTimer?.invalidate()
        positionTimer = nil
        positionAnchorDate = nil
        positionAnchorSeconds = 0
        isFinished = false
        isPlaying = false
        wantsPlayback = autoplay
        if !wantsPlayback { isBuffering = false }
        priorityIndex = index
        kickGeneration()
        playCurrentIfReady()
        updateNowPlaying()
    }

    func next() {
        guard currentIndex + 1 < sentences.count else { return }
        seek(toSentence: currentIndex + 1)
    }
    func previous() { seek(toSentence: max(0, currentIndex - 1)) }

    /// Jump (search match, bookmark, chapter) without changing whether
    /// playback is running: a paused reader stays paused at the target,
    /// a playing/buffering reader keeps playing from there.
    func seekPreservingPlayState(toSentence index: Int) {
        seek(toSentence: index, autoplay: wantsPlayback)
    }

    /// Skip by seconds, landing on the sentence that contains the target
    /// time (sentence granularity is the reader's seek unit).
    func skip(bySeconds seconds: Double) {
        guard !sentences.isEmpty, totalDuration > 0 else { return }
        if isOfflinePlayback, let player = offlinePlayer {
            let target = min(player.duration, max(0, player.currentTime + seconds))
            seekOffline(toTime: target, autoplay: wantsPlayback)
            return
        }
        let target = min(totalDuration, max(0, elapsedDuration + seconds))
        seekPreservingPlayState(toSentence: sentenceIndex(forFraction: target / totalDuration))
    }

    // MARK: - Sleep timer

    /// Minutes-based sleep timer with a volume fade. `nil` cancels and
    /// restores full volume immediately.
    func setSleepTimer(minutes: Int?) {
        clearSleepTimer(restoreVolume: true)
        guard let minutes, minutes > 0 else { return }
        let ends = Date().addingTimeInterval(TimeInterval(minutes * 60))
        sleepTimerEndsAt = ends
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let ends = self.sleepTimerEndsAt else { return }
                self.updateSleepFade()
                if Date() >= ends {
                    guard self.isPlaying else {
                        // Sleep timer must not expire while paused.
                        self.sleepTimerEndsAt = Date().addingTimeInterval(0.5)
                        return
                    }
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
                onRemoteNextChapter()
            } else {
                next()
            }
        case .previousTrack:
            if chapterContext != nil, let onRemotePreviousChapter {
                onRemotePreviousChapter()
            } else {
                previous()
            }
        case .skipForward(let seconds):
            skip(bySeconds: seconds)
        case .skipBackward(let seconds):
            skip(bySeconds: -seconds)
        case .changePosition(let seconds):
            guard totalDuration > 0 else { return false }
            seekPreservingPlayState(
                toSentence: sentenceIndex(forFraction: seconds / totalDuration))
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
        guard !affected.isEmpty else { return [] }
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
        return affected
    }

    @discardableResult
    func transitionOfflineToLive(newSettings: LiveReaderSettings, startHardware: Bool = true) -> Bool {
        guard isOfflinePlayback else { return false }
        let resumeIdx = min(max(0, currentIndex), max(0, sentences.count - 1))
        let shouldPlay = isPlaying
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
            if resumeIdx > 0 {
                seek(toSentence: resumeIdx, autoplay: shouldPlay)
            } else if !shouldPlay {
                pause()
            }
            return true
        }
        isOfflinePlayback = false
        settings = newSettings
        states = Dictionary(uniqueKeysWithValues: sentences.map { ($0.id, SentenceState.pending) })
        currentIndex = resumeIdx
        isPlaying = shouldPlay
        wantsPlayback = shouldPlay
        return true
    }

    // MARK: - Settings (apply to unplayed sentences only)

    func applySettings(_ newSettings: LiveReaderSettings) {
        guard let current = settings, newSettings != current else { return }
        if isOfflinePlayback {
            if engine != nil {
                _ = transitionOfflineToLive(newSettings: newSettings, startHardware: true)
            } else {
                settings = newSettings
            }
            return
        }
        let voiceOnlyChange = Self.isVoiceOnlyChange(from: current, to: newSettings)
        settings = newSettings
        settingsVersion += 1
        if let identity = persistenceIdentity {
            diskStore.updateSettingsFingerprint(
                identity: identity,
                fingerprint: newSettings.cacheFingerprint(engine: engine)
            )
        }
        if voiceOnlyChange {
            // Keep every finished sentence on disk. Remaining / in-flight
            // unplayed sentences pick up the new voice.
            if let generatingIndex, generatingIndex > currentIndex {
                generationTask?.cancel()
                generationTask = nil
                generationID += 1
                self.generatingIndex = nil
                if case .generating = states[generatingIndex] {
                    states[generatingIndex] = .pending
                }
            }
            if sentences.indices.contains(currentIndex), states[currentIndex] == .failed {
                states[currentIndex] = .pending
                errorMessage = nil
            }
            kickGeneration()
            return
        }
        // Speed / pitch / expressiveness / dialogue changes still rebuild
        // unplayed sentences so those controls apply going forward.
        for i in sentences.indices where i > currentIndex {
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
            }
        }
        if sentences.indices.contains(currentIndex), states[currentIndex] == .failed {
            states[currentIndex] = .pending
            errorMessage = nil
        }
        // If we are generating an unplayed sentence with old settings, restart
        // generation so the new settings take effect as early as possible.
        if let generatingIndex, generatingIndex > currentIndex {
            generationTask?.cancel()
            generationTask = nil
            generationID += 1
            self.generatingIndex = nil
            if case .generating = states[generatingIndex] {
                states[generatingIndex] = .pending
            }
        }
        kickGeneration()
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
        var total = 0.0
        var index = currentIndex
        while sentences.indices.contains(index), isReady(index), hasCachedAudio(index) {
            total += duration(of: index)
            index += 1
        }
        return max(0, total - positionInSentence)
    }

    private func nextGenerationTarget() -> Int? {
        // Prebuffer window: up to prebufferMaxSentences ahead, stopping
        // once prebufferTargetSeconds of saved audio is banked (the
        // current sentence always generates). Earlier ungenerated
        // sentences (skipped by a seek) wait until the playhead
        // returns to them; the window slides as playback advances.
        if priorityIndex == nil,
           !BackgroundSynthesisPolicy.shouldGenerateAhead(
               bufferedAheadSeconds: bufferedAheadSeconds,
               isCurrentReady: isReady(currentIndex)) {
            return nil
        }
        let window = Self.generationWindow(
            currentIndex: currentIndex, sentenceCount: sentences.count,
            lookahead: BackgroundSynthesisPolicy.prebufferMaxSentences)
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

    /// Entering background: always pause synthesis, playing or not.
    /// The old `!isPlaying` guard was the device bug — while playing,
    /// lookahead kept submitting GPU work, iOS denied it
    /// (kIOGPU...BackgroundExecutionNotPermitted), the sentence was
    /// marked failed and playback stalled. Playback itself is not
    /// touched: saved/prebuffered audio keeps playing under the
    /// .playback session + Now Playing, and generation resumes on
    /// foreground (resumeGenerationIfNeeded).
    func pauseGenerationIfNotPlaying() {
        guard !isOfflinePlayback else { return }
        pauseGenerationForBackground()
        updateNowPlaying()
        maybeStartBackgroundCPURefill()
        // Playback wants audio the bank does not have and refill
        // cannot run (serious/critical thermal, or low-power
        // watermark): say so instead of buffering silently in the
        // background until foreground. Foreground resume clears it.
        if wantsPlayback, !isPlaying, !isFinished,
           sentences.indices.contains(currentIndex),
           !isReady(currentIndex),
           !BackgroundSynthesisPolicy.shouldRefillInBackground(
               bufferedAheadSeconds: bufferedAheadSeconds,
               wantsPlayback: wantsPlayback,
               thermalState: ProcessInfo.processInfo.thermalState,
               lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled) {
            isBuffering = false
            errorMessage = Self.backgroundPauseNotice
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
            if !holdsBackgroundCPUMode, !backgroundRefillSwapInFlight {
                // CPU mode is another owner's (BG queue drain):
                // take our own hold so its release cannot swap the
                // GPU manager back under background refill.
                backgroundRefillSwapInFlight = true
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer { self.backgroundRefillSwapInFlight = false }
                    _ = await engine.acquireBackgroundCPUMode(
                        owner: Self.backgroundCPUModeOwner)
                    self.holdsBackgroundCPUMode = engine.backgroundCPUModeIsHeld(
                        by: Self.backgroundCPUModeOwner)
                }
            }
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
        // Single-flight the manager swap: sentence advance and
        // scene transitions can both call here while a swap is in
        // flight, and each extra acquisition pinned CPU mode for
        // another foreground cycle.
        guard !backgroundRefillSwapInFlight else { return }
        backgroundRefillSwapInFlight = true
        let token = sessionToken
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.backgroundRefillSwapInFlight = false }
            guard self.sessionToken == token,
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
                  UIApplication.shared.applicationState != .active else {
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
        // retry cannot restart lookahead synthesis in the background.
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
            states[idx] = .pending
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

    private func kickGeneration() {
        guard !isOfflinePlayback, !isGenerationPausedForBackground,
              generationTask == nil, settings != nil, engine != nil else { return }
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
        while !Task.isCancelled, sessionToken == token {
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
        // generation's state or pause it outright.
        func isCurrentGeneration() -> Bool {
            sessionToken == token && generationID == id
        }
        guard let settings, let engine, sentences.indices.contains(index) else { return }
        generatingIndex = index
        states[index] = .generating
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
                guard isCurrentGeneration() else { return }
                // Settings changed while generating an unplayed sentence: discard
                // stale audio; the loop will regenerate it with new settings.
                if versionAtStart != settingsVersion, index > currentIndex {
                    states[index] = .pending
                    return
                }
                // Pronunciation edit invalidated this sentence mid-generation.
                if tokenAtStart != sentenceGenerationTokens[index, default: 0],
                   index > currentIndex {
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
            guard isCurrentGeneration() else { return }
            if versionAtStart != settingsVersion, index > currentIndex {
                states[index] = .pending
                return
            }
            if tokenAtStart != sentenceGenerationTokens[index, default: 0],
               index > currentIndex {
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
            let expectedTextHash = GenerationStorage.textHash(sessionText)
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
            guard isCurrentGeneration() else { return }
            // Settings/pronunciation changed during the detached
            // save: the sentence just written is stale-voice audio
            // under the new manifest fingerprint. Remove it and
            // regenerate instead of marking it ready (the pre-save
            // recheck cannot close the save-duration race).
            if (versionAtStart != settingsVersion
                    || tokenAtStart != sentenceGenerationTokens[index, default: 0]),
               index > currentIndex {
                diskStore.removeSentence(identity: identity, index: index)
                states[index] = .pending
                sentenceFiles[index] = nil
                sampleCounts[index] = nil
                sentenceVersions[index] = nil
                return
            }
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
            if isCurrentGeneration(), case .generating = states[index] {
                states[index] = .pending
            }
        } catch {
            guard isCurrentGeneration() else { return }
            // A settings/pronunciation change during generation can
            // make the detached save throw fingerprint validation.
            // That is staleness, not failure: regenerate with the
            // new settings instead of marking the sentence failed.
            if versionAtStart != settingsVersion
                || tokenAtStart != sentenceGenerationTokens[index, default: 0] {
                if case .generating = states[index] {
                    states[index] = .pending
                }
                return
            }
            if BackgroundSynthesisPolicy.isBackgroundGPUError(error) {
                // App switched mid-inference: pause, never fail. The
                // sentence stays pending, playback of saved audio
                // continues, no raw CoreML card, and foreground
                // resume regenerates exactly this sentence.
                if case .generating = states[index] {
                    states[index] = .pending
                }
                if priorityIndex == index { priorityIndex = nil }
                pauseGenerationForBackground()
                if index == currentIndex, wantsPlayback, !isPlaying {
                    isBuffering = false
                    errorMessage = Self.backgroundPauseNotice
                }
                updateNowPlaying()
                return
            }
            states[index] = .failed
            // A failed sentence must never stay the priority target:
            // nextGenerationTarget would retry it forever.
            if priorityIndex == index { priorityIndex = nil }
            errorMessage = TTSEngine.friendlyMessage(for: error)
            if index == currentIndex { isBuffering = false }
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
        sessionObservers = [interruption, routeChange, engineConfigChange]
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

    private func playCurrentIfReady(startingAt: TimeInterval = 0) {
        guard wantsPlayback, !sentences.isEmpty else { return }
        // A failed current sentence is terminal until invalidated:
        // don't re-prioritise it or sit in buffering (errorMessage
        // already explains; the user can seek past it).
        if states[currentIndex] == .failed {
            if autoRetriedSentences.insert(currentIndex).inserted {
                retryFailedSentence(at: currentIndex)
            } else if currentIndex + 1 < sentences.count {
                // Advancing into a failed sentence must not stall
                // forever: one auto-retry, then skip it.
                seek(toSentence: currentIndex + 1, autoplay: wantsPlayback)
            } else {
                isBuffering = false
                isPlaying = false
                isFinished = true
                wantsPlayback = false
            }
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
            if isGenerationPausedForBackground {
                isBuffering = false
                isPlaying = false
                errorMessage = Self.backgroundPauseNotice
                return
            }
            isBuffering = true
            isPlaying = false
            priorityIndex = currentIndex
            kickGeneration()
            return
        }
        guard scheduledIndex != currentIndex else { return }
        ensureAudioEngine()
        guard let format, let playerNode else { return }
        guard activateSession() else { return }
        let requestedStart = startingAt.isFinite ? max(0, startingAt) : 0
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
        flushListeningClock(keepRunning: false)
        guard index == currentIndex else { return }
        if let stopAt = sleepStopAtSentence, index + 1 >= stopAt {
            // End-of-chapter sleep timer: pause on the boundary instead
            // of starting the next chapter.
            sleepStopAtSentence = nil
            if index + 1 < sentences.count {
                currentIndex = index + 1
                positionInSentence = 0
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
            return
        }
        if index + 1 < sentences.count {
            let isParagraphBreak = sentences[index + 1].paragraphIndex != sentences[index].paragraphIndex
            let prosody = ReaderProsodySettings.preferred
            let targetGap = isParagraphBreak ? prosody.paragraphGapSeconds : prosody.sentenceGapSeconds
            let extraDelay = max(0, targetGap - 0.05)
            currentIndex = index + 1
            positionInSentence = 0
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
        if UIApplication.shared.applicationState != .active {
            maybeStartBackgroundCPURefill()
        }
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
        sentences = rawSentences.enumerated().map { idx, text in
            Sentence(id: idx, text: text, paragraphIndex: idx, estimatedDuration: 1.0)
        }
        self.chapterContext = chapterContext
        currentIndex = 0
        positionInSentence = 0
        isFinished = false
        isPlaying = true
        wantsPlayback = true
    }

    func configureOfflineSessionForTesting(text: String, settings: LiveReaderSettings, currentIndex: Int = 0) {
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
        isPlaying = false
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
            isPlaying: isPlaying,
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
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(effectivePlaybackRate) : 0.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if let image = nowPlayingArtwork {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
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
        states = newStates
    }

    private func seekOffline(toTime time: Double, autoplay: Bool) {
        guard let player = offlinePlayer else { return }
        let duration = max(player.duration, 0.1)
        let clamped = min(max(0, time), duration)
        player.currentTime = clamped
        wantsPlayback = autoplay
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
        if !player.isPlaying, wantsPlayback, player.currentTime >= player.duration - 0.08 {
            isPlaying = false
            isFinished = true
            wantsPlayback = false
            offlineTimer?.invalidate()
            offlineTimer = nil
            onChapterFinished?()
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
