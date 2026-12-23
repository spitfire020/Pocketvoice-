import Foundation
import Observation

/// Persists cloned voices (metadata JSON + reference audio + voice data
/// files) in Documents/Voices. Preset voices are not stored.
@Observable
@MainActor
final class VoiceStore {
    private(set) var clonedVoices: [VoiceProfile] = []
    var errorMessage: String?

    private var metadataURL: URL {
        AppDirectories.voices.appendingPathComponent("voices.json")
    }
    @ObservationIgnored private var loadFailed = false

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
            loadFailed = false
        } catch {
            loadFailed = true
            errorMessage = "Saved voices could not be loaded: \(error.localizedDescription)"
        }
    }

    private func save() {
        if loadFailed {
            backupCorruptFile(at: metadataURL)
            loadFailed = false
        }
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
@Observable
@MainActor
final class LibraryStore {
    private(set) var clips: [LibraryClip] = []
    private(set) var downloadedBytes: Int64 = 0
    var errorMessage: String?

    @ObservationIgnored private var fileSizes: [UUID: Int64] = [:]
    @ObservationIgnored private var loadFailed = false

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
        voiceID: UUID? = nil,
        voicePresetID: String? = nil,
        sourceURL: String? = nil,
        sourceTitle: String? = nil,
        preferredRate: Float? = nil
    ) throws -> LibraryClip {
        let wavData = AudioProcessing.processedWAV(wavData)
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
            voiceID: voiceID,
            voicePresetID: voicePresetID,
            filename: filename,
            createdAt: Date(),
            sourceURL: sourceURL,
            sourceTitle: sourceTitle,
            durationSeconds: WAVStitcher.duration(of: wavData),
            preferredRate: preferredRate
        )
        clips.insert(clip, at: 0)
        fileSizes[id] = Int64(wavData.count)
        recomputeDownloadedBytes()
        save()
        return clip
    }

    /// Deletes the clip and its audio file entirely.
    func delete(_ clip: LibraryClip) {
        try? FileManager.default.removeItem(at: url(for: clip))
        clips.removeAll { $0.id == clip.id }
        fileSizes.removeValue(forKey: clip.id)
        recomputeDownloadedBytes()
        save()
    }

    /// Deletes only the downloaded audio, keeping the clip (and its text)
    /// in the library so it can be regenerated for offline listening later.
    func deleteDownload(_ clip: LibraryClip) {
        try? FileManager.default.removeItem(at: url(for: clip))
        fileSizes.removeValue(forKey: clip.id)
        update(clip.id) { $0.isDownloaded = false; $0.lastPosition = 0 }
        recomputeDownloadedBytes()
    }

    /// Stores regenerated audio for a clip whose download was deleted.
    /// Returns false if the clip was removed while regenerating.
    @discardableResult
    func restoreDownload(_ clip: LibraryClip, wavData: Data) throws -> Bool {
        let wavData = AudioProcessing.processedWAV(wavData)
        guard clips.contains(where: { $0.id == clip.id }) else {
            return false
        }
        try wavData.write(to: url(for: clip), options: .atomic)
        fileSizes[clip.id] = Int64(wavData.count)
        let duration = WAVStitcher.duration(of: wavData)
        update(clip.id) {
            $0.isDownloaded = true
            if let duration { $0.durationSeconds = duration }
        }
        recomputeDownloadedBytes()
        return true
    }

    func setPreferredRate(clipID: UUID, rate: Float) {
        update(clipID) { $0.preferredRate = rate }
    }

    /// Converts a stored WAV clip to compact M4A/AAC in place.
    func convertToM4A(_ clip: LibraryClip) async throws {
        guard clip.isDownloaded, clip.filename.lowercased().hasSuffix(".wav") else { return }
        let source = url(for: clip)
        let newName = "\(clip.id.uuidString).m4a"
        let destination = AppDirectories.library.appendingPathComponent(newName)
        try await AudioProcessing.exportM4A(from: source, to: destination)
        try? FileManager.default.removeItem(at: source)
        if let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value {
            fileSizes[clip.id] = size
        }
        update(clip.id) { $0.filename = newName }
        recomputeDownloadedBytes()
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
        guard let index = clips.firstIndex(where: { $0.id == clipID }) else { return }
        guard clips[index].lastPosition != position else { return }
        clips[index].lastPosition = position
        save()
    }

    private func update(_ id: UUID, _ mutate: (inout LibraryClip) -> Void) {
        guard let index = clips.firstIndex(where: { $0.id == id }) else { return }
        mutate(&clips[index])
        save()
    }

    func fileSize(of clip: LibraryClip) -> Int64? {
        guard clip.isDownloaded else { return nil }
        return fileSizes[clip.id]
    }

    private func refreshFileSizes() {
        var sizes: [UUID: Int64] = [:]
        for clip in clips where clip.isDownloaded {
            if let size = (try? FileManager.default.attributesOfItem(atPath: url(for: clip).path)[.size] as? NSNumber)?.int64Value {
                sizes[clip.id] = size
            }
        }
        fileSizes = sizes
        recomputeDownloadedBytes()
    }

    private func recomputeDownloadedBytes() {
        downloadedBytes = clips.filter(\.isDownloaded).reduce(0) { $0 + (fileSizes[$1.id] ?? 0) }
    }

    private func load() {
        guard let data = try? Data(contentsOf: metadataURL) else { return }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            clips = try decoder.decode([LibraryClip].self, from: data)
                .sorted { $0.createdAt > $1.createdAt }
            loadFailed = false
            refreshFileSizes()
        } catch {
            loadFailed = true
            errorMessage = "Your library could not be loaded: \(error.localizedDescription)"
        }
    }

    private func save() {
        if loadFailed {
            backupCorruptFile(at: metadataURL)
            loadFailed = false
        }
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

private func backupCorruptFile(at url: URL) {
    guard FileManager.default.fileExists(atPath: url.path) else { return }
    let stamp = Int(Date().timeIntervalSince1970)
    let backup = url.deletingLastPathComponent()
        .appendingPathComponent("\(url.deletingPathExtension().lastPathComponent).corrupt-\(stamp).json")
    try? FileManager.default.copyItem(at: url, to: backup)
}
