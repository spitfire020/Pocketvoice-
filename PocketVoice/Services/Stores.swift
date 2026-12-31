import Foundation
import Observation

/// Per-voice Voice Studio preferences: default pace, expressiveness preset,
/// and voice-specific pronunciation overrides.
struct VoiceStudioTuning: Codable, Equatable, Sendable {
    var pace: Float = 1.0
    var stylePresetRaw: String = "natural"
    var pronunciations: [PronunciationEntry] = []

    init(
        pace: Float = 1.0,
        stylePresetRaw: String = "natural",
        pronunciations: [PronunciationEntry] = []
    ) {
        self.pace = pace
        self.stylePresetRaw = stylePresetRaw
        self.pronunciations = pronunciations
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawPace = (try? container.decodeIfPresent(Float.self, forKey: .pace)) ?? 1.0
        pace = rawPace.isFinite ? rawPace : 1.0
        stylePresetRaw = (try? container.decodeIfPresent(String.self, forKey: .stylePresetRaw)) ?? "natural"
        let rawPronunciations = (try? container.decodeIfPresent([PronunciationEntry].self, forKey: .pronunciations)) ?? []
        pronunciations = PronunciationStore.sanitized(rawPronunciations)
    }
}

/// Persists cloned voices (metadata JSON + reference audio + voice data
/// files) in Documents/Voices. Preset voices are not stored.
@Observable
@MainActor
final class VoiceStore {
    private(set) var clonedVoices: [VoiceProfile] = []
    /// Per-voice Studio tuning keyed by presetID (for presets) or UUID string (for clones).
    private(set) var tunings: [String: VoiceStudioTuning] = [:]
    /// Favourite voice keys (presetID for presets, UUID string for clones),
    /// persisted in UserDefaults so presets (rebuilt each launch) keep theirs.
    private(set) var favouriteVoiceKeys: Set<String> = []
    var errorMessage: String?
    var recoveryNotice: String?

    private static let favouritesDefaultsKey = "favouriteVoiceKeys"

    @ObservationIgnored private let voicesDirectory: URL
    private var metadataURL: URL {
        voicesDirectory.appendingPathComponent("voices.json")
    }
    private var tuningsURL: URL {
        voicesDirectory.appendingPathComponent("voice_tunings.json")
    }
    @ObservationIgnored private var loadFailed = false
    @ObservationIgnored private var tuningsLoadFailed = false
    @ObservationIgnored private var pronunciationRegexCache: [String: (entries: [PronunciationEntry], regex: NSRegularExpression, map: [String: String])] = [:]

    init(voicesDirectory: URL = AppDirectories.voices) {
        self.voicesDirectory = voicesDirectory
        if voicesDirectory == AppDirectories.voices {
            AppDirectories.ensureCreated()
        } else {
            try? FileManager.default.createDirectory(at: voicesDirectory, withIntermediateDirectories: true)
        }
        favouriteVoiceKeys = Set(
            UserDefaults.standard.stringArray(forKey: Self.favouritesDefaultsKey) ?? []
        )
        load()
        loadTunings()
    }

    static func favouriteKey(for voice: VoiceProfile) -> String {
        voice.presetID ?? voice.id.uuidString
    }

    func tuning(for voice: VoiceProfile) -> VoiceStudioTuning {
        tunings[Self.favouriteKey(for: voice)] ?? VoiceStudioTuning()
    }

    func setTuning(_ tuning: VoiceStudioTuning, for voice: VoiceProfile) {
        let key = Self.favouriteKey(for: voice)
        let previous = tunings[key]
        var sanitized = tuning
        sanitized.pronunciations = PronunciationStore.sanitized(tuning.pronunciations)
        tunings[key] = sanitized
        pronunciationRegexCache.removeValue(forKey: key)
        if !saveTunings() {
            tunings[key] = previous
            pronunciationRegexCache.removeValue(forKey: key)
        }
    }

    func applyVoicePronunciations(to text: String, voiceKey: String) -> String {
        guard let rawList = tunings[voiceKey]?.pronunciations, !rawList.isEmpty else { return text }
        let list = PronunciationStore.sanitized(rawList)
        guard !list.isEmpty else { return text }
        let compiled: (regex: NSRegularExpression, map: [String: String])
        if let cached = pronunciationRegexCache[voiceKey], cached.entries == list {
            compiled = (cached.regex, cached.map)
        } else {
            let sorted = list.sorted { $0.word.count > $1.word.count }
            var map: [String: String] = [:]
            for entry in sorted {
                map[entry.word.lowercased()] = entry.spoken
            }
            let alternation = sorted.map { NSRegularExpression.escapedPattern(for: $0.word) }.joined(separator: "|")
            let pattern = "(?i)(?<![\\p{L}\\p{N}])(?:" + alternation + ")(?![\\p{L}\\p{N}])"
            guard let re = try? NSRegularExpression(pattern: pattern) else { return text }
            pronunciationRegexCache[voiceKey] = (entries: list, regex: re, map: map)
            compiled = (re, map)
        }
        var result = text
        let matches = compiled.regex.matches(in: result, range: NSRange(result.startIndex..., in: result))
        for match in matches.reversed() {
            guard let range = Range(match.range, in: result),
                  let replacement = compiled.map[result[range].lowercased()] else { continue }
            result.replaceSubrange(range, with: replacement)
        }
        return result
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
        if !save() {
            clonedVoices.removeAll { $0.id == voice.id }
        }
    }

    func rename(_ voice: VoiceProfile, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard voice.isCloned, !trimmed.isEmpty,
              let index = clonedVoices.firstIndex(where: { $0.id == voice.id }) else { return }
        let previousName = clonedVoices[index].name
        clonedVoices[index].name = trimmed
        if !save() {
            clonedVoices[index].name = previousName
        }
    }

    func replaceSample(for voiceID: UUID, referenceFilename: String, voiceDataFilename: String) {
        guard let index = clonedVoices.firstIndex(where: { $0.id == voiceID }) else { return }
        let oldRef = clonedVoices[index].referenceFilename
        let oldData = clonedVoices[index].voiceDataFilename
        clonedVoices[index].referenceFilename = referenceFilename
        clonedVoices[index].voiceDataFilename = voiceDataFilename
        guard save() else {
            clonedVoices[index].referenceFilename = oldRef
            clonedVoices[index].voiceDataFilename = oldData
            return
        }
        if let oldRef, oldRef != referenceFilename {
            LibraryStore.removeContainedFile(filename: oldRef, under: voicesDirectory)
        }
        if let oldData, oldData != voiceDataFilename {
            LibraryStore.removeContainedFile(filename: oldData, under: voicesDirectory)
        }
        removeCachedVoiceDataFiles(for: voiceID)
    }

    func delete(_ voice: VoiceProfile) {
        guard voice.isCloned,
              let index = clonedVoices.firstIndex(where: { $0.id == voice.id }) else { return }
        let removed = clonedVoices.remove(at: index)
        guard save() else {
            clonedVoices.insert(removed, at: min(index, clonedVoices.count))
            return
        }
        for filename in [removed.referenceFilename, removed.voiceDataFilename].compactMap({ $0 }) {
            LibraryStore.removeContainedFile(filename: filename, under: voicesDirectory)
        }
        removeCachedVoiceDataFiles(for: removed.id)
        let key = Self.favouriteKey(for: removed)
        pronunciationRegexCache.removeValue(forKey: key)
        if tunings.removeValue(forKey: key) != nil {
            saveTunings()
        }
        if favouriteVoiceKeys.remove(key) != nil {
            UserDefaults.standard.set(
                Array(favouriteVoiceKeys).sorted(),
                forKey: Self.favouritesDefaultsKey
            )
        }
    }

    private func removeCachedVoiceDataFiles(for voiceID: UUID) {
        let prefix = "\(voiceID.uuidString)-voice-"
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: voicesDirectory,
            includingPropertiesForKeys: nil
        ) else { return }
        for entry in entries {
            let name = entry.lastPathComponent
            if name.hasPrefix(prefix) && name.hasSuffix(".bin") {
                try? FileManager.default.removeItem(at: entry)
            }
        }
    }

    private func load() {
        let result: ResilientJSONStore.LoadResult<[VoiceProfile]> = ResilientJSONStore.load(
            from: metadataURL,
            label: "saved voices"
        )
        switch result {
        case .missing:
            loadFailed = false
        case .loaded(let voices):
            clonedVoices = voices
            loadFailed = false
        case .recovered(let voices, let notice):
            clonedVoices = voices
            loadFailed = false
            recoveryNotice = notice
        case .failed(let message):
            loadFailed = true
            errorMessage = message
        }
    }

    private func loadTunings() {
        let result: ResilientJSONStore.LoadResult<[String: VoiceStudioTuning]> = ResilientJSONStore.load(
            from: tuningsURL,
            label: "voice settings"
        )
        switch result {
        case .missing:
            tuningsLoadFailed = false
        case .loaded(let decoded):
            tunings = decoded
            tuningsLoadFailed = false
        case .recovered(let decoded, let notice):
            tunings = decoded
            tuningsLoadFailed = false
            recoveryNotice = recoveryNotice ?? notice
        case .failed(let message):
            tuningsLoadFailed = true
            errorMessage = errorMessage ?? message
        }
    }

    @discardableResult
    private func saveTunings() -> Bool {
        if tuningsLoadFailed {
            guard backupCorruptFile(at: tuningsURL) else {
                errorMessage = "Could not back up corrupted voice settings; save aborted."
                return false
            }
            tuningsLoadFailed = false
        }
        do {
            try ResilientJSONStore.save(tunings, to: tuningsURL, prettyPrinted: true)
            return true
        } catch {
            errorMessage = "Voice settings could not be saved: \(error.localizedDescription)"
            return false
        }
    }

    @discardableResult
    private func save() -> Bool {
        if loadFailed {
            guard backupCorruptFile(at: metadataURL) else {
                errorMessage = "Could not back up corrupted voices metadata; save aborted."
                return false
            }
            loadFailed = false
        }
        do {
            try ResilientJSONStore.save(clonedVoices, to: metadataURL, prettyPrinted: true)
            return true
        } catch {
            errorMessage = "Voices could not be saved: \(error.localizedDescription)"
            return false
        }
    }
}

/// Persists generated clips (metadata JSON + WAV/M4A files) in Documents/Library.
@Observable
@MainActor
final class LibraryStore {
    private(set) var clips: [LibraryClip] = []
    private(set) var collections: [LibraryCollection] = []
    private(set) var downloadedBytes: Int64 = 0
    private(set) var convertingIDs: Set<UUID> = []
    /// Bumped whenever on-disk book chapter audio is saved, compressed, or deleted
    /// so SwiftUI views querying disk presence stay reactive.
    private(set) var chapterAudioRevision: Int = 0
    /// Active offline download, if any. Library rows read this for
    /// percentage, chunk progress, and ETA.
    private(set) var downloadProgress: LibraryDownloadProgress?
    var errorMessage: String?
    var recoveryNotice: String?

    nonisolated static let externalTextThreshold = 2_000

    @ObservationIgnored private var fileSizes: [UUID: Int64] = [:]
    @ObservationIgnored private var bookAudioBytes: [UUID: Int64] = [:]
    @ObservationIgnored private var loadFailed = false
    @ObservationIgnored private var collectionsLoadFailed = false
    @ObservationIgnored private var unreadableExternalTextIDs: Set<UUID> = []
    @ObservationIgnored private var lastChapterProgressSaveAt: [UUID: Date] = [:]
    @ObservationIgnored private let libraryRoot: URL
    @ObservationIgnored private let saveQueue = DispatchQueue(label: "com.pocketvoice.library-store.save", qos: .utility)
    @ObservationIgnored private var pendingSaveTask: Task<Void, Never>?
    @ObservationIgnored private var hasPendingSave = false

