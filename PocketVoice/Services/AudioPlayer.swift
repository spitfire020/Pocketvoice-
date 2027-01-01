import AVFoundation
import Foundation
import MediaPlayer
import UIKit
import Observation

/// Single source of truth for which audio subsystem currently owns the
/// shared `AVAudioSession`, Now Playing metadata, and interruption-resume right.
/// Prevents an inactive or torn-down owner from deactivating the session,
/// wiping another owner's Now Playing info, or resuming alongside another owner.
@MainActor
final class AudioOwnership {
    enum Owner: Equatable, Sendable {
        case none
        case audioPlayer
        case liveReader
        case liveStream
        case recorder
        /// A short voice/pronunciation/phrase preview. Distinct from
        /// `.audioPlayer` so preview-end can restore the interrupted
        /// owner instead of clearing its Now Playing/session.
        case preview
    }

    static let shared = AudioOwnership()

    private(set) var activeOwner: Owner = .none
    private(set) var interruptedOwner: Owner = .none

    var clearNowPlayingHandler: () -> Void = {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        NowPlayingActivity.shared.end()
    }

    var deactivateSessionHandler: () -> Void = {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    init() {}

    func claim(_ owner: Owner) {
        guard owner != .none else { return }
        activeOwner = owner
        if interruptedOwner != owner {
            interruptedOwner = .none
        }
    }

    @discardableResult
    func release(_ owner: Owner, deactivateSession: Bool = true, clearNowPlaying: Bool = true) -> Bool {
        guard activeOwner == owner else { return false }
        activeOwner = .none
        if interruptedOwner == owner {
            interruptedOwner = .none
        }
        if clearNowPlaying {
            clearNowPlayingHandler()
        }
        if deactivateSession {
            deactivateSessionHandler()
        }
        return true
    }

    @discardableResult
    func clearNowPlayingIfOwner(_ owner: Owner) -> Bool {
        guard activeOwner == owner else { return false }
        clearNowPlayingHandler()
        return true
    }

    @discardableResult
    func deactivateSessionIfOwner(_ owner: Owner) -> Bool {
        guard activeOwner == owner else { return false }
        deactivateSessionHandler()
        return true
    }

    func beginInterruption(for owner: Owner, wasPlaying: Bool) {
        guard activeOwner == owner, wasPlaying else { return }
        interruptedOwner = owner
    }

    /// Returns `true` and consumes the interrupted token iff `owner` owned active
    /// playback when the interruption began (and no other owner claimed playback since).
    /// Explicit pause during an interruption cancels the resume
    /// right for that owner (F19).
    func cancelInterruptionResume(for owner: Owner) {
        if interruptedOwner == owner {
            interruptedOwner = .none
        }
    }

    func consumeResumePermission(for owner: Owner, shouldResume: Bool) -> Bool {
        guard interruptedOwner == owner else { return false }
        interruptedOwner = .none
        return shouldResume && (activeOwner == owner || activeOwner == .none)
    }

    func resetForTesting() {
        activeOwner = .none
        interruptedOwner = .none
    }
}

/// Playback engine: AVAudioPlayer plus lock-screen / Control Centre
/// controls (MPNowPlayingInfoCenter + MPRemoteCommandCenter), playback
/// speed, 15-second skips, scrubbing, a play-next queue, a sleep timer,
/// and per-clip resume positions. Requires the `audio` background mode
/// (set in PocketVoice/Info.plist) for background playback.
@Observable
@MainActor
final class AudioPlayer: NSObject {
    struct QueueItem: Identifiable, Equatable {
        let id = UUID()
        var url: URL
        var key: String
        var title: String
        var subtitle: String?
        var text: String? = nil
        var preferredRate: Float? = nil
        var paragraphTimings: [ParagraphTiming]? = nil
    }

    private(set) var isPlaying = false
    private(set) var playingKey: String?
    private(set) var nowPlayingTitle: String?
    private(set) var nowPlayingSubtitle: String?
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    private(set) var queue: [QueueItem] = [] {
        didSet { updateRemoteCommandAvailability() }
    }
    var playbackRate: Float = 1.0 { // 0.5x-4x, pitch-corrected
        didSet {
            // Non-finite rates must clamp, not recurse: NaN != NaN
            // made the clamp assignment re-enter didSet forever.
            let clamped = playbackRate.isFinite
                ? min(max(0.5, playbackRate), 4.0) : 1.0
            if clamped != playbackRate {
                playbackRate = clamped
                return
            }
            guard !suppressRateRestart else { return }
            let previousRate = oldValue.isFinite
                ? min(max(0.5, oldValue), 4.0) : 1.0
            flushListeningClock(keepRunning: isPlaying, rate: previousRate)
            // AVAudioPlayer caps at 2x; above that an AVAudioEngine +
            // AVAudioUnitTimePitch path keeps pitch corrected up to 4x.
            let needsEngine = playbackRate > 2
            if let item = currentItem, (player != nil || engine != nil), (engine != nil) != needsEngine {
                let position = playbackTime(atRate: previousRate)
                let wasPlaying = isPlaying
                pendingText = item.text
                pendingParagraphTimings = item.paragraphTimings
                if wasPlaying {
                    // Restart failure stays on this item; it must not
                    // silently fall through to the next queued clip.
                    _ = start(item, startAt: position, autoPlay: true)
                } else {
                    _ = start(item, startAt: position, autoPlay: false)
                }
                return
            } else if engine != nil {
                engineOffset = playbackTime(atRate: previousRate)
                currentTime = engineOffset
                if isPlaying { engineStartedAt = Date() }
                timePitch?.rate = playbackRate
            } else {
                player?.rate = min(playbackRate, 2.0)
            }
            if player != nil || engine != nil {
                updateNowPlayingInfo()
            }
        }
    }
    private(set) var sleepTimerEndsAt: Date?
    private(set) var sleepAtEndOfClip = false
    var isSleepTimerActive: Bool { sleepTimerEndsAt != nil || sleepAtEndOfClip }
    /// Estimated sentence start times (weighted by sentence length and punctuation),
    /// set when the clip text is known; enables prev/next-sentence seek.
    private(set) var sentenceStartTimes: [TimeInterval] = []
    /// Active transcript text for the currently loaded item (used by PlayerView).
    private(set) var activeText: String?
    /// Measured per-paragraph bounds (`0...1`) when available for the active item.
    private(set) var activeParagraphTimings: [ParagraphTiming]?
    var errorMessage: String?

    var currentURL: URL? { currentItem?.url }

    /// Called periodically with (key, position, force) so the library can persist
    /// resume positions. Wired up by AppState.
    @ObservationIgnored var onPositionUpdate: ((String, TimeInterval, Bool) -> Void)?
    @ObservationIgnored var onListeningSeconds: ((Double) -> Void)?
    /// Called when a clip finishes playing naturally so completion state persists.
    @ObservationIgnored var onClipFinished: ((String) -> Void)?
    /// Called after playback stops explicitly for a clip (key).
    @ObservationIgnored var onClipStopped: ((String) -> Void)?
    /// Called immediately before activating playback so live streaming stops cleanly.
    @ObservationIgnored var onWillStartPlayback: (() -> Void)?
    /// Called on remote play/toggle commands when no AVAudioPlayer is loaded; returns true if handled.
    @ObservationIgnored var onRemotePlayFallback: (() -> Bool)?
    /// Called on remote pause/toggle commands when no AVAudioPlayer is loaded; returns true if handled.
    @ObservationIgnored var onRemotePauseFallback: (() -> Bool)?

