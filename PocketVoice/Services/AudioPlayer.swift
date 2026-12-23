import AVFoundation
import Foundation
import MediaPlayer
import Observation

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
            let clamped = min(max(0.5, playbackRate), 4.0)
            if clamped != playbackRate {
                playbackRate = clamped
                return
            }
            // AVAudioPlayer caps at 2x; above that an AVAudioEngine +
            // AVAudioUnitTimePitch path keeps pitch corrected up to 4x.
            if let item = currentItem, (oldValue > 2) != (playbackRate > 2) {
                let position = currentPlaybackTime
                let wasPlaying = isPlaying
                start(item, startAt: position)
                if !wasPlaying { pause() }
            } else {
                player?.rate = min(playbackRate, 2.0)
                timePitch?.rate = playbackRate
            }
            if player != nil || engine != nil {
                updateNowPlayingInfo()
            }
        }
    }
    private(set) var sleepTimerEndsAt: Date?
    /// Estimated sentence start times (proportional to sentence length),
    /// set when the clip text is known; enables prev/next-sentence seek.
    private(set) var sentenceStartTimes: [TimeInterval] = []
    var errorMessage: String?

    var currentURL: URL? { currentItem?.url }

    /// Called periodically with (key, position, force) so the library can persist
    /// resume positions. Wired up by AppState.
    @ObservationIgnored var onPositionUpdate: ((String, TimeInterval, Bool) -> Void)?
    /// Called immediately before activating playback so live streaming stops cleanly.
    @ObservationIgnored var onWillStartPlayback: (() -> Void)?
    /// Called on remote pause/toggle commands when no AVAudioPlayer is loaded; returns true if handled.
    @ObservationIgnored var onRemotePauseFallback: (() -> Bool)?

    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var engineNode: AVAudioPlayerNode?
    @ObservationIgnored private var timePitch: AVAudioUnitTimePitch?
    @ObservationIgnored private var engineOffset: TimeInterval = 0
    @ObservationIgnored private var engineStartedAt: Date?
    @ObservationIgnored private var engineGeneration = 0
    var currentPlaybackTime: TimeInterval {
        if engine != nil {
            guard isPlaying, let engineStartedAt else { return engineOffset }
            return min(duration, engineOffset + Date().timeIntervalSince(engineStartedAt) * Double(playbackRate))
        }
        return player?.currentTime ?? currentTime
    }
    @ObservationIgnored private var pendingText: String?
    @ObservationIgnored private var currentItem: QueueItem?
    @ObservationIgnored private var progressTimer: Timer?
    @ObservationIgnored private var sleepTimer: Timer?
    @ObservationIgnored private var lastReportedSecond = -1
    @ObservationIgnored private var wasPlayingBeforeInterruption = false
    @ObservationIgnored private var sessionObservers: [NSObjectProtocol] = []

    override init() {
        super.init()
        configureRemoteCommands()
        observeAudioSession()
        updateRemoteCommandAvailability()
    }

    deinit {
        progressTimer?.invalidate()
        sleepTimer?.invalidate()
        for observer in sessionObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - Playback

    func play(url: URL, key: String? = nil, title: String? = nil, subtitle: String? = nil, startAt: TimeInterval = 0, text: String? = nil) {
        let item = QueueItem(url: url, key: key ?? url.absoluteString, title: title ?? "PocketVoice", subtitle: subtitle)
        pendingText = text
        start(item, startAt: startAt)
    }

    func toggle(url: URL, key: String? = nil, title: String? = nil, subtitle: String? = nil, startAt: TimeInterval = 0) {
        let resolvedKey = key ?? url.absoluteString
        if playingKey == resolvedKey, currentItem?.url == url, player != nil || engine != nil {
            if isPlaying { pause() } else { resume() }
        } else {
            play(url: url, key: resolvedKey, title: title, subtitle: subtitle, startAt: startAt)
        }
    }

    private func activatePlaybackSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio)
        try session.setActive(true)
    }

    private func start(_ item: QueueItem, startAt: TimeInterval) {
        onWillStartPlayback?()
        stopEngine()
        player?.stop(); player = nil
        if playbackRate > 2 {
            startEngine(item, startAt: startAt)
            return
        }
        do {
            try activatePlaybackSession()

            let player = try AVAudioPlayer(contentsOf: item.url)
            player.delegate = self
            player.enableRate = true
            player.rate = min(playbackRate, 2.0)
            if startAt > 0.25, startAt < player.duration - 2 {
                player.currentTime = startAt
            }
            guard player.play() else {
                errorMessage = "Playback could not start."
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                return
            }
            errorMessage = nil
            self.player = player
            currentItem = item
            isPlaying = true
            playingKey = item.key
            nowPlayingTitle = item.title
            nowPlayingSubtitle = item.subtitle
            duration = player.duration
            sentenceStartTimes = Self.sentenceStarts(text: pendingText, duration: player.duration)
            currentTime = player.currentTime
            lastReportedSecond = -1
            startProgressTimer()
            updateNowPlayingInfo()
        } catch {
            errorMessage = "Playback failed: \(error.localizedDescription)"
        }
    }

    private func startEngine(_ item: QueueItem, startAt: TimeInterval) {
        do {
            try activatePlaybackSession()
            let file = try AVAudioFile(forReading: item.url)
            let engine = AVAudioEngine()
            let node = AVAudioPlayerNode()
            let pitch = AVAudioUnitTimePitch()
            pitch.rate = playbackRate
            pitch.pitch = 0
            engine.attach(node); engine.attach(pitch)
            engine.connect(node, to: pitch, format: file.processingFormat)
            engine.connect(pitch, to: engine.mainMixerNode, format: file.processingFormat)
            try engine.start()
            let totalFrames = file.length
            let sampleRate = file.processingFormat.sampleRate
            let startFrame = AVAudioFramePosition(min(max(0, startAt) * sampleRate, Double(totalFrames)))
            let frames = AVAudioFrameCount(max(0, totalFrames - startFrame))
            engineGeneration += 1
            let generation = engineGeneration
            node.scheduleSegment(file, startingFrame: startFrame, frameCount: frames, at: nil) { [weak self] in
                Task { @MainActor in
                    guard let self, self.engineGeneration == generation, self.isPlaying else { return }
                    self.finishPlayback()
                }
            }
            node.play()
            self.engine = engine; engineNode = node; timePitch = pitch
            engineOffset = Double(startFrame) / sampleRate
            engineStartedAt = Date()
            currentItem = item; isPlaying = true; playingKey = item.key
            nowPlayingTitle = item.title; nowPlayingSubtitle = item.subtitle
            duration = Double(totalFrames) / sampleRate
            currentTime = engineOffset; lastReportedSecond = -1
            errorMessage = nil
            startProgressTimer(); updateNowPlayingInfo()
        } catch {
            errorMessage = "Playback failed: \(error.localizedDescription)"
        }
    }

    private func stopEngine() {
        engineGeneration += 1
        engineNode?.stop(); engine?.stop()
        engine = nil; engineNode = nil; timePitch = nil; engineStartedAt = nil
    }

    private func finishPlayback() {
        if let key = playingKey { onPositionUpdate?(key, 0, true) }
        if queue.isEmpty { stop(persistPosition: false) } else { playNextInQueue() }
    }

    func resume() {
        if engine != nil, let node = engineNode {
            onWillStartPlayback?()
            do {
                try activatePlaybackSession()
                if engine?.isRunning != true { try engine?.start() }
                timePitch?.rate = playbackRate
                node.play(); engineStartedAt = Date(); isPlaying = true
                errorMessage = nil; startProgressTimer(); updateNowPlayingInfo()
            } catch { errorMessage = "Playback could not resume: \(error.localizedDescription)"; isPlaying = false }
            return
        }
        guard let player else { return }
        onWillStartPlayback?()
        do {
            try activatePlaybackSession()
            player.rate = min(playbackRate, 2.0)
            guard player.play() else {
                errorMessage = "Playback could not resume."
                isPlaying = false
                return
            }
            errorMessage = nil
            isPlaying = true
            startProgressTimer()
            updateNowPlayingInfo()
        } catch {
            errorMessage = "Playback could not resume: \(error.localizedDescription)"
            isPlaying = false
        }
    }

    func pause() {
        if engine != nil {
            engineOffset = currentPlaybackTime; engineStartedAt = nil; engineNode?.pause()
        }
        player?.pause()
        isPlaying = false
        stopProgressTimer()
        reportPosition(force: true)
        updateNowPlayingInfo()
    }

    func stop(persistPosition: Bool = true) {
        if persistPosition {
            reportPosition(force: true)
        }
        player?.stop()
        player = nil
        stopEngine()
        currentItem = nil
        isPlaying = false
        playingKey = nil
        nowPlayingTitle = nil
        nowPlayingSubtitle = nil
        currentTime = 0
        duration = 0
        wasPlayingBeforeInterruption = false
        stopProgressTimer()
        setSleepTimer(minutes: nil)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func seek(to time: TimeInterval) {
        if engine != nil, let item = currentItem {
            let wasPlaying = isPlaying
            start(item, startAt: min(max(0, time), duration))
            if !wasPlaying { pause() }
            reportPosition(force: true); updateNowPlayingInfo(); return
        }
        guard let player else { return }
        player.currentTime = min(max(0, time), player.duration)
        currentTime = player.currentTime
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
        let now = player?.currentTime ?? currentTime
        let target = sentenceStartTimes.last(where: { $0 < now - 2 }) ?? 0
        seek(to: target)
    }

    func nextSentence() {
        guard !sentenceStartTimes.isEmpty else { skip(by: 10); return }
        let now = player?.currentTime ?? currentTime
        if let target = sentenceStartTimes.first(where: { $0 > now + 0.5 }) {
            seek(to: target)
        } else {
            seek(to: duration)
        }
    }

    static func sentenceStarts(text: String?, duration: TimeInterval) -> [TimeInterval] {
        guard let text, duration > 0 else { return [] }
        let sentences = text.split(whereSeparator: { ".!?\n".contains($0) })
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard sentences.count > 1 else { return [0] }
        let total = Double(sentences.reduce(0) { $0 + $1.count + 1 })
        var starts: [TimeInterval] = []
        var elapsed = 0.0
        for sentence in sentences {
            starts.append(duration * elapsed / total)
            elapsed += Double(sentence.count + 1)
        }
        return starts
    }

    // MARK: - Queue

    func playNext(_ item: QueueItem) {
        queue.insert(item, at: 0)
    }

    func enqueue(_ item: QueueItem) {
        queue.append(item)
    }

    func removeFromQueue(_ item: QueueItem) {
        queue.removeAll { $0.id == item.id }
    }

    func removeFromQueue(key: String) {
        queue.removeAll { $0.key == key }
    }

    func playNextInQueue() {
        guard !queue.isEmpty else {
            stop()
            return
        }
        start(queue.removeFirst(), startAt: 0)
    }

    // MARK: - Sleep timer

    func setSleepTimer(minutes: Int?) {
        sleepTimer?.invalidate()
        sleepTimer = nil
        sleepTimerEndsAt = nil
        player?.volume = 1
        guard let minutes else { return }
        let ends = Date().addingTimeInterval(TimeInterval(minutes * 60))
        sleepTimerEndsAt = ends
        sleepTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in guard Date() >= ends else { return };
            Task { @MainActor in
                self?.pause()
                self?.sleepTimerEndsAt = nil
                self?.sleepTimer?.invalidate(); self?.sleepTimer = nil
            }
        }
    }

    /// Fades volume out over the last 30 seconds of the sleep timer.
    private func updateSleepFade() {
        guard let player else { return }
        guard let ends = sleepTimerEndsAt else { if player.volume != 1 { player.volume = 1 }; return }
        let remaining = ends.timeIntervalSinceNow
        player.volume = remaining >= 30 ? 1 : max(0, Float(remaining / 30))
    }

    // MARK: - Progress / resume

    private func startProgressTimer() {
        stopProgressTimer()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.player != nil || self.engine != nil else { return }
                self.currentTime = self.currentPlaybackTime
                self.reportPosition(force: false)
            }
        }
    }

    private func stopProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = nil
    }

    private func reportPosition(force: Bool) {
        guard let key = playingKey, player != nil || engine != nil else { return }
        let position = currentPlaybackTime
        let second = Int(position)
        guard force || second != lastReportedSecond else { return }
        lastReportedSecond = second
        onPositionUpdate?(key, position, force)
    }

    // MARK: - Audio session notifications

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
                    self.wasPlayingBeforeInterruption = self.isPlaying
                    if self.isPlaying {
                        self.pause()
                    }
                case .ended:
                    let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
                    if self.wasPlayingBeforeInterruption && options.contains(.shouldResume) {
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
                if reason == .oldDeviceUnavailable && self.isPlaying {
                    self.pause()
                }
            }
        }
        sessionObservers = [interruption, routeChange]
    }

    // MARK: - Lock screen / Control Centre

    private func updateRemoteCommandAvailability() {
        let center = MPRemoteCommandCenter.shared()
        center.nextTrackCommand.isEnabled = !queue.isEmpty
        center.changePlaybackPositionCommand.isEnabled = player != nil || engine != nil
    }

    private func updateNowPlayingInfo() {
        updateRemoteCommandAvailability()
        NowPlayingActivity.shared.update(
            title: nowPlayingTitle, isPlaying: isPlaying,
            elapsed: currentTime, duration: duration, clipKey: playingKey)
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: nowPlayingTitle ?? "PocketVoice",
            MPMediaItemPropertyArtist: nowPlayingSubtitle ?? "PocketVoice",
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(playbackRate) : 0,
        ]
        info[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.audio.rawValue
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resume() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.isPlaying {
                    self.pause()
                } else {
                    _ = self.onRemotePauseFallback?()
                }
            }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.isPlaying {
                    self.pause()
                } else if self.onRemotePauseFallback?() != true {
                    self.resume()
                }
            }
            return .success
        }
        center.skipForwardCommand.preferredIntervals = [15]
        center.skipForwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skip(by: 15) }
            return .success
        }
        center.skipBackwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skip(by: -15) }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = event.positionTime
            Task { @MainActor in self?.seek(to: position) }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.playNextInQueue() }
            return .success
        }
    }
}

extension AudioPlayer: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            // Finished clips resume from the start next time.
            if let key = self.playingKey {
                self.onPositionUpdate?(key, 0, true)
            }
            if self.queue.isEmpty {
                self.stop(persistPosition: false)
            } else {
                self.playNextInQueue()
            }
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in
            self.errorMessage = "This audio file could not be played."
            self.stop(persistPosition: false)
        }
    }
}