    private var metadataURL: URL {
        libraryRoot.appendingPathComponent("clips.json")
    }
    private var collectionsURL: URL {
        libraryRoot.appendingPathComponent("collections.json")
    }

    init(libraryRoot: URL = AppDirectories.library) {
        self.libraryRoot = libraryRoot
        if libraryRoot == AppDirectories.library {
            AppDirectories.ensureCreated()
        } else {
            try? FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(
                at: libraryRoot.appendingPathComponent("books", isDirectory: true),
                withIntermediateDirectories: true
            )
            try? FileManager.default.createDirectory(
                at: libraryRoot.appendingPathComponent("texts", isDirectory: true),
                withIntermediateDirectories: true
            )
        }
        load()
        loadCollections()
        if libraryRoot == AppDirectories.library && !loadFailed {
            LiveReaderDiskStore().pruneOrphans(validClipIDs: Set(clips.map(\.id)))
        }
    }

    func beginDownload(clipID: UUID, isResuming: Bool) {
        downloadProgress = LibraryDownloadProgress(
            clipID: clipID,
            progress: TTSEngine.GenerationProgress(
                fraction: 0, chunkDone: 0, chunkTotal: 1,
                generatedAudioSeconds: 0, estimatedTotalAudioSeconds: 0,
                elapsedSeconds: 0, etaSeconds: nil, speedRTFx: nil
            ),
            isResuming: isResuming
        )
    }

    func updateDownloadProgress(clipID: UUID, progress: TTSEngine.GenerationProgress) {
        guard downloadProgress?.clipID == clipID else { return }
        downloadProgress?.progress = progress
    }

    func endDownload(clipID: UUID) {
        if downloadProgress?.clipID == clipID {
            downloadProgress = nil
        }
    }

    func isDownloading(_ clip: LibraryClip) -> Bool {
        downloadProgress?.clipID == clip.id
    }

    // MARK: - Collections & Auto-Add Domain Rules