    /// Commands the LiveReader can consume from the lock screen /
    /// Control Centre / headset. `AudioPlayer` stays the single owner
    /// of the `MPRemoteCommandCenter` targets (registering a second set
    /// in the reader would double-fire play/pause and let next-track
    /// stop the session); while a reader handler is installed it gets
    /// first refusal on every command.
    enum ReaderRemoteAction {
        case play
        case pause
        case togglePlayPause
        case nextTrack
        case previousTrack
        case skipForward(seconds: Double)
        case skipBackward(seconds: Double)
        case changePosition(seconds: Double)
        case changeRate(Float)
    }

    @ObservationIgnored var readerRemoteHandler: ((ReaderRemoteAction) -> Bool)? {
        didSet { updateRemoteCommandAvailability() }
    }

    // MARK: - Preview restore coordinator
    //
    // Every short preview (voice picker, Voices, Studio, designed
    // audition, clone window/test, pronunciation, phrase board,
    // onboarding, reader quick-preview) plays through this player.
    // Before this coordinator a preview was an ordinary direct play:
    // it cleared the clip queue, replaced the loaded clip, and (via
    // `onWillStartPlayback`) stopped the live reader/stream outright;
    // preview-end then cleared Now Playing with nothing restored.
    // Now the first preview snapshots the interrupted clip + queue +
    // position + rate + sleep timer, AppState pauses (never stops)
    // the reader/stream via `onPreviewWillStart`, and preview
    // finish/stop/error restores the snapshot and lets AppState
    // resume/republish the reader/stream via `onPreviewDidEnd`.
    // A deliberate non-preview play discards the snapshot instead
    // (`onPreviewDiscarded`): the new playback is the user's intent,
    // so the interrupted state must not resurrect afterwards.

    /// Called once, before the first preview of a run starts, so the
    /// host can snapshot + pause the reader/stream. Not called when
    /// one preview replaces another.
    @ObservationIgnored var onPreviewWillStart: (() -> Void)?
    /// Called after a preview ends and any clip snapshot has been
    /// restored. `restoredClip` is true when a clip item is loaded
    /// again (playing or paused exactly as it was).
    @ObservationIgnored var onPreviewDidEnd: ((_ restoredClip: Bool) -> Void)?
    /// Called when a non-preview playback supersedes a preview, so
    /// the host drops its reader/stream restore snapshot.
    @ObservationIgnored var onPreviewDiscarded: (() -> Void)?

    private struct PreviewSnapshot {
        var item: QueueItem?
        var queue: [QueueItem]
        var position: TimeInterval
        var wasPlaying: Bool
        var rate: Float
        var sleepEndsAt: Date?
        var sleepAtEndOfClip: Bool
    }

    @ObservationIgnored private var previewSnapshot: PreviewSnapshot?
    /// True while `endPreview` restarts the interrupted clip: that
    /// restart is a restore, not a new clip play, so it must not
    /// fire `onWillStartPlayback` (which stops reader/stream).
    @ObservationIgnored private var isRestoringPreviewSnapshot = false
    /// True when the last preview-end restored paused (route loss /
    /// sleep expiry / sleep deadline passed during preview, F15);
    /// the host reads this in `onPreviewDidEnd` and restores the
    /// reader/stream paused too instead of resuming past it.
    private(set) var lastPreviewRestoreWasPaused = false
    /// True from the first preview of a run until it ends or is
    /// superseded, including while a replacement preview is being
    /// synthesised between two preview plays.
    private(set) var isPreviewActive = false

    /// Preview identity is by key prefix: every preview surface
    /// already keys its playback distinctly from library clips
    /// (UUID keys) and Speak (`speak-preview`, a main playback).
    nonisolated static func isPreviewKey(_ key: String?) -> Bool {
        guard let key else { return false }
        let prefixes = [
            "voice-preview-", "designed-audition-", "studio-preview-",
            "pronunciation-preview-", "phrase-", "onboarding-voice-",
            "onboarding-sample",
        ]
        if prefixes.contains(where: { key.hasPrefix($0) }) { return true }
        return key == "clone-preview" || key == "clone-ready-test"
    }

    var isPreviewPlaying: Bool {
        isPreviewActive && Self.isPreviewKey(playingKey)
    }

    private func beginPreviewIfNeeded() {
        guard !isPreviewActive else { return }
        let interruptedItem = Self.isPreviewKey(currentItem?.key) ? nil : currentItem
        previewSnapshot = PreviewSnapshot(
            item: interruptedItem,
            queue: queue,
            position: interruptedItem == nil ? 0 : currentPlaybackTime,
            wasPlaying: interruptedItem != nil && isPlaying,
            rate: playbackRate,
            sleepEndsAt: sleepTimerEndsAt,
            sleepAtEndOfClip: sleepAtEndOfClip
        )
        isPreviewActive = true
        if interruptedItem != nil {
            reportPosition(force: true)
        }
        onPreviewWillStart?()
    }

    /// Drops the restore snapshot without restoring (a deliberate
    /// non-preview playback superseded the preview).
    func discardPreviewRestore() {
        guard isPreviewActive else { return }
        isPreviewActive = false
        previewSnapshot = nil
        onPreviewDiscarded?()
    }

    /// A clip deleted/converted while its restore snapshot is held
    /// must not be resurrected at preview-end.
    func discardPreviewRestoreItem(key: String) {
        guard var snapshot = previewSnapshot else { return }
        if snapshot.item?.key == key {
            snapshot.item = nil
            snapshot.wasPlaying = false
            snapshot.position = 0
        }
        snapshot.queue.removeAll { $0.key == key }
        previewSnapshot = snapshot
        queue.removeAll { $0.key == key }
    }

