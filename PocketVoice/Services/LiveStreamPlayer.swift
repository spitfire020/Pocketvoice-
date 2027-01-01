import AVFoundation
import Foundation
import MediaPlayer
import Observation

/// Streams 24 kHz mono Float32 frames from Pocket TTS directly to `AVAudioEngine`
/// so playback starts in ~1–2 seconds instead of waiting for the whole utterance
/// to finish synthesizing.
@Observable
@MainActor
final class LiveStreamPlayer {
    private(set) var isActive = false
    private(set) var isPaused = false
    private(set) var nowPlayingTitle: String?
    private(set) var nowPlayingSubtitle: String?
    private(set) var elapsedSeconds: TimeInterval = 0
    private(set) var estimatedDuration: TimeInterval = 0
    var playbackRate: Float = 1.0 {
        didSet {
            let clamped = playbackRate.isFinite ? min(2.0, max(0.5, playbackRate)) : 1.0
            if clamped != playbackRate {
                playbackRate = clamped
                return
            }
            flushElapsedAnchor()
            timePitchNode?.rate = clamped
            if isActive {
                updateNowPlayingInfo()
            }
        }
    }
    var errorMessage: String?

    /// Why a stream ended. Only `.natural` (buffered tail played
    /// out / watchdog) may hand playback back to a deferred owner
    /// (F14); explicit user stop, a superseding stream/playback and
    /// system stops (interruption, engine config change) win over
    /// any deferred intent.
    enum EndReason: Equatable {
        case natural
        case explicitStop
        case superseded
        case systemStop
    }

    /// Why a stream paused. Only `.explicit` (user transport:
    /// mini-player, Speak card, remote, toggle) cancels deferred
    /// reader intent; preview and route-loss pauses preserve it.
    enum PauseReason: Equatable {
        case explicit
        case preview
        case system
    }

    /// Fired once after teardown (ownership/Now Playing released)
    /// when an active stream ends, so the host can resume a reader
    /// whose intent was deferred behind this stream (F14).
    @ObservationIgnored var onPlaybackEnded: ((EndReason) -> Void)?
    /// Fired when the user explicitly pauses; the host parks any
    /// deferred reader intent so it cannot auto-resume later.
    @ObservationIgnored var onExplicitlyPaused: (() -> Void)?

    /// Bounded live-stream queue (~30 s at 24 kHz mono Float32 ≈ 2.88 MB) so fast
    /// producers or paused playback cannot grow memory unboundedly.
    static let maxBufferedFrames = 375
    static let maxBufferedSamples = 24_000 * 30
    private(set) var bufferedSamples = 0
    private(set) var droppedFrames = 0
    /// Frames spooled to disk because playback is paused/full. Producer
    /// backpressure via spool: synthesis faster than realtime (or a
    /// pause mid-generation) no longer silently loses the middle of
    /// the audio.
    private(set) var spooledSamples = 0
    private(set) var didDropAudio = false

    var canAcceptMoreAudio: Bool {
        isActive && !isPaused && inFlightBuffers < Self.maxBufferedFrames && bufferedSamples < Self.maxBufferedSamples
    }

    func canAcceptFrame(sampleCount: Int) -> Bool {
        guard isActive, !isPaused, sampleCount > 0,
              inFlightBuffers < Self.maxBufferedFrames else {
            return false
        }
        return bufferedSamples <= Self.maxBufferedSamples - min(sampleCount, Self.maxBufferedSamples)
            && sampleCount <= Self.maxBufferedSamples
    }

    @ObservationIgnored private let sampleRate: Double = 24_000
    @ObservationIgnored private let prebufferFrames = 3 // ~240 ms at 80 ms/frame
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var playerNode: AVAudioPlayerNode?
    @ObservationIgnored private var timePitchNode: AVAudioUnitTimePitch?
    @ObservationIgnored private var format: AVAudioFormat?
    @ObservationIgnored private var sessionToken = 0
    @ObservationIgnored private var inFlightBuffers = 0
    @ObservationIgnored private var scheduledCount = 0
    @ObservationIgnored private var hasStartedNode = false
    @ObservationIgnored private var didFinishScheduling = false
    @ObservationIgnored private var elapsedAnchorSeconds: TimeInterval = 0
    @ObservationIgnored private var playAnchorDate: Date?
    @ObservationIgnored private var progressTimer: Timer?
    @ObservationIgnored private var tailWatchdog: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var anchorRate: Float = 1.0
    @ObservationIgnored private var spoolURL: URL?
    @ObservationIgnored private var spoolWriteHandle: FileHandle?
    @ObservationIgnored private var spoolReadHandle: FileHandle?
    @ObservationIgnored private var spoolReadOffset: UInt64 = 0
    @ObservationIgnored private var progressTickCount = 0

