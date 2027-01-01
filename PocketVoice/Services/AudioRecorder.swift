import AVFoundation
import Foundation
import Observation

/// Records a short reference sample for voice cloning as 24 kHz mono WAV,
/// matching Pocket TTS's native sample rate.
@Observable
@MainActor
final class AudioRecorder {
    enum PermissionState {
        case unknown
        case granted
        case denied
    }

    private(set) var isRecording = false
    private(set) var elapsed: TimeInterval = 0
    private(set) var level: Float = 0
    private(set) var permission: PermissionState = .unknown
    /// Human-readable active input (e.g. "iPhone Microphone"), shown before recording.
    private(set) var inputRouteName: String?
    /// Set when capture would use a narrowband Bluetooth HFP mic; recording is blocked.
    private(set) var routeWarning: String?
    var errorMessage: String?

    /// Called when the recorder hits `maxDuration` or stops on interruption.
    @ObservationIgnored var onAutoStop: ((URL, TimeInterval) -> Void)?
    /// Called whenever the in-progress recording temp URL changes so cleanup skips it.
    @ObservationIgnored var onActiveURLChange: ((URL?) -> Void)?

    /// URL of the most recent finished recording, if any.
    @ObservationIgnored private(set) var recordedURL: URL?

    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var isStarting = false
    @ObservationIgnored private var startCancelled = false
    @ObservationIgnored private var startGeneration: UInt64 = 0
    @ObservationIgnored private var interruptionObserver: NSObjectProtocol?
    @ObservationIgnored private var routeObserver: NSObjectProtocol?
    @ObservationIgnored private var previousPreferredInput: AVAudioSessionPortDescription?

    /// Matches FluidAudio v0.18.8's `mimi_encoderv2` fixed 10 s input window.
    static let maxDuration: TimeInterval = 10