    /// Ends the preview run: stops preview audio, restores the
    /// interrupted clip/queue/position/rate/sleep exactly as they
    /// were, then hands reader/stream restore to the host. When
    /// nothing was interrupted this is a plain stop that clears
    /// Now Playing. Idempotent.
    func endPreview(restoringPaused: Bool = false) {
        guard isPreviewActive else { return }
        var snapshot = previewSnapshot
        // Sleep deadline passed while the preview played: the
        // restored clip must not play past it (F15).
        let sleepDeadlinePassed = snapshot?.sleepEndsAt.map { $0 <= Date() } ?? false
        let restorePaused = restoringPaused || sleepDeadlinePassed
        lastPreviewRestoreWasPaused = restorePaused
        if restorePaused {
            snapshot?.wasPlaying = false
            if sleepDeadlinePassed {
                snapshot?.sleepEndsAt = nil
            }
        }
        isPreviewActive = false
        previewSnapshot = nil
        flushListeningClock(keepRunning: false)
        player?.stop(); player = nil
        stopEngine()
        stopProgressTimer()
        pendingEngineFinish = false
        pausedAt = nil
        wasPlayingBeforeInterruption = false
        // Release preview ownership without clearing Now Playing or
        // deactivating the session yet: the restored owner (clip,
        // reader, or stream) republishes/claims below, and only a
        // restore-to-nothing clears.
        _ = AudioOwnership.shared.release(
            .preview, deactivateSession: false, clearNowPlaying: false)

        var restoredClip = false
        if let snapshot {
            queue = snapshot.queue
            // Restore rate/sleep before starting the clip so the
            // restored playback uses them from the first frame.
            suppressRateRestart = true
            playbackRate = snapshot.rate
            suppressRateRestart = false
            if let ends = snapshot.sleepEndsAt {
                let remaining = ends.timeIntervalSinceNow
                if remaining > 0 {
                    setSleepTimer(minutes: max(1, Int((remaining / 60).rounded(.up))))
                    sleepTimerEndsAt = ends
                }
            } else {
                // A sleep timer set *during* the preview belongs to
                // the preview; it must not carry over and pause the
                // restored clip.
                setSleepTimer(minutes: nil)
            }
            // After setSleepTimer, which clears this flag.
            sleepAtEndOfClip = snapshot.sleepAtEndOfClip
            isRestoringPreviewSnapshot = true
            if let item = snapshot.item {
                if !snapshot.wasPlaying {
                    // Paused restore does not activate the session,
                    // but ownership/Now Playing return to the clip.
                    AudioOwnership.shared.claim(.audioPlayer)
                }
                pendingText = item.text
                pendingParagraphTimings = item.paragraphTimings
                if start(item, startAt: snapshot.position,
                         autoPlay: snapshot.wasPlaying) {
                    restoredClip = true
                } else if snapshot.wasPlaying, !queue.isEmpty {
                    // Interrupted clip vanished during the preview
                    // (deleted/download removed): advance to the
                    // queued clip instead of dead-ending.
                    let next = queue.removeFirst()
                    pendingText = next.text
                    pendingParagraphTimings = next.paragraphTimings
                    restoredClip = start(next, startAt: 0, autoPlay: true)
                }
            }
            isRestoringPreviewSnapshot = false
            if !restoredClip {
                currentItem = nil
                pendingText = nil
                pendingParagraphTimings = nil
                activeText = nil
                activeParagraphTimings = nil
                isPlaying = false
                playingKey = nil
                nowPlayingTitle = nil
                nowPlayingSubtitle = nil
                currentTime = 0
                duration = 0
                sentenceStartTimes = []
            }
        }
        onPreviewDidEnd?(restoredClip)
        if !restoredClip,
           AudioOwnership.shared.activeOwner == .none {
            // Nothing restored and the host did not reclaim Now
            // Playing for a reader/stream: clear the preview's
            // metadata and deactivate, as a plain stop would.
            _ = AudioOwnership.shared.release(
                .audioPlayer, deactivateSession: true, clearNowPlaying: true)
            AudioOwnership.shared.clearNowPlayingHandler()
            AudioOwnership.shared.deactivateSessionHandler()
        }
        updateRemoteCommandAvailability()
    }

    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var engineNode: AVAudioPlayerNode?
    @ObservationIgnored private var timePitch: AVAudioUnitTimePitch?
    @ObservationIgnored private var engineOffset: TimeInterval = 0
    @ObservationIgnored private var engineStartedAt: Date?
    @ObservationIgnored private var engineGeneration = 0
    @ObservationIgnored private var suppressRateRestart = false
    @ObservationIgnored private var uiUpdatesPaused = false
    @ObservationIgnored private var listeningAnchorDate: Date?
    var currentPlaybackTime: TimeInterval {
        playbackTime(atRate: playbackRate)
    }

    private func playbackTime(atRate rate: Float) -> TimeInterval {
        if engine != nil {
            guard isPlaying, let engineStartedAt else { return engineOffset }
            return min(duration, engineOffset + Date().timeIntervalSince(engineStartedAt) * Double(rate))
        }
        return player?.currentTime ?? currentTime
    }
    @ObservationIgnored private var pendingText: String?
    @ObservationIgnored private var pendingParagraphTimings: [ParagraphTiming]?
    @ObservationIgnored private var currentItem: QueueItem?
    @ObservationIgnored private var progressTimer: Timer?
    @ObservationIgnored private var sleepTimer: Timer?
    @ObservationIgnored private var sleepLastTickAt: Date?
    @ObservationIgnored private var lastReportedSecond = -1
    @ObservationIgnored private var wasPlayingBeforeInterruption = false
    @ObservationIgnored private var sessionObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var remoteTargets: [(MPRemoteCommand, Any)] = []
    @ObservationIgnored private var pausedAt: Date?
    @ObservationIgnored private var pendingEngineFinish = false

    override init() {
        super.init()
        configureRemoteCommands()
        observeAudioSession()
        updateRemoteCommandAvailability()
    }

    deinit {
        progressTimer?.invalidate()
        sleepTimer?.invalidate()
        player?.stop()
        engineNode?.stop()
        engine?.stop()
        for observer in sessionObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        for (command, target) in remoteTargets {
            command.removeTarget(target)
        }
    }

    // MARK: - Playback

    /// A queue/play target is only usable if the file exists, is a regular
    /// non-empty file, and AVFoundation can open it with frames to play.
    /// Checking up front lets the queue skip missing/corrupt clips instead
    /// of stalling on them.
    nonisolated static func isPlayableFile(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values?.isRegularFile == true, (values?.fileSize ?? 0) > 0,
              let file = try? AVAudioFile(forReading: url) else {
            return false
        }
        return file.length > 0 && file.processingFormat.sampleRate > 0
    }

    func play(
        url: URL,
        key: String? = nil,
        title: String? = nil,
        subtitle: String? = nil,
        startAt: TimeInterval = 0,
        text: String? = nil,
        preferredRate: Float? = nil,
        paragraphTimings: [ParagraphTiming]? = nil
    ) {
        let item = QueueItem(
            url: url,
            key: key ?? url.absoluteString,
            title: title ?? "Pocket Reader",
            subtitle: subtitle,
            text: text,
            preferredRate: preferredRate,
            paragraphTimings: paragraphTimings
        )
        if Self.isPreviewKey(item.key) {
            // Preview: snapshot + pause the interrupted owner, keep
            // the clip queue intact for restore, and never let a
            // failed preview start leave the snapshot orphaned.
            guard Self.isPlayableFile(item.url) else {
                errorMessage = "\u{201C}\(item.title)\u{201D} could not be played — the audio file is missing or unreadable."
                return
            }
            beginPreviewIfNeeded()
            pendingText = text
            pendingParagraphTimings = paragraphTimings
            if let preferredRate {
                suppressRateRestart = true
                playbackRate = preferredRate
                suppressRateRestart = false
            }
            if !start(item, startAt: startAt, autoPlay: true) {
                endPreview()
            }
            return
        }
        // A deliberate non-preview play supersedes any preview: its
        // restore snapshot must not resurrect afterwards.
        discardPreviewRestore()
        // A direct play replaces the play-next queue; stale queued items
        // must not resurrect via remote-next after stop/sleep-at-end.
        clearQueue()
        pendingText = text
        pendingParagraphTimings = paragraphTimings
        if let preferredRate {
            suppressRateRestart = true
            playbackRate = preferredRate
            suppressRateRestart = false
        }
        _ = start(item, startAt: startAt, autoPlay: true)
    }

