import Foundation
import FluidAudio
import Observation

/// Adapter around FluidAudio's Pocket TTS manager.
///
/// This is the ONLY file that talks to FluidAudio, so if the upstream API
/// changes, this is the single place to fix.
///
/// API verified against FluidAudio v0.18.8:
///   - `PocketTtsManager(language: .english, precision:)` — an actor; language is immutable.
///   - `PocketTtsResourceDownloader.ensureModels(language:precision:progressHandler:)` —
///     downloads the CoreML pack with `DownloadProgress` (`fractionCompleted` + `phase`).
///   - `try await manager.initialize()` — loads CoreML models from cache (or downloads if missing).
///   - `try await manager.synthesize(text:voice:)` -> WAV `Data` at 24 kHz (de-essed).
///   - `try await manager.synthesize(text:voiceData:)` for cloned voices.
///   - `try await manager.synthesizeStreaming(text:voice:/voiceData:)` ->
///     `AsyncThrowingStream<PocketTtsSynthesizer.AudioFrame, Error>` with
///     `chunkIndex`/`chunkCount` and continuous Mimi decoder state.
///   - `try await manager.cloneVoice(from: URL)` -> `PocketTtsVoiceData`
///     (1–10 s used; `mimi_encoderv2` truncates longer audio to 240,000 samples).
///   - `nonisolated saveClonedVoice(_:to:)` / `nonisolated loadClonedVoice(from:)`
///     persist voice data synchronously.
@Observable
@MainActor
final class TTSEngine {
    enum ModelPrecision: String, CaseIterable, Identifiable {
        case compact = "int8"
        case full = "fp16"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .compact: return "Compact (int8 · ~550 MB)"
            case .full: return "Full (fp16 · ~767 MB)"
            }
        }

        var shortTitle: String {
            switch self {
            case .compact: return "Compact (~550 MB)"
            case .full: return "Full (~767 MB)"
            }
        }

        fileprivate var fluidPrecision: PocketTtsPrecision {
            switch self {
            case .compact: return .int8
            case .full: return .fp16
            }
        }
    }

    enum ModelState: Equatable {
        case notPrepared
        case preparing
        case loading
        case ready
        case failed(String)
    }

    private(set) var modelState: ModelState = .notPrepared
    /// Model download progress (0...1) while preparing; nil when unknown or not downloading.
    private(set) var downloadProgress: Double?
    private(set) var downloadPhaseText: String = "Preparing download…"
    private(set) var precision: ModelPrecision

    @ObservationIgnored private var manager: PocketTtsManager?
    @ObservationIgnored private var prepareTask: Task<Void, Never>?

    private static let precisionDefaultsKey = "modelPrecision"

    var isReady: Bool { modelState == .ready }

    init() {
        let saved = UserDefaults.standard.string(forKey: Self.precisionDefaultsKey)
        precision = saved.flatMap(ModelPrecision.init(rawValue:)) ?? .full
    }

    /// Switches between fp16 and int8 FlowLM weights and reloads the model.
    func setPrecision(_ newPrecision: ModelPrecision) async {
        guard newPrecision != precision else { return }
        precision = newPrecision
        UserDefaults.standard.set(newPrecision.rawValue, forKey: Self.precisionDefaultsKey)
        if let prepareTask {
            prepareTask.cancel()
            await prepareTask.value
        }
        manager = nil
        downloadProgress = nil
        downloadPhaseText = "Preparing download…"
        modelState = .notPrepared
        await prepare()
    }

    /// Downloads (first launch) and loads the English Pocket TTS model.
    /// Safe to call repeatedly; concurrent calls await the same in-flight task.
    func prepare() async {
        if modelState == .ready { return }
        if let prepareTask {
            await prepareTask.value
            return
        }
        let selectedPrecision = precision
        modelState = .preparing
        downloadProgress = nil
        downloadPhaseText = "Checking model files…"

        let task = Task { @MainActor in
            defer { self.prepareTask = nil }
            let throttle = DownloadProgressThrottle()
            do {
                let manager = PocketTtsManager(
                    language: .english,
                    precision: selectedPrecision.fluidPrecision
                )
                // Download first so progress can be shown; initialize() then loads from cache.
                _ = try await PocketTtsResourceDownloader.ensureModels(
                    language: .english,
                    precision: selectedPrecision.fluidPrecision
                ) { [weak self] progress in
                    guard let update = throttle.nextUpdate(from: progress) else { return }
                    Task { @MainActor in
                        guard let self, self.modelState == .preparing else { return }
                        self.downloadProgress = update.fraction
                        self.downloadPhaseText = update.label
                    }
                }
                try Task.checkCancellation()
                self.downloadProgress = nil
                self.downloadPhaseText = "Loading CoreML models…"
                self.modelState = .loading
                try await manager.initialize()
                try Task.checkCancellation()
                self.manager = manager
                self.downloadPhaseText = ""
                self.modelState = .ready
            } catch is CancellationError {
                self.downloadProgress = nil
                self.downloadPhaseText = ""
                if self.modelState != .ready {
                    self.modelState = .notPrepared
                }
            } catch {
                self.downloadProgress = nil
                self.downloadPhaseText = ""
                self.modelState = .failed(error.localizedDescription)
            }
        }
        prepareTask = task
        await task.value
    }

    private func requireManager() async throws -> PocketTtsManager {
        if let manager, isReady { return manager }
        await prepare()
        guard let manager, isReady else {
            if case .failed(let message) = modelState {
                throw EngineError.modelUnavailable(message)
            }
            throw EngineError.modelUnavailable("The model is still preparing. Try again in a moment.")
        }
        return manager
    }

    private func loadClonedVoiceData(for voice: VoiceProfile, using manager: PocketTtsManager) throws -> PocketTtsVoiceData {
        guard let filename = voice.voiceDataFilename else {
            throw EngineError.missingVoiceData
        }
        let url = AppDirectories.voices.appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw EngineError.missingVoiceData
        }
        return try manager.loadClonedVoice(from: url)
    }

    /// Synthesizes short speech (e.g. voice previews) and returns WAV data (24 kHz mono).
    func synthesize(text: String, voice: VoiceProfile) async throws -> Data {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw EngineError.emptyText }
        let manager = try await requireManager()

        switch voice.kind {
        case .preset:
            let presetID = voice.presetID ?? PresetVoices.defaultVoice.presetID ?? "alba"
            return try await manager.synthesize(text: trimmed, voice: presetID)
        case .cloned:
            let voiceData = try loadClonedVoiceData(for: voice, using: manager)
            return try await manager.synthesize(text: trimmed, voiceData: voiceData)
        }
    }

    /// Synthesizes short or long text in a single streaming pass so Mimi decoder
    /// state stays continuous, loudness is normalized once across the whole clip
    /// (avoiding per-chunk volume jumps), cloned voice data is loaded once, and
    /// task cancellation stops generation promptly.
    func synthesizeLong(
        text: String,
        voice: VoiceProfile,
        progress: @escaping (Int, Int) -> Void,
        onFrame: (([Float]) -> Void)? = nil
    ) async throws -> Data {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw EngineError.emptyText }
        let manager = try await requireManager()
        try Task.checkCancellation()

        let stream: AsyncThrowingStream<PocketTtsSynthesizer.AudioFrame, Error>
        switch voice.kind {
        case .preset:
            let presetID = voice.presetID ?? PresetVoices.defaultVoice.presetID ?? "alba"
            stream = try await manager.synthesizeStreaming(text: trimmed, voice: presetID)
        case .cloned:
            let voiceData = try loadClonedVoiceData(for: voice, using: manager)
            stream = try await manager.synthesizeStreaming(text: trimmed, voiceData: voiceData)
        }

        var allSamples: [Float] = []
        var lastChunkIndex = -1
        var lastChunkCount = 1
        progress(0, 1)

        for try await frame in stream {
            try Task.checkCancellation()
            allSamples.append(contentsOf: frame.samples)
            onFrame?(frame.samples)
            if frame.chunkIndex != lastChunkIndex || frame.chunkCount != lastChunkCount {
                lastChunkIndex = frame.chunkIndex
                lastChunkCount = max(1, frame.chunkCount)
                progress(frame.chunkIndex, lastChunkCount)
            }
        }

        guard !allSamples.isEmpty else {
            throw EngineError.emptyAudio
        }
        progress(lastChunkCount, lastChunkCount)
        return try AudioWAV.data(
            from: allSamples,
            sampleRate: Double(PocketTtsConstants.audioSampleRate)
        )
    }

    /// Clones a voice from a reference recording (first 10 s used by the encoder)
    /// and saves the resulting voice data to `voiceDataURL` for reuse across launches.
    func cloneVoice(referenceURL: URL, savingTo voiceDataURL: URL) async throws {
        let manager = try await requireManager()
        let voiceData = try await manager.cloneVoice(from: referenceURL)
        try manager.saveClonedVoice(voiceData, to: voiceDataURL)
    }

    enum EngineError: LocalizedError {
        case emptyText
        case emptyAudio
        case missingVoiceData
        case modelUnavailable(String)

        var errorDescription: String? {
            switch self {
            case .emptyText:
                return "Enter some text first."
            case .emptyAudio:
                return "No audio was generated. Try again with different text."
            case .missingVoiceData:
                return "This cloned voice's data file is missing. Please clone the voice again."
            case .modelUnavailable(let message):
                return "The on-device model isn't ready: \(message)"
            }
        }
    }
}