    init() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self, let rawType,
                      AVAudioSession.InterruptionType(rawValue: rawType) == .began else { return }
                if self.isStarting {
                    self.startCancelled = true
                    self.startGeneration &+= 1
                }
                guard self.isRecording else { return }
                let finalURL = self.recordedURL
                let finalDuration = max(self.recorder?.currentTime ?? 0, self.elapsed)
                self.finishRecording()
                if let finalURL {
                    self.onAutoStop?(finalURL, finalDuration)
                }
            }
        }
        // A headset connecting mid-record can switch capture to narrowband
        // HFP (garbled clone). Fail the capture instead of silently
        // recording through it.
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRecording else { return }
                let inputs = AVAudioSession.sharedInstance().currentRoute.inputs
                if inputs.contains(where: { $0.portType == .bluetoothHFP }) {
                    self.routeWarning = "Bluetooth headset mic took over recording — it records narrowband, garbled audio. Disconnect it and record with the iPhone microphone."
                    self.errorMessage = self.routeWarning
                    self.finishRecording()
                }
            }
        }
    }

    deinit {
        timer?.invalidate()
        recorder?.stop()
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
        if let routeObserver {
            NotificationCenter.default.removeObserver(routeObserver)
        }
    }

    func requestPermission() async -> Bool {
        let granted = await AVAudioApplication.requestRecordPermission()
        permission = granted ? .granted : .denied
        return granted
    }

    func startRecording() async {
        guard !isRecording, !isStarting else { return }
        isStarting = true
        startCancelled = false
        startGeneration &+= 1
        let generation = startGeneration
        defer { isStarting = false }
        errorMessage = nil
        let granted = await requestPermission()
        // Stop/reset/interruption during the permission prompt must
        // not then claim the session and start capture anyway.
        guard !Task.isCancelled, !startCancelled, startGeneration == generation else { return }
        guard granted else {
            errorMessage = "Microphone access is off. Enable it in Settings > Privacy & Security > Microphone, or import an audio file instead."
            return
        }

        let previous = recordedURL
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("reference-\(UUID().uuidString).wav")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 24_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVEncoderAudioQualityKey: AVAudioQuality.max.rawValue,
            AVSampleRateConverterAudioQualityKey: AVAudioQuality.max.rawValue,
            AVSampleRateConverterAlgorithmKey: AVSampleRateConverterAlgorithm_Mastering,
        ]

        onActiveURLChange?(url)
        do {
            let session = AVAudioSession.sharedInstance()
            // Claim ownership before touching the shared session, so the
            // HFP-block/failure paths release through the ownership
            // coordinator instead of deactivating another owner's session.
            AudioOwnership.shared.claim(.recorder)
            previousPreferredInput = session.preferredInput
            // .default mode keeps system AGC / noise suppression / echo cancellation.
            // PR #89's .measurement mode disabled all three and produced quiet,
            // room-heavy, garbled reference samples on device. Deliberately omit
            // .allowBluetooth so a headset cannot claim capture via narrowband HFP.
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothA2DP])
            if let builtIn = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                try? session.setPreferredInput(builtIn)
            }
            try session.setActive(true)
            let inputs = session.currentRoute.inputs
            inputRouteName = inputs.first?.portName
            if inputs.contains(where: { $0.portType == .bluetoothHFP }) {
                routeWarning = "Bluetooth headset mic is active — it records narrowband, garbled audio. Disconnect it and record with the iPhone microphone."
                onActiveURLChange?(nil)
                try? FileManager.default.removeItem(at: url)
                restorePreferredInput()
                AudioOwnership.shared.release(.recorder, deactivateSession: true, clearNowPlaying: true)
                errorMessage = routeWarning
                return
            }
            routeWarning = nil

            let recorder = try AVAudioRecorder(url: url, settings: settings)
            recorder.isMeteringEnabled = true
            recorder.prepareToRecord()
            // Pre-roll: let the route switch settle so the first syllable is not
            // eaten by the input-change transient.
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, !startCancelled, startGeneration == generation else {
                onActiveURLChange?(nil)
                try? FileManager.default.removeItem(at: url)
                restorePreferredInput()
                AudioOwnership.shared.release(.recorder, deactivateSession: true, clearNowPlaying: true)
                return
            }
            guard recorder.record(forDuration: Self.maxDuration) else {
                onActiveURLChange?(nil)
                try? FileManager.default.removeItem(at: url)
                restorePreferredInput()
                AudioOwnership.shared.release(.recorder, deactivateSession: true, clearNowPlaying: true)
                errorMessage = "Recording could not start. Please try again."
                return
            }
            if let previous {
                try? FileManager.default.removeItem(at: previous)
            }
            self.recorder = recorder
            recordedURL = url
            elapsed = 0
            level = 0
            isRecording = true

            timer?.invalidate()
            let meterTimer = Timer(timeInterval: 0.08, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let recorder = self.recorder else { return }
                    if !recorder.isRecording && self.isRecording {
                        let finalURL = self.recordedURL
                        let finalDuration = max(recorder.currentTime, self.elapsed)
                        self.finishRecording()
                        if let finalURL {
                            self.onAutoStop?(finalURL, finalDuration)
                        }
                        return
                    }
                    self.elapsed = recorder.currentTime
                    recorder.updateMeters()
                    let power = recorder.averagePower(forChannel: 0)
                    self.level = power.isFinite ? max(0, min(1, (power + 50) / 50)) : 0
                }
            }
            RunLoop.main.add(meterTimer, forMode: .common)
            timer = meterTimer
        } catch {
            onActiveURLChange?(nil)
            try? FileManager.default.removeItem(at: url)
            restorePreferredInput()
            AudioOwnership.shared.release(.recorder, deactivateSession: true, clearNowPlaying: true)
            errorMessage = "Recording failed: \(error.localizedDescription)"
        }
    }

    /// Stops recording and returns the file URL plus its duration.
    @discardableResult
    func stopRecording() -> (url: URL, duration: TimeInterval)? {
        if isStarting {
            startCancelled = true
            startGeneration &+= 1
        }
        guard isRecording, let url = recordedURL else { return nil }
        let duration = max(recorder?.currentTime ?? 0, elapsed)
        finishRecording()
        elapsed = duration
        return (url, duration)
    }

    private func restorePreferredInput() {
        try? AVAudioSession.sharedInstance().setPreferredInput(previousPreferredInput)
        previousPreferredInput = nil
    }

    private func finishRecording() {
        recorder?.stop()
        recorder = nil
        timer?.invalidate()
        timer = nil
        level = 0
        isRecording = false
        onActiveURLChange?(nil)
        restorePreferredInput()
        AudioOwnership.shared.release(.recorder, deactivateSession: true, clearNowPlaying: true)
    }

    func reset() {
        if isStarting {
            startCancelled = true
            startGeneration &+= 1
        }
        if isRecording { finishRecording() }
        if let recordedURL {
            try? FileManager.default.removeItem(at: recordedURL)
        }
        recordedURL = nil
        onActiveURLChange?(nil)
        elapsed = 0
        level = 0
        errorMessage = nil
    }
}

/// Duration of an audio file in seconds, or nil if it cannot be read.
func audioDuration(of url: URL) async -> TimeInterval? {
    let asset = AVURLAsset(url: url)
    do {
        let duration = try await asset.load(.duration)
        let seconds = CMTimeGetSeconds(duration)
        return seconds.isFinite ? seconds : nil
    } catch {
        return nil
    }
}