    /// Play a whole list from the beginning of the first playable item
    /// (play-all never resumes mid-clip; tapping a clip still resumes).
    /// Invalid files are dropped up front and start failures skip forward,
    /// so the queue can never stall on a missing/corrupt clip.
    /// - Returns: whether playback started, and how many items were skipped.
    @discardableResult
    func playQueue(_ items: [QueueItem]) -> (started: Bool, skipped: Int) {
        let valid = items.filter { Self.isPlayableFile($0.url) }
        var skipped = items.count - valid.count
        guard let first = valid.first else {
            clearQueue()
            // Supersede (not discard-then-stop): stop must release
            // preview ownership or Now Playing/session stay claimed
            // by a dead preview.
            stop(supersedingPreview: true)
            if !items.isEmpty {
                errorMessage = "None of these clips could be played — the audio files are missing or unreadable."
            }
            return (false, skipped)
        }
        discardPreviewRestore()
        queue = Array(valid.dropFirst())
        pendingText = first.text
        pendingParagraphTimings = first.paragraphTimings
        if let preferredRate = first.preferredRate {
            suppressRateRestart = true
            playbackRate = preferredRate
            suppressRateRestart = false
        }
        let result = startWithQueueFallback(first, startAt: 0)
        skipped += result.failures
        return (result.started, skipped)
    }

    /// Start `item`; on failure, skip to queued items until one starts.
    /// Bounded by construction: every skip removes one queue item, so at
    /// most `1 + queue.count` attempts happen and the queue is left empty
    /// (with an error) rather than orphaned if everything fails.
    private func startWithQueueFallback(
        _ item: QueueItem, startAt: TimeInterval
    ) -> (started: Bool, failures: Int) {
        var candidate = item
        var candidateStartAt = startAt
        var failures = 0
        while true {
            if start(candidate, startAt: candidateStartAt, autoPlay: true) {
                return (true, failures)
            }
            failures += 1
            guard !queue.isEmpty else { return (false, failures) }
            candidate = queue.removeFirst()
            candidateStartAt = 0
            pendingText = candidate.text
            pendingParagraphTimings = candidate.paragraphTimings
            if let preferredRate = candidate.preferredRate {
                suppressRateRestart = true
                playbackRate = preferredRate
                suppressRateRestart = false
            }
        }
    }

    func toggle(
        url: URL,
        key: String? = nil,
        title: String? = nil,
        subtitle: String? = nil,
        startAt: TimeInterval = 0,
        text: String? = nil,
        preferredRate: Float? = nil,
        paragraphTimings: [ParagraphTiming]? = nil
    ) {
        let resolvedKey = key ?? url.absoluteString
        if playingKey == resolvedKey, currentItem?.url == url,
           (player != nil || engine != nil) {
            if isPlaying { pause() } else { resume() }
        } else {
            play(
                url: url,
                key: resolvedKey,
                title: title,
                subtitle: subtitle,
                startAt: startAt,
                text: text,
                preferredRate: preferredRate,
                paragraphTimings: paragraphTimings
            )
        }
    }

    /// Seamlessly re-keys the active item (e.g. after saving a Speak preview to Library)
    /// without stopping audio playback so bookmarks and resume persistence unlock immediately.
    func handoffKey(to newKey: String, url: URL? = nil, paragraphTimings: [ParagraphTiming]? = nil) {
        guard var item = currentItem else { return }
        item.key = newKey
        if let url { item.url = url }
        if let paragraphTimings {
            item.paragraphTimings = paragraphTimings
            pendingParagraphTimings = paragraphTimings
            activeParagraphTimings = paragraphTimings
            sentenceStartTimes = SentenceTiming.startTimes(
                text: activeText,
                duration: duration,
                paragraphTimings: paragraphTimings
            )
        }
        pendingText = item.text
        currentItem = item
        playingKey = newKey
        reportPosition(force: true)
        updateNowPlayingInfo()
    }

