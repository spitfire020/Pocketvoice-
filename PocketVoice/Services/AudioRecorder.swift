import AVFoundation
import Foundation

/// Records a short reference sample for voice cloning as 24 kHz mono WAV,
/// matching Pocket TTS's native sample rate.
@MainActor
final class AudioRecorder: ObservableObject {
    enum PermissionState {
        case unknown
        case granted
        case denied
    }

    @Published private(set) var isRecording = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var permission: PermissionState = .unknown
    @Published var errorMessage: String?

    /// URL of the most recent finished recording, if any.
    private(set) var recordedURL: URL?

    private var recorder: AVAudioRecorder?
    private var timer: Timer?

    static let maxDuration: TimeInterval = 30

    func requestPermission() async -> Bool {
        let granted = await AVAudioApplication.requestRecordPermission()
        permission = granted ? .granted : .denied
        return granted
    }

    func startRecording() async {
        errorMessage = nil
        guard await requestPermission() else {
            errorMessage = "Microphone access is off. Enable it in Settings > Privacy & Security > Microphone, or import an audio file instead."
            return
        }

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("reference-\(UUID().uuidString).wav")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 24_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
            try session.setActive(true)

            let recorder = try AVAudioRecorder(url: url, settings: settings)
            recorder.isMeteringEnabled = true
            guard recorder.record(forDuration: Self.maxDuration) else {
                errorMessage = "Recording could not start. Please try again."
                return
            }
            self.recorder = recorder
            recordedURL = url
            elapsed = 0
            isRecording = true

            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let recorder = self.recorder else { return }
                    self.elapsed = recorder.currentTime
                    if !recorder.isRecording && self.isRecording {
                        // Hit the 30 s cap.
                        self.finishRecording()
                    }
                }
            }
        } catch {
            errorMessage = "Recording failed: \(error.localizedDescription)"
        }
    }

    /// Stops recording and returns the file URL plus its duration.
    @discardableResult
    func stopRecording() -> (url: URL, duration: TimeInterval)? {
        guard let url = recordedURL else { return nil }
        let duration = elapsed
        finishRecording()
        return (url, duration)
    }

    private func finishRecording() {
        recorder?.stop()
        recorder = nil
        timer?.invalidate()
        timer = nil
        isRecording = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func reset() {
        if isRecording { finishRecording() }
        if let recordedURL {
            try? FileManager.default.removeItem(at: recordedURL)
        }
        recordedURL = nil
        elapsed = 0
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