private final class DownloadProgressThrottle: @unchecked Sendable {
    struct Update: Sendable {
        var fraction: Double
        var label: String
    }

    private let lock = NSLock()
    private var lastFraction: Double = -1
    private var lastLabel: String = ""
    private var lastTime: CFAbsoluteTime = 0

    func nextUpdate(from progress: DownloadProgress) -> Update? {
        let clamped = max(0, min(1, progress.fractionCompleted))
        let label: String
        switch progress.phase {
        case .listing:
            label = "Checking model files…"
        case .downloading(let completed, let total):
            if total > 0 {
                label = "Downloading model (\(min(completed, total))/\(total))…"
            } else {
                label = "Downloading the English model…"
            }
        case .compiling(let modelName):
            label = "Preparing \(modelName)…"
        }

        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        defer { lock.unlock() }
        let phaseChanged = label != lastLabel
        let movedEnough = abs(clamped - lastFraction) >= 0.01
        let timedEnough = (now - lastTime) >= 0.1
        let isTerminal = clamped >= 1.0 && lastFraction < 1.0
        guard phaseChanged || isTerminal || (movedEnough && timedEnough) else {
            return nil
        }
        lastFraction = clamped
        lastLabel = label
        lastTime = now
        return Update(fraction: clamped, label: label)
    }
}