    private func activatePlaybackSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio)
        try session.setActive(true)
        AudioOwnership.shared.claim(isPreviewActive ? .preview : .audioPlayer)
    }

    @discardableResult
    private func start(_ item: QueueItem, startAt: TimeInterval, autoPlay: Bool = true) -> Bool {
        // Validate and persist the outgoing position before destroying
        // previous (possibly paused) playback.
        guard Self.isPlayableFile(item.url) else {
            errorMessage = "\u{201C}\(item.title)\u{201D} could not be played — the audio file is missing or unreadable."
            return false
        }
        if playingKey != nil, playingKey != item.key {
            reportPosition(force: true)
        }
        pendingEngineFinish = false
        // Preview starts pause the reader/stream via the restore
        // coordinator; the ordinary clip-start hook stops them.
        if autoPlay, !Self.isPreviewKey(item.key),
           !isRestoringPreviewSnapshot { onWillStartPlayback?() }
        stopEngine()
        player?.stop(); player = nil
        if playbackRate > 2 {
            return startEngine(item, startAt: startAt, autoPlay: autoPlay)
        }
        do {
            if autoPlay { try activatePlaybackSession() }

            let player = try AVAudioPlayer(contentsOf: item.url)
            player.delegate = self
            player.enableRate = true
            player.rate = min(playbackRate, 2.0)
            if startAt > 0.25, startAt < player.duration - 0.25 {
                player.currentTime = startAt
            }
            if autoPlay {
                guard player.play() else {
                    clearPlaybackStateAfterFailure()
                    errorMessage = "Playback could not start."
                    return false
                }
            } else {
                player.prepareToPlay()
            }
            errorMessage = nil
            self.player = player
            currentItem = item
            isPlaying = autoPlay
            playingKey = item.key
            nowPlayingTitle = item.title
            nowPlayingSubtitle = item.subtitle
            duration = player.duration
            activeText = pendingText
            activeParagraphTimings = pendingParagraphTimings
            sentenceStartTimes = SentenceTiming.startTimes(
                text: pendingText,
                duration: player.duration,
                paragraphTimings: pendingParagraphTimings
            )
            currentTime = player.currentTime
            lastReportedSecond = -1
            updateSleepFade()
            if autoPlay {
                beginListeningClock()
                startProgressTimer()
            } else {
                stopProgressTimer()
            }
            updateNowPlayingInfo()
            return true
        } catch {
            clearPlaybackStateAfterFailure()
            errorMessage = "Playback failed: \(error.localizedDescription)"
            return false
        }
    }

    @discardableResult
    private func startEngine(_ item: QueueItem, startAt: TimeInterval, autoPlay: Bool = true) -> Bool {
        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        do {
            if autoPlay { try activatePlaybackSession() }
            let file = try AVAudioFile(forReading: item.url)
            let totalFrames = file.length
            let sampleRate = file.processingFormat.sampleRate
            guard totalFrames > 0, sampleRate > 0 else {
                clearPlaybackStateAfterFailure()
                errorMessage = "This audio file is empty."
                return false
            }
            let pitch = AVAudioUnitTimePitch()
            pitch.rate = playbackRate
            pitch.pitch = 0
            engine.attach(node); engine.attach(pitch)
            engine.connect(node, to: pitch, format: file.processingFormat)
            engine.connect(pitch, to: engine.mainMixerNode, format: file.processingFormat)
            if autoPlay { try engine.start() }
            let totalDuration = Double(totalFrames) / sampleRate
            let clampedStartAt = min(max(0, startAt), max(0, totalDuration - 0.25))
            let startFrame = min(AVAudioFramePosition(clampedStartAt * sampleRate), totalFrames - 1)
            guard let frames = AVAudioFrameCount(exactly: totalFrames - startFrame), frames > 0 else {
                node.stop(); engine.stop()
                clearPlaybackStateAfterFailure()
                errorMessage = "This audio file is empty."
                return false
            }
            engineGeneration += 1
            let generation = engineGeneration
            node.scheduleSegment(file, startingFrame: startFrame, frameCount: frames, at: nil, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.engineGeneration == generation else { return }
                    if self.isPlaying {
                        self.finishPlayback()
                    } else {
                        // Completion dropped while paused exactly at the
                        // end left resume playing silence forever.
                        self.pendingEngineFinish = true
                    }
                }
            }
            self.engine = engine; engineNode = node; timePitch = pitch
            engineOffset = Double(startFrame) / sampleRate
            engineStartedAt = autoPlay ? Date() : nil
            currentItem = item; isPlaying = autoPlay; playingKey = item.key
            nowPlayingTitle = item.title; nowPlayingSubtitle = item.subtitle
            duration = totalDuration
            activeText = pendingText
            activeParagraphTimings = pendingParagraphTimings
            sentenceStartTimes = SentenceTiming.startTimes(
                text: pendingText,
                duration: totalDuration,
                paragraphTimings: pendingParagraphTimings
            )
            currentTime = engineOffset; lastReportedSecond = -1
            errorMessage = nil
            updateSleepFade()
            if autoPlay {
                node.play()
                beginListeningClock()
                startProgressTimer()
            } else {
                stopProgressTimer()
            }
            updateNowPlayingInfo()
            return true
        } catch {
            node.stop(); engine.stop()
            clearPlaybackStateAfterFailure()
            errorMessage = "Playback failed: \(error.localizedDescription)"
            return false
        }
    }

    private func clearPlaybackStateAfterFailure() {
        flushListeningClock(keepRunning: false)
        stopEngine()
        player?.stop(); player = nil
        currentItem = nil
        pendingText = nil
        pendingParagraphTimings = nil
        activeText = nil
        activeParagraphTimings = nil
        isPlaying = false
        playingKey = nil
        nowPlayingTitle = nil
        nowPlayingSubtitle = nil
        currentTime = 0
        duration = 0
        sentenceStartTimes = []
        stopProgressTimer()
        if isPreviewActive {
            // Preview start/resume failed: restore the interrupted
            // owner instead of clearing its Now Playing.
            endPreview()
        } else {
            // A superseding non-preview play that fails after
            // discardPreviewRestore() still holds .preview
            // ownership; release whichever owner is actually held
            // (owner-guarded, so only one can succeed).
            if !AudioOwnership.shared.release(.audioPlayer, deactivateSession: true, clearNowPlaying: true) {
                _ = AudioOwnership.shared.release(.preview, deactivateSession: true, clearNowPlaying: true)
            }
        }
    }

    private func stopEngine() {
        engineGeneration += 1
        engineNode?.stop(); engine?.stop()
        engine = nil; engineNode = nil; timePitch = nil; engineStartedAt = nil
    }

    private func finishPlayback() {
        if isPreviewActive {
            // Preview-end restores the interrupted clip/reader/
            // stream; it must not advance the clip queue, consume
            // sleep-at-end-of-clip, or clear Now Playing.
            endPreview()
            return
        }
        flushListeningClock(keepRunning: false)
        if let key = playingKey {
            onPositionUpdate?(key, 0, true)
            onClipFinished?(key)
        }
        if sleepAtEndOfClip {
            sleepAtEndOfClip = false
            stop(persistPosition: false)
        } else if queue.isEmpty {
            stop(persistPosition: false)
        } else {
            playNextInQueue()
        }
    }

    func resume() {
        guard !isPlaying else { return }
        if pendingEngineFinish
            || (engine != nil && duration > 0 && currentPlaybackTime >= duration - 0.05) {
            pendingEngineFinish = false
            finishPlayback()
            return
        }
        let pausedDuration = pausedAt.map { Date().timeIntervalSince($0) } ?? 0
        pausedAt = nil
        let rewind = SmartRewindPolicy.rewindSeconds(pausedDuration: pausedDuration, currentPosition: currentPlaybackTime)
        if rewind > 0 {
            let target = max(0, currentPlaybackTime - rewind)
            seek(to: target)
        }
        if engine != nil, let node = engineNode {
            if !isPreviewActive { onWillStartPlayback?() }
            do {
                try activatePlaybackSession()
                if engine?.isRunning != true { try engine?.start() }
                timePitch?.rate = playbackRate
                updateSleepFade()
                node.play(); engineStartedAt = Date(); isPlaying = true
                beginListeningClock()
                errorMessage = nil; startProgressTimer(); updateNowPlayingInfo()
            } catch { errorMessage = "Playback could not resume: \(error.localizedDescription)"; isPlaying = false }
            return
        }
        guard let player else {
            if let item = currentItem {
                pendingText = activeText
                pendingParagraphTimings = activeParagraphTimings
                _ = start(item, startAt: currentTime, autoPlay: true)
            }
            return
        }
        if !isPreviewActive { onWillStartPlayback?() }
        do {
            try activatePlaybackSession()
            player.rate = min(playbackRate, 2.0)
            updateSleepFade()
            guard player.play() else {
                errorMessage = "Playback could not resume."
                isPlaying = false
                return
            }
            errorMessage = nil
            isPlaying = true
            beginListeningClock()
            startProgressTimer()
            updateNowPlayingInfo()
        } catch {
            errorMessage = "Playback could not resume: \(error.localizedDescription)"
            isPlaying = false
        }
    }

    func pause() {
        pause(clearingInterruptionResume: true)
    }

    /// Explicit pause clears interruption-resume (F19, mirroring
    /// LiveReaderPlayer); only the interruption's own pause keeps it.
    private func pause(clearingInterruptionResume: Bool) {
        if clearingInterruptionResume {
            wasPlayingBeforeInterruption = false
            AudioOwnership.shared.cancelInterruptionResume(
                for: isPreviewActive ? .preview : .audioPlayer)
        }
        flushListeningClock(keepRunning: false)
        pausedAt = Date()
        if engine != nil {
            engineOffset = currentPlaybackTime; engineStartedAt = nil; engineNode?.pause()
            currentTime = engineOffset
        }
        player?.pause()
        isPlaying = false
        stopProgressTimer()
        reportPosition(force: true)
        updateNowPlayingInfo()
    }

    /// `supersedingPreview` is for a new owner taking over (fresh
    /// reader session, recorder, play-all): the preview and its
    /// restore snapshot are discarded instead of restored into the
    /// new owner's playback.
    func stop(persistPosition: Bool = true, supersedingPreview: Bool = false) {
        if isPreviewActive {
            if supersedingPreview {
                discardPreviewRestore()
            } else {
                endPreview()
                return
            }
        }
        clearQueue()
        pendingEngineFinish = false
        pausedAt = nil
        let stoppedKey = playingKey
        flushListeningClock(keepRunning: false)
        if persistPosition {
            reportPosition(force: true)
        }
        player?.stop()
        player = nil
        stopEngine()
        currentItem = nil
        pendingText = nil
        pendingParagraphTimings = nil
        activeText = nil
        activeParagraphTimings = nil
        isPlaying = false
        playingKey = nil
        nowPlayingTitle = nil
        nowPlayingSubtitle = nil
        currentTime = 0
        duration = 0
        sentenceStartTimes = []
        wasPlayingBeforeInterruption = false
        stopProgressTimer()
        setSleepTimer(minutes: nil)
        _ = AudioOwnership.shared.release(.audioPlayer, deactivateSession: true, clearNowPlaying: true)
        if let stoppedKey {
            onClipStopped?(stoppedKey)
        }
    }

    func seek(to time: TimeInterval) {
        flushListeningClock(keepRunning: false)
        let safeTime = time.isFinite ? min(max(0, time), duration) : 0
        if engine != nil, let item = currentItem {
            if duration > 0, safeTime >= duration - 0.05 {
                if isPlaying {
                    finishPlayback()
                } else {
                    engineOffset = duration
                    currentTime = duration
                    reportPosition(force: true)
                    updateNowPlayingInfo()
                }
                return
            }
            let wasPlaying = isPlaying
            if wasPlaying {
                _ = start(item, startAt: safeTime, autoPlay: true)
            } else {
                _ = start(item, startAt: safeTime, autoPlay: false)
            }
            if player != nil || engine != nil {
                reportPosition(force: true)
                updateNowPlayingInfo()
            }
            return
        }
        guard let player else { return }
        player.currentTime = min(max(0, safeTime), player.duration)
        currentTime = player.currentTime
        if isPlaying { beginListeningClock() }
        reportPosition(force: true)
        updateNowPlayingInfo()
    }

    func skip(by seconds: TimeInterval) {
        let base = currentPlaybackTime
        seek(to: base + seconds)
    }

    /// Seek to the previous sentence start (or restart current sentence
    /// if more than 2s into it). Falls back to 10s skip without text.
    func previousSentence() {
        guard !sentenceStartTimes.isEmpty else { skip(by: -10); return }
        let now = currentPlaybackTime
        let target = sentenceStartTimes.last(where: { $0 < now - 2 }) ?? 0
        seek(to: target)
    }

    func nextSentence() {
        guard !sentenceStartTimes.isEmpty else { skip(by: 10); return }
        let now = currentPlaybackTime
        if let target = sentenceStartTimes.first(where: { $0 > now + 0.5 }) {
            seek(to: target)
        } else {
            seek(to: duration)
        }
    }

    static func sentenceStarts(text: String?, duration: TimeInterval, paragraphTimings: [ParagraphTiming]? = nil) -> [TimeInterval] {
        SentenceTiming.startTimes(text: text, duration: duration, paragraphTimings: paragraphTimings)
    }

    // MARK: - Queue

    @discardableResult
    func playNext(_ item: QueueItem) -> Bool {
        guard Self.isPlayableFile(item.url) else {
            errorMessage = "\u{201C}\(item.title)\u{201D} could not be queued — the audio file is missing or unreadable."
            return false
        }
        queue.insert(item, at: 0)
        previewSnapshot?.queue = queue
        return true
    }

    @discardableResult
    func enqueue(_ item: QueueItem) -> Bool {
        guard Self.isPlayableFile(item.url) else {
            errorMessage = "\u{201C}\(item.title)\u{201D} could not be queued — the audio file is missing or unreadable."
            return false
        }
        queue.append(item)
        previewSnapshot?.queue = queue
        return true
    }

    func removeFromQueue(_ item: QueueItem) {
        queue.removeAll { $0.id == item.id }
        previewSnapshot?.queue.removeAll { $0.id == item.id }
    }

    func removeFromQueue(key: String) {
        queue.removeAll { $0.key == key }
        previewSnapshot?.queue.removeAll { $0.key == key }
    }

    func clearQueue() {
        queue.removeAll()
        previewSnapshot?.queue.removeAll()
    }

    func moveQueueItem(fromOffsets source: IndexSet, toOffset destination: Int) {
        let validOffsets = source.filter { queue.indices.contains($0) }.sorted()
        guard !validOffsets.isEmpty else { return }
        let moved = validOffsets.map { queue[$0] }
        let adjustedDestination = max(
            0,
            min(queue.count - moved.count, destination - validOffsets.filter { $0 < destination }.count)
        )
        for index in validOffsets.reversed() {
            queue.remove(at: index)
        }
        queue.insert(contentsOf: moved, at: adjustedDestination)
        previewSnapshot?.queue = queue
    }

    func jumpToQueueItem(_ item: QueueItem) {
        // Validate first: discarding the preview snapshot for a
        // stale queue item orphaned the still-playing preview
        // (finish no longer restored the interrupted owner).
        guard let index = queue.firstIndex(where: { $0.id == item.id }) else { return }
        // Jumping to a queued clip is a deliberate non-preview play.
        discardPreviewRestore()
        let target = queue.remove(at: index)
        pendingText = target.text
        pendingParagraphTimings = target.paragraphTimings
        if let preferredRate = target.preferredRate {
            suppressRateRestart = true
            playbackRate = preferredRate
            suppressRateRestart = false
        }
        _ = startWithQueueFallback(target, startAt: 0)
    }

    func playNextInQueue() {
        if isPreviewActive {
            endPreview()
            return
        }
        guard !queue.isEmpty else {
            stop()
            return
        }
        let next = queue.removeFirst()
        pendingText = next.text
        pendingParagraphTimings = next.paragraphTimings
        if let preferredRate = next.preferredRate {
            suppressRateRestart = true
            playbackRate = preferredRate
            suppressRateRestart = false
        }
        _ = startWithQueueFallback(next, startAt: 0)
    }

    // MARK: - Sleep timer

    func setSleepTimer(minutes: Int?) {
        sleepTimer?.invalidate()
        sleepTimer = nil
        sleepTimerEndsAt = nil
        sleepLastTickAt = nil
        sleepAtEndOfClip = false
        player?.volume = 1
        engine?.mainMixerNode.outputVolume = 1
        guard let minutes, minutes > 0 else { return }
        let ends = Date().addingTimeInterval(TimeInterval(minutes) * 60)
        sleepTimerEndsAt = ends
        sleepLastTickAt = Date()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, var ends = self.sleepTimerEndsAt else { return }
                let now = Date()
                // Sleep time is banked while paused (matrix): shift
                // the deadline by the paused interval instead of
                // collapsing the remainder to ~1 s, which expired
                // almost immediately on resume after a long pause
                // (and faded volume to near-zero meanwhile).
                if !self.isPlaying, let lastTick = self.sleepLastTickAt {
                    ends = ends.addingTimeInterval(max(0, now.timeIntervalSince(lastTick)))
                    self.sleepTimerEndsAt = ends
                }
                self.sleepLastTickAt = now
                self.updateSleepFade()
                guard now >= ends, self.isPlaying else { return }
                self.handleSleepTimerExpiry()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        sleepTimer = timer
    }

    /// Sleep expiry. During a preview it ends the preview through
    /// the normal restore path, paused (F15): pausing the preview
    /// alone stranded the snapshot, and a later preview-end
    /// resumed the interrupted clip past the sleep deadline.
    func handleSleepTimerExpiry() {
        if isPreviewActive {
            previewSnapshot?.sleepEndsAt = nil
            setSleepTimer(minutes: nil)
            endPreview(restoringPaused: true)
            return
        }
        pause()
        setSleepTimer(minutes: nil)
    }

    /// Route loss (headphones unplugged). During a preview, end
    /// it through the restore path paused (F15) instead of
    /// pausing the preview and stranding the snapshot.
    func handleRouteLoss() {
        if isPreviewActive {
            endPreview(restoringPaused: true)
            return
        }
        if isPlaying {
            pause()
        }
    }

    func setSleepAtEndOfClip(_ enabled: Bool) {
        if enabled {
            setSleepTimer(minutes: nil)
            sleepAtEndOfClip = true
        } else {
            sleepAtEndOfClip = false
        }
    }

    /// Fades volume out over the last 30 seconds of the sleep timer.
    private func updateSleepFade() {
        let volume: Float
        if let ends = sleepTimerEndsAt {
            let remaining = ends.timeIntervalSinceNow
            volume = remaining >= 30 ? 1 : max(0, Float(remaining / 30))
        } else {
            volume = 1
        }
        if let player, player.volume != volume {
            player.volume = volume
        }
        if let mixer = engine?.mainMixerNode, mixer.outputVolume != volume {
            mixer.outputVolume = volume
        }
    }

    // MARK: - Progress / resume

    /// Suspends the 0.12s UI polling timer while backgrounded to save battery.
    /// Lock Screen timing continues smoothly via `MPNowPlayingInfoCenter`.
    func setUIUpdatesPaused(_ paused: Bool) {
        uiUpdatesPaused = paused
        if paused {
            stopProgressTimer()
        } else if player != nil || engine != nil {
            currentTime = currentPlaybackTime
            flushListeningClock(keepRunning: isPlaying)
            updateSleepFade()
            if isPlaying {
                startProgressTimer()
            }
        }
    }

    private func startProgressTimer() {
        stopProgressTimer()
        guard !uiUpdatesPaused else { return }
        let timer = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.player != nil || self.engine != nil else { return }
                self.currentTime = self.currentPlaybackTime
                self.updateSleepFade()
                self.reportPosition(force: false)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        progressTimer = timer
    }

    private func stopProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = nil
    }

    /// Forces persistence of the active clip's resume position (e.g. on backgrounding).
    func persistCurrentPosition() {
        reportPosition(force: true)
    }

    private func beginListeningClock() {
        if listeningAnchorDate == nil {
            listeningAnchorDate = Date()
        }
    }

    private func flushListeningClock(keepRunning: Bool, rate: Float? = nil) {
        guard let anchor = listeningAnchorDate else { return }
        let now = Date()
        let wallElapsed = now.timeIntervalSince(anchor)
        if keepRunning {
            guard wallElapsed >= 1.0 else { return }
            listeningAnchorDate = now
        } else {
            listeningAnchorDate = nil
        }
        // Listening time is audio time, not wall time: scale by the
        // applied playback rate (AVAudioPlayer path caps at 2x).
        let appliedRate = rate ?? (engine != nil ? playbackRate : min(playbackRate, 2.0))
        let elapsed = wallElapsed * Double(min(max(0.5, appliedRate), 4.0))
        if elapsed > 0 {
            onListeningSeconds?(elapsed)
        }
    }

    private func reportPosition(force: Bool) {
        flushListeningClock(keepRunning: isPlaying)
        guard let key = playingKey, player != nil || engine != nil else { return }
        let position = currentPlaybackTime
        let second = Int(position)
        guard force || second != lastReportedSecond else { return }
        lastReportedSecond = second
        onPositionUpdate?(key, position, force)
    }

    // MARK: - Audio session notifications

    func handleAudioInterruptionBegan() {
        let wasPlaying = isPlaying
        if isPlaying {
            pause(clearingInterruptionResume: false)
        }
        AudioOwnership.shared.beginInterruption(
            for: isPreviewActive ? .preview : .audioPlayer,
            wasPlaying: wasPlaying)
        if !wasPlayingBeforeInterruption {
            wasPlayingBeforeInterruption = wasPlaying
        }
    }

    func handleAudioInterruptionEnded(shouldResume: Bool) {
        let allowed = AudioOwnership.shared.consumeResumePermission(
            for: isPreviewActive ? .preview : .audioPlayer,
            shouldResume: shouldResume)
        if allowed && wasPlayingBeforeInterruption {
            resume()
        }
        wasPlayingBeforeInterruption = false
    }

    var wasPlayingBeforeInterruptionForTesting: Bool {
        wasPlayingBeforeInterruption
    }

    /// Test seam: mark a preview active with a paused-clip snapshot
    /// shape for route-loss/sleep restore tests.
    func simulatePreviewActiveForTesting() {
        isPreviewActive = true
        previewSnapshot = PreviewSnapshot(
            item: nil, queue: [], position: 0, wasPlaying: true,
            rate: playbackRate, sleepEndsAt: sleepTimerEndsAt,
            sleepAtEndOfClip: false)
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
                if reason == .oldDeviceUnavailable {
                    self.handleRouteLoss()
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
                guard let self, let senderID, let engine = self.engine,
                      senderID == ObjectIdentifier(engine) else { return }
                let savedPosition = self.currentPlaybackTime
                let wasPlaying = self.isPlaying
                self.flushListeningClock(keepRunning: false)
                // Persist before teardown: reportPosition no-ops once
                // the engine is nil.
                self.reportPosition(force: true)
                self.isPlaying = false
                self.engineOffset = savedPosition
                self.currentTime = savedPosition
                self.stopProgressTimer()
                self.stopEngine()
                if let item = self.currentItem {
                    self.pendingText = self.activeText
                    self.pendingParagraphTimings = self.activeParagraphTimings
                    _ = self.start(item, startAt: savedPosition, autoPlay: wasPlaying)
                } else {
                    self.updateNowPlayingInfo()
                }
            }
        }
        sessionObservers = [interruption, routeChange, engineConfigChange]
    }

    // MARK: - Lock screen / Control Centre

    private func updateRemoteCommandAvailability() {
        let center = MPRemoteCommandCenter.shared()
        let readerActive = readerRemoteHandler != nil
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = isPreviewActive || readerActive || !queue.isEmpty
        center.previousTrackCommand.isEnabled = isPreviewActive || readerActive || player != nil || engine != nil
        center.skipForwardCommand.isEnabled = readerActive || player != nil || engine != nil
        center.skipBackwardCommand.isEnabled = readerActive || player != nil || engine != nil
        center.changePlaybackPositionCommand.isEnabled =
            readerActive || player != nil || engine != nil
        center.changePlaybackRateCommand.isEnabled =
            readerActive || player != nil || engine != nil
        center.changePlaybackRateCommand.supportedPlaybackRates =
            [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0, 3.5, 4.0].map { NSNumber(value: $0) }
    }

    private func updateNowPlayingInfo() {
        updateRemoteCommandAvailability()
        guard AudioOwnership.shared.activeOwner == .audioPlayer
                || AudioOwnership.shared.activeOwner == .preview
                || AudioOwnership.shared.activeOwner == .none else {
            return
        }
        let currentChapterTitle: String?
        if let activeText, !activeText.isEmpty, duration.isFinite, duration > 0 {
            let fraction = min(1.0, max(0.0, currentTime / duration))
            currentChapterTitle = DocumentNavigation.chapters(in: activeText)
                .last(where: { $0.fraction <= fraction })?.title
        } else {
            currentChapterTitle = nil
        }
        NowPlayingActivity.shared.update(
            title: nowPlayingTitle,
            isPlaying: isPlaying,
            elapsed: currentTime,
            duration: duration,
            clipKey: playingKey,
            subtitle: nowPlayingSubtitle,
            chapterTitle: currentChapterTitle,
            upNextTitles: Array(queue.prefix(3).map(\.title))
        )
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: nowPlayingTitle ?? "Pocket Reader",
            MPMediaItemPropertyArtist: nowPlayingSubtitle ?? "Pocket Reader",
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            // AVAudioPlayer fallback caps at 2.0x; report the applied rate.
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying
                ? Double(engine != nil ? playbackRate : min(playbackRate, 2.0)) : 0,
        ]
        info[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.audio.rawValue
        if let key = playingKey, let uuid = UUID(uuidString: key),
           let clip = AppState.shared?.libraryStore.clips.first(where: { $0.id == uuid }) {
            if let author = clip.author, !author.isEmpty {
                info[MPMediaItemPropertyArtist] = author
            }
            if let image = CoverArt.image(for: clip) {
                info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// Lock-screen/headset routing while a preview owns playback:
    /// commands act on the preview (the Now Playing item), never on
    /// the paused reader behind it. Next/previous end the preview
    /// and restore the interrupted owner. Returns true when handled.
    func handlePreviewRemote(_ action: ReaderRemoteAction) -> Bool {
        guard isPreviewActive else { return false }
        switch action {
        case .play:
            if player != nil || engine != nil { resume() }
        case .pause:
            // Explicit even when already paused by an interruption:
            // clears interruption-resume (F19).
            pause()
        case .togglePlayPause:
            if isPlaying { pause() } else if player != nil || engine != nil { resume() }
        case .nextTrack, .previousTrack:
            endPreview()
        case .skipForward(let seconds):
            skip(by: seconds)
        case .skipBackward(let seconds):
            skip(by: -seconds)
        case .changePosition(let seconds):
            seek(to: seconds)
        case .changeRate(let rate):
            playbackRate = rate
        }
        return true
    }

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        remoteTargets.append((center.playCommand, center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.handlePreviewRemote(.play) { return }
                if self.readerRemoteHandler?(.play) == true {
                    return
                }
                if self.player != nil || self.engine != nil {
                    self.resume()
                } else {
                    _ = self.onRemotePlayFallback?()
                }
            }
            return .success
        }))
        remoteTargets.append((center.pauseCommand, center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.handlePreviewRemote(.pause) { return }
                if self.readerRemoteHandler?(.pause) == true {
                    return
                }
                if self.player != nil || self.engine != nil || self.wasPlayingBeforeInterruption {
                    // Explicit pause during an interruption wins
                    // over auto-resume even though nothing is
                    // audible right now (F19).
                    self.pause()
                } else {
                    _ = self.onRemotePauseFallback?()
                }
            }
            return .success
        }))
        remoteTargets.append((center.togglePlayPauseCommand, center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.handlePreviewRemote(.togglePlayPause) { return }
                if self.readerRemoteHandler?(.togglePlayPause) == true {
                    return
                }
                if self.isPlaying {
                    self.pause()
                } else if self.player != nil || self.engine != nil {
                    self.resume()
                } else if self.onRemotePauseFallback?() != true {
                    _ = self.onRemotePlayFallback?()
                }
            }
            return .success
        }))
        center.skipForwardCommand.preferredIntervals = [15]
        remoteTargets.append((center.skipForwardCommand, center.skipForwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 15
            Task { @MainActor in
                guard let self else { return }
                if self.handlePreviewRemote(.skipForward(seconds: interval)) { return }
                if self.readerRemoteHandler?(.skipForward(seconds: interval)) == true {
                    return
                }
                self.skip(by: interval)
            }
            return .success
        }))
        center.skipBackwardCommand.preferredIntervals = [15]
        remoteTargets.append((center.skipBackwardCommand, center.skipBackwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 15
            Task { @MainActor in
                guard let self else { return }
                if self.handlePreviewRemote(.skipBackward(seconds: interval)) { return }
                if self.readerRemoteHandler?(.skipBackward(seconds: interval)) == true {
                    return
                }
                self.skip(by: -interval)
            }
            return .success
        }))
        remoteTargets.append((center.changePlaybackPositionCommand, center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = event.positionTime
            Task { @MainActor in
                guard let self else { return }
                if self.handlePreviewRemote(.changePosition(seconds: position)) { return }
                if self.readerRemoteHandler?(.changePosition(seconds: position)) == true {
                    return
                }
                self.seek(to: position)
            }
            return .success
        }))
        remoteTargets.append((center.nextTrackCommand, center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.handlePreviewRemote(.nextTrack) { return }
                if self.readerRemoteHandler?(.nextTrack) == true {
                    return
                }
                // With nothing loaded and no queue, next-track must not
                // stop() and tear down another surface's session.
                guard self.player != nil || self.engine != nil || !self.queue.isEmpty else {
                    return
                }
                self.playNextInQueue()
            }
            return .success
        }))
        remoteTargets.append((center.previousTrackCommand, center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.handlePreviewRemote(.previousTrack) { return }
                if self.readerRemoteHandler?(.previousTrack) == true {
                    return
                }
                self.previousSentence()
            }
            return .success
        }))
        remoteTargets.append((center.changePlaybackRateCommand, center.changePlaybackRateCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackRateCommandEvent else { return .commandFailed }
            let rate = event.playbackRate
            Task { @MainActor in
                guard let self else { return }
                if self.handlePreviewRemote(.changeRate(rate)) { return }
                if self.readerRemoteHandler?(.changeRate(rate)) == true {
                    return
                }
                self.playbackRate = rate
            }
            return .success
        }))
    }
}

