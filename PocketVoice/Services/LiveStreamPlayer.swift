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

    /// Bounded live-stream queue (~30 s at 24 kHz mono Float32 ≈ 2.88 MB) so fast
    /// producers or paused playback cannot grow memory unboundedly.
    static let maxBufferedFrames = 375
    static let maxBufferedSamples = 24_000 * 30
    private(set) var bufferedSamples = 0
    private(set) var droppedFrames = 0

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
        stop(deactivateSession: false)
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
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
            AudioOwnership.shared.claim(.liveStream)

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
            stop(deactivateSession: true)
            return false
        }
    }

    func updateEstimatedDuration(_ seconds: TimeInterval) {
        guard isActive, seconds.isFinite, seconds >= 0 else { return }
        estimatedDuration = max(estimatedDuration, seconds)
    }

    func pause() {
        guard isActive, !isPaused else { return }
        flushElapsedAnchor(keepRunning: false)
        isPaused = true
        playerNode?.pause()
        stopProgressTimer()
        updateNowPlayingInfo()
    }

    func resume() {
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
            if hasStartedNode || didFinishScheduling {
                hasStartedNode = true
                playAnchorDate = Date()
                playerNode?.play()
            }
            startProgressTimer()
            updateNowPlayingInfo()
        } catch {
            errorMessage = "Could not resume live playback: \(error.localizedDescription)"
        }
    }

    /// Appends one frame of 24 kHz mono Float32 samples.
    /// Drops incoming frames while paused or once the bounded buffer cap is reached.
    func enqueue(samples: [Float]) {
        guard isActive, !samples.isEmpty else { return }
        guard canAcceptFrame(sampleCount: samples.count) else {
            droppedFrames += 1
            return
        }
        guard let format,
              let playerNode,
              let engine else { return }
        if !engine.isRunning {
            do {
                try engine.start()
            } catch {
                errorMessage = "Live audio output paused: \(error.localizedDescription)"
                return
            }
        }

        let frameCount = AVAudioFrameCount(samples.count)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let channel = buffer.floatChannelData?[0] else {
            return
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
                if self.didFinishScheduling && self.inFlightBuffers == 0 {
                    self.stop(deactivateSession: true)
                }
            }
        }

        if !isPaused && !hasStartedNode && scheduledCount >= prebufferFrames {
            hasStartedNode = true
            playAnchorDate = Date()
            playerNode.play()
        }
    }

    /// Signals that no more frames will arrive; lets the buffered tail finish playing.
    /// Includes a watchdog timeout so route/engine glitches never leave UI stuck.
    func finishScheduling() {
        guard isActive else { return }
        didFinishScheduling = true
        if scheduledCount == 0 || inFlightBuffers == 0 || engine?.isRunning != true {
            stop(deactivateSession: true)
            return
        }
        if !isPaused && !hasStartedNode, let playerNode {
            hasStartedNode = true
            playAnchorDate = Date()
            playerNode.play()
        }
        let token = sessionToken
        tailWatchdog?.cancel()
        let rate = Double(max(0.5, playbackRate))
        let remainingSeconds = max(3.0, (Double(inFlightBuffers) * 0.09) / rate + 3.0)
        tailWatchdog = Task { [weak self] in
            var waited: Double = 0
            while waited < remainingSeconds {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled else { return }
                let stillPaused = await MainActor.run { [weak self] in
                    guard let self, self.sessionToken == token, self.isActive else { return false }
                    return self.isPaused
                }
                if !stillPaused {
                    waited += 0.5
                }
                let active = await MainActor.run { [weak self] in
                    guard let self else { return false }
                    return self.sessionToken == token && self.isActive
                }
                if !active { return }
            }
            await MainActor.run { [weak self] in
                guard let self, self.sessionToken == token, self.isActive else { return }
                self.stop(deactivateSession: true)
            }
        }
    }

    /// Stops live playback immediately and releases audio resources.
    func stop(deactivateSession: Bool = true) {
        let wasActive = isActive || engine != nil
        sessionToken += 1
        inFlightBuffers = 0
        bufferedSamples = 0
        droppedFrames = 0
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
    }

    private func flushElapsedAnchor(keepRunning: Bool = true) {
        if let anchor = playAnchorDate {
            let delta = max(0, Date().timeIntervalSince(anchor))
            elapsedAnchorSeconds += delta * Double(playbackRate)
            elapsedSeconds = elapsedAnchorSeconds
            playAnchorDate = keepRunning ? Date() : nil
        } else {
            elapsedSeconds = elapsedAnchorSeconds
        }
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
                    self.stop(deactivateSession: false)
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
                    self.pause()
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
                self.stop(deactivateSession: false)
            }
        }
        observers = [interruption, routeChange, configChange]
    }
}