    nonisolated static func normalizeDomain(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return "" }
        let candidateHost: String
        if trimmed.contains("://"), let host = URL(string: trimmed)?.host {
            candidateHost = host.lowercased()
        } else {
            candidateHost = trimmed
                .components(separatedBy: CharacterSet(charactersIn: "/?#"))
                .first ?? trimmed
        }
        return candidateHost.hasPrefix("www.") ? String(candidateHost.dropFirst(4)) : candidateHost
    }

    func matchingCollectionID(forSourceURL sourceURL: String?) -> UUID? {
        guard let sourceURL, !sourceURL.isEmpty else { return nil }
        let host = Self.normalizeDomain(sourceURL)
        guard !host.isEmpty else { return nil }
        return collections.first(where: { collection in
            collection.autoAddDomains.contains { rule in
                let normalizedRule = Self.normalizeDomain(rule)
                return !normalizedRule.isEmpty && (host == normalizedRule || host.hasSuffix("." + normalizedRule))
            }
        })?.id
    }

    @discardableResult
    func saveCollection(
        id: UUID? = nil,
        name: String,
        icon: String,
        rawDomains: String,
        preferredVoicePresetID: String? = nil,
        preferredVoiceID: UUID? = nil,
        preferredVoiceName: String? = nil,
        preferredRate: Float? = nil
    ) -> LibraryCollection? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return nil }
        let domains = Array(Set(
            rawDomains
                .components(separatedBy: CharacterSet(charactersIn: ",\n;"))
                .map { Self.normalizeDomain($0) }
                .filter { !$0.isEmpty }
        )).sorted()
        let clampedRate = preferredRate.flatMap { $0.isFinite ? min(4.0, max(0.5, $0)) : nil }

        let previousCollections = collections
        let saved: LibraryCollection
        if let id, let idx = collections.firstIndex(where: { $0.id == id }) {
            collections[idx].name = trimmedName
            collections[idx].icon = icon.isEmpty ? "folder.fill" : icon
            collections[idx].autoAddDomains = domains
            collections[idx].preferredVoicePresetID = preferredVoicePresetID
            collections[idx].preferredVoiceID = preferredVoiceID
            collections[idx].preferredVoiceName = preferredVoiceName
            collections[idx].preferredRate = clampedRate
            saved = collections[idx]
        } else {
            let created = LibraryCollection(
                name: trimmedName,
                icon: icon.isEmpty ? "folder.fill" : icon,
                autoAddDomains: domains,
                preferredVoicePresetID: preferredVoicePresetID,
                preferredVoiceID: preferredVoiceID,
                preferredVoiceName: preferredVoiceName,
                preferredRate: clampedRate
            )
            collections.append(created)
            saved = created
        }
        guard saveCollections() else {
            collections = previousCollections
            return nil
        }

        // Retroactively auto-assign unassigned clips matching the updated domain rules.
        if !domains.isEmpty {
            var clipsChanged = false
            for idx in clips.indices where clips[idx].collectionID == nil {
                guard let source = clips[idx].sourceURL else { continue }
                let host = Self.normalizeDomain(source)
                if domains.contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
                    clips[idx].collectionID = saved.id
                    clipsChanged = true
                }
            }
            if clipsChanged { save() }
        }
        return saved
    }

    func deleteCollection(_ collection: LibraryCollection) {
        let previousCollections = collections
        collections.removeAll { $0.id == collection.id }
        guard saveCollections() else {
            collections = previousCollections
            return
        }
        var clipsChanged = false
        for idx in clips.indices where clips[idx].collectionID == collection.id {
            clips[idx].collectionID = nil
            clipsChanged = true
        }
        if clipsChanged { save() }
    }

    func setCollection(_ collectionID: UUID?, for clip: LibraryClip) {
        update(clip.id) { $0.collectionID = collectionID }
    }

    private func loadCollections() {
        let result: ResilientJSONStore.LoadResult<[LibraryCollection]> = ResilientJSONStore.load(
            from: collectionsURL,
            label: "collections"
        )
        switch result {
        case .missing:
            break
        case .loaded(let decoded):
            collections = decoded
            collectionsLoadFailed = false
        case .recovered(let decoded, let notice):
            collections = decoded
            collectionsLoadFailed = false
            recoveryNotice = recoveryNotice ?? notice
        case .failed(let message):
            collectionsLoadFailed = true
            errorMessage = errorMessage ?? message
        }
    }

    @discardableResult
    private func saveCollections() -> Bool {
        if collectionsLoadFailed {
            // Preserve the corrupt file (and its .bak) for recovery and
            // report failure so callers roll back instead of claiming
            // success for a save that never happened.
            errorMessage = "Collections could not be loaded, so changes can't be saved safely."
            return false
        }
        do {
            try ResilientJSONStore.save(collections, to: collectionsURL, prettyPrinted: true)
            return true
        } catch {
            errorMessage = "Collections could not be saved: \(error.localizedDescription)"
            return false
        }
    }

    func url(for clip: LibraryClip) -> URL {
        // Persisted filenames are untrusted (crafted/restored JSON): never
        // resolve an empty or traversing filename to the library root or
        // outside it. Fall back to the canonical per-clip filename.
        Self.containedFileURL(filename: clip.filename, under: libraryRoot)
            ?? libraryRoot.appendingPathComponent("\(clip.id.uuidString).wav")
    }

    /// Strict single-filename URL resolver preventing empty filenames,
    /// directory deletion, and `../` path traversal outside `root`.
    nonisolated static func containedFileURL(filename: String, under root: URL) -> URL? {
        let trimmed = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0")
        else { return nil }
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
        let candidate = root.appendingPathComponent(trimmed, isDirectory: false)
        let resolvedPath = candidate.resolvingSymlinksInPath().standardizedFileURL.path
        guard resolvedPath.hasPrefix(rootPath + "/"),
              resolvedPath != rootPath
        else { return nil }
        return candidate
    }

    /// Removes a regular file only if `filename` resolves strictly inside `root`.
    nonisolated static func removeContainedFile(filename: String, under root: URL) {
        guard let target = containedFileURL(filename: filename, under: root) else { return }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.path, isDirectory: &isDir),
              !isDir.boolValue
        else { return }
        try? FileManager.default.removeItem(at: target)
    }

    /// Moves `staging` onto `destination`, preserving any previous file as
    /// a backup until the caller commits metadata. Returns the backup URL
    /// (nil when there was no previous file). Pair with
    /// `rollbackCommittedFile` on metadata-save failure so a failed save
    /// never leaves new audio under old metadata (or destroys old audio).
    nonisolated static func commitStagedFile(_ staging: URL, to destination: URL) throws -> URL? {
        let fm = FileManager.default
        var backup: URL?
        if fm.fileExists(atPath: destination.path) {
            let backupURL = destination.deletingLastPathComponent()
                .appendingPathComponent(".\(UUID().uuidString).bak.tmp")
            try fm.moveItem(at: destination, to: backupURL)
            backup = backupURL
        }
        do {
            try fm.moveItem(at: staging, to: destination)
        } catch {
            if let backup {
                try? fm.moveItem(at: backup, to: destination)
            }
            throw error
        }
        return backup
    }

    nonisolated static func rollbackCommittedFile(destination: URL, backup: URL?) {
        let fm = FileManager.default
        try? fm.removeItem(at: destination)
        if let backup {
            try? fm.moveItem(at: backup, to: destination)
        }
    }

    nonisolated static func discardCommittedBackup(_ backup: URL?) {
        if let backup {
            try? FileManager.default.removeItem(at: backup)
        }
    }

    nonisolated private static func fileSize(at url: URL) -> Int64 {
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
        preferredRate: Float? = nil,
        paragraphTimings: [ParagraphTiming]? = nil
    ) throws -> LibraryClip {
        let id = UUID()
        let filename = "\(id.uuidString).wav"
        let destination = libraryRoot.appendingPathComponent(filename)
        try? FileManager.default.removeItem(at: destination)
        if Self.fileSize(at: wavFileURL) <= 25_000_000,
           let raw = try? Data(contentsOf: wavFileURL) {
            var processed = AudioProcessing.processedWAV(raw)
            if voiceID != nil {
                processed = CloneSafety.addingDisclosure(to: processed, voiceName: voiceName)
            }
            try processed.write(to: destination, options: .atomic)
        } else {
            try FileManager.default.copyItem(at: wavFileURL, to: destination)
            if voiceID != nil {
                CloneSafety.addingDisclosure(toFileAt: destination, voiceName: voiceName)
            }
        }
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
            durationSeconds: WAVStitcher.duration(ofFileAt: destination),
            preferredRate: preferredRate,
            paragraphTimings: paragraphTimings,
            collectionID: matchingCollectionID(forSourceURL: sourceURL),
            hasCustomVoice: true
        )
        clips.insert(clip, at: 0)
        fileSizes[id] = Self.fileSize(at: destination)
        recomputeDownloadedBytes()
        if !save() {
            clips.removeAll { $0.id == id }
            fileSizes.removeValue(forKey: id)
            recomputeDownloadedBytes()
            try? FileManager.default.removeItem(at: destination)
            throw NSError(domain: "PocketVoice", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: errorMessage ?? "Could not save clip metadata."])
        }
        return clip
    }

    /// Async wrapper that trims, polishes, and embeds clone disclosure off the main thread.
    @discardableResult
    func addAsync(
        wavFileURL: URL,
        text: String,
        voiceName: String,
        voiceID: UUID? = nil,
        voicePresetID: String? = nil,
        sourceURL: String? = nil,
        sourceTitle: String? = nil,
        preferredRate: Float? = nil,
        paragraphTimings: [ParagraphTiming]? = nil
    ) async throws -> LibraryClip {
        let id = UUID()
        let filename = "\(id.uuidString).wav"
        let destination = libraryRoot.appendingPathComponent(filename)
        let polish = VoicePolishPreset.preferred
        let (size, duration) = try await Task.detached(priority: .userInitiated) { () -> (Int64, TimeInterval?) in
            try? FileManager.default.removeItem(at: destination)
            if Self.fileSize(at: wavFileURL) <= 25_000_000,
               let raw = try? Data(contentsOf: wavFileURL) {
                var processed = AudioProcessing.processedWAV(raw, polish: polish)
                if voiceID != nil {
                    processed = CloneSafety.addingDisclosure(to: processed, voiceName: voiceName)
                }
                try processed.write(to: destination, options: .atomic)
            } else {
                try FileManager.default.copyItem(at: wavFileURL, to: destination)
                if voiceID != nil {
                    CloneSafety.addingDisclosure(toFileAt: destination, voiceName: voiceName)
                }
            }
            return (Self.fileSize(at: destination), WAVStitcher.duration(ofFileAt: destination))
        }.value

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
            durationSeconds: duration,
            preferredRate: preferredRate,
            paragraphTimings: paragraphTimings,
            collectionID: matchingCollectionID(forSourceURL: sourceURL),
            hasCustomVoice: true
        )
        clips.insert(clip, at: 0)
        fileSizes[id] = size
        recomputeDownloadedBytes()
        if !save() {
            clips.removeAll { $0.id == id }
            fileSizes.removeValue(forKey: id)
            recomputeDownloadedBytes()
            try? FileManager.default.removeItem(at: destination)
            throw NSError(domain: "PocketVoice", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: errorMessage ?? "Could not save clip metadata."])
        }
        return clip
    }

    /// Ensures imported/extracted/pasted text is present in the library immediately
    /// without duplicating identical items. Text-only entries start with
    /// `isDownloaded == false` and `durationSeconds == nil` so Library can open
    /// them straight into LiveReader or generate offline audio later.
    @discardableResult
    func addOrFindText(
        text: String,
        voice: VoiceProfile,
        sourceURL: String? = nil,
        sourceTitle: String? = nil,
        author: String? = nil
    ) -> (clip: LibraryClip, isNew: Bool)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalizedSource = sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSource = (normalizedSource?.isEmpty == false) ? normalizedSource : nil
        let normalizedTitle = sourceTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTitle = (normalizedTitle?.isEmpty == false) ? normalizedTitle : nil

        if let index = clips.firstIndex(where: { existing in
            guard !existing.isBook else { return false }
            let existingText = existing.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard existingText == trimmed else { return false }
            if let cleanSource, let existingSource = existing.sourceURL, !existingSource.isEmpty {
                return existingSource == cleanSource
            }
            return true
        }) {
            var changed = false
            if clips[index].sourceTitle == nil, let cleanTitle {
                clips[index].sourceTitle = cleanTitle
                changed = true
            }
            if clips[index].sourceURL == nil, let cleanSource {
                clips[index].sourceURL = cleanSource
                changed = true
            }
            if clips[index].collectionID == nil, let matched = matchingCollectionID(forSourceURL: clips[index].sourceURL) {
                clips[index].collectionID = matched
                changed = true
            }
            if clips[index].author == nil, let author, !author.isEmpty {
                clips[index].author = author
                changed = true
            }
            if changed { save() }
            return (clips[index], false)
        }

        let id = UUID()
        let clip = LibraryClip(
            id: id,
            text: trimmed,
            voiceName: voice.name,
            voiceID: voice.isCloned ? voice.id : nil,
            voicePresetID: voice.presetID,
            filename: "\(id.uuidString).wav",
            createdAt: Date(),
            sourceURL: cleanSource,
            sourceTitle: cleanTitle,
            isFavourite: false,
            isDownloaded: false,
            durationSeconds: nil,
            lastPosition: 0,
            collectionID: matchingCollectionID(forSourceURL: cleanSource),
            author: author
        )
        clips.insert(clip, at: 0)
        guard save() else {
            clips.removeAll { $0.id == id }
            return nil
        }
        return (clip, true)
    }

    /// Attaches bibliographic metadata and an optional cover image after import.
    func applyCoverMetadata(
        clipID: UUID,
        author: String?,
        coverData: Data?
    ) {
        guard let idx = clips.firstIndex(where: { $0.id == clipID }) else { return }
        var changed = false
        if clips[idx].author == nil, let author, !author.isEmpty {
            clips[idx].author = author
            changed = true
        }
        if clips[idx].coverFilename == nil, let coverData, !coverData.isEmpty {
            if let filename = try? CoverArt.saveCover(data: coverData, clipID: clipID, under: libraryRoot) {
                clips[idx].coverFilename = filename
                changed = true
            }
        }
        if changed { save() }
    }

    // MARK: - Multi-chapter books

    private static let bookPreviewLimit = 1_000
    private static let chapterProgressSaveThrottle: TimeInterval = 3.0

    nonisolated static func bookPreviewText(from chapters: [ImportedChapter], limit: Int = bookPreviewLimit) -> String {
        var preview = ""
        for chapter in chapters {
            let trimmed = chapter.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if !preview.isEmpty { preview += "\n\n" }
            preview += trimmed
            if preview.count >= limit { break }
        }
        if preview.count > limit {
            return String(preview.prefix(limit))
        }
        return preview
    }

    func bookSourcePDFURL(for clipID: UUID) -> URL {
        AppDirectories.bookSourcePDFURL(for: clipID, under: libraryRoot)
    }

    func chapterAudioURL(clipID: UUID, chapterIndex: Int, ext: String = "wav") -> URL {
        AppDirectories.chapterAudioURL(clipID: clipID, index: chapterIndex, ext: ext, under: libraryRoot)
    }

    private func matchesExistingBook(
        _ clip: LibraryClip,
        resolvedTitle: String?,
        resolvedSource: String?,
        sourceKind: BookSourceKind,
        chapters: [ImportedChapter],
        totalChars: Int,
        preview: String
    ) -> Bool {
        guard clip.isBook,
              clip.bookSourceKind == sourceKind,
              let existingChapters = clip.chapters,
              existingChapters.count == chapters.count,
              clip.totalChapterCharacters == totalChars
        else { return false }
        let existingTitle = (clip.sourceTitle ?? clip.title)?.trimmingCharacters(in: .whitespacesAndNewlines)
        switch (resolvedTitle, existingTitle) {
        case let (lhs?, rhs?):
            guard lhs.caseInsensitiveCompare(rhs) == .orderedSame else { return false }
        case (nil, nil):
            break
        default:
            return false
        }
        if resolvedSource != nil || clip.sourceURL != nil {
            guard clip.sourceURL == resolvedSource else { return false }
        }
        guard existingChapters.elementsEqual(chapters, by: { $0.title == $1.title && $0.characterCount == $1.text.count }) else {
            return false
        }
        let expectedText = preview.isEmpty ? (resolvedTitle ?? "Book") : preview
        guard clip.text == expectedText else { return false }
        // Metadata (title/kind/counts/preview) can collide for different
        // books; only exact on-disk chapter text proves identity. If a
        // chapter file is unreadable, treat as a different book rather
        // than discarding the import.
        for (existing, incoming) in zip(existingChapters, chapters) {
            guard let stored = try? chapterText(clipID: clip.id, chapterIndex: existing.index),
                  stored == incoming.text else {
                return false
            }
        }
        return true
    }

    /// Saves an imported multi-chapter EPUB/PDF book to external chapter files under
    /// `Documents/Library/books/<clipID>/chapters/<index>.txt` and inserts compact
    /// metadata into `clips.json`. Rolls back the chapter folder if saving metadata fails.
    @discardableResult
    func addBook(
        title: String?,
        sourceURL: String? = nil,
        sourceKind: BookSourceKind,
        chapters: [ImportedChapter],
        voice: VoiceProfile,
        sourcePDFURL: URL? = nil,
        author: String? = nil
    ) throws -> (clip: LibraryClip, isNew: Bool) {
        guard !chapters.isEmpty else {
            throw NSError(
                domain: "PocketVoice",
                code: 20,
                userInfo: [NSLocalizedDescriptionKey: "No chapters to save."]
            )
        }
        let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = (cleanTitle?.isEmpty == false) ? cleanTitle : nil
        let cleanSource = sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSource = (cleanSource?.isEmpty == false) ? cleanSource : nil
        let totalChars = chapters.reduce(0) { $0 + $1.text.count }
        let preview = Self.bookPreviewText(from: chapters)

        if let existing = clips.first(where: {
            matchesExistingBook(
                $0,
                resolvedTitle: resolvedTitle,
                resolvedSource: resolvedSource,
                sourceKind: sourceKind,
                chapters: chapters,
                totalChars: totalChars,
                preview: preview
            )
        }) {
            return (existing, false)
        }

        let id = UUID()
        let fm = FileManager.default
        let booksRoot = libraryRoot.appendingPathComponent("books", isDirectory: true)
        try fm.createDirectory(at: booksRoot, withIntermediateDirectories: true)

        let tempDir = booksRoot.appendingPathComponent(".\(id.uuidString).tmp", isDirectory: true)
        let tempChaptersDir = tempDir.appendingPathComponent("chapters", isDirectory: true)
        let finalDir = AppDirectories.bookDirectory(for: id, under: libraryRoot)

        try? fm.removeItem(at: tempDir)
        do {
            try fm.createDirectory(at: tempChaptersDir, withIntermediateDirectories: true)
            var bookChapters: [BookChapter] = []
            bookChapters.reserveCapacity(chapters.count)

            for (idx, chapter) in chapters.enumerated() {
                let fileURL = tempChaptersDir.appendingPathComponent("\(idx).txt")
                try Data(chapter.text.utf8).write(to: fileURL, options: .atomic)
                bookChapters.append(BookChapter(
                    index: idx,
                    title: chapter.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? "Chapter \(idx + 1)"
                        : chapter.title.trimmingCharacters(in: .whitespacesAndNewlines),
                    characterCount: chapter.text.count,
                    sourceRef: chapter.sourceRef,
                    needsOCR: chapter.needsOCR,
                    lastSentence: 0,
                    isCompleted: false
                ))
            }

            if bookChapters.contains(where: { $0.needsOCR }), let sourcePDFURL {
                let pdfDest = tempDir.appendingPathComponent("source.pdf")
                try fm.copyItem(at: sourcePDFURL, to: pdfDest)
            }

            if fm.fileExists(atPath: finalDir.path) {
                try fm.removeItem(at: finalDir)
            }
            try fm.moveItem(at: tempDir, to: finalDir)

            let preview = Self.bookPreviewText(from: chapters)
            let clip = LibraryClip(
                id: id,
                text: preview.isEmpty ? (resolvedTitle ?? "Book") : preview,
                voiceName: voice.name,
                voiceID: voice.isCloned ? voice.id : nil,
                voicePresetID: voice.presetID,
                filename: "\(id.uuidString).wav",
                createdAt: Date(),
                sourceURL: resolvedSource,
                sourceTitle: resolvedTitle,
                isFavourite: false,
                isDownloaded: false,
                durationSeconds: nil,
                lastPosition: 0,
                collectionID: matchingCollectionID(forSourceURL: resolvedSource),
                chapters: bookChapters,
                bookSourceKind: sourceKind,
                currentChapterIndex: 0,
                author: author
            )
            clips.insert(clip, at: 0)
            guard save() else {
                clips.removeAll { $0.id == id }
                try? fm.removeItem(at: finalDir)
                throw NSError(
                    domain: "PocketVoice",
                    code: 21,
                    userInfo: [NSLocalizedDescriptionKey: errorMessage ?? "Couldn't save book metadata."]
                )
            }
            return (clip, true)
        } catch {
            try? fm.removeItem(at: tempDir)
            throw error
        }
    }

    /// Matches a library clip against a search query, including book chapter
    /// titles and chapter text on disk when the 1,000-char preview doesn't match.
    func matchesSearch(_ clip: LibraryClip, query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        if clip.displayTitle.localizedCaseInsensitiveContains(trimmed)
            || (clip.sourceTitle?.localizedCaseInsensitiveContains(trimmed) ?? false)
            || (clip.sourceURL?.localizedCaseInsensitiveContains(trimmed) ?? false)
            || clip.text.localizedCaseInsensitiveContains(trimmed)
            || clip.voiceName.localizedCaseInsensitiveContains(trimmed)
            || (clip.author?.localizedCaseInsensitiveContains(trimmed) ?? false) {
            return true
        }
        guard let chapters = clip.chapters, !chapters.isEmpty else { return false }
        if chapters.contains(where: { $0.title.localizedCaseInsensitiveContains(trimmed) }) {
            return true
        }
        guard trimmed.count >= 2 else { return false }
        for chapter in chapters {
            if let text = try? chapterText(clipID: clip.id, chapterIndex: chapter.index),
               text.localizedCaseInsensitiveContains(trimmed) {
                return true
            }
        }
        return false
    }

    /// Exact clip lookup by UUID (eliminates fragile title/text matching).
    func clip(withID id: UUID?) -> LibraryClip? {
        guard let id else { return nil }
        return clips.first(where: { $0.id == id })
    }

    /// Returns the saved offline audio URL for a book chapter if it exists on disk.
    func savedChapterAudioURL(clipID: UUID, chapterIndex: Int) -> URL? {
        _ = chapterAudioRevision
        let wav = AppDirectories.chapterAudioURL(clipID: clipID, index: chapterIndex, ext: "wav", under: libraryRoot)
        if FileManager.default.fileExists(atPath: wav.path) { return wav }
        let m4a = AppDirectories.chapterAudioURL(clipID: clipID, index: chapterIndex, ext: "m4a", under: libraryRoot)
        if FileManager.default.fileExists(atPath: m4a.path) { return m4a }
        return nil
    }

    func queueableChapters(
        for clip: LibraryClip,
        skipFrontMatter: Bool? = nil
    ) -> [BookChapter] {
        guard clip.isBook, let chapters = clip.chapters, !chapters.isEmpty else { return [] }
        let speakable = chapters.filter { !$0.needsOCR }
        guard !speakable.isEmpty else { return [] }
        let skipFM = skipFrontMatter ?? OfflineGenerationQueue.isSkipFrontMatterEnabled()
        return FrontMatterDetector.partition(chapters: speakable, skipFrontMatter: skipFM).queueable
    }

    func missingOfflineChapters(
        for clip: LibraryClip,
        skipFrontMatter: Bool? = nil
    ) -> [BookChapter] {
        queueableChapters(for: clip, skipFrontMatter: skipFrontMatter).filter {
            savedChapterAudioURL(clipID: clip.id, chapterIndex: $0.index) == nil
        }
    }

    /// Reads one chapter's UTF-8 text from disk.
    func chapterText(clipID: UUID, chapterIndex: Int) throws -> String {
        let url = AppDirectories.chapterTextURL(clipID: clipID, index: chapterIndex, under: libraryRoot)
        let data = try Data(contentsOf: url)
        guard let text = String(data: data, encoding: .utf8) else {
            throw NSError(
                domain: "PocketVoice",
                code: 22,
                userInfo: [NSLocalizedDescriptionKey: "Chapter \(chapterIndex + 1) could not be decoded as UTF-8."]
            )
        }
        return text
    }

    /// Overwrites a chapter's text file (e.g. after lazy OCR) and optionally clears `needsOCR`.
    /// Removes `source.pdf` once no chapter in the book still requires OCR.
    func saveChapterText(
        _ text: String,
        clipID: UUID,
        chapterIndex: Int,
        clearNeedsOCR: Bool = false
    ) throws {
        let dir = AppDirectories.bookChaptersDirectory(for: clipID, under: libraryRoot)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = AppDirectories.chapterTextURL(clipID: clipID, index: chapterIndex, under: libraryRoot)
        try Data(text.utf8).write(to: url, options: .atomic)
        if let idx = clips.firstIndex(where: { $0.id == clipID }),
           var chapters = clips[idx].chapters,
           chapters.indices.contains(chapterIndex) {
            chapters[chapterIndex].characterCount = text.count
            if clearNeedsOCR {
                chapters[chapterIndex].needsOCR = false
            }
            clips[idx].chapters = chapters
            save()
            if !chapters.contains(where: { $0.needsOCR }) {
                try? FileManager.default.removeItem(at: bookSourcePDFURL(for: clipID))
            }
        }
    }

    /// Updates per-chapter reading progress and throttles metadata writes so
    /// `clips.json` isn't rewritten on every sentence advance.
    func updateChapterProgress(
        clipID: UUID,
        chapterIndex: Int,
        sentence: Int,
        completed: Bool? = nil,
        forceSave: Bool = false
    ) {
        guard let idx = clips.firstIndex(where: { $0.id == clipID }),
              var chapters = clips[idx].chapters,
              chapters.indices.contains(chapterIndex) else { return }

        let chapterChanged = clips[idx].currentChapterIndex != chapterIndex
        clips[idx].currentChapterIndex = chapterIndex
        chapters[chapterIndex].lastSentence = max(0, sentence)
        if let completed {
            chapters[chapterIndex].isCompleted = completed
            if completed && chapterIndex == chapters.count - 1 {
                clips[idx].isCompleted = true
            } else if !completed {
                clips[idx].isCompleted = false
            }
        }
        clips[idx].chapters = chapters

        let now = Date()
        let lastSaved = lastChapterProgressSaveAt[clipID] ?? .distantPast
        if forceSave {
            lastChapterProgressSaveAt[clipID] = now
            save()
        } else if chapterChanged || completed != nil || now.timeIntervalSince(lastSaved) >= Self.chapterProgressSaveThrottle {
            lastChapterProgressSaveAt[clipID] = now
            dispatchBackgroundSave()
        } else {
            scheduleSave(debounceSeconds: Self.chapterProgressSaveThrottle)
        }
    }

    /// Saves offline audio for one book chapter under `books/<clipID>/audio/<index>.wav`.
    @discardableResult
    func saveChapterAudio(wavFileURL: URL, clipID: UUID, chapterIndex: Int) throws -> URL {
        let dir = AppDirectories.bookAudioDirectory(for: clipID, under: libraryRoot)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = AppDirectories.chapterAudioURL(clipID: clipID, index: chapterIndex, under: libraryRoot)
        let staging = dir.appendingPathComponent(".\(chapterIndex)-\(UUID().uuidString).tmp.wav")
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileManager.default.copyItem(at: wavFileURL, to: staging)
        if FileManager.default.fileExists(atPath: dest.path) {
            _ = try FileManager.default.replaceItemAt(dest, withItemAt: staging)
        } else {
            try FileManager.default.moveItem(at: staging, to: dest)
        }
        refreshBookAudioBytes(for: clipID)
        recomputeDownloadedBytes()
        return dest
    }

    /// Saves offline audio for one book chapter as compact M4A/AAC (`<index>.m4a`),
    /// removing any stale `.wav` sibling and falling back to `.wav` if AAC encoding fails.
    @discardableResult
    func saveChapterAudioAsM4AAsync(
        wavFileURL: URL,
        clipID: UUID,
        chapterIndex: Int,
        disclosureVoiceName: String? = nil,
        paragraphTimings: [ParagraphTiming]? = nil
    ) async throws -> URL {
        let dir = AppDirectories.bookAudioDirectory(for: clipID, under: libraryRoot)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let m4aDest = AppDirectories.chapterAudioURL(clipID: clipID, index: chapterIndex, ext: "m4a", under: libraryRoot)
        let wavDest = AppDirectories.chapterAudioURL(clipID: clipID, index: chapterIndex, ext: "wav", under: libraryRoot)
        let staging = dir.appendingPathComponent(".\(chapterIndex)-\(UUID().uuidString).tmp.m4a")
        do {
            try await AudioProcessing.exportM4A(
                from: wavFileURL,
                to: staging,
                disclosureVoiceName: disclosureVoiceName
            )
            let size = Self.fileSize(at: staging)
            guard size > 0 else {
                try? FileManager.default.removeItem(at: staging)
                throw NSError(
                    domain: "PocketVoice",
                    code: 23,
                    userInfo: [NSLocalizedDescriptionKey: "Chapter M4A export produced an empty file."]
                )
            }
            if FileManager.default.fileExists(atPath: m4aDest.path) {
                _ = try FileManager.default.replaceItemAt(m4aDest, withItemAt: staging)
            } else {
                try FileManager.default.moveItem(at: staging, to: m4aDest)
            }
            try? FileManager.default.removeItem(at: wavDest)
            if let paragraphTimings {
                saveChapterTimings(paragraphTimings, clipID: clipID, chapterIndex: chapterIndex)
            }
            refreshBookAudioBytes(for: clipID)
            recomputeDownloadedBytes()
            return m4aDest
        } catch {
            try? FileManager.default.removeItem(at: staging)
            let fallback = try saveChapterAudio(wavFileURL: wavFileURL, clipID: clipID, chapterIndex: chapterIndex)
            if let paragraphTimings {
                saveChapterTimings(paragraphTimings, clipID: clipID, chapterIndex: chapterIndex)
            }
            return fallback
        }
    }

    func saveChapterTimings(_ timings: [ParagraphTiming], clipID: UUID, chapterIndex: Int) {
        let dir = AppDirectories.bookAudioDirectory(for: clipID, under: libraryRoot)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = AppDirectories.chapterTimingsURL(clipID: clipID, index: chapterIndex, under: libraryRoot)
        if timings.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        if let data = try? JSONEncoder().encode(timings) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Removes only one chapter's offline audio (stale-text rollback in the
    /// queue drain), leaving other chapters and chapter text intact.
    func removeChapterAudio(clipID: UUID, chapterIndex: Int) {
        for ext in ["wav", "m4a"] {
            try? FileManager.default.removeItem(
                at: AppDirectories.chapterAudioURL(clipID: clipID, index: chapterIndex, ext: ext, under: libraryRoot)
            )
        }
        try? FileManager.default.removeItem(
            at: AppDirectories.chapterTimingsURL(clipID: clipID, index: chapterIndex, under: libraryRoot)
        )
        refreshBookAudioBytes(for: clipID)
        recomputeDownloadedBytes()
    }

    func savedChapterTimings(clipID: UUID, chapterIndex: Int) -> [ParagraphTiming]? {
        let url = AppDirectories.chapterTimingsURL(clipID: clipID, index: chapterIndex, under: libraryRoot)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode([ParagraphTiming].self, from: data)
    }

    /// Lists legacy `.wav` offline chapter audio files for a book.
    func wavChapterAudioURLs(for clipID: UUID) -> [(chapterIndex: Int, url: URL)] {
        let dir = AppDirectories.bookAudioDirectory(for: clipID, under: libraryRoot)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey]
        ) else { return [] }
        return files.compactMap { file in
            guard file.pathExtension.lowercased() == "wav",
                  !file.lastPathComponent.hasPrefix("."),
                  let index = Int(file.deletingPathExtension().lastPathComponent) else {
                return nil
            }
            return (chapterIndex: index, url: file)
        }.sorted { $0.chapterIndex < $1.chapterIndex }
    }

    /// Returns downloaded offline chapters in reading order (`.m4a` preferred, `.wav` fallback).
    func downloadedChapterAudio(for clip: LibraryClip) -> [(chapter: BookChapter, url: URL)] {
        _ = chapterAudioRevision
        guard let chapters = clip.chapters, !chapters.isEmpty else { return [] }
        return chapters.compactMap { chapter in
            guard let audioURL = savedChapterAudioURL(clipID: clip.id, chapterIndex: chapter.index) else {
                return nil
            }
            return (chapter: chapter, url: audioURL)
        }
    }

    /// Converts all legacy `.wav` offline chapter files for a book to `.m4a`.
    func compressBookChaptersToM4A(
        clipID: UUID,
        disclosureVoiceName: String? = nil
    ) async -> (converted: Int, savedBytes: Int64) {
        let wavChapters = wavChapterAudioURLs(for: clipID)
        guard !wavChapters.isEmpty else { return (0, 0) }
        var converted = 0
        var savedBytes: Int64 = 0
        for item in wavChapters {
            let before = Self.fileSize(at: item.url)
            let dest = AppDirectories.chapterAudioURL(clipID: clipID, index: item.chapterIndex, ext: "m4a", under: libraryRoot)
            let staging = item.url.deletingLastPathComponent()
                .appendingPathComponent(".\(item.chapterIndex)-\(UUID().uuidString).tmp.m4a")
            do {
                try await AudioProcessing.exportM4A(
                    from: item.url,
                    to: staging,
                    disclosureVoiceName: disclosureVoiceName
                )
                let after = Self.fileSize(at: staging)
                guard after > 0 else {
                    try? FileManager.default.removeItem(at: staging)
                    continue
                }
                if FileManager.default.fileExists(atPath: dest.path) {
                    _ = try FileManager.default.replaceItemAt(dest, withItemAt: staging)
                } else {
                    try FileManager.default.moveItem(at: staging, to: dest)
                }
                try? FileManager.default.removeItem(at: item.url)
                converted += 1
                savedBytes += max(0, before - after)
            } catch {
                try? FileManager.default.removeItem(at: staging)
            }
        }
        refreshBookAudioBytes(for: clipID)
        recomputeDownloadedBytes()
        return (converted, savedBytes)
    }

    /// Attaches generated WAV audio to an existing library entry (e.g. an
    /// auto-added import or LiveReader item) without creating a duplicate row.
    @discardableResult
    func attachAudioAsync(
        to clipID: UUID,
        wavFileURL: URL,
        voice: VoiceProfile,
        paragraphTimings: [ParagraphTiming]? = nil
    ) async throws -> LibraryClip? {
        guard let current = clips.first(where: { $0.id == clipID }) else {
            return nil
        }
        let filename = "\(current.id.uuidString).wav"
        let destination = libraryRoot.appendingPathComponent(filename)
        let oldFilename = current.filename
        let staging = libraryRoot.appendingPathComponent(".\(current.id.uuidString)-\(UUID().uuidString).wav.tmp")
        let polish = VoicePolishPreset.preferred
        let isCloned = voice.isCloned
        let voiceName = voice.name
        let (size, duration) = try await Task.detached(priority: .userInitiated) { () -> (Int64, TimeInterval?) in
            do {
                if Self.fileSize(at: wavFileURL) <= 25_000_000,
                   let raw = try? Data(contentsOf: wavFileURL) {
                    var processed = AudioProcessing.processedWAV(raw, polish: polish)
                    if isCloned {
                        processed = CloneSafety.addingDisclosure(to: processed, voiceName: voiceName)
                    }
                    try processed.write(to: staging, options: .atomic)
                } else {
                    try FileManager.default.copyItem(at: wavFileURL, to: staging)
                    if isCloned {
                        CloneSafety.addingDisclosure(toFileAt: staging, voiceName: voiceName)
                    }
                }
                let size = Self.fileSize(at: staging)
                guard size > 0 else {
                    throw NSError(domain: "PocketVoice", code: 5,
                                  userInfo: [NSLocalizedDescriptionKey: "Generated audio file was empty."])
                }
                return (size, WAVStitcher.duration(ofFileAt: staging))
            } catch {
                try? FileManager.default.removeItem(at: staging)
                throw error
            }
        }.value

        guard let idx = clips.firstIndex(where: { $0.id == clipID }) else {
            try? FileManager.default.removeItem(at: staging)
            return nil
        }
        let backup = try Self.commitStagedFile(staging, to: destination)
        let previousClip = clips[idx]
        let previousSize = fileSizes[clipID]
        clips[idx].filename = filename
        clips[idx].isDownloaded = true
        clips[idx].durationSeconds = duration
        clips[idx].voiceName = voice.name
        clips[idx].voiceID = voice.isCloned ? voice.id : nil
        clips[idx].voicePresetID = voice.presetID
        clips[idx].hasCustomVoice = true
        if let paragraphTimings {
            clips[idx].paragraphTimings = paragraphTimings
        }
        fileSizes[clipID] = size
        recomputeDownloadedBytes()
        guard save() else {
            Self.rollbackCommittedFile(destination: destination, backup: backup)
            clips[idx] = previousClip
            fileSizes[clipID] = previousSize
            recomputeDownloadedBytes()
            throw NSError(domain: "PocketVoice", code: 6,
                          userInfo: [NSLocalizedDescriptionKey: errorMessage ?? "Could not update clip metadata."])
        }
        Self.discardCommittedBackup(backup)
        if let prevURL = Self.containedFileURL(filename: oldFilename, under: libraryRoot),
           prevURL.standardizedFileURL != destination.standardizedFileURL {
            Self.removeContainedFile(filename: oldFilename, under: libraryRoot)
        }
        LiveReaderDiskStore().removeAll(clipID: clipID)
        return clips[idx]
    }

    /// Deletes the clip and its audio file entirely.
    func delete(_ clip: LibraryClip) {
        guard let index = clips.firstIndex(where: { $0.id == clip.id }) else {
            Self.removeContainedFile(filename: clip.filename, under: libraryRoot)
            try? FileManager.default.removeItem(at: AppDirectories.clipTextURL(for: clip.id, under: libraryRoot))
            try? FileManager.default.removeItem(at: AppDirectories.bookDirectory(for: clip.id, under: libraryRoot))
            GenerationCheckpointStore().removeAll(clipID: clip.id)
            LiveReaderDiskStore().removeAll(clipID: clip.id)
            CoverArt.deleteCover(filename: clip.coverFilename, under: libraryRoot)
            return
        }
        let removed = clips.remove(at: index)
        guard save() else {
            clips.insert(removed, at: min(index, clips.count))
            return
        }
        Self.removeContainedFile(filename: removed.filename, under: libraryRoot)
        try? FileManager.default.removeItem(at: AppDirectories.clipTextURL(for: removed.id, under: libraryRoot))
        try? FileManager.default.removeItem(at: AppDirectories.bookDirectory(for: removed.id, under: libraryRoot))
        GenerationCheckpointStore().removeAll(clipID: removed.id)
        LiveReaderDiskStore().removeAll(clipID: removed.id)
        CoverArt.deleteCover(filename: removed.coverFilename, under: libraryRoot)
        fileSizes.removeValue(forKey: removed.id)
        bookAudioBytes.removeValue(forKey: removed.id)
        if removed.isBook {
            chapterAudioRevision &+= 1
        }
        unreadableExternalTextIDs.remove(removed.id)
        lastChapterProgressSaveAt.removeValue(forKey: removed.id)
        recomputeDownloadedBytes()
    }

    /// Deletes only the downloaded audio, keeping the clip (and its text)
    /// in the library so it can be regenerated for offline listening later.
    func deleteDownload(_ clip: LibraryClip) {
        if clip.isBook {
            try? FileManager.default.removeItem(
                at: AppDirectories.bookAudioDirectory(for: clip.id, under: libraryRoot)
            )
            GenerationCheckpointStore().removeAll(clipID: clip.id)
            LiveReaderDiskStore().removeAll(clipID: clip.id)
            bookAudioBytes.removeValue(forKey: clip.id)
            chapterAudioRevision &+= 1
            recomputeDownloadedBytes()
            return
        }
        if clips.contains(where: { $0.id == clip.id }) {
            let ok = update(clip.id) { $0.isDownloaded = false; $0.lastPosition = 0; $0.paragraphTimings = nil }
            guard ok else { return }
        }
        Self.removeContainedFile(filename: clip.filename, under: libraryRoot)
        GenerationCheckpointStore().removeAll(clipID: clip.id)
        fileSizes.removeValue(forKey: clip.id)
        recomputeDownloadedBytes()
    }

    /// Async variant of `addBook` that writes external chapter files and
    /// copies any lazy-OCR `source.pdf` off the main actor before committing
    /// metadata on `@MainActor`.
    func addBookAsync(
        title: String?,
        sourceURL: String? = nil,
        sourceKind: BookSourceKind,
        chapters: [ImportedChapter],
        voice: VoiceProfile,
        sourcePDFURL: URL? = nil,
        author: String? = nil
    ) async throws -> (clip: LibraryClip, isNew: Bool) {
        let nonEmpty = chapters.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || $0.needsOCR
        }
        guard !nonEmpty.isEmpty else {
            throw NSError(
                domain: "PocketVoice",
                code: 20,
                userInfo: [NSLocalizedDescriptionKey: "No readable chapters were found in that book."]
            )
        }

        let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = (cleanTitle?.isEmpty == false) ? cleanTitle : nil
        let cleanSource = sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSource = (cleanSource?.isEmpty == false) ? cleanSource : nil
        let totalChars = nonEmpty.reduce(0) { $0 + $1.text.count }
        let bookPreview = Self.bookPreviewText(from: chapters)

        if let existing = clips.first(where: {
            matchesExistingBook(
                $0,
                resolvedTitle: resolvedTitle,
                resolvedSource: resolvedSource,
                sourceKind: sourceKind,
                chapters: nonEmpty,
                totalChars: totalChars,
                preview: bookPreview
            )
        }) {
            return (existing, false)
        }

        let clipID = UUID()
        let root = libraryRoot
        let stagedBookDir: URL = try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let booksRoot = root.appendingPathComponent("books", isDirectory: true)
            let tempDir = booksRoot.appendingPathComponent(".tmp-\(clipID.uuidString)", isDirectory: true)
            let tempChaptersDir = tempDir.appendingPathComponent("chapters", isDirectory: true)
            do {
                try fm.createDirectory(at: tempChaptersDir, withIntermediateDirectories: true)
                for (index, chapter) in nonEmpty.enumerated() {
                    let chapterFile = tempChaptersDir.appendingPathComponent("\(index).txt")
                    try Data(chapter.text.utf8).write(to: chapterFile, options: .atomic)
                }
                if let sourcePDFURL, nonEmpty.contains(where: { $0.needsOCR }) {
                    let pdfDest = tempDir.appendingPathComponent("source.pdf")
                    try fm.copyItem(at: sourcePDFURL, to: pdfDest)
                }
                return tempDir
            } catch {
                try? fm.removeItem(at: tempDir)
                throw error
            }
        }.value

        let fm = FileManager.default
        let finalDir = AppDirectories.bookDirectory(for: clipID, under: libraryRoot)
        do {
            if fm.fileExists(atPath: finalDir.path) {
                try fm.removeItem(at: finalDir)
            }
            try fm.moveItem(at: stagedBookDir, to: finalDir)
            let bookChapters = nonEmpty.enumerated().map { index, chapter in
                BookChapter(
                    index: index,
                    title: chapter.title,
                    characterCount: chapter.text.count,
                    sourceRef: chapter.sourceRef,
                    needsOCR: chapter.needsOCR
                )
            }
            let preview = Self.bookPreviewText(from: chapters)
            let clip = LibraryClip(
                id: clipID,
                text: preview.isEmpty ? (resolvedTitle ?? "Book") : preview,
                voiceName: voice.name,
                voiceID: voice.isCloned ? voice.id : nil,
                voicePresetID: voice.presetID,
                filename: "\(clipID.uuidString).wav",
                createdAt: Date(),
                sourceURL: resolvedSource,
                sourceTitle: resolvedTitle,
                title: resolvedTitle,
                isFavourite: false,
                isDownloaded: false,
                durationSeconds: nil,
                lastPosition: 0,
                collectionID: matchingCollectionID(forSourceURL: resolvedSource),
                chapters: bookChapters,
                bookSourceKind: sourceKind,
                currentChapterIndex: 0,
                author: author
            )
            clips.insert(clip, at: 0)
            guard save() else {
                clips.removeAll { $0.id == clipID }
                try? fm.removeItem(at: finalDir)
                throw NSError(
                    domain: "PocketVoice",
                    code: 21,
                    userInfo: [NSLocalizedDescriptionKey: errorMessage ?? "Could not save book metadata."]
                )
            }
            return (clip, true)
        } catch {
            try? fm.removeItem(at: stagedBookDir)
            throw error
        }
    }

    /// Async variant of `restoreDownload` that runs WAV audio processing and
    /// disk writes off the main actor before committing metadata.
    @discardableResult
    func restoreDownloadAsync(
        _ clip: LibraryClip,
        wavFileURL: URL,
        voice: VoiceProfile? = nil,
        paragraphTimings: [ParagraphTiming]? = nil
    ) async throws -> Bool {
        guard let current = clips.first(where: { $0.id == clip.id }) else {
            return false
        }
        let filename = "\(current.id.uuidString).wav"
        let root = libraryRoot
        let destination = root.appendingPathComponent(filename)
        let oldFilename = current.filename
        let staging = root.appendingPathComponent(".\(current.id.uuidString)-\(UUID().uuidString).wav.tmp")
        let hasVoiceID = voice?.isCloned ?? (current.voiceID != nil)
        let voiceName = voice?.name ?? current.voiceName

        let staged: (size: Int64, duration: Double?) = try await Task.detached(priority: .userInitiated) {
            do {
                if Self.fileSize(at: wavFileURL) <= 25_000_000,
                   let raw = try? Data(contentsOf: wavFileURL) {
                    var processed = AudioProcessing.processedWAV(raw)
                    if hasVoiceID {
                        processed = CloneSafety.addingDisclosure(to: processed, voiceName: voiceName)
                    }
                    try processed.write(to: staging, options: .atomic)
                } else {
                    try FileManager.default.copyItem(at: wavFileURL, to: staging)
                    if hasVoiceID {
                        CloneSafety.addingDisclosure(toFileAt: staging, voiceName: voiceName)
                    }
                }
                let size = Self.fileSize(at: staging)
                guard size > 0 else {
                    throw NSError(domain: "PocketVoice", code: 5,
                                  userInfo: [NSLocalizedDescriptionKey: "Regenerated audio file was empty."])
                }
                let duration = WAVStitcher.duration(ofFileAt: staging)
                return (size, duration)
            } catch {
                try? FileManager.default.removeItem(at: staging)
                throw error
            }
        }.value

        guard let stillPresent = clips.first(where: { $0.id == current.id }) else {
            try? FileManager.default.removeItem(at: staging)
            return false
        }
        do {
            let backup = try Self.commitStagedFile(staging, to: destination)
            let previousFilename = stillPresent.filename
            let previousDownloaded = stillPresent.isDownloaded
            let previousDuration = stillPresent.durationSeconds
            let previousTimings = stillPresent.paragraphTimings
            let previousVoiceName = stillPresent.voiceName
            let previousVoiceID = stillPresent.voiceID
            let previousVoicePresetID = stillPresent.voicePresetID
            let previousSize = fileSizes[stillPresent.id]
            fileSizes[stillPresent.id] = staged.size
            let saved = update(stillPresent.id) {
                $0.filename = filename
                $0.isDownloaded = true
                $0.durationSeconds = staged.duration
                $0.paragraphTimings = paragraphTimings
                if let voice {
                    $0.voiceName = voice.name
                    $0.voiceID = voice.isCloned ? voice.id : nil
                    $0.voicePresetID = voice.presetID
                }
            }
            guard saved else {
                Self.rollbackCommittedFile(destination: destination, backup: backup)
                fileSizes[stillPresent.id] = previousSize
                if let idx = clips.firstIndex(where: { $0.id == stillPresent.id }) {
                    clips[idx].filename = previousFilename
                    clips[idx].isDownloaded = previousDownloaded
                    clips[idx].durationSeconds = previousDuration
                    clips[idx].paragraphTimings = previousTimings
                    clips[idx].voiceName = previousVoiceName
                    clips[idx].voiceID = previousVoiceID
                    clips[idx].voicePresetID = previousVoicePresetID
                }
                recomputeDownloadedBytes()
                throw NSError(domain: "PocketVoice", code: 6,
                              userInfo: [NSLocalizedDescriptionKey: errorMessage ?? "Could not save restored clip metadata."])
            }
            Self.discardCommittedBackup(backup)
            if let prevURL = Self.containedFileURL(filename: oldFilename, under: root),
               prevURL.standardizedFileURL != destination.standardizedFileURL {
                Self.removeContainedFile(filename: oldFilename, under: root)
            }
            recomputeDownloadedBytes()
            GenerationCheckpointStore().removeAll(clipID: stillPresent.id)
            return true
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    /// Stores regenerated audio for a clip whose download was deleted.
    /// Returns false if the clip was removed while regenerating.
    @discardableResult
    func restoreDownload(_ clip: LibraryClip, wavFileURL: URL) throws -> Bool {
        guard let current = clips.first(where: { $0.id == clip.id }) else {
            return false
        }
        let filename = "\(current.id.uuidString).wav"
        let destination = libraryRoot.appendingPathComponent(filename)
        let oldFilename = current.filename
        let staging = libraryRoot.appendingPathComponent(".\(current.id.uuidString)-\(UUID().uuidString).wav.tmp")
        do {
            if Self.fileSize(at: wavFileURL) <= 25_000_000,
               let raw = try? Data(contentsOf: wavFileURL) {
                var processed = AudioProcessing.processedWAV(raw)
                if current.voiceID != nil {
                    processed = CloneSafety.addingDisclosure(to: processed, voiceName: current.voiceName)
                }
                try processed.write(to: staging, options: .atomic)
            } else {
                try FileManager.default.copyItem(at: wavFileURL, to: staging)
                if current.voiceID != nil {
                    CloneSafety.addingDisclosure(toFileAt: staging, voiceName: current.voiceName)
                }
            }
            let size = Self.fileSize(at: staging)
            guard size > 0 else {
                throw NSError(domain: "PocketVoice", code: 5,
                              userInfo: [NSLocalizedDescriptionKey: "Regenerated audio file was empty."])
            }
            let backup = try Self.commitStagedFile(staging, to: destination)
            let previousFilename = current.filename
            let previousDownloaded = current.isDownloaded
            let previousDuration = current.durationSeconds
            let previousSize = fileSizes[current.id]
            let duration = WAVStitcher.duration(ofFileAt: destination)
            fileSizes[current.id] = size
            let saved = update(current.id) {
                $0.filename = filename
                $0.isDownloaded = true
                $0.durationSeconds = duration
            }
            guard saved else {
                Self.rollbackCommittedFile(destination: destination, backup: backup)
                fileSizes[current.id] = previousSize
                if let idx = clips.firstIndex(where: { $0.id == current.id }) {
                    clips[idx].filename = previousFilename
                    clips[idx].isDownloaded = previousDownloaded
                    clips[idx].durationSeconds = previousDuration
                }
                recomputeDownloadedBytes()
                throw NSError(domain: "PocketVoice", code: 6,
                              userInfo: [NSLocalizedDescriptionKey: errorMessage ?? "Could not save restored clip metadata."])
            }
            Self.discardCommittedBackup(backup)
            if let prevURL = Self.containedFileURL(filename: oldFilename, under: libraryRoot),
               prevURL.standardizedFileURL != destination.standardizedFileURL {
                Self.removeContainedFile(filename: oldFilename, under: libraryRoot)
            }
            recomputeDownloadedBytes()
            GenerationCheckpointStore().removeAll(clipID: current.id)
            return true
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    func setPreferredRate(clipID: UUID, rate: Float) {
        guard rate.isFinite, rate > 0 else { return }
        update(clipID) { $0.preferredRate = rate }
    }

    func setPreferredVoice(clipID: UUID, voice: VoiceProfile) {
        update(clipID) {
            $0.voiceName = voice.name
            $0.voiceID = voice.isCloned ? voice.id : nil
            $0.voicePresetID = voice.presetID
            $0.hasCustomVoice = true
        }
    }

    func setPreferredLanguage(clipID: UUID, language: SpeechLanguage?) {
        update(clipID) { $0.preferredLanguageRaw = language?.rawValue }
    }

    /// Converts a stored WAV clip to compact M4A/AAC in place.
    /// Commits clips.json before deleting the source WAV to avoid data loss.
    func convertToM4A(_ clip: LibraryClip, beforeCommit: ((String) -> Void)? = nil) async throws {
        guard !convertingIDs.contains(clip.id) else { return }
        guard let current = clips.first(where: { $0.id == clip.id }),
              current.isDownloaded,
              current.filename.lowercased().hasSuffix(".wav"),
              let source = Self.containedFileURL(filename: current.filename, under: libraryRoot) else { return }
        let originalFilename = current.filename
        guard FileManager.default.fileExists(atPath: source.path) else { return }
        let newName = "\(current.id.uuidString).m4a"
        let destination = libraryRoot.appendingPathComponent(newName)
        let staging = libraryRoot.appendingPathComponent(".\(current.id.uuidString)-\(UUID().uuidString).tmp.m4a")
        convertingIDs.insert(clip.id)
        defer { convertingIDs.remove(clip.id) }
        do {
            try await AudioProcessing.exportM4A(
                from: source,
                to: staging,
                disclosureVoiceName: current.voiceID != nil ? current.voiceName : nil
            )
            let outputSize = Self.fileSize(at: staging)
            guard outputSize > 0 else {
                try? FileManager.default.removeItem(at: staging)
                throw NSError(domain: "PocketVoice", code: 3,
                              userInfo: [NSLocalizedDescriptionKey: "M4A conversion produced an empty file."])
            }
            guard let index = clips.firstIndex(where: { $0.id == current.id }),
                  clips[index].isDownloaded,
                  clips[index].filename == originalFilename else {
                try? FileManager.default.removeItem(at: staging)
                return
            }
            beforeCommit?(current.id.uuidString)
            if FileManager.default.fileExists(atPath: destination.path) {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: staging)
            } else {
                try FileManager.default.moveItem(at: staging, to: destination)
            }
            let previousSize = fileSizes[current.id]
            clips[index].filename = newName
            fileSizes[current.id] = outputSize
            guard save() else {
                clips[index].filename = originalFilename
                fileSizes[current.id] = previousSize
                recomputeDownloadedBytes()
                try? FileManager.default.removeItem(at: destination)
                throw NSError(domain: "PocketVoice", code: 7,
                              userInfo: [NSLocalizedDescriptionKey: errorMessage ?? "Could not save M4A metadata."])
            }
            Self.removeContainedFile(filename: originalFilename, under: libraryRoot)
            recomputeDownloadedBytes()
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    func addBookmark(_ clip: LibraryClip, position: Double, label: String) {
        guard position.isFinite, position >= 0 else { return }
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
        guard seconds.isFinite, seconds >= 0 else { return }
        update(clip.id) { $0.durationSeconds = seconds }
    }

    func updatePosition(clipID: UUID, position: Double, completed: Bool? = nil) {
        guard position.isFinite, position >= 0 else { return }
        guard let index = clips.firstIndex(where: { $0.id == clipID }) else { return }
        var changed = false
        if clips[index].lastPosition != position {
            clips[index].lastPosition = position
            changed = true
        }
        if let completed, clips[index].isCompleted != completed {
            clips[index].isCompleted = completed
            changed = true
        }
        if changed {
            if completed == true {
                dispatchBackgroundSave()
            } else {
                scheduleSave()
            }
        }
    }

    /// Updates the text of an existing clip and persists `clips.json`.
    /// If the clip had downloaded audio, removes the stale audio file and marks
    /// it not downloaded so fresh audio can be generated for the edited text.
    @discardableResult
    func updateText(clipID: UUID, text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = clips.firstIndex(where: { $0.id == clipID }) else {
            return false
        }
        let existing = clips[index]
        // The on-disk sidecar could not be read at load, so `existing.text`
        // may be empty while the real text still exists in the sidecar.
        // Editing from that state would delete the sidecar permanently.
        guard !unreadableExternalTextIDs.contains(clipID) else {
            errorMessage = "This clip's saved text could not be read, so it can't be edited safely. Restore it from a backup first."
            return false
        }
        if existing.text == trimmed {
            return true
        }
        let staleAudioFilename = existing.isDownloaded ? existing.filename : nil
        let ok = update(clipID) { clip in
            clip.text = trimmed
            if clip.isDownloaded {
                clip.isDownloaded = false
                clip.durationSeconds = nil
                clip.lastPosition = 0
                clip.isCompleted = false
                clip.paragraphTimings = nil
            }
        }
        if ok {
            unreadableExternalTextIDs.remove(clipID)
            GenerationCheckpointStore().removeAll(clipID: clipID)
            LiveReaderDiskStore().removeAll(clipID: clipID)
        }
        if ok, let staleAudioFilename {
            Self.removeContainedFile(filename: staleAudioFilename, under: libraryRoot)
            fileSizes.removeValue(forKey: clipID)
            recomputeDownloadedBytes()
        }
        return ok
    }

    @discardableResult
    private func update(_ id: UUID, _ mutate: (inout LibraryClip) -> Void) -> Bool {
        guard let index = clips.firstIndex(where: { $0.id == id }) else { return false }
        let previous = clips[index]
        mutate(&clips[index])
        if save() {
            return true
        }
        if let currentIndex = clips.firstIndex(where: { $0.id == id }) {
            clips[currentIndex] = previous
        }
        return false
    }

    func fileSize(of clip: LibraryClip) -> Int64? {
        if clip.isBook {
            _ = chapterAudioRevision
            if let bookBytes = bookAudioBytes[clip.id], bookBytes > 0 {
                return bookBytes
            }
        }
        guard clip.isDownloaded else { return nil }
        return fileSizes[clip.id]
    }

    private func refreshBookAudioBytes(for clipID: UUID) {
        let dir = AppDirectories.bookAudioDirectory(for: clipID, under: libraryRoot)
        let total = Self.directoryAudioBytes(at: dir)
        if total > 0 {
            bookAudioBytes[clipID] = total
        } else {
            bookAudioBytes.removeValue(forKey: clipID)
        }
        chapterAudioRevision &+= 1
    }

    private nonisolated static func directoryAudioBytes(at dir: URL) -> Int64 {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for file in files {
            let ext = file.pathExtension.lowercased()
            guard ext == "m4a" || ext == "wav",
                  let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true else {
                continue
            }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }

    private func refreshFileSizes() {
        var sizes: [UUID: Int64] = [:]
        var bookSizes: [UUID: Int64] = [:]
        for clip in clips {
            if clip.isBook {
                let dir = AppDirectories.bookAudioDirectory(for: clip.id, under: libraryRoot)
                let total = Self.directoryAudioBytes(at: dir)
                if total > 0 {
                    bookSizes[clip.id] = total
                }
            } else if clip.isDownloaded,
                      let fileURL = Self.containedFileURL(filename: clip.filename, under: libraryRoot),
                      let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value {
                sizes[clip.id] = size
            }
        }
        fileSizes = sizes
        bookAudioBytes = bookSizes
        recomputeDownloadedBytes()
    }

    private func recomputeDownloadedBytes() {
        let singleBytes = clips.reduce(Int64(0)) { sum, clip in
            guard clip.isDownloaded, !clip.isBook else { return sum }
            return sum + (fileSizes[clip.id] ?? 0)
        }
        let bookBytes = bookAudioBytes.values.reduce(Int64(0), +)
        downloadedBytes = singleBytes + bookBytes
    }

    private func load() {
        let result: ResilientJSONStore.LoadResult<[LibraryClip]> = ResilientJSONStore.load(
            from: metadataURL,
            label: "your library"
        )
        let decoded: [LibraryClip]
        switch result {
        case .missing:
            loadFailed = false
            return
        case .loaded(let items):
            decoded = items
            loadFailed = false
        case .recovered(let items, let notice):
            decoded = items
            loadFailed = false
            recoveryNotice = notice
        case .failed(let message):
            loadFailed = true
            errorMessage = message
            return
        }

        var hydrated: [LibraryClip] = []
        hydrated.reserveCapacity(decoded.count)
        var didMigrate = false
        let root = libraryRoot
        for var clip in decoded {
            if Self.containedFileURL(filename: clip.filename, under: root) == nil {
                clip.filename = "\(clip.id.uuidString).wav"
                didMigrate = true
            }
            if let cover = clip.coverFilename,
               Self.containedFileURL(filename: cover, under: root.appendingPathComponent("covers", isDirectory: true)) == nil {
                clip.coverFilename = nil
                didMigrate = true
            }
            if !clip.isBook && clip.hasExternalText {
                let sidecar = AppDirectories.clipTextURL(for: clip.id, under: root)
                if let textData = try? Data(contentsOf: sidecar),
                   let text = String(data: textData, encoding: .utf8) {
                    clip.text = text
                } else {
                    unreadableExternalTextIDs.insert(clip.id)
                }
            } else if !clip.isBook && !clip.hasExternalText && clip.text.count > Self.externalTextThreshold {
                if Self.writeVerifiedTextSidecar(clip.text, clipID: clip.id, libraryRoot: root) {
                    clip.hasExternalText = true
                    didMigrate = true
                }
            }
            hydrated.append(clip)
        }
        clips = hydrated.sorted { $0.createdAt > $1.createdAt }
        refreshFileSizes()
        if didMigrate {
            save()
        }
    }

    private nonisolated static func writeVerifiedTextSidecar(_ text: String, clipID: UUID, libraryRoot: URL) -> Bool {
        let sidecar = AppDirectories.clipTextURL(for: clipID, under: libraryRoot)
        let dir = sidecar.deletingLastPathComponent()
        let utf8 = Data(text.utf8)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try utf8.write(to: sidecar, options: .atomic)
            let readBack = try Data(contentsOf: sidecar)
            return readBack == utf8
        } catch {
            return false
        }
    }

    private nonisolated static func prepareClipsForPersistence(
        _ snapshot: [LibraryClip],
        libraryRoot: URL,
        protectedExternalIDs: Set<UUID> = []
    ) -> [LibraryClip] {
        var prepared: [LibraryClip] = []
        prepared.reserveCapacity(snapshot.count)
        for var clip in snapshot {
            guard !clip.isBook else {
                prepared.append(clip)
                continue
            }
            let sidecar = AppDirectories.clipTextURL(for: clip.id, under: libraryRoot)
            if clip.text.count > externalTextThreshold {
                let utf8 = Data(clip.text.utf8)
                let alreadySynced = (try? Data(contentsOf: sidecar)) == utf8
                if alreadySynced || writeVerifiedTextSidecar(clip.text, clipID: clip.id, libraryRoot: libraryRoot) {
                    clip.hasExternalText = true
                    clip.text = ""
                } else {
                    clip.hasExternalText = false
                }
            } else if clip.hasExternalText {
                if clip.text.isEmpty && protectedExternalIDs.contains(clip.id) {
                    // Sidecar failed to load (e.g. partial restore or transient I/O error):
                    // preserve the pointer and leave any existing sidecar file untouched.
                    prepared.append(clip)
                    continue
                }
                clip.hasExternalText = false
                try? FileManager.default.removeItem(at: sidecar)
            }
            prepared.append(clip)
        }
        return prepared
    }

    /// Schedules a debounced background write of `clips.json` off the main actor.
    func scheduleSave(debounceSeconds: Double = 2.0) {
        hasPendingSave = true
        pendingSaveTask?.cancel()
        let delayNs = UInt64(max(0.05, debounceSeconds) * 1_000_000_000)
        pendingSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled, let self, self.hasPendingSave else { return }
            self.dispatchBackgroundSave()
        }
    }

    /// Flushes any debounced or in-flight `clips.json` save immediately (e.g. on app backgrounding).
    func flushPendingSave() {
        guard hasPendingSave else {
            saveQueue.sync {}
            return
        }
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        save()
    }

    private func dispatchBackgroundSave() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        hasPendingSave = false
        if loadFailed {
            guard backupCorruptFile(at: metadataURL) else {
                errorMessage = "Could not back up corrupted library metadata; save aborted."
                return
            }
            loadFailed = false
        }
        let snapshot = clips
        let dest = metadataURL
        let root = libraryRoot
        let protectedIDs = unreadableExternalTextIDs
        saveQueue.async {
            do {
                let dto = Self.prepareClipsForPersistence(snapshot, libraryRoot: root, protectedExternalIDs: protectedIDs)
                try ResilientJSONStore.save(dto, to: dest)
            } catch {
                Task { @MainActor [weak self] in
                    self?.errorMessage = "Your library could not be saved: \(error.localizedDescription)"
                }
            }
        }
    }

    @discardableResult
    private func save() -> Bool {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        hasPendingSave = false
        if loadFailed {
            guard backupCorruptFile(at: metadataURL) else {
                errorMessage = "Could not back up corrupted library metadata; save aborted."
                return false
            }
            loadFailed = false
        }
        let snapshot = clips
        let dest = metadataURL
        let root = libraryRoot
        let protectedIDs = unreadableExternalTextIDs
        var saveError: Error?
        saveQueue.sync {
            do {
                let dto = Self.prepareClipsForPersistence(snapshot, libraryRoot: root, protectedExternalIDs: protectedIDs)
                try ResilientJSONStore.save(dto, to: dest)
            } catch {
                saveError = error
            }
        }
        if let saveError {
            errorMessage = "Your library could not be saved: \(saveError.localizedDescription)"
            return false
        }
        return true
    }
}

enum ResilientJSONStore {
    enum LoadResult<T> {
        case missing
        case loaded(T)
        case recovered(T, notice: String)
        case failed(String)
    }

    nonisolated static func backupURL(for url: URL) -> URL {
        URL(fileURLWithPath: url.path + ".bak")
    }

    nonisolated static func load<T: Decodable>(from url: URL, label: String) -> LoadResult<T> {
        let fm = FileManager.default
        let bakURL = backupURL(for: url)
        let primaryExists = fm.fileExists(atPath: url.path)
        let backupExists = fm.fileExists(atPath: bakURL.path)
        guard primaryExists || backupExists else { return .missing }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var primaryError: Error?
        if primaryExists {
            do {
                let data = try Data(contentsOf: url)
                return .loaded(try decoder.decode(T.self, from: data))
            } catch {
                primaryError = error
                _ = backupCorruptFile(at: url)
            }
        }

        if backupExists {
            do {
                let bakData = try Data(contentsOf: bakURL)
                let decoded = try decoder.decode(T.self, from: bakData)
                try? bakData.write(to: url, options: .atomic)
                return .recovered(decoded, notice: "Recovered \(label) from backup.")
            } catch {
                let detail = primaryError?.localizedDescription ?? error.localizedDescription
                return .failed("\(label.capitalized) could not be loaded: \(detail)")
            }
        }

        return .failed("\(label.capitalized) could not be loaded: \(primaryError?.localizedDescription ?? "Unknown error")")
    }

    nonisolated static func save<T: Encodable>(_ value: T, to url: URL, prettyPrinted: Bool = false) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if prettyPrinted {
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        }
        let data = try encoder.encode(value)
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: url.path),
           let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
           size > 0,
           let existing = try? Data(contentsOf: url),
           (try? JSONSerialization.jsonObject(with: existing)) != nil {
            // Only a parseable primary may replace the backup; copying a
            // corrupt primary over a good .bak destroys the last recovery.
            let bakURL = backupURL(for: url)
            let stagedBackup = URL(fileURLWithPath: bakURL.path + ".tmp")
            try? fm.removeItem(at: stagedBackup)
            if (try? fm.copyItem(at: url, to: stagedBackup)) != nil {
                if fm.fileExists(atPath: bakURL.path) {
                    _ = try? fm.replaceItemAt(bakURL, withItemAt: stagedBackup)
                } else {
                    try? fm.moveItem(at: stagedBackup, to: bakURL)
                }
            }
        }
        try data.write(to: url, options: .atomic)
    }
}