    init() {
        observeSystemEvents()
    }

    deinit {
        progressTimer?.invalidate()
        tailWatchdog?.cancel()
        playerNode?.stop()
        engine?.stop()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Prepares the audio session and `AVAudioEngine` for a new stream.
    /// Returns `false` if audio output could not start (synthesis can still continue).
    @discardableResult
    func start(title: String, subtitle: String? = nil, estimatedDuration: TimeInterval = 0) -> Bool {
        stop(deactivateSession: false, reason: .superseded)
        errorMessage = nil

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            errorMessage = "Could not configure live audio format."
            return false
        }

        let localEngine = AVAudioEngine()
        let localNode = AVAudioPlayerNode()
        let localTimePitch = AVAudioUnitTimePitch()
        localTimePitch.rate = playbackRate
        var claimedOwnership = false
        do {
            let session = AVAudioSession.sharedInstance()
            // Claim before touching the shared session (as the
            // recorder does), so a failure path releases through
            // the ownership coordinator and never reconfigures
            // another owner's session unclaimed.
            AudioOwnership.shared.claim(.liveStream)
            claimedOwnership = true
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)

            localEngine.attach(localNode)
            localEngine.attach(localTimePitch)
            localEngine.connect(localNode, to: localTimePitch, format: format)
            localEngine.connect(localTimePitch, to: localEngine.mainMixerNode, format: format)
            try localEngine.start()

            self.engine = localEngine
            self.playerNode = localNode
            self.timePitchNode = localTimePitch
            self.format = format
            self.sessionToken += 1
            self.inFlightBuffers = 0
            self.bufferedSamples = 0
            self.droppedFrames = 0
            self.scheduledCount = 0
            self.hasStartedNode = false
            self.didFinishScheduling = false
            self.isActive = true
            self.isPaused = false
            self.elapsedSeconds = 0
            self.elapsedAnchorSeconds = 0
            self.playAnchorDate = nil
            self.anchorRate = playbackRate
            self.didDropAudio = false
            self.estimatedDuration = estimatedDuration.isFinite ? max(0, estimatedDuration) : 0
            self.nowPlayingTitle = title
            self.nowPlayingSubtitle = subtitle

            startProgressTimer()
            updateNowPlayingInfo()
            return true
        } catch {
            localNode.stop()
            localEngine.stop()
            errorMessage = "Live playback unavailable: \(error.localizedDescription)"
            // Release only a claim this start actually made, even
            // though isActive never became true.
            if claimedOwnership {
                _ = AudioOwnership.shared.release(
                    .liveStream, deactivateSession: true, clearNowPlaying: true)
            }
            stop(deactivateSession: true)
            return false
        }
    }

    func updateEstimatedDuration(_ seconds: TimeInterval) {
        guard isActive, seconds.isFinite, seconds >= 0 else { return }
        estimatedDuration = max(estimatedDuration, seconds)
    }

    func pause(reason: PauseReason = .explicit) {
        guard isActive, !isPaused else { return }
        flushElapsedAnchor(keepRunning: false)
        isPaused = true
        playerNode?.pause()
        stopProgressTimer()
        updateNowPlayingInfo()
        if reason == .explicit {
            onExplicitlyPaused?()
        }
    }

    /// Preview-end restore for a paused stream: reclaim ownership
    /// and republish Now Playing without resuming.
    func refreshNowPlayingForRestore() {
        guard isActive else { return }
        AudioOwnership.shared.claim(.liveStream)
        updateNowPlayingInfo()
    }

    func resume() {
        guard AudioOwnership.shared.activeOwner != .preview else { return }
        guard isActive, isPaused else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
            AudioOwnership.shared.claim(.liveStream)
            if engine?.isRunning != true {
                try engine?.start()
            }
            isPaused = false
            anchorRate = playbackRate
            if hasStartedNode || didFinishScheduling || spooledSamples > 0 {
                hasStartedNode = true
                playAnchorDate = Date()
                playerNode?.play()
            }
            drainSpool()
            startProgressTimer()
            updateNowPlayingInfo()
        } catch {
            errorMessage = "Could not resume live playback: \(error.localizedDescription)"
        }
    }

    /// Appends one frame of 24 kHz mono Float32 samples. When paused or
    /// the bounded in-flight buffer is full, frames spool to disk and
    /// drain as buffers complete — never silently dropped. Frames are
    /// only counted dropped when there is no live engine at all.
    func enqueue(samples: [Float]) {
        guard isActive, !samples.isEmpty else {
            if !samples.isEmpty {
                droppedFrames += 1
                didDropAudio = true
            }
            return
        }
        guard engine != nil, playerNode != nil, format != nil else {
            droppedFrames += 1
            didDropAudio = true
            return
        }
        if spooledSamples > 0 || !canAcceptFrame(sampleCount: samples.count) {
            appendToSpool(samples)
            drainSpool()
            return
        }
        if !schedule(samples: samples) {
            appendToSpool(samples)
        }
    }

    private func appendToSpool(_ samples: [Float]) {
        do {
            if spoolWriteHandle == nil {
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("livestream-spool-\(UUID().uuidString).f32")
                FileManager.default.createFile(atPath: url.path, contents: nil)
                spoolURL = url
                spoolWriteHandle = try FileHandle(forWritingTo: url)
                spoolReadHandle = try FileHandle(forReadingFrom: url)
                spoolReadOffset = 0
            }
            guard let spoolWriteHandle else { throw CocoaError(.fileWriteUnknown) }
            try spoolWriteHandle.seekToEnd()
            try samples.withUnsafeBufferPointer { buffer in
                try spoolWriteHandle.write(contentsOf: Data(buffer: buffer))
            }
            spooledSamples += samples.count
        } catch {
            droppedFrames += 1
            didDropAudio = true
            errorMessage = "Live playback could not buffer audio: \(error.localizedDescription)"
        }
    }

    private func drainSpool() {
        while spooledSamples > 0, isActive, !isPaused {
            let chunkSamples = min(1_920, spooledSamples)
            guard canAcceptFrame(sampleCount: chunkSamples),
                  let spoolReadHandle else { return }
            do {
                try spoolReadHandle.seek(toOffset: spoolReadOffset)
                guard let data = try spoolReadHandle.read(upToCount: chunkSamples * 4),
                      data.count == chunkSamples * 4 else { return }
                let samples = data.withUnsafeBytes { raw in
                    Array(raw.bindMemory(to: Float.self))
                }
                guard schedule(samples: samples) else { return }
                spoolReadOffset += UInt64(data.count)
                spooledSamples -= chunkSamples
            } catch {
                return
            }
        }
        if spooledSamples == 0 {
            cleanupSpool()
            if didFinishScheduling, inFlightBuffers == 0, isActive {
                stop(deactivateSession: true, reason: .natural)
            }
        }
    }

    private func cleanupSpool() {
        try? spoolWriteHandle?.close()
        try? spoolReadHandle?.close()
        spoolWriteHandle = nil
        spoolReadHandle = nil
        if let spoolURL {
            try? FileManager.default.removeItem(at: spoolURL)
        }
        spoolURL = nil
        spoolReadOffset = 0
        spooledSamples = 0
    }

    @discardableResult
    private func schedule(samples: [Float]) -> Bool {
        guard let format, let playerNode, let engine else { return false }
        if !engine.isRunning {
            do {
                try engine.start()
            } catch {
                errorMessage = "Live audio output paused: \(error.localizedDescription)"
                return false
            }
        }
        let frameCount = AVAudioFrameCount(samples.count)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let channel = buffer.floatChannelData?[0] else {
            return false
        }
        buffer.frameLength = frameCount
        for i in 0..<samples.count {
            let sample = samples[i]
            channel[i] = sample.isFinite ? max(-1.0, min(1.0, sample)) : 0
        }
        let token = sessionToken
        let enqueuedCount = samples.count
        inFlightBuffers += 1
        bufferedSamples += enqueuedCount
        scheduledCount += 1
        playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.sessionToken == token else { return }
                self.inFlightBuffers = max(0, self.inFlightBuffers - 1)
                self.bufferedSamples = max(0, self.bufferedSamples - enqueuedCount)
                self.drainSpool()
                if self.didFinishScheduling && self.inFlightBuffers == 0
                    && self.spooledSamples == 0 {
                    self.stop(deactivateSession: true, reason: .natural)
                }
            }
        }
        if !isPaused && !hasStartedNode && scheduledCount >= prebufferFrames {
            hasStartedNode = true
            anchorRate = playbackRate
            playAnchorDate = Date()
            playerNode.play()
        }
        return true
    }

    /// Signals that no more frames will arrive; lets the buffered tail finish playing.
    /// Includes a watchdog timeout so route/engine glitches never leave UI stuck.
    func finishScheduling() {
        guard isActive else { return }
        didFinishScheduling = true
        drainSpool()
        // drainSpool may already have ended the stream naturally.
        guard isActive else { return }
        if (scheduledCount == 0 && spooledSamples == 0)
            || (inFlightBuffers == 0 && spooledSamples == 0)
            || (engine?.isRunning != true && spooledSamples == 0) {
            stop(deactivateSession: true, reason: .natural)
            return
        }
        if !isPaused && !hasStartedNode, let playerNode {
            hasStartedNode = true
            playAnchorDate = Date()
            playerNode.play()
        }
        let token = sessionToken
        tailWatchdog?.cancel()
        // Remaining audio is debited at the *current* rate each
        // tick: a fixed wall-clock budget computed at the old rate
        // truncated the tail when the user slowed playback
        // (2x -> 0.5x quadruples the tail's wall time). 3 s grace
        // after the estimated end covers engine drain lag.
        let queuedAudioSeconds = Double(bufferedSamples + spooledSamples) / sampleRate
        tailWatchdog = Task { [weak self] in
            var remainingAudioSeconds = queuedAudioSeconds
            while remainingAudioSeconds > -3.0 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled else { return }
                let tick = await MainActor.run { [weak self] () -> (active: Bool, paused: Bool, rate: Double) in
                    guard let self, self.sessionToken == token, self.isActive else {
                        return (false, false, 1)
                    }
                    return (true, self.isPaused, Double(max(0.5, self.playbackRate)))
                }
                if !tick.active { return }
                if !tick.paused {
                    remainingAudioSeconds -= 0.5 * tick.rate
                }
            }
            await MainActor.run { [weak self] in
                guard let self, self.sessionToken == token, self.isActive else { return }
                self.stop(deactivateSession: true, reason: .natural)
            }
        }
    }

    /// Stops live playback immediately and releases audio resources.
    /// `reason` defaults to explicit: every transport/clip-takeover
    /// call site is a deliberate stop unless it passes `.natural`,
    /// `.superseded` or `.systemStop`.
    func stop(deactivateSession: Bool = true, reason: EndReason = .explicitStop) {
        let wasActive = isActive || engine != nil
        sessionToken += 1
        inFlightBuffers = 0
        bufferedSamples = 0
        // droppedFrames/didDropAudio survive stop() so the host can
        // report loss after teardown; start() resets them.
        scheduledCount = 0
        hasStartedNode = false
        didFinishScheduling = false
        isActive = false
        isPaused = false
        elapsedSeconds = 0
        elapsedAnchorSeconds = 0
        playAnchorDate = nil
        estimatedDuration = 0
        nowPlayingTitle = nil
        nowPlayingSubtitle = nil

        stopProgressTimer()
        tailWatchdog?.cancel()
        tailWatchdog = nil
        cleanupSpool()

        playerNode?.stop()
        engine?.stop()
        playerNode = nil
        timePitchNode = nil
        engine = nil
        format = nil

        _ = AudioOwnership.shared.release(
            .liveStream,
            deactivateSession: deactivateSession && wasActive,
            clearNowPlaying: wasActive
        )
        // After release, so a deferred reader resumed by the host
        // can claim ownership/Now Playing without being cleared by
        // this teardown. Inactive stops (e.g. failed start) do not
        // fire: nothing ended.
        if wasActive {
            onPlaybackEnded?(reason)
        }
    }

    private func flushElapsedAnchor(keepRunning: Bool = true) {
        if let anchor = playAnchorDate {
            let delta = max(0, Date().timeIntervalSince(anchor))
            // The elapsed interval ran at the *old* rate; applying a
            // just-changed rate to it skews elapsed/Now Playing.
            elapsedAnchorSeconds += delta * Double(anchorRate)
            elapsedSeconds = elapsedAnchorSeconds
            playAnchorDate = keepRunning ? Date() : nil
        } else {
            elapsedSeconds = elapsedAnchorSeconds
        }
        anchorRate = playbackRate
    }

    private func startProgressTimer() {
        stopProgressTimer()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isActive, !self.isPaused, self.hasStartedNode else { return }
                guard self.engine?.isRunning == true else {
                    self.flushElapsedAnchor(keepRunning: false)
                    return
                }
                if self.playAnchorDate == nil {
                    self.playAnchorDate = Date()
                }
                self.flushElapsedAnchor(keepRunning: true)
                if self.estimatedDuration > 0 && self.elapsedSeconds > self.estimatedDuration {
                    self.estimatedDuration = self.elapsedSeconds
                }
                self.progressTickCount += 1
                if self.progressTickCount % 4 == 0 {
                    self.updateNowPlayingInfo()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        progressTimer = timer
    }

    private func stopProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = nil
    }

    func configureBufferStateForTesting(isActive: Bool, isPaused: Bool, inFlightBuffers: Int, bufferedSamples: Int) {
        self.isActive = isActive
        self.isPaused = isPaused
        self.inFlightBuffers = max(0, inFlightBuffers)
        self.bufferedSamples = max(0, bufferedSamples)
        self.droppedFrames = 0
    }

    private func updateNowPlayingInfo() {
        guard AudioOwnership.shared.activeOwner == .liveStream || AudioOwnership.shared.activeOwner == .none else { return }
        let title = nowPlayingTitle ?? "Pocket Reader"
        NowPlayingActivity.shared.update(
            title: title,
            isPlaying: !isPaused,
            elapsed: elapsedSeconds,
            duration: max(estimatedDuration, elapsedSeconds),
            clipKey: "live-stream"
        )
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: nowPlayingSubtitle ?? "Pocket Reader · Live",
            MPMediaItemPropertyPlaybackDuration: max(estimatedDuration, elapsedSeconds),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsedSeconds,
            MPNowPlayingInfoPropertyPlaybackRate: isPaused ? 0.0 : Double(playbackRate),
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
    }

    private func observeSystemEvents() {
        let center = NotificationCenter.default
        let interruption = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self, self.isActive, let rawType,
                      let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
                if type == .began {
                    let hadQueuedAudio = self.bufferedSamples > 0 || self.spooledSamples > 0
                    self.stop(deactivateSession: false, reason: .systemStop)
                    if hadQueuedAudio {
                        self.didDropAudio = true
                        self.errorMessage = "Live playback was interrupted; the generated file will still be saved."
                    }
                }
            }
        }
        let routeChange = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self, self.isActive, let rawReason,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason) else { return }
                if reason == .oldDeviceUnavailable {
                    self.pause(reason: .system)
                }
            }
        }
        let configChange = center.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let senderID = notification.object.map { ObjectIdentifier($0 as AnyObject) }
            Task { @MainActor [weak self] in
                guard let self, self.isActive,
                      let senderID,
                      let engine = self.engine,
                      senderID == ObjectIdentifier(engine) else { return }
                let hadQueuedAudio = self.bufferedSamples > 0 || self.spooledSamples > 0
                self.stop(deactivateSession: false, reason: .systemStop)
                if hadQueuedAudio {
                    self.didDropAudio = true
                    self.errorMessage = "Live playback stopped after an audio route change; the generated file will still be saved."
                }
            }
        }
        observers = [interruption, routeChange, configChange]
    }
}
