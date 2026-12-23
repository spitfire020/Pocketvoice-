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
    private(set) var nowPlayingTitle: String?
    var errorMessage: String?

    @ObservationIgnored private let sampleRate: Double = 24_000
    @ObservationIgnored private let prebufferFrames = 3 // ~240 ms at 80 ms/frame
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var playerNode: AVAudioPlayerNode?
    @ObservationIgnored private var format: AVAudioFormat?
    @ObservationIgnored private var sessionToken = 0
    @ObservationIgnored private var inFlightBuffers = 0
    @ObservationIgnored private var scheduledCount = 0
    @ObservationIgnored private var hasStartedNode = false
    @ObservationIgnored private var didFinishScheduling = false
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    init() {
        observeSystemEvents()
    }

    deinit {
        playerNode?.stop()
        engine?.stop()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Prepares the audio session and `AVAudioEngine` for a new stream.
    /// Returns `false` if audio output could not start (synthesis can still continue).
    @discardableResult
    func start(title: String, subtitle: String? = nil) -> Bool {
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
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)

            localEngine.attach(localNode)
            localEngine.connect(localNode, to: localEngine.mainMixerNode, format: format)
            try localEngine.start()

            self.engine = localEngine
            self.playerNode = localNode
            self.format = format
            self.sessionToken += 1
            self.inFlightBuffers = 0
            self.scheduledCount = 0
            self.hasStartedNode = false
            self.didFinishScheduling = false
            self.isActive = true
            self.nowPlayingTitle = title

            updateNowPlayingInfo(title: title, subtitle: subtitle)
            return true
        } catch {
            localNode.stop()
            localEngine.stop()
            errorMessage = "Live playback unavailable: \(error.localizedDescription)"
            stop(deactivateSession: true)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            return false
        }
    }

    /// Appends one frame of 24 kHz mono Float32 samples.
    func enqueue(samples: [Float]) {
        guard isActive,
              !samples.isEmpty,
              let format,
              let playerNode,
              let engine,
              engine.isRunning else { return }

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
        inFlightBuffers += 1
        scheduledCount += 1
        playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.sessionToken == token else { return }
                self.inFlightBuffers = max(0, self.inFlightBuffers - 1)
                if self.didFinishScheduling && self.inFlightBuffers == 0 {
                    self.stop(deactivateSession: true)
                }
            }
        }

        if !hasStartedNode && scheduledCount >= prebufferFrames {
            hasStartedNode = true
            playerNode.play()
        }
    }

    /// Signals that no more frames will arrive; lets the buffered tail finish playing.
    func finishScheduling() {
        guard isActive else { return }
        didFinishScheduling = true
        if scheduledCount == 0 || inFlightBuffers == 0 || engine?.isRunning != true {
            stop(deactivateSession: true)
            return
        }
        if !hasStartedNode, let playerNode {
            hasStartedNode = true
            playerNode.play()
        }
    }

    /// Stops live playback immediately and releases audio resources.
    func stop(deactivateSession: Bool = true) {
        let wasActive = isActive || engine != nil
        sessionToken += 1
        inFlightBuffers = 0
        scheduledCount = 0
        hasStartedNode = false
        didFinishScheduling = false
        isActive = false
        nowPlayingTitle = nil

        playerNode?.stop()
        engine?.stop()
        playerNode = nil
        engine = nil
        format = nil

        if wasActive {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        }
        if deactivateSession && wasActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func updateNowPlayingInfo(title: String, subtitle: String?) {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: subtitle ?? "PocketVoice · Live",
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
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
                    self.stop(deactivateSession: true)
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