func backupCorruptFile(at url: URL) -> Bool {
    guard FileManager.default.fileExists(atPath: url.path) else { return true }
    let stamp = Int(Date().timeIntervalSince1970)
    let suffix = UUID().uuidString.prefix(8)
    let backup = url.deletingLastPathComponent()
        .appendingPathComponent("\(url.deletingPathExtension().lastPathComponent).corrupt-\(stamp)-\(suffix).json")
    do {
        try FileManager.default.copyItem(at: url, to: backup)
        return true
    } catch {
        return false
    }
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
    var recoveryNotice: String?
    @ObservationIgnored private var loadFailed = false
    @ObservationIgnored private let url: URL
    @ObservationIgnored private var cachedRegex: NSRegularExpression?
    @ObservationIgnored private var cachedMap: [String: String] = [:]

    nonisolated static func sanitized(_ raw: [PronunciationEntry]) -> [PronunciationEntry] {
        var seen = Set<String>()
        var result: [PronunciationEntry] = []
        for entry in raw {
            let word = entry.word.trimmingCharacters(in: .whitespacesAndNewlines)
            let spoken = entry.spoken.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !word.isEmpty, !spoken.isEmpty else { continue }
            let key = word.lowercased()
            guard seen.insert(key).inserted else { continue }
            result.append(PronunciationEntry(id: entry.id, word: word, spoken: spoken))
        }
        return result
    }

    init(fileURL: URL = AppDirectories.documents.appendingPathComponent("pronunciations.json")) {
        self.url = fileURL
        load()
    }

    func add(word: String, spoken: String) {
        let w = word.trimmingCharacters(in: .whitespacesAndNewlines)
        let s = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !w.isEmpty, !s.isEmpty else { return }
        let previous = entries
        entries.removeAll { $0.word.localizedCaseInsensitiveCompare(w) == .orderedSame }
        entries.append(PronunciationEntry(word: w, spoken: s))
        entries.sort { $0.word.localizedCaseInsensitiveCompare($1.word) == .orderedAscending }
        rebuildRegexCache()
        if !save() {
            entries = previous
            rebuildRegexCache()
        }
    }

    func delete(_ entry: PronunciationEntry) {
        let previous = entries
        entries.removeAll { $0.id == entry.id }
        rebuildRegexCache()
        if !save() {
            entries = previous
            rebuildRegexCache()
        }
    }

    func apply(to text: String) -> String {
        guard !entries.isEmpty, let re = cachedRegex else { return text }
        var result = text
        let matches = re.matches(in: result, range: NSRange(result.startIndex..., in: result))
        for match in matches.reversed() {
            guard let range = Range(match.range, in: result),
                  let replacement = cachedMap[result[range].lowercased()] else { continue }
            result.replaceSubrange(range, with: replacement)
        }
        return result
    }

    private func rebuildRegexCache() {
        let valid = Self.sanitized(entries)
        guard !valid.isEmpty else {
            cachedRegex = nil
            cachedMap = [:]
            return
        }
        let sorted = valid.sorted { $0.word.count > $1.word.count }
        var map: [String: String] = [:]
        for entry in sorted {
            map[entry.word.lowercased()] = entry.spoken
        }
        let alternation = sorted.map { NSRegularExpression.escapedPattern(for: $0.word) }.joined(separator: "|")
        let pattern = "(?i)(?<![\\p{L}\\p{N}])(?:" + alternation + ")(?![\\p{L}\\p{N}])"
        cachedRegex = try? NSRegularExpression(pattern: pattern)
        cachedMap = map
    }

    private func load() {
        let result: ResilientJSONStore.LoadResult<[PronunciationEntry]> = ResilientJSONStore.load(
            from: url,
            label: "pronunciations"
        )
        switch result {
        case .missing:
            loadFailed = false
            rebuildRegexCache()
        case .loaded(let items):
            entries = Self.sanitized(items)
            loadFailed = false
            rebuildRegexCache()
        case .recovered(let items, let notice):
            entries = Self.sanitized(items)
            loadFailed = false
            recoveryNotice = notice
            rebuildRegexCache()
        case .failed(let message):
            loadFailed = true
            errorMessage = message
            rebuildRegexCache()
        }
    }

    @discardableResult
    private func save() -> Bool {
        if loadFailed {
            guard backupCorruptFile(at: url) else {
                errorMessage = "Could not back up corrupted pronunciations; save aborted."
                return false
            }
            loadFailed = false
        }
        do {
            try ResilientJSONStore.save(entries, to: url, prettyPrinted: true)
            return true
        } catch {
            errorMessage = "Pronunciations could not be saved: \(error.localizedDescription)"
            return false
        }
    }
}

