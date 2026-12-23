import Foundation
import FluidAudio

/// Adapter around FluidAudio's Pocket TTS manager.
///
/// This is the ONLY file that talks to FluidAudio, so if the upstream API
/// changes, this is the single place to fix.
///
/// API verified against FluidAudio v0.18.8:
///   - `PocketTtsManager(language: .english)` — an actor; language is immutable.
///   - `try await manager.initialize()` — downloads the English CoreML pack
///     (`.english` -> `v2.1/english_2026-10`) from Hugging Face on first use,
///     then loads it. Download progress is reported via `PocketTtsResourceDownloader`.
///   - `try await manager.synthesize(text:voice:)` -> WAV `Data` at 24 kHz (de-essed).
///   - `try await manager.synthesize(text:voiceData:)` for cloned voices.
///   - `try await manager.synthesizeStreaming(text:voice:/voiceData:)` ->
///     `AsyncThrowingStream<PocketTtsSynthesizer.AudioFrame, Error>` with
///     `chunkIndex`/`chunkCount` and continuous Mimi decoder state.
///   - `try await manager.cloneVoice(from: URL)` -> `PocketTtsVoiceData`
///     (1–10 s used; `mimi_encoderv2` truncates longer audio to 240,000 samples).
///   - `nonisolated saveClonedVoice(_:to:)` / `nonisolated loadClonedVoice(from:)`
///     persist voice data synchronously.
@MainActor
final class TTSEngine: ObservableObject {
    enum ModelState: Equatable {
        case notPrepared
        case preparing
        case ready
        case failed(String)
    }

    @Published private(set) var modelState: ModelState = .notPrepared
    /// Model download progress (0...1) while preparing; nil when unknown.
    @Published private(set) var downloadProgress: Double?

    private var manager: PocketTtsManager?
    private var prepareTask: Task<Void, Never>?

    var isReady: Bool { modelState == .ready }

    /// Downloads (first launch) and loads the English Pocket TTS model.
    /// Safe to call repeatedly; concurrent calls await the same in-flight task.
    func prepare() async {
        if modelState == .ready { return }
        if let prepareTask {
            await prepareTask.value
            return
        }
        modelState = .preparing
        let task = Task { @MainActor in
            defer { self.prepareTask = nil }
            do {
                let manager = PocketTtsManager(language: .english)
                // Download first so progress can be shown; initialize() then loads from cache.
                downloadProgress = 0
                _ = try await PocketTtsResourceDownloader.ensureModels(language: .english) { [weak self] progress in
                    Task { @MainActor in self?.downloadProgress = progress.fractionCompleted }
                }
                downloadProgress = 1
                try await manager.initialize()
                self.manager = manager
                self.modelState = .ready
            } catch {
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
        progress: @escaping (Int, Int) -> Void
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
