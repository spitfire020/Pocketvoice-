import Foundation
import Observation

/// Persists cloned voices (metadata JSON + reference audio + voice data
/// files) in Documents/Voices. Preset voices are not stored.
@Observable
@MainActor
final class VoiceStore {
    private(set) var clonedVoices: [VoiceProfile] = []
    /// Favourite voice keys (presetID for presets, UUID string for clones),
    /// persisted in UserDefaults so presets (rebuilt each launch) keep theirs.
    private(set) var favouriteVoiceKeys: Set<String> = []
    var errorMessage: String?

    private static let favouritesDefaultsKey = "favouriteVoiceKeys"

    private var metadataURL: URL {
        AppDirectories.voices.appendingPathComponent("voices.json")
    }
    @ObservationIgnored private var loadFailed = false

    init() {
        AppDirectories.ensureCreated()
        favouriteVoiceKeys = Set(
            UserDefaults.standard.stringArray(forKey: Self.favouritesDefaultsKey) ?? []
        )
        load()
    }

    static func favouriteKey(for voice: VoiceProfile) -> String {
        voice.presetID ?? voice.id.uuidString
    }

    func isFavourite(_ voice: VoiceProfile) -> Bool {
        favouriteVoiceKeys.contains(Self.favouriteKey(for: voice))
    }

    func toggleFavourite(_ voice: VoiceProfile) {
        let key = Self.favouriteKey(for: voice)
        if favouriteVoiceKeys.contains(key) {
            favouriteVoiceKeys.remove(key)
        } else {
            favouriteVoiceKeys.insert(key)
        }
        UserDefaults.standard.set(
            Array(favouriteVoiceKeys).sorted(),
            forKey: Self.favouritesDefaultsKey
        )
    }

    var favouriteVoices: [VoiceProfile] {
        allVoices.filter { isFavourite($0) }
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
        if favouriteVoiceKeys.remove(Self.favouriteKey(for: voice)) != nil {
            UserDefaults.standard.set(
                Array(favouriteVoiceKeys).sorted(),
                forKey: Self.favouritesDefaultsKey
            )
        }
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

    private static func fileSize(at url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
    }

    /// Copies a WAV file into the library and records its metadata.
    @discardableResult
    func add(
        wavFileURL: URL,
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
        let destination = AppDirectories.library.appendingPathComponent(filename)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.copyItem(at: wavFileURL, to: destination)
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
            durationSeconds: WAVStitcher.duration(ofFileAt: destination)
                    )
                            clips.insert(clip, at: 0)
                                    fileSizes[id] = Self.fileSize(at: destination)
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

                                                                                                                        /// Deletes o, preferredRate: preferredRate
        )
        clips.insert(clip, at: 0)
        fileSizes[id] = Self.fileSize(at: destination)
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
    func restoreDownload(_ clip: LibraryClip, wavFileURL: URL) throws -> Bool {
        guard clips.contains(where: { $0.id == clip.id }) else {
            return false
        }
        let destination = url(for: clip)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.copyItem(at: wavFileURL, to: destination)
        fileSizes[clip.id] = Self.fileSize(at: destination)
        let duration = WAVStitcher.duration(ofFileAt: destination)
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

    /// Deletes every clip generated with a cloned voice (voice deletion).
    func deleteClips(forVoiceID voiceID: UUID) {
        for clip in clips where clip.voiceID == voiceID {
            try? FileManager.default.removeItem(at: url(for: clip))
            fileSizes.removeValue(forKey: clip.id)
        }
        clips.removeAll { $0.voiceID == voiceID }
        recomputeDownloadedBytes(); save()
    }

    func addBookmark(_ clip: LibraryClip, position: Double, label: String) {
        update(clip.id) { $0.bookmarks.append(ClipBookmark(positionSeconds: position, label: label)); $0.bookmarks.sort { $0.positionSeconds < $1.positionSeconds } }
    }
    func removeBookmark(_ clip: LibraryClip, bookmarkID: UUID) {
        update(clip.id) { $0.bookmarks.removeAll { $0.id == bookmarkID } }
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

/// Global pronunciation dictionary: word/name -> spoken form, applied
/// before synthesis. Persisted in Documents/pronunciations.json.
struct PronunciationEntry: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var word: String
    var spoken: String
}
@Observable @MainActor
final class PronunciationStore {
    private(set) var entries: [PronunciationEntry] = []
    var errorMessage: String?
    private var url: URL { AppDirectories.documents.appendingPathComponent("pronunciations.json") }
    init() { if let d = try? Data(contentsOf: url), let e = try? JSONDecoder().decode([PronunciationEntry].self, from: d) { entries = e } }
    func add(word: String, spoken: String) {
        let w = word.trimmingCharacters(in: .whitespacesAndNewlines), s = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !w.isEmpty, !s.isEmpty else { return }
        entries.removeAll { $0.word.localizedCaseInsensitiveCompare(w) == .orderedSame }
        entries.append(PronunciationEntry(word: w, spoken: s)); entries.sort { $0.word.localizedCaseInsensitiveCompare($1.word) == .orderedAscending }; save()
    }
    func delete(_ entry: PronunciationEntry) { entries.removeAll { $0.id == entry.id }; save() }
    func apply(to text: String) -> String {
        var result = text
        for entry in entries.sorted(by: { $0.word.count > $1.word.count }) {
            let pattern = "(?i)(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: entry.word) + "(?![\\p{L}\\p{N}])"
            guard let re = try? NSRegularExpression(pattern: pattern) else { continue }
            result = re.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: NSRegularExpression.escapedTemplate(for: entry.spoken))
        }
        return result
    }
    private func save() { do { try JSONEncoder().encode(entries).write(to: url, options: .atomic) } catch { errorMessage = "Pronunciations could not be saved." } }
}

/// Chapter/section markers derived from document headings.
struct ChapterMarker: Identifiable { let id = UUID(); let title: String; let fraction: Double }
enum DocumentNavigation {
    static func chapters(in text: String) -> [ChapterMarker] {
        let lines = text.components(separatedBy: .newlines); var offset = 0; var out: [ChapterMarker] = []
        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces)
            let isHeading = t.hasPrefix("#") || t.lowercased().hasPrefix("chapter ") || t.lowercased().hasPrefix("part ")
            if isHeading, t.count > 2, t.count < 120 {
                out.append(ChapterMarker(title: t.trimmingCharacters(in: CharacterSet(charactersIn: "# ")), fraction: text.isEmpty ? 0 : Double(offset) / Double(text.count)))
            }
            offset += line.count + 1
        }
        return out
    }
    static func search(_ query: String, in text: String) -> [(snippet: String, fraction: Double)] {
        guard query.count >= 2 else { return [] }
        var out: [(String, Double)] = []; var start = text.startIndex
        while out.count < 20, let r = text.range(of: query, options: .caseInsensitive, range: start..<text.endIndex) {
            let lo = text.index(r.lowerBound, offsetBy: -40, limitedBy: text.startIndex) ?? text.startIndex
            let hi = text.index(r.upperBound, offsetBy: 40, limitedBy: text.endIndex) ?? text.endIndex
            out.append((String(text[lo..<hi]).replacingOccurrences(of: "\n", with: " "), Double(text.distance(from: text.startIndex, to: r.lowerBound)) / Double(max(1, text.count))))
            start = r.upperBound
        }
        return out
    }
}