/// Chapter/section markers derived from document headings.
struct ChapterMarker: Identifiable { let id = UUID(); let title: String; let fraction: Double }
enum DocumentNavigation {
    static func chapters(in text: String) -> [ChapterMarker] {
        guard !text.isEmpty else { return [] }
        let total = Double(text.count)
        var out: [ChapterMarker] = []
        var index = text.startIndex
        var charOffset = 0
        while index < text.endIndex {
            let lineEnd = text[index...].firstIndex(where: \.isNewline) ?? text.endIndex
            let rawLine = text[index..<lineEnd]
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            let isMarkdownHeading = trimmed.range(of: #"^#{1,6}\s+\S"#, options: .regularExpression) != nil
            let lower = trimmed.lowercased()
            let isHeading = isMarkdownHeading || lower.hasPrefix("chapter ") || lower.hasPrefix("part ")
            if isHeading, trimmed.count > 2, trimmed.count < 120 {
                let title = trimmed.replacingOccurrences(of: #"^#{1,6}\s+"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespaces)
                if !title.isEmpty {
                    let fraction = min(1.0, max(0.0, Double(charOffset) / total))
                    out.append(ChapterMarker(title: title, fraction: fraction))
                }
            }
            charOffset += rawLine.count
            if lineEnd < text.endIndex {
                charOffset += 1
                index = text.index(after: lineEnd)
            } else {
                break
            }
        }
        return out
    }

    static func search(_ query: String, in text: String) -> [(snippet: String, fraction: Double)] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, !text.isEmpty else { return [] }
        var out: [(String, Double)] = []
        var start = text.startIndex
        while out.count < 20, let r = text.range(of: trimmed, options: .caseInsensitive, range: start..<text.endIndex) {
            let lo = text.index(r.lowerBound, offsetBy: -40, limitedBy: text.startIndex) ?? text.startIndex
            let hi = text.index(r.upperBound, offsetBy: 40, limitedBy: text.endIndex) ?? text.endIndex
            let fraction = min(1.0, max(0.0, Double(text.distance(from: text.startIndex, to: r.lowerBound)) / Double(text.count)))
            out.append((String(text[lo..<hi]).replacingOccurrences(of: "\n", with: " "), fraction))
            start = r.upperBound
        }
        return out
    }
}


/// Recursive backup and restore for external book folders (`Documents/Library/books/`).
enum ICloudBookSync {
    /// True when a local JSON file holds no data (`[]` / `{}` / empty), so
    /// an iCloud restore may overwrite it. A fresh install writes empty
    /// metadata on first save; treating that as "already restored" blocks
    /// restore forever.
    nonisolated static func isEmptyJSONFile(at url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url) else { return true }
        let trimmed = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == "[]" || trimmed == "{}"
    }

