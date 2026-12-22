import Foundation

/// Persists cloned voices (metadata JSON + reference audio + voice data
/// files) in Documents/Voices. Preset voices are not stored.
@MainActor
final class VoiceStore: ObservableObject {
    @Published private(set) var clonedVoices: [VoiceProfile] = []
    @Published var errorMessage: String?

    private var metadataURL: URL {
        AppDirectories.voices.appendingPathComponent("voices.json")
    }

    init() {
        AppDirectories.ensureCreated()
        load()
    }

    var allVoices: [VoiceProfile] {
        PresetVoices.all + clonedVoices
    }

    func voice(withID id: UUID?) -> VoiceProfile {
        guard let id else { return PresetVoices.defaultVoice }
        return allVoices.first(where: { $0.id == id }) ?? PresetVoices.defaultVoice
    }

    func add(_ voice: VoiceProfile) {
        clonedVoices.append(voice)
        save()
    }

    func delete(_ voice: VoiceProfile) {
        guard voice.isCloned else { return }
        for filename in [voice.referenceFilename, voice.voiceDataFilename].compactMap({ $0 }) {
            try? FileManager.default.removeItem(
                at: AppDirectories.voices.appendingPathComponent(filename)
            )
        }
        clonedVoices.removeAll { $0.id == voice.id }
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: metadataURL) else { return }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            clonedVoices = try decoder.decode([VoiceProfile].self, from: data)
        } catch {
            errorMessage = "Saved voices could not be loaded: \(error.localizedDescription)"
        }
    }

    private func save() {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(clonedVoices)
            try data.write(to: metadataURL, options: .atomic)
        } catch {
            errorMessage = "Voices could not be saved: \(error.localizedDescription)"
        }
    }
}

/// Persists generated clips (metadata JSON + WAV files) in Documents/Library.
@MainActor
final class LibraryStore: ObservableObject {
    @Published private(set) var clips: [LibraryClip] = []
    @Published var errorMessage: String?

    private var metadataURL: URL {
        AppDirectories.library.appendingPathComponent("clips.json")
    }

    init() {
        AppDirectories.ensureCreated()
        load()
    }

    func url(for clip: LibraryClip) -> URL {
        AppDirectories.library.appendingPathComponent(clip.filename)
    }

    /// Writes WAV data into the library and records its metadata.
    @discardableResult
    func add(
        wavData: Data,
        text: String,
        voiceName: String,
        sourceURL: String? = nil,
        sourceTitle: String? = nil
    ) throws -> LibraryClip {
        let id = UUID()
        let filename = "\(id.uuidString).wav"
        try wavData.write(
            to: AppDirectories.library.appendingPathComponent(filename),
            options: .atomic
        )
        let clip = LibraryClip(
            id: id,
            text: text,
            voiceName: voiceName,
            filename: filename,
            createdAt: Date(),
            sourceURL: sourceURL,
            sourceTitle: sourceTitle
        )
        clips.insert(clip, at: 0)
        save()
        return clip
    }

    /// Deletes the clip and its audio file entirely.
    func delete(_ clip: LibraryClip) {
        try? FileManager.default.removeItem(at: url(for: clip))
        clips.removeAll { $0.id == clip.id }
        save()
    }

    /// Deletes only the downloaded audio, keeping the clip (and its text)
    /// in the library so it can be regenerated for offline listening later.
    func deleteDownload(_ clip: LibraryClip) {
        try? FileManager.default.removeItem(at: url(for: clip))
        update(clip.id) { $0.isDownloaded = false; $0.lastPosition = 0 }
    }

    /// Stores regenerated audio for a clip whose download was deleted.
    func restoreDownload(_ clip: LibraryClip, wavData: Data) throws {
        try wavData.write(to: url(for: clip), options: .atomic)
        update(clip.id) { $0.isDownloaded = true }
    }

    func toggleFavourite(_ clip: LibraryClip) {
        update(clip.id) { $0.isFavourite.toggle() }
    }

    func rename(_ clip: LibraryClip, to title: String) {
        update(clip.id) { $0.title = title.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    func setDuration(_ clip: LibraryClip, seconds: Double) {
        update(clip.id) { $0.durationSeconds = seconds }
    }

    func updatePosition(clipID: UUID, position: Double) {
        // Avoid rewriting JSON every second while playing: only persist
        // meaningful changes; AppState throttles calls further.
        guard let index = clips.firstIndex(where: { $0.id == clipID }) else { return }
        clips[index].lastPosition = position
        save()
    }

    private func update(_ id: UUID, _ mutate: (inout LibraryClip) -> Void) {
        guard let index = clips.firstIndex(where: { $0.id == id }) else { return }
        mutate(&clips[index])
        save()
    }

    /// Total bytes of downloaded clip audio on disk.
    var downloadedBytes: Int64 {
        clips.filter(\.isDownloaded).reduce(0) { total, clip in
            let size = (try? FileManager.default.attributesOfItem(atPath: url(for: clip).path)[.size] as? NSNumber)?.int64Value ?? 0
            return total + size
        }
    }

    func fileSize(of clip: LibraryClip) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url(for: clip).path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    private func load() {
        guard let data = try? Data(contentsOf: metadataURL) else { return }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            clips = try decoder.decode([LibraryClip].self, from: data)
                .sorted { $0.createdAt > $1.createdAt }
        } catch {
            errorMessage = "Your library could not be loaded: \(error.localizedDescription)"
        }
    }

    private func save() {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(clips)
            try data.write(to: metadataURL, options: .atomic)
        } catch {
            errorMessage = "Your library could not be saved: \(error.localizedDescription)"
        }
    }
}
