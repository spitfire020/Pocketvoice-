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
    @ObservationIgnored private var interruptionObserver: NSObjectProtocol?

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
                guard let self, self.isRecording, let rawType,
                      AVAudioSession.InterruptionType(rawValue: rawType) == .began else { return }
                let finalURL = self.recordedURL
                let finalDuration = max(self.recorder?.currentTime ?? 0, self.elapsed)
                self.finishRecording()
                if let finalURL {
                    self.onAutoStop?(finalURL, finalDuration)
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
    }

    func requestPermission() async -> Bool {
        let granted = await AVAudioApplication.requestRecordPermission()
        permission = granted ? .granted : .denied
        return granted
    }

    func startRecording() async {
        guard !isRecording, !isStarting else { return }
        isStarting = true
        defer { isStarting = false }
        errorMessage = nil
        guard await requestPermission() else {
            errorMessage = "Microphone access is off. Enable it in Settings > Privacy & Security > Microphone, or import an audio file instead."
            return
        }

        let previous = recordedURL
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("reference-\(UUID().uuidString).wav")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 48_000,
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
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker])
            try session.setActive(true)

            let recorder = try AVAudioRecorder(url: url, settings: settings)
            recorder.isMeteringEnabled = true
            guard recorder.record(forDuration: Self.maxDuration) else {
                onActiveURLChange?(nil)
                try? FileManager.default.removeItem(at: url)
                try? session.setActive(false, options: .notifyOthersOnDeactivation)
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
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            errorMessage = "Recording failed: \(error.localizedDescription)"
        }
    }

    /// Stops recording and returns the file URL plus its duration.
    @discardableResult
    func stopRecording() -> (url: URL, duration: TimeInterval)? {
        guard isRecording, let url = recordedURL else { return nil }
        let duration = max(recorder?.currentTime ?? 0, elapsed)
        finishRecording()
        elapsed = duration
        return (url, duration)
    }

    private func finishRecording() {
        recorder?.stop()
        recorder = nil
        timer?.invalidate()
        timer = nil
        level = 0
        isRecording = false
        onActiveURLChange?(nil)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func reset() {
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