    static let remoteBooksFolderName = "LibraryBooks"
    static let remoteTextsFolderName = "LibraryTexts"
    static let remoteCoversFolderName = "LibraryCovers"

    @discardableResult
    nonisolated static func backupBooks(from libraryDir: URL, to remoteSyncDir: URL) throws -> Int {
        let sourceRoot = libraryDir.appendingPathComponent("books", isDirectory: true)
        let destRoot = remoteSyncDir.appendingPathComponent(remoteBooksFolderName, isDirectory: true)
        return try copyTree(from: sourceRoot, to: destRoot)
    }

    @discardableResult
    nonisolated static func restoreBooks(from remoteSyncDir: URL, to libraryDir: URL) throws -> Int {
        let sourceRoot = remoteSyncDir.appendingPathComponent(remoteBooksFolderName, isDirectory: true)
        let destRoot = libraryDir.appendingPathComponent("books", isDirectory: true)
        return try copyTree(from: sourceRoot, to: destRoot)
    }

    @discardableResult
    nonisolated static func backupTexts(from libraryDir: URL, to remoteSyncDir: URL) throws -> Int {
        let sourceRoot = libraryDir.appendingPathComponent("texts", isDirectory: true)
        let destRoot = remoteSyncDir.appendingPathComponent(remoteTextsFolderName, isDirectory: true)
        return try copyTree(from: sourceRoot, to: destRoot)
    }

