import Foundation
import FluidAudio

/// Adapter around FluidAudio's Pocket TTS manager.
///
/// This is the ONLY file that talks to FluidAudio, so if the upstream API
/// changes, this is the single place to fix.
///
/// API verified against the FluidAudio README and Documentation/TTS/PocketTTS.md
/// (github.com/FluidInference/FluidAudio, checked 22 Dec 2026):
///   - `PocketTtsManager(language: .english)` — an actor; language is immutable.
///   - `try await manager.initialize()` — downloads the English CoreML pack
///     from Hugging Face on first use, then loads it. No progress callback is
///     documented, so the UI shows an indeterminate state.
///   - `try await manager.synthesize(text:)` -> WAV `Data` at 24 kHz.
///   - `try await manager.synthesize(text:voiceData:)` for cloned voices.
///   - `try await manager.cloneVoice(from: URL)` -> `PocketTtsVoiceData`
///     (1–30 s sample; the Mimi encoder model downloads on first clone).
///   - `saveClonedVoice(_:to:)` / `loadClonedVoice(from:)` persist voice data.
///
/// Less certain, isolated here:
///   - `synthesize(text:voice:)` with a preset voice name. The docs show
///     preset synthesis via the manager's default voice and a `voice:`
///     parameter in the session API (`makeSession(voice: "alba")`); the
///     manager source resolves `voice ?? defaultVoice`. If this label
///     differs in the resolved package version, adjust it here only.
///   - `saveClonedVoice`/`loadClonedVoice` are shown without `await` in the
///     docs but the manager is an actor, so they are awaited here. Awaiting
///     a non-async call is a warning, not an error.
@MainActor
final class TTSEngine: ObservableObject {
    enum ModelState: Equatable {
        case notPrepared
        case preparing
        case ready
        case failed(String)
    }

    @Published private(set) var modelState: ModelState = .notPrepared

    private var manager: PocketTtsManager?

    var isReady: Bool { modelState == .ready }

    /// Downloads (first launch) and loads the English Pocket TTS model.
    /// Safe to call repeatedly; concurrent calls share the preparing state.
    func prepare() async {
        switch modelState {
        case .ready, .preparing:
            return
        case .notPrepared, .failed:
            break
        }
        modelState = .preparing
        do {
            let manager = PocketTtsManager(language: .english)
            try await manager.initialize()
            self.manager = manager
            modelState = .ready
        } catch {
            modelState = .failed(error.localizedDescription)
        }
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

    /// Synthesizes speech and returns WAV data (24 kHz mono).
    func synthesize(text: String, voice: VoiceProfile) async throws -> Data {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw EngineError.emptyText }
        let manager = try await requireManager()

        switch voice.kind {
        case .preset:
            let presetID = voice.presetID ?? PresetVoices.defaultVoice.presetID ?? "alba"
            return try await manager.synthesize(text: trimmed, voice: presetID)
        case .cloned:
            guard let filename = voice.voiceDataFilename else {
                throw EngineError.missingVoiceData
            }
            let url = AppDirectories.voices.appendingPathComponent(filename)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw EngineError.missingVoiceData
            }
            let voiceData = try await manager.loadClonedVoice(from: url)
            return try await manager.synthesize(text: trimmed, voiceData: voiceData)
        }
    }

    /// Synthesizes long text (e.g. an extracted article) in sentence-based
    /// chunks, reporting progress, and stitches the WAV output into one file.
    func synthesizeLong(
        text: String,
        voice: VoiceProfile,
        progress: @escaping (Int, Int) -> Void
    ) async throws -> Data {
        let chunks = TextChunker.chunks(from: text)
        guard chunks.count > 1 else {
            progress(1, 1)
            return try await synthesize(text: text, voice: voice)
        }
        var parts: [Data] = []
        for (index, chunk) in chunks.enumerated() {
            progress(index, chunks.count)
            parts.append(try await synthesize(text: chunk, voice: voice))
        }
        progress(chunks.count, chunks.count)
        if let stitched = WAVStitcher.stitch(parts) {
            return stitched
        }
        // Unexpected WAV layout: fall back to one synthesis call.
        return try await synthesize(text: text, voice: voice)
    }

    /// Clones a voice from a reference recording and saves the resulting
    /// voice data to `voiceDataURL` for reuse across launches.
    func cloneVoice(referenceURL: URL, savingTo voiceDataURL: URL) async throws {
        let manager = try await requireManager()
        let voiceData = try await manager.cloneVoice(from: referenceURL)
        try await manager.saveClonedVoice(voiceData, to: voiceDataURL)
    }

    enum EngineError: LocalizedError {
        case emptyText
        case missingVoiceData
        case modelUnavailable(String)

        var errorDescription: String? {
            switch self {
            case .emptyText:
                return "Enter some text first."
            case .missingVoiceData:
                return "This cloned voice's data file is missing. Please clone the voice again."
            case .modelUnavailable(let message):
                return "The on-device model isn't ready: \(message)"
            }
        }
    }
}