extension AudioPlayer: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finishedID = ObjectIdentifier(player)
        Task { @MainActor in
            guard let current = self.player, ObjectIdentifier(current) == finishedID else { return }
            if self.isPreviewActive {
                if !flag { self.errorMessage = "Playback stopped unexpectedly." }
                self.endPreview()
                return
            }
            guard flag else {
                self.errorMessage = "Playback stopped unexpectedly."
                if self.queue.isEmpty {
                    self.pause()
                } else {
                    self.playNextInQueue()
                }
                return
            }
            // Finished clips resume from the start next time.
            if let key = self.playingKey {
                self.onPositionUpdate?(key, 0, true)
                self.onClipFinished?(key)
            }
            if self.sleepAtEndOfClip {
                self.sleepAtEndOfClip = false
                self.stop(persistPosition: false)
            } else if self.queue.isEmpty {
                self.stop(persistPosition: false)
            } else {
                self.playNextInQueue()
            }
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let failedID = ObjectIdentifier(player)
        Task { @MainActor in
            guard let current = self.player, ObjectIdentifier(current) == failedID else { return }
            self.errorMessage = "This audio file could not be played."
            if self.isPreviewActive {
                self.endPreview()
            } else if self.queue.isEmpty {
                self.stop(persistPosition: false)
            } else {
                self.playNextInQueue()
            }
        }
    }
}