    @discardableResult
    nonisolated static func restoreTexts(from remoteSyncDir: URL, to libraryDir: URL) throws -> Int {
        let sourceRoot = remoteSyncDir.appendingPathComponent(remoteTextsFolderName, isDirectory: true)
        let destRoot = libraryDir.appendingPathComponent("texts", isDirectory: true)
        return try copyTree(from: sourceRoot, to: destRoot)
    }

    @discardableResult
    nonisolated static func backupCovers(from libraryDir: URL, to remoteSyncDir: URL) throws -> Int {
        let sourceRoot = libraryDir.appendingPathComponent("covers", isDirectory: true)
        let destRoot = remoteSyncDir.appendingPathComponent(remoteCoversFolderName, isDirectory: true)
        return try copyTree(from: sourceRoot, to: destRoot)
    }

    @discardableResult
    nonisolated static func restoreCovers(from remoteSyncDir: URL, to libraryDir: URL) throws -> Int {
        let sourceRoot = remoteSyncDir.appendingPathComponent(remoteCoversFolderName, isDirectory: true)
        let destRoot = libraryDir.appendingPathComponent("covers", isDirectory: true)
        return try copyTree(from: sourceRoot, to: destRoot)
    }

    private nonisolated static func copyTree(from sourceRoot: URL, to destRoot: URL) throws -> Int {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: sourceRoot.path, isDirectory: &isDir), isDir.boolValue else {
            return 0
        }
        try fm.createDirectory(at: destRoot, withIntermediateDirectories: true)
        guard let enumerator = fm.enumerator(
            at: sourceRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        let basePath = sourceRoot.standardizedFileURL.path
        var copied = 0
        for case let fileURL as URL in enumerator {
            let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
            guard values.isRegularFile == true else { continue }
            let fullPath = fileURL.standardizedFileURL.path
            guard fullPath.hasPrefix(basePath) else { continue }
            let relPath = String(fullPath.dropFirst(basePath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !relPath.isEmpty else { continue }
            let destURL = destRoot.appendingPathComponent(relPath)
            try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: destURL.path) {
                let destValues = try? destURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let sameSize = destValues?.fileSize == values.fileSize
                let destNewerOrEqual: Bool = {
                    guard let srcDate = values.contentModificationDate,
                          let dstDate = destValues?.contentModificationDate else { return sameSize }
                    return dstDate >= srcDate
                }()
                if sameSize && destNewerOrEqual {
                    continue
                }
                try fm.removeItem(at: destURL)
            }
            try fm.copyItem(at: fileURL, to: destURL)
            copied += 1
        }
        return copied
    }
}
