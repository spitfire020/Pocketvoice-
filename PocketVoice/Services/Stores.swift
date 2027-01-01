import CryptoKit
import Foundation
import Observation

/// Monotonic epoch for generation-settings inputs that saved-audio
/// fingerprint validation depends on (pronunciations, per-voice
/// tunings, cloned-voice samples). LibraryStore's validation memo
/// keys on this value, so any app-owned write to those inputs must
/// bump it; writers outside this file (precision/compat/prosody/
/// model defaults) must call `bump()` too or cached validation
/// results survive until the next library mutation.
@MainActor
enum GenerationSettingsEpoch {
    private(set) static var value = 0
    static func bump() { value &+= 1 }
}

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
        self.pace = Self.clampPace(pace)
        self.stylePresetRaw = stylePresetRaw
        self.pronunciations = pronunciations
    }

    static func clampPace(_ pace: Float) -> Float {
        pace.isFinite ? min(4, max(0.25, pace)) : 1.0
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawPace = (try? container.decodeIfPresent(Float.self, forKey: .pace)) ?? 1.0
        pace = Self.clampPace(rawPace)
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

    /// Cloned/designed voices key by UUID even when they carry a
    /// presetID (seed), so they cannot collide with the preset itself
    /// in favourite/tuning/selected keys.
    nonisolated static func favouriteKey(for voice: VoiceProfile) -> String {
        voice.isCloned ? voice.id.uuidString : (voice.presetID ?? voice.id.uuidString)
    }

    /// Pre-fix key, read as a fallback so existing favourites/tunings
    /// for cloned voices with a presetID are not orphaned.
    nonisolated static func legacyFavouriteKey(for voice: VoiceProfile) -> String {
        voice.presetID ?? voice.id.uuidString
    }

    func tuning(for voice: VoiceProfile) -> VoiceStudioTuning {
        tunings[Self.favouriteKey(for: voice)]
            ?? tunings[Self.legacyFavouriteKey(for: voice)]
            ?? VoiceStudioTuning()
    }

    func setTuning(_ tuning: VoiceStudioTuning, for voice: VoiceProfile) {
        let key = Self.favouriteKey(for: voice)
        let previous = tunings[key]
        var sanitized = tuning
        sanitized.pace = VoiceStudioTuning.clampPace(tuning.pace)
        sanitized.pronunciations = PronunciationStore.sanitized(tuning.pronunciations)
        tunings[key] = sanitized
        pronunciationRegexCache.removeValue(forKey: key)
        if !saveTunings() {
            tunings[key] = previous
            pronunciationRegexCache.removeValue(forKey: key)
        }
        GenerationSettingsEpoch.bump()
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
        return PronunciationStore.applying(regex: compiled.regex, map: compiled.map, to: text)
    }

    func isFavourite(_ voice: VoiceProfile) -> Bool {
        favouriteVoiceKeys.contains(Self.favouriteKey(for: voice))
            || favouriteVoiceKeys.contains(Self.legacyFavouriteKey(for: voice))
    }

    func toggleFavourite(_ voice: VoiceProfile) {
        let key = Self.favouriteKey(for: voice)
        if isFavourite(voice) {
            favouriteVoiceKeys.remove(key)
            favouriteVoiceKeys.remove(Self.legacyFavouriteKey(for: voice))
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

    // MARK: - Unique voice names
    //
    // Duplicate names made voices indistinguishable in the picker,
    // Now Playing, and delete confirmations (matrix V19). Names are
    // unique across presets + clones under case/diacritic/whitespace
    // folding; a colliding save/rename is disambiguated with a
    // numeric suffix ("Alba 2") instead of being blocked, and
    // already-stored duplicates are disambiguated on load.

    nonisolated static func foldedVoiceName(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive],
                     locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    /// First free variant of `name` ("Name", "Name 2", "Name 3", …)
    /// against presets + stored clones, ignoring `excludingID`
    /// (the voice being renamed/replaced).
    func uniqueVoiceName(_ name: String, excludingID: UUID? = nil) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? "Voice" : trimmed
        let taken = Set(
            (PresetVoices.all + clonedVoices)
                .filter { $0.id != excludingID }
                .map { Self.foldedVoiceName($0.name) }
        )
        return Self.uniqueVoiceName(base, takenFoldedNames: taken)
    }

    nonisolated static func uniqueVoiceName(
        _ base: String, takenFoldedNames: Set<String>
    ) -> String {
        if !takenFoldedNames.contains(foldedVoiceName(base)) {
            return base
        }
        var suffix = 2
        while takenFoldedNames.contains(foldedVoiceName("\(base) \(suffix)")) {
            suffix += 1
        }
        return "\(base) \(suffix)"
    }

    func add(_ voice: VoiceProfile) {
        guard !clonedVoices.contains(where: { $0.id == voice.id }) else { return }
        var voice = voice
        voice.name = uniqueVoiceName(voice.name, excludingID: voice.id)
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
        clonedVoices[index].name = uniqueVoiceName(trimmed, excludingID: voice.id)
        if !save() {
            clonedVoices[index].name = previousName
        }
        GenerationSettingsEpoch.bump()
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
        GenerationSettingsEpoch.bump()
    }

    /// Returns false when nothing was deleted (not cloned / not
    /// stored / save rolled back) so callers must not prune queue
    /// jobs or selection for a voice that still exists.
    @discardableResult
    func delete(_ voice: VoiceProfile) -> Bool {
        guard voice.isCloned,
              let index = clonedVoices.firstIndex(where: { $0.id == voice.id }) else { return false }
        let removed = clonedVoices[index]
        let key = Self.favouriteKey(for: removed)
        let legacyKey = Self.legacyFavouriteKey(for: removed)
        let previousTunings = tunings
        let previousFavourites = favouriteVoiceKeys
        // Commit tunings first, then metadata; files are deleted only
        // after both commits land. Any failure rolls everything back.
        tunings.removeValue(forKey: key)
        tunings.removeValue(forKey: legacyKey)
        guard saveTunings() else {
            tunings = previousTunings
            return false
        }
        clonedVoices.remove(at: index)
        guard save() else {
            clonedVoices.insert(removed, at: min(index, clonedVoices.count))
            tunings = previousTunings
            _ = saveTunings()
            return false
        }
        for filename in [removed.referenceFilename, removed.voiceDataFilename].compactMap({ $0 }) {
            LibraryStore.removeContainedFile(filename: filename, under: voicesDirectory)
        }
        removeCachedVoiceDataFiles(for: removed.id)
        pronunciationRegexCache.removeValue(forKey: key)
        pronunciationRegexCache.removeValue(forKey: legacyKey)
        favouriteVoiceKeys.remove(key)
        favouriteVoiceKeys.remove(legacyKey)
        if favouriteVoiceKeys != previousFavourites {
            UserDefaults.standard.set(
                Array(favouriteVoiceKeys).sorted(),
                forKey: Self.favouritesDefaultsKey
            )
        }
        GenerationSettingsEpoch.bump()
        return true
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
            clonedVoices = Self.sanitizedLoadedVoices(voices, voicesDirectory: voicesDirectory)
            loadFailed = false
        case .recovered(let voices, let notice):
            clonedVoices = Self.sanitizedLoadedVoices(voices, voicesDirectory: voicesDirectory)
            loadFailed = false
            recoveryNotice = notice
        case .failed(let message):
            loadFailed = true
            errorMessage = message
        }
    }

    /// Drops duplicate IDs and reserved/traversing file references
    /// from restored/crafted metadata.
    private static func sanitizedLoadedVoices(_ voices: [VoiceProfile], voicesDirectory: URL) -> [VoiceProfile] {
        var seen: Set<UUID> = []
        var takenNames = Set(PresetVoices.all.map { foldedVoiceName($0.name) })
        return voices.compactMap { voice in
            // Designed voices are permanent bundled presets now;
            // a previously saved designed clone is the same voice
            // in the narrator picker, so drop the stored copy
            // instead of showing a duplicate ("Rowan 2").
            if let recipe = voice.designedRecipe,
               DesignedVoices.all.contains(where: { $0.id == recipe.id }) {
                return nil
            }
            guard seen.insert(voice.id).inserted else { return nil }
            var sanitized = voice
            // Pre-existing duplicates (or a clone named like a
            // preset) become distinguishable deterministically by
            // stored order; the suffixed name persists on next save.
            sanitized.name = uniqueVoiceName(
                sanitized.name.trimmingCharacters(in: .whitespacesAndNewlines),
                takenFoldedNames: takenNames)
            takenNames.insert(foldedVoiceName(sanitized.name))
            if let ref = sanitized.referenceFilename,
               LibraryStore.containedFileURL(filename: ref, under: voicesDirectory) == nil {
                sanitized.referenceFilename = nil
            }
            if let data = sanitized.voiceDataFilename,
               LibraryStore.containedFileURL(filename: data, under: voicesDirectory) == nil {
                sanitized.voiceDataFilename = nil
            }
            return sanitized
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
            // I10: corrupt/future file is preserved and overwrite
            // refused; mutators roll back. (Previously this backed
            // up then overwrote the primary with in-memory state,
            // silently discarding the unreadable file's contents.)
            errorMessage = "Voice settings could not be loaded, so changes can't be saved safely. The existing file was preserved."
            return false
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
            errorMessage = "Saved voices could not be loaded, so changes can't be saved safely. The existing file was preserved."
            return false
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


/// Fingerprint sidecar for saved (downloaded) chapter/clip audio.
///
/// Saved audio used to be existence-only: any file at the chapter /
/// clip path counted as downloaded, so audio generated for a
/// different voice or older text was served and counted as the
/// current narrator's offline copy. Every save now stamps this
/// record beside the audio (chapter: `books/<id>/audio/<n>.fingerprint.json`,
/// clip: `<clipID>.audio-fingerprint.json`) and every downloaded /
/// use check validates it against the current text and narrator.
///
/// Identity is text + voice + language + dialogue/second voice +
/// a settings tag scoped to this render's voices and the
/// pronunciation entries occurring in its text (F8/F11): an
/// unrelated voice's tuning or dictionary edit does not
/// invalidate this download, a relevant one does. A cloned
/// voice's sample or designed recipe change invalidates via
/// `voiceFingerprint`.
///
/// Decoding is tolerant: fields added later decode as nil/false so
/// sidecars written by older builds of this schema still load. A
/// sidecar from a newer schema, or a corrupt one, is preserved and
/// treated as not-downloaded, never overwritten by adoption.
struct SavedAudioFingerprint: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int = Self.currentSchemaVersion
    var clipID: UUID
    var chapterIndex: Int?
    /// Basename of the audio file this record describes. A record
    /// left behind by a replaced/converted file must not validate
    /// its successor.
    var audioFilename: String
    /// SHA-256 of the exact stored text the audio was generated from.
    var textHash: String
    /// Stable narrator identity: clone UUID, preset ID, or
    /// `name:<lowercased name>` when only a display name is known
    /// (legacy clips with no voice ID/preset recorded).
    var voiceKey: String
    var voiceName: String?
    /// Content identity of the voice (clone sample/recipe hash via
    /// `TTSEngine.voiceFingerprintKey`); nil when stamped from
    /// recorded metadata without a live voice profile.
    var voiceFingerprint: String?
    var secondVoiceKey: String?
    var dialogue: Bool = false
    var languageRaw: String?
    /// Size of the audio file at stamp time; catches truncation and
    /// same-name replacement even when text/voice still match.
    var audioByteCount: Int64?
    /// Generation-settings identity at stamp time (F8:
    /// pronunciation/expressiveness/precision/compatibility/
    /// prosody/model version via `TTSEngine.generationSettingsTag`).
    /// Nil on pre-F8 records, which still validate (legacy).
    var generationSettingsTag: String?
    /// Head+tail content hash (F10): byte count alone let a
    /// same-size replacement/corruption validate as downloaded.
    var audioContentHash: String?
    /// True when adopted from pre-fingerprint audio on first
    /// validation (trust-on-first-use against the then-recorded
    /// narrator/text; see `LibraryStore` legacy handling).
    var legacyAdopted: Bool = false
    var createdAt: Date = Date()

    init(
        clipID: UUID,
        chapterIndex: Int?,
        audioFilename: String,
        textHash: String,
        voiceKey: String,
        voiceName: String? = nil,
        voiceFingerprint: String? = nil,
        secondVoiceKey: String? = nil,
        dialogue: Bool = false,
        languageRaw: String? = nil,
        audioByteCount: Int64? = nil,
        generationSettingsTag: String? = nil,
        audioContentHash: String? = nil,
        legacyAdopted: Bool = false,
        createdAt: Date = Date()
    ) {
        self.clipID = clipID
        self.chapterIndex = chapterIndex
        self.audioFilename = audioFilename
        self.textHash = textHash
        self.voiceKey = voiceKey
        self.voiceName = voiceName
        self.voiceFingerprint = voiceFingerprint
        self.secondVoiceKey = secondVoiceKey
        self.dialogue = dialogue
        self.languageRaw = languageRaw
        self.audioByteCount = audioByteCount
        self.generationSettingsTag = generationSettingsTag
        self.audioContentHash = audioContentHash
        self.legacyAdopted = legacyAdopted
        self.createdAt = createdAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
            ?? Self.currentSchemaVersion
        clipID = try container.decode(UUID.self, forKey: .clipID)
        chapterIndex = try container.decodeIfPresent(Int.self, forKey: .chapterIndex)
        audioFilename = try container.decodeIfPresent(String.self, forKey: .audioFilename) ?? ""
        textHash = try container.decodeIfPresent(String.self, forKey: .textHash) ?? ""
        voiceKey = try container.decodeIfPresent(String.self, forKey: .voiceKey) ?? ""
        voiceName = try container.decodeIfPresent(String.self, forKey: .voiceName)
        voiceFingerprint = try container.decodeIfPresent(String.self, forKey: .voiceFingerprint)
        secondVoiceKey = try container.decodeIfPresent(String.self, forKey: .secondVoiceKey)
        dialogue = try container.decodeIfPresent(Bool.self, forKey: .dialogue) ?? false
        languageRaw = try container.decodeIfPresent(String.self, forKey: .languageRaw)
        audioByteCount = try container.decodeIfPresent(Int64.self, forKey: .audioByteCount)
        generationSettingsTag = try container.decodeIfPresent(String.self, forKey: .generationSettingsTag)
        audioContentHash = try container.decodeIfPresent(String.self, forKey: .audioContentHash)
        legacyAdopted = try container.decodeIfPresent(Bool.self, forKey: .legacyAdopted) ?? false
        createdAt = (try? container.decodeIfPresent(Date.self, forKey: .createdAt)) ?? nil
            ?? Date(timeIntervalSince1970: 0)
    }
}

/// Durable record of a clip/download deletion that has committed
/// (or is committing) but whose prune + file removal may not have
/// finished. Written before the metadata commit, phase-flipped to
/// `committed` after it, and cleared only after queue/resume/
/// annotation pruning and file deletion are verified. A crash or a
/// failed prune therefore retries on next launch/foreground
/// instead of resurrecting the clip/download or orphaning files.
///
/// Stored in a hidden file in the library root so book backup /
/// restore (which copies visible trees) never resurrects a
/// tombstone onto a restored library. Only relative filenames are
/// recorded; every path is re-derived and containment-checked
/// under the current library root at finish time.
struct LibraryDeletionTombstone: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case clip
        case download
    }

    enum Phase: String, Codable, Sendable {
        /// Recorded, metadata commit not yet confirmed. Recovery
        /// decides from library state whether the commit landed.
        case intent
        /// Metadata commit landed; prune/files are owed.
        case committed
    }

    static let currentSchemaVersion = 1

    var schemaVersion: Int = Self.currentSchemaVersion
    var clipID: UUID
    var kind: Kind
    var phase: Phase = .intent
    var isBook: Bool = false
    /// Clip audio basename at delete time (download + clip kinds).
    var audioFilename: String?
    var coverFilename: String?
    /// Annotation document keys (UUID + legacy hash) captured while
    /// the stored clip still existed; after the metadata commit the
    /// legacy key can no longer be recomputed.
    var documentIDs: [String] = []
    var createdAt: Date = Date()
    var updatedAt: Date = Date()

    init(
        clipID: UUID,
        kind: Kind,
        phase: Phase = .intent,
        isBook: Bool = false,
        audioFilename: String? = nil,
        coverFilename: String? = nil,
        documentIDs: [String] = [],
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.clipID = clipID
        self.kind = kind
        self.phase = phase
        self.isBook = isBook
        self.audioFilename = audioFilename
        self.coverFilename = coverFilename
        self.documentIDs = documentIDs
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
            ?? Self.currentSchemaVersion
        clipID = try container.decode(UUID.self, forKey: .clipID)
        kind = try container.decode(Kind.self, forKey: .kind)
        phase = (try? container.decodeIfPresent(Phase.self, forKey: .phase)) ?? nil ?? .intent
        isBook = try container.decodeIfPresent(Bool.self, forKey: .isBook) ?? false
        audioFilename = try container.decodeIfPresent(String.self, forKey: .audioFilename)
        coverFilename = try container.decodeIfPresent(String.self, forKey: .coverFilename)
        documentIDs = try container.decodeIfPresent([String].self, forKey: .documentIDs) ?? []
        createdAt = (try? container.decodeIfPresent(Date.self, forKey: .createdAt)) ?? nil
            ?? Date(timeIntervalSince1970: 0)
        updatedAt = (try? container.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? nil
            ?? createdAt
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
    /// Bumped on every in-memory `clips` mutation (see
    /// `noteClipsMutated`). Views key derived-section caches on it
    /// instead of re-sorting/filtering the whole library per body
    /// pass or allocating a per-clip string array for `onChange`.
    private(set) var clipsRevision: Int = 0
    /// Bumped only when clip identity/order changes (insert,
    /// remove, whole-array load/rollback); keys the clip-ID index.
    private(set) var clipsStructureRevision: Int = 0
    /// Current generation-settings epoch (see
    /// `GenerationSettingsEpoch`); part of view cache keys so a
    /// pronunciation/tuning/sample change revalidates saved audio.
    var validationEpoch: Int { GenerationSettingsEpoch.value }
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
    @ObservationIgnored private var inFlightBookImportKeys: Set<String> = []
    /// Outcome of the most recent in-flight import per key, so a
    /// concurrent duplicate waiting on it can tell "imported then
    /// deleted" (must not resurrect, HxI) from "leader failed"
    /// (waiter may retry as leader). Cleared when a new leader for
    /// the key starts.
    @ObservationIgnored private var bookImportOutcomes: [String: UUID?] = [:]
    @ObservationIgnored private var inFlightAttachClipIDs: Set<UUID> = []
    /// HxI tombstones: delete wins over an import that *started*
    /// before the delete. `importIntentToken()` snapshots the delete
    /// sequence when extraction begins; `delete` records identity
    /// keys at a higher sequence. A commit carrying an older token
    /// for a tombstoned identity is refused instead of resurrecting
    /// the clip, while an import started after the delete (token >=
    /// tombstone) is an explicit re-import and proceeds. In-memory
    /// only: extraction tasks do not survive process death, and a
    /// staged external import confirmed after relaunch is a fresh,
    /// explicit intent. Bounded FIFO so keys cannot grow forever.
    @ObservationIgnored private var deleteSequence = 0
    @ObservationIgnored private var importTombstones: [String: Int] = [:]
    @ObservationIgnored private var importTombstoneOrder: [String] = []

    /// Snapshot to capture when an import starts (extraction, file
    /// pick, URL fetch) and pass to the eventual commit.
    func importIntentToken() -> Int { deleteSequence }

    private func recordImportTombstones(for clip: LibraryClip) {
        deleteSequence += 1
        for key in Self.deletedIdentityKeys(for: clip, chapterText: {
            cachedChapterText(clipID: clip.id, chapterIndex: $0)
        }) {
            if importTombstones[key] == nil {
                importTombstoneOrder.append(key)
            }
            importTombstones[key] = deleteSequence
        }
        while importTombstoneOrder.count > 512 {
            let oldest = importTombstoneOrder.removeFirst()
            importTombstones.removeValue(forKey: oldest)
        }
    }

    private func isImportTombstoned(keys: [String], intentToken: Int?) -> Bool {
        guard let intentToken else { return false }
        return keys.contains { (importTombstones[$0] ?? 0) > intentToken }
    }

    private static func deletedImportError() -> NSError {
        NSError(
            domain: "PocketVoice", code: 22,
            userInfo: [NSLocalizedDescriptionKey: "That item was deleted while it was importing, so it was not added again."]
        )
    }

    /// Identity keys shared by import commits and delete tombstones.
    /// The exact key proves same content; the broader source /
    /// title+shape keys cover an edition whose bytes changed while
    /// extraction ran. Broad keys are safe because they only block
    /// imports that started before the delete — retrying after the
    /// delete carries a fresh token and succeeds.
    private static func bookIdentityKeys(
        title: String?, sourceURL: String?, sourceKind: BookSourceKind,
        chapters: [ImportedChapter]
    ) -> [String] {
        var keys = [GenerationStorage.textHash(
            [title ?? "", sourceURL ?? "", sourceKind.rawValue]
                .joined(separator: "\u{1}")
                + chapters.map { "\($0.title)\u{1}\($0.text.count)\u{1}\(GenerationStorage.textHash($0.text))" }
                    .joined(separator: "\u{2}")
        )]
        if let sourceURL, !sourceURL.isEmpty {
            keys.append("book-source:\(sourceURL)")
        }
        let totalChars = chapters.reduce(0) { $0 + $1.text.count }
        keys.append("book-shape:\(title?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "")\u{1}\(sourceKind.rawValue)\u{1}\(chapters.count)\u{1}\(totalChars)")
        return keys
    }

    private static func textIdentityKeys(text: String, sourceURL: String?) -> [String] {
        var keys = ["text:\(GenerationStorage.textHash(text))"]
        if let sourceURL, !sourceURL.isEmpty {
            keys.append("text-source:\(sourceURL)\u{1}\(GenerationStorage.textHash(text))")
        }
        return keys
    }

    private static func deletedIdentityKeys(
        for clip: LibraryClip, chapterText: (Int) -> String?
    ) -> [String] {
        if clip.isBook, let chapters = clip.chapters, let kind = clip.bookSourceKind {
            var imported: [ImportedChapter] = []
            var complete = true
            for chapter in chapters {
                guard let text = chapterText(chapter.index) else {
                    complete = false
                    break
                }
                imported.append(ImportedChapter(
                    title: chapter.title, text: text,
                    sourceRef: chapter.sourceRef, needsOCR: chapter.needsOCR))
            }
            if complete {
                return bookIdentityKeys(
                    title: clip.sourceTitle ?? clip.title,
                    sourceURL: clip.sourceURL, sourceKind: kind,
                    chapters: imported)
            }
            // Chapter text unreadable: broad keys only, built from
            // stored metadata (shape uses stored character counts).
            var keys: [String] = []
            if let sourceURL = clip.sourceURL, !sourceURL.isEmpty {
                keys.append("book-source:\(sourceURL)")
            }
            let title = (clip.sourceTitle ?? clip.title)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            keys.append("book-shape:\(title)\u{1}\(kind.rawValue)\u{1}\(chapters.count)\u{1}\(clip.totalChapterCharacters)")
            return keys
        }
        return textIdentityKeys(
            text: clip.text.trimmingCharacters(in: .whitespacesAndNewlines),
            sourceURL: clip.sourceURL)
    }
    @ObservationIgnored private var chapterSearchCache: [String: (modified: Date, size: Int, text: String)] = [:]
    @ObservationIgnored private var chapterSearchCacheChars = 0
    /// Deletion tombstones loaded from disk (see
    /// `LibraryDeletionTombstone`). Reloaded when the file's stamp
    /// changes so a second store instance cannot clobber or miss a
    /// pending deletion.
    @ObservationIgnored private var deletionTombstones: [LibraryDeletionTombstone] = []
    @ObservationIgnored private var deletionTombstonesLoadFailed = false
    @ObservationIgnored private var deletionTombstoneStamp: String?
    /// Decoded fingerprint sidecars keyed by sidecar path, validated
    /// against (size, mtime) so render-time downloaded checks do not
    /// re-read/re-decode JSON per row.
    @ObservationIgnored private var audioFingerprintCache: [String: (signature: String, record: SavedAudioFingerprint?, corrupt: Bool)] = [:]
    /// Chapter text hashes keyed by `clipID|index`, validated against
    /// the text file's (size, mtime): fingerprint validation must
    /// not re-read and re-hash a whole chapter per render.
    @ObservationIgnored private var chapterTextHashCache: [String: (signature: String, hash: String)] = [:]
    /// Memoised saved-audio validation results (clip + chapter).
    /// Keyed by every cheap input that determines the result:
    /// clip/chapter identity, existence-vs-strict mode, recorded
    /// and expected voice identity, dialogue/second-voice/language
    /// assertions, stored-text signature, audio + fingerprint
    /// sidecar (size, mtime) signatures, deletion-tombstone state,
    /// chapter-audio revision and the generation-settings epoch.
    /// A hit therefore skips the full-text SHA-256, the settings
    /// tag recompute (file reads + hashes) and the head/tail audio
    /// content hash that fingerprint matching otherwise repeats
    /// per row per render. Same-size/same-mtime external file
    /// replacement is the accepted signature-cache exception,
    /// matching `audioFingerprintCache`/`chapterTextHashCache`;
    /// every app-owned audio/text/settings write bumps one of the
    /// keyed revisions/epoch. Value is the validated URL (nil =
    /// not downloaded); strict legacy adoption still stamps its
    /// sidecar on the computing call, never on a hit.
    @ObservationIgnored private var validationCache: [ValidationCacheKey: URL?] = [:]
    /// Clip-ID -> position index, rebuilt when the structure
    /// revision moves. Lookups verify the indexed position still
    /// holds the requested ID and fall back to the linear scan
    /// otherwise, so a missed structural bump can only cost time,
    /// never return a different clip (duplicate IDs are deduped
    /// at load and inserts mint fresh UUIDs).
    @ObservationIgnored private var clipIndexByID: [UUID: Int] = [:]
    @ObservationIgnored private var clipIndexRevision: Int = -1

    private struct ValidationCacheKey: Hashable {
        var clipID: UUID
        var chapterIndex: Int
        var existenceOnly: Bool
        var recordedKey: String
        var recordedName: String?
        var expectedKey: String
        var expectedName: String?
        var secondVoiceKey: String?
        var secondVoiceName: String?
        var dialogue: Int
        var expectedLanguageRaw: String
        var defaultLanguageRaw: String
        var filename: String
        var isDownloaded: Bool
        var textSignature: String
        var audioSignature: String
        var sidecarSignature: String
        var epoch: Int
        var chapterAudioRevision: Int
    }

    /// Number of memoised validation results; test/diagnostic
    /// visibility into cache hits and invalidation only.
    var validationCacheCountForTesting: Int { validationCache.count }

    /// Records an in-memory `clips` mutation for revision-keyed
    /// caches. Every site that inserts/removes/replaces a clip or
    /// assigns a clip field must call this (structural sites pass
    /// `structural: true`); `update(_:_:)` covers its closures.
    private func noteClipsMutated(structural: Bool = false) {
        clipsRevision &+= 1
        if structural {
            clipsStructureRevision &+= 1
        }
    }

    private var deletionTombstonesURL: URL {
        libraryRoot.appendingPathComponent(".deletion-tombstones.json")
    }

    private var metadataURL: URL {
        libraryRoot.appendingPathComponent("clips.json")
    }
    private var collectionsURL: URL {
        libraryRoot.appendingPathComponent("collections.json")
    }

    init(libraryRoot: URL = AppDirectories.library) {
        let perfToken = PerfSignpost.begin(.storeInit)
        defer { PerfSignpost.end(perfToken) }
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
        loadDeletionTombstones()
        if libraryRoot == AppDirectories.library && !loadFailed {
            // Prune off the main actor; the age floor protects caches
            // for clips created after this snapshot.
            // Tombstoned clips are excluded from orphan pruning:
            // their caches are deleted files-last by the tombstone
            // finish, after AppState prunes queue/resume/annotations.
            let validIDs = Set(clips.map(\.id))
                .union(deletionTombstones.map(\.clipID))
            // Never evict the cache of the session resume will
            // reopen, even under the total cache budget.
            let resumeIdentities = GenerationStorage.resumeProtectedIdentities(
                for: ReaderResumeStore().lastSession
            )
            let protectedPaths = resumeIdentities.flatMap { identity in
                [LiveReaderDiskStore().directory(for: identity).standardizedFileURL.path,
                 GenerationCheckpointStore().directory(for: identity).standardizedFileURL.path]
            }
            DispatchQueue.global(qos: .utility).async {
                LiveReaderDiskStore().pruneOrphans(
                    validClipIDs: validIDs,
                    minimumAgeSeconds: 3_600,
                    excluding: protectedPaths
                )
            }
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
            let previousClips = clips
            var clipsChanged = false
            for idx in clips.indices where clips[idx].collectionID == nil {
                guard let source = clips[idx].sourceURL else { continue }
                let host = Self.normalizeDomain(source)
                if domains.contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
                    clips[idx].collectionID = saved.id
                    clipsChanged = true
                }
            }
            if clipsChanged {
                noteClipsMutated()
            }
            if clipsChanged && !save() {
                // Two-file commit failed halfway: roll both back so
                // collections and clips never diverge silently.
                clips = previousClips
                noteClipsMutated(structural: true)
                collections = previousCollections
                _ = saveCollections()
                return nil
            }
        }
        // A collection default-narrator change revalidates every
        // inheriting clip's saved audio.
        chapterAudioRevision &+= 1
        return saved
    }

    @discardableResult
    func deleteCollection(_ collection: LibraryCollection) -> Bool {
        let previousCollections = collections
        let previousClips = clips
        collections.removeAll { $0.id == collection.id }
        guard saveCollections() else {
            collections = previousCollections
            return false
        }
        var clipsChanged = false
        for idx in clips.indices where clips[idx].collectionID == collection.id {
            clips[idx].collectionID = nil
            clipsChanged = true
        }
        if clipsChanged {
            noteClipsMutated()
        }
        if clipsChanged && !save() {
            clips = previousClips
            noteClipsMutated(structural: true)
            collections = previousCollections
            _ = saveCollections()
            return false
        }
        chapterAudioRevision &+= 1
        return true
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
            collections = Self.dedupedCollections(decoded)
            collectionsLoadFailed = false
        case .recovered(let decoded, let notice):
            collections = Self.dedupedCollections(decoded)
            collectionsLoadFailed = false
            recoveryNotice = recoveryNotice ?? notice
        case .failed(let message):
            collectionsLoadFailed = true
            errorMessage = errorMessage ?? message
        }
    }

    private static func dedupedCollections(_ decoded: [LibraryCollection]) -> [LibraryCollection] {
        var seen: Set<UUID> = []
        return decoded.filter { seen.insert($0.id).inserted }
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
    /// Store-owned basenames that persisted clip/voice/cover metadata
    /// must never resolve to: a crafted `filename: "clips.json"` would
    /// otherwise let delete paths remove the library metadata itself.
    nonisolated static let reservedFilenames: Set<String> = [
        "clips.json", "collections.json", "generation-queue.json",
        "voices.json", "voice_tunings.json", "pronunciations.json",
        "reader-bookmarks.json", "reader-highlights.json",
        "reader-resume-state.json", "last-reader-text.txt",
        "speak-draft.json", "manifest.json",
        "deletion-tombstones.json", ".deletion-tombstones.json",
    ]

    nonisolated static func isReservedFilename(_ filename: String) -> Bool {
        let lower = filename.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return reservedFilenames.contains(lower)
            || lower.hasSuffix(".bak")
            || lower.hasSuffix(".state.json")
            || lower.hasSuffix(".schema.json")
            || lower.contains(".corrupt-")
            || lower.hasSuffix(".audio-fingerprint.json")
            || lower.hasSuffix(".fingerprint.json")
            || lower.hasPrefix(".")
    }

    nonisolated static func containedFileURL(filename: String, under root: URL) -> URL? {
        let trimmed = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0"),
              !isReservedFilename(trimmed)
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
        noteClipsMutated(structural: true)
        fileSizes[id] = Self.fileSize(at: destination)
        recomputeDownloadedBytes()
        if !save() {
            clips.removeAll { $0.id == id }
            noteClipsMutated(structural: true)
            fileSizes.removeValue(forKey: id)
            recomputeDownloadedBytes()
            try? FileManager.default.removeItem(at: destination)
            throw NSError(domain: "PocketVoice", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: errorMessage ?? "Could not save clip metadata."])
        }
        stampClipAudioFingerprint(clip: clip, audioURL: destination, text: text, voice: nil)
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
        noteClipsMutated(structural: true)
        fileSizes[id] = size
        recomputeDownloadedBytes()
        if !save() {
            clips.removeAll { $0.id == id }
            noteClipsMutated(structural: true)
            fileSizes.removeValue(forKey: id)
            recomputeDownloadedBytes()
            try? FileManager.default.removeItem(at: destination)
            throw NSError(domain: "PocketVoice", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: errorMessage ?? "Could not save clip metadata."])
        }
        stampClipAudioFingerprint(clip: clip, audioURL: destination, text: text, voice: nil)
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
        author: String? = nil,
        intentToken: Int? = nil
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
            let previousExisting = clips[index]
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
            if changed {
                noteClipsMutated()
            }
            if changed && !save() {
                if let idx = clips.firstIndex(where: { $0.id == previousExisting.id }) {
                    clips[idx] = previousExisting
                    noteClipsMutated()
                }
            }
            return (clips[index], false)
        }

        // HxI: an import that started before this text was deleted
        // must not resurrect it. (An existing match above is a clip
        // the user kept or explicitly re-added, so it still dedupes.)
        if isImportTombstoned(
            keys: Self.textIdentityKeys(text: trimmed, sourceURL: cleanSource),
            intentToken: intentToken
        ) {
            errorMessage = Self.deletedImportError().localizedDescription
            return nil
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
        noteClipsMutated(structural: true)
        guard save() else {
            clips.removeAll { $0.id == id }
            noteClipsMutated(structural: true)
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
        let previous = clips[idx]
        var changed = false
        var savedCoverFilename: String?
        if clips[idx].author == nil, let author, !author.isEmpty {
            clips[idx].author = author
            changed = true
        }
        if clips[idx].coverFilename == nil, let coverData, !coverData.isEmpty {
            if let filename = try? CoverArt.saveCover(data: coverData, clipID: clipID, under: libraryRoot) {
                clips[idx].coverFilename = filename
                savedCoverFilename = filename
                changed = true
            }
        }
        if changed {
            noteClipsMutated()
        }
        if changed && !save() {
            clips[idx] = previous
            noteClipsMutated()
            if let savedCoverFilename {
                CoverArt.deleteCover(filename: savedCoverFilename, under: libraryRoot)
            }
        }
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
            guard let stored = cachedChapterText(clipID: clip.id, chapterIndex: existing.index),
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
        author: String? = nil,
        intentToken: Int? = nil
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

        // The synchronous path shares the async path's HxI rules —
        // it must not bypass them: a pre-delete import is refused,
        // and a book already importing via addBookAsync cannot be
        // inserted a second time before the leader commits.
        let identityKeys = Self.bookIdentityKeys(
            title: resolvedTitle, sourceURL: resolvedSource,
            sourceKind: sourceKind, chapters: chapters)
        if isImportTombstoned(keys: identityKeys, intentToken: intentToken) {
            throw Self.deletedImportError()
        }
        let importKey = identityKeys[0]
        guard !inFlightBookImportKeys.contains(importKey) else {
            throw NSError(
                domain: "PocketVoice", code: 23,
                userInfo: [NSLocalizedDescriptionKey: "That book is already importing."]
            )
        }
        inFlightBookImportKeys.insert(importKey)
        bookImportOutcomes.removeValue(forKey: importKey)
        defer { inFlightBookImportKeys.remove(importKey) }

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
            noteClipsMutated(structural: true)
            guard save() else {
                clips.removeAll { $0.id == id }
                noteClipsMutated(structural: true)
                try? fm.removeItem(at: finalDir)
                throw NSError(
                    domain: "PocketVoice",
                    code: 21,
                    userInfo: [NSLocalizedDescriptionKey: errorMessage ?? "Couldn't save book metadata."]
                )
            }
            bookImportOutcomes[importKey] = id
            return (clip, true)
        } catch {
            bookImportOutcomes[importKey] = .some(nil)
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
            if let text = cachedChapterText(clipID: clip.id, chapterIndex: chapter.index),
               text.localizedCaseInsensitiveContains(trimmed) {
                return true
            }
        }
        return false
    }

    /// Chapter text for search/dedupe, cached by (clip, chapter, mtime,
    /// size) so per-keystroke search does not re-read every chapter
    /// file on the main actor. Cache is char-capped and self-clearing.
    private func cachedChapterText(clipID: UUID, chapterIndex: Int) -> String? {
        let url = AppDirectories.chapterTextURL(clipID: clipID, index: chapterIndex, under: libraryRoot)
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let modified = values?.contentModificationDate ?? .distantPast
        let size = values?.fileSize ?? -1
        let key = "\(clipID.uuidString)|\(chapterIndex)"
        if let cached = chapterSearchCache[key], cached.modified == modified, cached.size == size {
            return cached.text
        }
        guard let text = try? chapterText(clipID: clipID, chapterIndex: chapterIndex) else { return nil }
        if chapterSearchCacheChars + text.count > 20_000_000 {
            chapterSearchCache.removeAll()
            chapterSearchCacheChars = 0
        }
        if let old = chapterSearchCache[key] {
            chapterSearchCacheChars -= old.text.count
        }
        chapterSearchCache[key] = (modified: modified, size: size, text: text)
        chapterSearchCacheChars += text.count
        return text
    }

    /// Exact clip lookup by UUID (eliminates fragile title/text matching).
    /// Indexed by position (rebuilt when clip identity/order
    /// changes); the indexed slot is verified and any mismatch
    /// falls back to the first-match linear scan, preserving the
    /// exact result even if a structural mutation missed its
    /// revision bump.
    func clip(withID id: UUID?) -> LibraryClip? {
        guard let id else { return nil }
        if clipIndexRevision != clipsStructureRevision {
            var index: [UUID: Int] = [:]
            index.reserveCapacity(clips.count)
            for (position, clip) in clips.enumerated() where index[clip.id] == nil {
                index[clip.id] = position
            }
            clipIndexByID = index
            clipIndexRevision = clipsStructureRevision
        }
        if let position = clipIndexByID[id],
           clips.indices.contains(position),
           clips[position].id == id {
            return clips[position]
        }
        return clips.first(where: { $0.id == id })
    }


    // MARK: - Saved-audio fingerprints

    /// Narrator identity used for fingerprint validation when no
    /// live voice profile is supplied: explicit clip voice, then
    /// collection default narrator, then stored clip voice — the
    /// same precedence `LibraryVoiceResolver` applies, expressed in
    /// IDs/names because the store does not own the voice list.
    func recordedNarratorIdentity(for clip: LibraryClip) -> (key: String, name: String?) {
        func identity(voiceID: UUID?, presetID: String?, name: String?) -> (key: String, name: String?)? {
            if let voiceID {
                return (voiceID.uuidString, name)
            }
            if let presetID, !presetID.isEmpty {
                let presetName = PresetVoices.all.first { $0.presetID == presetID }?.name
                return (presetID, name ?? presetName)
            }
            if let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if let preset = PresetVoices.all.first(where: {
                    $0.name.caseInsensitiveCompare(name) == .orderedSame
                }), let presetID = preset.presetID {
                    return (presetID, preset.name)
                }
                return ("name:\(name.lowercased())", name)
            }
            return nil
        }
        if clip.hasCustomVoice,
           let custom = identity(voiceID: clip.voiceID, presetID: clip.voicePresetID, name: clip.voiceName) {
            return custom
        }
        if let collectionID = clip.collectionID,
           let collection = collections.first(where: { $0.id == collectionID }),
           collection.preferredVoiceID != nil || collection.preferredVoicePresetID != nil,
           let inherited = identity(
               voiceID: collection.preferredVoiceID,
               presetID: collection.preferredVoicePresetID,
               name: collection.preferredVoiceName) {
            return inherited
        }
        return identity(voiceID: clip.voiceID, presetID: clip.voicePresetID, name: clip.voiceName)
            ?? ("unknown", nil)
    }

    private static func voiceIdentityMatches(
        recordKey: String, recordName: String?,
        expectedKey: String, expectedName: String?
    ) -> Bool {
        if recordKey == expectedKey { return true }
        // Legacy/name-only identities match a live profile by name.
        func nameComponent(key: String, name: String?) -> String? {
            if key.hasPrefix("name:") { return String(key.dropFirst(5)) }
            if key == "unknown" { return name?.lowercased() }
            return nil
        }
        if let recordNameOnly = nameComponent(key: recordKey, name: recordName),
           let expectedName, recordNameOnly == expectedName.lowercased() {
            return true
        }
        if let expectedNameOnly = nameComponent(key: expectedKey, name: expectedName),
           let recordName, expectedNameOnly == recordName.lowercased() {
            return true
        }
        return false
    }

    private static func fileSignature(at url: URL) -> String? {
        guard let values = try? url.resourceValues(
            forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize else { return nil }
        let modified = values.contentModificationDate?.timeIntervalSince1970 ?? 0
        return "\(size):\(modified)"
    }

    /// Loads a fingerprint sidecar. `corrupt` covers undecodable and
    /// future-schema sidecars: both are preserved untouched and the
    /// audio counts as not downloaded, never legacy-adopted over.
    private func loadAudioFingerprint(
        at url: URL
    ) -> (record: SavedAudioFingerprint?, corrupt: Bool) {
        guard let signature = Self.fileSignature(at: url) else {
            audioFingerprintCache.removeValue(forKey: url.path)
            return (nil, false)
        }
        if let cached = audioFingerprintCache[url.path], cached.signature == signature {
            return (cached.record, cached.corrupt)
        }
        var record: SavedAudioFingerprint?
        var corrupt = false
        if let data = try? Data(contentsOf: url) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let decoded = try? decoder.decode(SavedAudioFingerprint.self, from: data),
               decoded.schemaVersion <= SavedAudioFingerprint.currentSchemaVersion {
                record = decoded
            } else {
                corrupt = true
            }
        } else {
            corrupt = true
        }
        if audioFingerprintCache.count > 2_000 {
            audioFingerprintCache.removeAll()
        }
        audioFingerprintCache[url.path] = (signature, record, corrupt)
        return (record, corrupt)
    }

    @discardableResult
    private func writeAudioFingerprint(_ record: SavedAudioFingerprint, to url: URL) -> Bool {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(record).write(to: url, options: .atomic)
        } catch {
            // A missing sidecar self-heals by legacy adoption against
            // the recorded narrator (metadata already committed), so
            // a stamp failure must not fail the audio save itself.
            NSLog("LibraryStore: could not write audio fingerprint %@: %@",
                  url.lastPathComponent, error.localizedDescription)
            return false
        }
        if let signature = Self.fileSignature(at: url) {
            audioFingerprintCache[url.path] = (signature, record, false)
        }
        return true
    }

    /// SHA-256 over size + first/last 64 KB: catches same-size
    /// replacement without hashing a whole book chapter on every
    /// downloaded check (F10).
    static func audioContentHash(at url: URL) -> String? {
        // fileSize(at:) is non-optional; `guard let` here did
        // not compile.
        let size = fileSize(at: url)
        guard size > 0,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        hasher.update(data: Data("\(size):".utf8))
        // read(upToCount:) may return short reads; loop so the
        // stamp-time and validate-time hashes cover the same
        // bytes for the same file.
        func hashSpan(offset: UInt64, count: Int) -> Bool {
            do {
                try handle.seek(toOffset: offset)
                var remaining = count
                while remaining > 0 {
                    guard let chunk = try handle.read(
                        upToCount: min(65_536, remaining)),
                          !chunk.isEmpty else { return false }
                    hasher.update(data: chunk)
                    remaining -= chunk.count
                }
                return true
            } catch {
                return false
            }
        }
        let headCount = Int(min(size, 65_536))
        guard hashSpan(offset: 0, count: headCount) else { return nil }
        if size > 65_536 {
            guard hashSpan(offset: UInt64(size - 65_536),
                           count: 65_536) else { return nil }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func fingerprintRecord(
        clipID: UUID,
        chapterIndex: Int?,
        audioURL: URL,
        text: String,
        voice: VoiceProfile?,
        recordedIdentity: (key: String, name: String?),
        secondVoice: VoiceProfile?,
        dialogue: Bool,
        languageRaw: String?,
        legacyAdopted: Bool
    ) -> SavedAudioFingerprint {
        SavedAudioFingerprint(
            clipID: clipID,
            chapterIndex: chapterIndex,
            audioFilename: audioURL.lastPathComponent,
            textHash: GenerationStorage.textHash(text),
            voiceKey: voice.map { VoiceStore.favouriteKey(for: $0) } ?? recordedIdentity.key,
            voiceName: voice?.name ?? recordedIdentity.name,
            voiceFingerprint: voice.map { TTSEngine.voiceFingerprintKey(for: $0) },
            secondVoiceKey: secondVoice.map { VoiceStore.favouriteKey(for: $0) },
            dialogue: dialogue,
            languageRaw: languageRaw,
            audioByteCount: Self.fileSize(at: audioURL),
            // F8 scoped: only this render's voices + pronunciation
            // entries that occur in this text, not every tuning /
            // dictionary entry on the device.
            generationSettingsTag: TTSEngine.generationSettingsTag(
                voiceKeys: [voice.map { VoiceStore.favouriteKey(for: $0) }
                    ?? recordedIdentity.key,
                    secondVoice.map { VoiceStore.favouriteKey(for: $0) }]
                    .compactMap { $0 },
                text: text),
            audioContentHash: Self.audioContentHash(at: audioURL),
            legacyAdopted: legacyAdopted
        )
    }

    private func fingerprintMatches(
        _ record: SavedAudioFingerprint,
        clipID: UUID,
        chapterIndex: Int?,
        audioURL: URL,
        expectedTextHash: String,
        expectedVoiceKey: String,
        expectedVoiceName: String?,
        expectedVoiceFingerprint: String?,
        expectedSecondVoice: VoiceProfile?,
        expectedDialogue: Bool?,
        expectedLanguageRaw: String?,
        expectedText: String? = nil,
        defaultLanguageRaw: String? = nil,
        // Existence queries (downloaded counts / delete checks)
        // may accept any dialogue state, but they only ever
        // return Bool to callers; URL-returning playback paths
        // always pass false here (F11).
        existenceOnly: Bool = false
    ) -> Bool {
        guard record.clipID == clipID,
              record.chapterIndex == chapterIndex,
              record.audioFilename == audioURL.lastPathComponent,
              record.textHash == expectedTextHash,
              Self.voiceIdentityMatches(
                  recordKey: record.voiceKey, recordName: record.voiceName,
                  expectedKey: expectedVoiceKey, expectedName: expectedVoiceName)
        else { return false }
        // Clone sample / designed recipe replaced under the same
        // voice identity: the saved render is the old voice.
        if let recordFingerprint = record.voiceFingerprint,
           let expectedVoiceFingerprint,
           recordFingerprint != expectedVoiceFingerprint {
            return false
        }
        // F11: unasserted dialogue means single-voice, never
        // "any". A dialogue / second-voice record the caller did
        // not assert must not validate for playback; only
        // Bool-only existence queries may accept any dialogue
        // state, and they cannot hand back a playable URL.
        if !existenceOnly {
            let assertedDialogue = expectedDialogue ?? false
            guard record.dialogue == assertedDialogue else { return false }
            if assertedDialogue {
                if let expectedSecondVoice {
                    guard let recordSecond = record.secondVoiceKey,
                          Self.voiceIdentityMatches(
                              recordKey: recordSecond, recordName: nil,
                              expectedKey: VoiceStore.favouriteKey(for: expectedSecondVoice),
                              expectedName: expectedSecondVoice.name)
                    else { return false }
                } else if record.secondVoiceKey != nil {
                    // Dialogue asserted but second voice not: an
                    // unasserted second voice must not validate.
                    return false
                }
            } else if record.secondVoiceKey != nil {
                return false
            }
        }
        if let recordLanguage = record.languageRaw {
            guard let expectedLanguageRaw, recordLanguage == expectedLanguageRaw else {
                return false
            }
        }
        // Nil-language records (stamped before language was
        // always recorded) cannot prove a non-default language:
        // they validate only for the stored/default expectation,
        // never for an explicitly different asserted language.
        // New stamps always record a language (stamp* below).
        if record.languageRaw == nil, let expectedLanguageRaw,
           let defaultLanguageRaw, expectedLanguageRaw != defaultLanguageRaw {
            return false
        }
        if let byteCount = record.audioByteCount,
           byteCount != Self.fileSize(at: audioURL) {
            return false
        }
        // F8: generation settings changed since the render
        // (pronunciation/expressiveness/precision/compat/prosody/
        // model) -> stale, regenerate instead of serving it.
        // Scoped tags recompute from this record's voices + the
        // expected text, so an unrelated voice's tuning or a
        // pronunciation for a word absent from this text does
        // not invalidate this download. Pre-scoping global tags
        // still compare globally until the audio is restamped.
        if let tag = record.generationSettingsTag {
            if tag.hasPrefix(TTSEngine.scopedSettingsTagPrefix) {
                guard let expectedText,
                      tag == TTSEngine.generationSettingsTag(
                          voiceKeys: [record.voiceKey, record.secondVoiceKey]
                              .compactMap { $0 },
                          text: expectedText)
                else { return false }
            } else if tag != TTSEngine.generationSettingsTag() {
                return false
            }
        }
        // F10: same-size replacement/corruption.
        if let hash = record.audioContentHash,
           hash != Self.audioContentHash(at: audioURL) {
            return false
        }
        return true
    }

    private func chapterTextHash(clipID: UUID, chapterIndex: Int) -> String? {
        let url = AppDirectories.chapterTextURL(
            clipID: clipID, index: chapterIndex, under: libraryRoot)
        guard let signature = Self.fileSignature(at: url) else { return nil }
        let key = "\(clipID.uuidString)|\(chapterIndex)"
        if let cached = chapterTextHashCache[key], cached.signature == signature {
            return cached.hash
        }
        guard let text = try? chapterText(clipID: clipID, chapterIndex: chapterIndex) else {
            return nil
        }
        let hash = GenerationStorage.textHash(text)
        if chapterTextHashCache.count > 2_000 {
            chapterTextHashCache.removeAll()
        }
        chapterTextHashCache[key] = (signature, hash)
        return hash
    }

    /// Validated saved audio for a non-book clip, or nil when the
    /// file is missing/empty, a deletion is pending, or its
    /// fingerprint does not match the current text/narrator.
    /// Legacy audio (no sidecar) is adopted once against the
    /// recorded narrator/text; it never validates for a different
    /// explicitly-expected voice.
    /// Language a caller implicitly expects when it does not
    /// assert one: clip preference, else the current speech
    /// language. Makes the fingerprint language check strict
    /// (F11) without breaking downloaded-existence queries.
    private func defaultExpectedLanguageRaw(for clip: LibraryClip) -> String {
        clip.preferredLanguageRaw
            ?? UserDefaults.standard.string(forKey: SpeechLanguage.defaultsKey)
            ?? SpeechLanguage.english.rawValue
    }

    /// Legacy adoption proof (F9): pre-fingerprint audio is only
    /// adopted when the text was not edited after the audio file
    /// was written. A newer text edit means the audio may be a
    /// render of the old text; treat as not downloaded.
    private func legacyAdoptionAllowed(audioURL: URL, textEditedAt: Date?) -> Bool {
        guard let textEditedAt else { return true }
        let audioModified = (try? audioURL.resourceValues(
            forKeys: [.contentModificationDateKey]))?.contentModificationDate
        guard let audioModified else { return false }
        return textEditedAt <= audioModified
    }

    /// Playback/share certification: unasserted dialogue means
    /// single-voice (F11). Existence/count callers must use
    /// `hasDownloadedClipAudioForExistence`, which returns Bool
    /// only and can never certify dialogue audio for playback.
    func validatedClipAudioURL(
        for clip: LibraryClip,
        expectedVoice: VoiceProfile? = nil,
        expectedText: String? = nil,
        expectedSecondVoice: VoiceProfile? = nil,
        expectedDialogue: Bool? = nil,
        expectedLanguageRaw: String? = nil
    ) -> URL? {
        validatedClipAudioURLImpl(
            for: clip, expectedVoice: expectedVoice,
            expectedText: expectedText,
            expectedSecondVoice: expectedSecondVoice,
            expectedDialogue: expectedDialogue,
            expectedLanguageRaw: expectedLanguageRaw,
            existenceOnly: false)
    }

    /// Downloaded-count / delete-check existence only: accepts
    /// any dialogue state so legit dialogue downloads still
    /// count, but returns Bool only (F11).
    func hasDownloadedClipAudioForExistence(_ clip: LibraryClip) -> Bool {
        validatedClipAudioURLImpl(for: clip, existenceOnly: true) != nil
    }

    private func validatedClipAudioURLImpl(
        for clip: LibraryClip,
        expectedVoice: VoiceProfile? = nil,
        expectedText: String? = nil,
        expectedSecondVoice: VoiceProfile? = nil,
        expectedDialogue: Bool? = nil,
        expectedLanguageRaw: String? = nil,
        existenceOnly: Bool
    ) -> URL? {
        _ = chapterAudioRevision
        guard let stored = self.clip(withID: clip.id), !stored.isBook, stored.isDownloaded,
              let audioURL = Self.containedFileURL(filename: stored.filename, under: libraryRoot),
              Self.fileSize(at: audioURL) > 0
        else { return nil }
        reloadDeletionTombstonesIfChanged()
        guard !isDeletionPendingAfterReload(clipID: stored.id, kind: .clip),
              !isDeletionPendingAfterReload(clipID: stored.id, kind: .download)
        else { return nil }
        let text = expectedText ?? stored.text
        // External text that failed to hydrate cannot prove the
        // audio matches the real text; do not serve it as current.
        guard !(stored.hasExternalText && text.isEmpty) else { return nil }
        let recorded = recordedNarratorIdentity(for: stored)
        let expectedKey = expectedVoice.map { VoiceStore.favouriteKey(for: $0) } ?? recorded.key
        let expectedName = expectedVoice?.name ?? recorded.name
        let sidecarURL = AppDirectories.clipAudioFingerprintURL(
            clipID: stored.id, under: libraryRoot)
        // Memoised result for the render/existence path (stored
        // text). Callers pinning an explicit expected text bypass
        // the memo: distinguishing pinned texts without hashing
        // them is exactly the cost being avoided, and those gates
        // are infrequent. See `validationCache`.
        let cacheKey: ValidationCacheKey? = expectedText == nil
            ? ValidationCacheKey(
                clipID: stored.id, chapterIndex: -1,
                existenceOnly: existenceOnly,
                recordedKey: recorded.key, recordedName: recorded.name,
                expectedKey: expectedKey, expectedName: expectedName,
                secondVoiceKey: expectedSecondVoice.map { VoiceStore.favouriteKey(for: $0) },
                secondVoiceName: expectedSecondVoice?.name,
                dialogue: expectedDialogue.map { $0 ? 1 : 0 } ?? -1,
                expectedLanguageRaw: expectedLanguageRaw
                    ?? defaultExpectedLanguageRaw(for: stored),
                defaultLanguageRaw: defaultExpectedLanguageRaw(for: stored),
                filename: stored.filename, isDownloaded: stored.isDownloaded,
                textSignature: "\(stored.hasExternalText)|\(stored.externalTextFingerprint ?? "")|\(stored.textEditedAt?.timeIntervalSince1970 ?? -1)|\(unreadableExternalTextIDs.contains(stored.id))",
                audioSignature: Self.fileSignature(at: audioURL) ?? "missing",
                sidecarSignature: Self.fileSignature(at: sidecarURL) ?? "missing",
                epoch: GenerationSettingsEpoch.value,
                chapterAudioRevision: chapterAudioRevision)
            : nil
        if let cacheKey, let hit = validationCache[cacheKey] {
            return hit
        }
        let compute: () -> URL? = {
        let loaded = self.loadAudioFingerprint(at: sidecarURL)
        if loaded.corrupt { return nil }
        if let record = loaded.record {
            return self.fingerprintMatches(
                record, clipID: stored.id, chapterIndex: nil, audioURL: audioURL,
                expectedTextHash: GenerationStorage.textHash(text),
                expectedVoiceKey: expectedKey, expectedVoiceName: expectedName,
                expectedVoiceFingerprint: expectedVoice.map { TTSEngine.voiceFingerprintKey(for: $0) },
                expectedSecondVoice: expectedSecondVoice,
                expectedDialogue: expectedDialogue,
                expectedLanguageRaw: expectedLanguageRaw ?? self.defaultExpectedLanguageRaw(for: stored),
                expectedText: text,
                defaultLanguageRaw: self.defaultExpectedLanguageRaw(for: stored),
                existenceOnly: existenceOnly
            ) ? audioURL : nil
        }
        // Legacy adoption: trust-on-first-use, but only for the
        // recorded narrator. A different expected voice must
        // regenerate rather than inherit unproven audio.
        guard Self.voiceIdentityMatches(
            recordKey: recorded.key, recordName: recorded.name,
            expectedKey: expectedKey, expectedName: expectedName)
        else { return nil }
        guard self.legacyAdoptionAllowed(audioURL: audioURL, textEditedAt: stored.textEditedAt)
        else { return nil }
        // An existence query must not stamp an adoption record
        // asserting single-voice/default-language it never
        // verified; adoption stamps only on the strict path.
        if existenceOnly { return audioURL }
        let adopted = self.fingerprintRecord(
            clipID: stored.id, chapterIndex: nil, audioURL: audioURL, text: text,
            voice: expectedVoice, recordedIdentity: recorded,
            secondVoice: expectedSecondVoice, dialogue: expectedDialogue ?? false,
            languageRaw: expectedLanguageRaw ?? self.defaultExpectedLanguageRaw(for: stored),
            legacyAdopted: true)
        self.writeAudioFingerprint(adopted, to: sidecarURL)
        return audioURL
        }
        let result = compute()
        if let cacheKey,
           // A strict legacy adoption that just stamped (or failed
           // to stamp) its sidecar must not be memoised under the
           // pre-stamp "missing" signature: the next call has to
           // observe the sidecar, or retry the stamp.
           !(result != nil && !existenceOnly
             && cacheKey.sidecarSignature == "missing") {
            if validationCache.count > 4_000 {
                validationCache.removeAll()
            }
            validationCache.updateValue(result, forKey: cacheKey)
        }
        return result
    }

    /// Strict certification (promote / enqueue / job-complete
    /// gates): unasserted dialogue means single-voice. Counts
    /// use `hasDownloadedClipAudioForExistence` instead.
    func isClipAudioDownloaded(
        _ clip: LibraryClip,
        expectedVoice: VoiceProfile? = nil,
        expectedText: String? = nil,
        expectedSecondVoice: VoiceProfile? = nil,
        expectedDialogue: Bool? = nil,
        expectedLanguageRaw: String? = nil
    ) -> Bool {
        validatedClipAudioURL(
            for: clip, expectedVoice: expectedVoice, expectedText: expectedText,
            expectedSecondVoice: expectedSecondVoice,
            expectedDialogue: expectedDialogue,
            expectedLanguageRaw: expectedLanguageRaw) != nil
    }

    /// Raw on-disk presence, ignoring fingerprint validity. Only
    /// for delete/cleanup affordances: stale wrong-voice audio must
    /// remain deletable even though it does not count downloaded.
    func hasSavedAudioFiles(for clip: LibraryClip) -> Bool {
        if deletionTombstone(clipID: clip.id, kind: .download) != nil
            || deletionTombstone(clipID: clip.id, kind: .clip) != nil {
            return true
        }
        guard let stored = self.clip(withID: clip.id) else { return false }
        if stored.isBook {
            let dir = AppDirectories.bookAudioDirectory(for: stored.id, under: libraryRoot)
            let files = (try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
            return files.contains {
                ["wav", "m4a"].contains($0.pathExtension.lowercased())
                    && Self.fileSize(at: $0) > 0
            }
        }
        guard let audioURL = Self.containedFileURL(filename: stored.filename, under: libraryRoot)
        else { return false }
        return FileManager.default.fileExists(atPath: audioURL.path)
    }

    // MARK: - Deletion tombstones

    private static func tombstoneStamp(at url: URL) -> String? {
        fileSignature(at: url)
    }

    private func loadDeletionTombstones() {
        let result: ResilientJSONStore.LoadResult<[LibraryDeletionTombstone]> =
            ResilientJSONStore.load(from: deletionTombstonesURL, label: "pending deletions")
        switch result {
        case .missing:
            deletionTombstones = []
            deletionTombstonesLoadFailed = false
        case .loaded(let decoded):
            adoptLoadedTombstones(decoded)
        case .recovered(let decoded, let notice):
            adoptLoadedTombstones(decoded)
            if !deletionTombstonesLoadFailed {
                recoveryNotice = recoveryNotice ?? notice
            }
        case .failed:
            // Fail closed for new deletions (a delete we cannot
            // record cannot be made resurrection-proof); reads and
            // playback continue, the file is preserved.
            deletionTombstones = []
            deletionTombstonesLoadFailed = true
        }
        deletionTombstoneStamp = Self.tombstoneStamp(at: deletionTombstonesURL)
    }

    private func adoptLoadedTombstones(_ decoded: [LibraryDeletionTombstone]) {
        if decoded.contains(where: {
            $0.schemaVersion > LibraryDeletionTombstone.currentSchemaVersion
        }) {
            deletionTombstones = []
            deletionTombstonesLoadFailed = true
            return
        }
        var seen: Set<String> = []
        deletionTombstones = decoded.filter {
            seen.insert("\($0.kind.rawValue):\($0.clipID.uuidString)").inserted
        }
        deletionTombstonesLoadFailed = false
    }

    private func reloadDeletionTombstonesIfChanged() {
        guard Self.tombstoneStamp(at: deletionTombstonesURL) != deletionTombstoneStamp
        else { return }
        loadDeletionTombstones()
    }

    @discardableResult
    private func persistDeletionTombstones() -> Bool {
        guard !deletionTombstonesLoadFailed else { return false }
        do {
            try ResilientJSONStore.save(deletionTombstones, to: deletionTombstonesURL)
        } catch {
            NSLog("LibraryStore: could not persist deletion tombstones: %@",
                  error.localizedDescription)
            return false
        }
        deletionTombstoneStamp = Self.tombstoneStamp(at: deletionTombstonesURL)
        return true
    }

    func deletionTombstone(
        clipID: UUID, kind: LibraryDeletionTombstone.Kind
    ) -> LibraryDeletionTombstone? {
        reloadDeletionTombstonesIfChanged()
        return deletionTombstones.first { $0.clipID == clipID && $0.kind == kind }
    }

    /// Whether a tombstone represents a committed deletion still
    /// owed prune/file removal, as opposed to an aborted intent
    /// (crash before the metadata commit) or a clip restored under
    /// the same ID after deletion completed elsewhere.
    func isDeletionPending(clipID: UUID, kind: LibraryDeletionTombstone.Kind) -> Bool {
        reloadDeletionTombstonesIfChanged()
        return isDeletionPendingAfterReload(clipID: clipID, kind: kind)
    }

    /// `isDeletionPending` for callers that already reloaded the
    /// tombstone file once for a batch of checks (validation runs
    /// two kinds per call; each reload check stats the file).
    /// Main-actor isolation means no write can interleave between
    /// the reload and these checks, so results are identical.
    private func isDeletionPendingAfterReload(
        clipID: UUID, kind: LibraryDeletionTombstone.Kind
    ) -> Bool {
        guard let tombstone = deletionTombstones.first(where: {
            $0.clipID == clipID && $0.kind == kind
        }) else {
            return false
        }
        switch kind {
        case .clip:
            // Metadata commit removes the clip; its absence is the
            // commit proof even if the phase flip never landed.
            return clip(withID: clipID) == nil
        case .download:
            guard let stored = clip(withID: clipID) else { return true }
            if tombstone.phase == .committed { return true }
            // Intent whose metadata flip (isDownloaded = false)
            // landed before a crash is committed in effect.
            return !stored.isDownloaded
        }
    }

    /// Committed deletions owed prune + file removal. Aborted
    /// intents and restored-clip tombstones are cleared here so
    /// they cannot block saves or delete a restored clip later.
    func pendingDeletions() -> [LibraryDeletionTombstone] {
        reloadDeletionTombstonesIfChanged()
        guard !deletionTombstonesLoadFailed else { return [] }
        let pending = deletionTombstones.filter {
            isDeletionPendingAfterReload(clipID: $0.clipID, kind: $0.kind)
        }
        if pending.count != deletionTombstones.count {
            deletionTombstones = pending
            // Best effort: if clearing aborted intents cannot
            // persist, they are reclassified (and ignored) next
            // time rather than acted on.
            persistDeletionTombstones()
            chapterAudioRevision &+= 1
        }
        return pending.sorted { $0.createdAt < $1.createdAt }
    }

    private func upsertDeletionTombstone(_ tombstone: LibraryDeletionTombstone) {
        deletionTombstones.removeAll {
            $0.clipID == tombstone.clipID && $0.kind == tombstone.kind
        }
        deletionTombstones.append(tombstone)
    }

    private func removeDeletionTombstone(
        clipID: UUID, kind: LibraryDeletionTombstone.Kind
    ) {
        deletionTombstones.removeAll { $0.clipID == clipID && $0.kind == kind }
    }

    /// Returns the saved offline audio URL for a book chapter only
    /// when a non-empty file exists AND its fingerprint matches the
    /// chapter's current text and narrator (the recorded narrator,
    /// or `expectedVoice` when the caller is about to play/queue
    /// for a specific voice). Wrong-voice/stale-text audio, corrupt
    /// or future-schema sidecars, empty files, and audio under a
    /// pending deletion tombstone all count as not downloaded.
    /// Legacy audio with no sidecar is adopted once against the
    /// recorded narrator/text (see `SavedAudioFingerprint`).
    /// Playback certification: unasserted dialogue means
    /// single-voice (F11). Counts use the Bool-only existence
    /// query below.
    func savedChapterAudioURL(
        clipID: UUID,
        chapterIndex: Int,
        expectedVoice: VoiceProfile? = nil,
        expectedText: String? = nil,
        expectedSecondVoice: VoiceProfile? = nil,
        expectedDialogue: Bool? = nil,
        expectedLanguageRaw: String? = nil
    ) -> URL? {
        savedChapterAudioURLImpl(
            clipID: clipID, chapterIndex: chapterIndex,
            expectedVoice: expectedVoice, expectedText: expectedText,
            expectedSecondVoice: expectedSecondVoice,
            expectedDialogue: expectedDialogue,
            expectedLanguageRaw: expectedLanguageRaw,
            existenceOnly: false)
    }

    /// Downloaded-count / chapter-list existence only: any
    /// dialogue state counts, Bool only, never a playable URL.
    func hasDownloadedChapterAudioForExistence(
        clipID: UUID, chapterIndex: Int,
        expectedVoice: VoiceProfile? = nil
    ) -> Bool {
        savedChapterAudioURLImpl(
            clipID: clipID, chapterIndex: chapterIndex,
            expectedVoice: expectedVoice, existenceOnly: true) != nil
    }

    private func savedChapterAudioURLImpl(
        clipID: UUID,
        chapterIndex: Int,
        expectedVoice: VoiceProfile? = nil,
        expectedText: String? = nil,
        expectedSecondVoice: VoiceProfile? = nil,
        expectedDialogue: Bool? = nil,
        expectedLanguageRaw: String? = nil,
        existenceOnly: Bool
    ) -> URL? {
        _ = chapterAudioRevision
        guard let stored = clip(withID: clipID),
              stored.chapters?.contains(where: { $0.index == chapterIndex }) == true
        else { return nil }
        reloadDeletionTombstonesIfChanged()
        guard !isDeletionPendingAfterReload(clipID: clipID, kind: .clip),
              !isDeletionPendingAfterReload(clipID: clipID, kind: .download)
        else { return nil }
        let candidateURLs = ["wav", "m4a"].map {
            AppDirectories.chapterAudioURL(
                clipID: clipID, index: chapterIndex, ext: $0, under: libraryRoot)
        }
        let candidates = candidateURLs.filter { Self.fileSize(at: $0) > 0 }
        guard !candidates.isEmpty else { return nil }
        let recorded = recordedNarratorIdentity(for: stored)
        let expectedKey = expectedVoice.map { VoiceStore.favouriteKey(for: $0) } ?? recorded.key
        let expectedName = expectedVoice?.name ?? recorded.name
        let sidecarURL = AppDirectories.chapterAudioFingerprintURL(
            clipID: clipID, index: chapterIndex, under: libraryRoot)
        // Memoised result for the stored-text path; explicit
        // expected-text callers bypass it (see clip validation).
        let cacheKey: ValidationCacheKey? = expectedText == nil
            ? ValidationCacheKey(
                clipID: clipID, chapterIndex: chapterIndex,
                existenceOnly: existenceOnly,
                recordedKey: recorded.key, recordedName: recorded.name,
                expectedKey: expectedKey, expectedName: expectedName,
                secondVoiceKey: expectedSecondVoice.map { VoiceStore.favouriteKey(for: $0) },
                secondVoiceName: expectedSecondVoice?.name,
                dialogue: expectedDialogue.map { $0 ? 1 : 0 } ?? -1,
                expectedLanguageRaw: expectedLanguageRaw
                    ?? defaultExpectedLanguageRaw(for: stored),
                defaultLanguageRaw: defaultExpectedLanguageRaw(for: stored),
                filename: stored.filename, isDownloaded: stored.isDownloaded,
                textSignature: Self.fileSignature(at: AppDirectories.chapterTextURL(
                    clipID: clipID, index: chapterIndex, under: libraryRoot)) ?? "missing",
                audioSignature: candidateURLs
                    .map { Self.fileSignature(at: $0) ?? "missing" }
                    .joined(separator: "|"),
                sidecarSignature: Self.fileSignature(at: sidecarURL) ?? "missing",
                epoch: GenerationSettingsEpoch.value,
                chapterAudioRevision: chapterAudioRevision)
            : nil
        if let cacheKey, let hit = validationCache[cacheKey] {
            return hit
        }
        let compute: () -> URL? = {
        let expectedTextHash: String?
        if let expectedText {
            expectedTextHash = GenerationStorage.textHash(expectedText)
        } else {
            expectedTextHash = self.chapterTextHash(clipID: clipID, chapterIndex: chapterIndex)
        }
        // Without readable chapter text the audio cannot be proven
        // current; never serve it as downloaded.
        guard let expectedTextHash else { return nil }
        let loaded = self.loadAudioFingerprint(at: sidecarURL)
        if loaded.corrupt { return nil }
        if let record = loaded.record {
            // Scoped settings tags (F8) recompute from the text;
            // load it only for scoped records.
            let scopedText = expectedText ?? (
                record.generationSettingsTag?.hasPrefix(
                    TTSEngine.scopedSettingsTagPrefix) == true
                    ? try? self.chapterText(clipID: clipID, chapterIndex: chapterIndex)
                    : nil)
            return candidates.first {
                self.fingerprintMatches(
                    record, clipID: clipID, chapterIndex: chapterIndex, audioURL: $0,
                    expectedTextHash: expectedTextHash,
                    expectedVoiceKey: expectedKey, expectedVoiceName: expectedName,
                    expectedVoiceFingerprint: expectedVoice.map {
                        TTSEngine.voiceFingerprintKey(for: $0)
                    },
                    expectedSecondVoice: expectedSecondVoice,
                    expectedDialogue: expectedDialogue,
                    expectedLanguageRaw: expectedLanguageRaw ?? self.defaultExpectedLanguageRaw(for: stored),
                    expectedText: scopedText,
                    defaultLanguageRaw: self.defaultExpectedLanguageRaw(for: stored),
                    existenceOnly: existenceOnly)
            }
        }
        // Legacy adoption, recorded narrator only.
        guard Self.voiceIdentityMatches(
            recordKey: recorded.key, recordName: recorded.name,
            expectedKey: expectedKey, expectedName: expectedName)
        else { return nil }
        guard let audioURL = candidates.first else { return nil }
        let chapterTextURL = AppDirectories.chapterTextURL(
            clipID: clipID, index: chapterIndex, under: self.libraryRoot)
        let textModified = (try? chapterTextURL.resourceValues(
            forKeys: [.contentModificationDateKey]))?.contentModificationDate
        guard self.legacyAdoptionAllowed(audioURL: audioURL, textEditedAt: textModified)
        else { return nil }
        if existenceOnly { return audioURL }
        let text = expectedText
            ?? (try? self.chapterText(clipID: clipID, chapterIndex: chapterIndex))
        if let text {
            let adopted = self.fingerprintRecord(
                clipID: clipID, chapterIndex: chapterIndex, audioURL: audioURL,
                text: text, voice: expectedVoice, recordedIdentity: recorded,
                secondVoice: expectedSecondVoice,
                dialogue: expectedDialogue ?? false,
                languageRaw: expectedLanguageRaw ?? self.defaultExpectedLanguageRaw(for: stored),
                legacyAdopted: true)
            self.writeAudioFingerprint(adopted, to: sidecarURL)
        }
        return audioURL
        }
        let result = compute()
        if let cacheKey,
           !(result != nil && !existenceOnly
             && cacheKey.sidecarSignature == "missing") {
            if validationCache.count > 4_000 {
                validationCache.removeAll()
            }
            validationCache.updateValue(result, forKey: cacheKey)
        }
        return result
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
        skipFrontMatter: Bool? = nil,
        expectedVoice: VoiceProfile? = nil
    ) -> [BookChapter] {
        // Existence semantics: a legit dialogue chapter is not
        // "missing" (requeueing would overwrite it single-voice);
        // playback still validates dialogue strictly (F11).
        queueableChapters(for: clip, skipFrontMatter: skipFrontMatter).filter {
            !hasDownloadedChapterAudioForExistence(
                clipID: clip.id, chapterIndex: $0.index,
                expectedVoice: expectedVoice)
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
                userInfo: [NSLocalizedDescriptionKey: "Chapter \(chapterIndex >= Int.max ? chapterIndex : chapterIndex + 1) could not be decoded as UTF-8."]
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
        // Never recreate a deleted book's directory from a stale save.
        guard let idx = clips.firstIndex(where: { $0.id == clipID }),
              clips[idx].chapters?.contains(where: { $0.index == chapterIndex }) == true else {
            throw NSError(
                domain: "PocketVoice", code: 24,
                userInfo: [NSLocalizedDescriptionKey: "That book chapter no longer exists."]
            )
        }
        let dir = AppDirectories.bookChaptersDirectory(for: clipID, under: libraryRoot)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = AppDirectories.chapterTextURL(clipID: clipID, index: chapterIndex, under: libraryRoot)
        let previousText = try? chapterText(clipID: clipID, chapterIndex: chapterIndex)
        try Data(text.utf8).write(to: url, options: .atomic)
        chapterSearchCache.removeValue(forKey: "\(clipID.uuidString)|\(chapterIndex)")
        if let previousText, previousText != text {
            // Text changed (edit / re-OCR): saved audio, timings and
            // the generation checkpoint for the old text must not be
            // served or resumed as if they were the new text. Same
            // invalidation updateText applies to non-book clips.
            removeChapterAudio(clipID: clipID, chapterIndex: chapterIndex)
            GenerationCheckpointStore().remove(
                identity: GenerationStorage.checkpointIdentity(
                    clipID: clipID, chapterIndex: chapterIndex, text: previousText))
        }
        if var chapters = clips[idx].chapters,
           let position = chapters.firstIndex(where: { $0.index == chapterIndex }) {
            chapters[position].characterCount = text.count
            if clearNeedsOCR {
                chapters[position].needsOCR = false
            }
            clips[idx].chapters = chapters
            noteClipsMutated()
            // Only drop source.pdf once the needsOCR=false
            // metadata actually committed; removing it after a
            // failed save left persisted needsOCR chapters with
            // no source to OCR from.
            if save(), !chapters.contains(where: { $0.needsOCR }) {
                try? FileManager.default.removeItem(at: bookSourcePDFURL(for: clipID))
            }
        }
    }

    /// Durable resume mirror for progress/voice changes. The
    /// clips.json write below is throttled/debounced, so a
    /// force-close inside that window used to lose the last
    /// sentence(s) and per-book voice; the resume envelope is one
    /// small synchronous atomic write. Real library only — test
    /// roots must not touch the user's resume state.
    private func recordResumePosition(
        clipID: UUID, chapterIndex: Int?, sentence: Int,
        audioPositionSeconds: Double? = nil
    ) {
        guard libraryRoot == AppDirectories.library else { return }
        ReaderResumeStore().recordPosition(
            clipID: clipID,
            chapterIndex: chapterIndex,
            sentenceIndex: sentence,
            audioPositionSeconds: audioPositionSeconds
        )
    }

    private func recordResumeBookVoice(
        clipID: UUID, voiceKey: String? = nil,
        speed: Double? = nil, languageRaw: String? = nil
    ) {
        guard libraryRoot == AppDirectories.library else { return }
        ReaderResumeStore().recordBookVoice(
            clipID: clipID, voiceKey: voiceKey,
            speed: speed, languageRaw: languageRaw
        )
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
              let position = chapters.firstIndex(where: { $0.index == chapterIndex }) else { return }

        let chapterChanged = clips[idx].currentChapterIndex != chapterIndex
        clips[idx].currentChapterIndex = chapterIndex
        chapters[position].lastSentence = min(1_000_000, max(0, sentence))
        if let completed {
            chapters[position].isCompleted = completed
            if completed && chapterIndex == chapters.map(\.index).max() {
                clips[idx].isCompleted = true
            } else if !completed {
                clips[idx].isCompleted = false
            }
        }
        clips[idx].chapters = chapters
        noteClipsMutated()
        recordResumePosition(
            clipID: clipID, chapterIndex: chapterIndex,
            sentence: chapters[position].lastSentence
        )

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


    /// Shared save gate for chapter audio: the chapter must still
    /// exist, no deletion tombstone may be pending (a save racing a
    /// delete must not resurrect audio the tombstone finish is
    /// about to remove), and audio generated for a text snapshot
    /// must still match the stored chapter text.
    private func guardChapterSaveAllowed(
        clipID: UUID, chapterIndex: Int, expectedText: String?
    ) throws -> LibraryClip {
        guard let stored = clip(withID: clipID),
              stored.chapters?.contains(where: { $0.index == chapterIndex }) == true,
              !isDeletionPending(clipID: clipID, kind: .clip),
              !isDeletionPending(clipID: clipID, kind: .download)
        else {
            throw NSError(
                domain: "PocketVoice", code: 24,
                userInfo: [NSLocalizedDescriptionKey: "That book chapter no longer exists."])
        }
        if let expectedText,
           (try? chapterText(clipID: clipID, chapterIndex: chapterIndex)) != expectedText {
            throw NSError(
                domain: "PocketVoice", code: 25,
                userInfo: [NSLocalizedDescriptionKey: "That chapter's text changed while audio was generating, so the audio was not saved."])
        }
        return stored
    }

    private func stampChapterAudioFingerprint(
        clipID: UUID,
        chapterIndex: Int,
        audioURL: URL,
        voice: VoiceProfile?,
        expectedText: String?,
        secondVoice: VoiceProfile?,
        dialogue: Bool,
        languageRaw: String?
    ) {
        guard let stored = clip(withID: clipID),
              let text = expectedText
                ?? (try? chapterText(clipID: clipID, chapterIndex: chapterIndex))
        else { return }
        let record = fingerprintRecord(
            clipID: clipID, chapterIndex: chapterIndex, audioURL: audioURL,
            text: text, voice: voice,
            recordedIdentity: recordedNarratorIdentity(for: stored),
            secondVoice: secondVoice, dialogue: dialogue,
            languageRaw: languageRaw ?? defaultExpectedLanguageRaw(for: stored),
            legacyAdopted: false)
        writeAudioFingerprint(
            record,
            to: AppDirectories.chapterAudioFingerprintURL(
                clipID: clipID, index: chapterIndex, under: libraryRoot))
    }

    private func stampClipAudioFingerprint(
        clip: LibraryClip,
        audioURL: URL,
        text: String,
        voice: VoiceProfile?,
        secondVoice: VoiceProfile? = nil,
        dialogue: Bool = false,
        languageRaw: String? = nil
    ) {
        let record = fingerprintRecord(
            clipID: clip.id, chapterIndex: nil, audioURL: audioURL,
            text: text, voice: voice,
            recordedIdentity: recordedNarratorIdentity(for: clip),
            secondVoice: secondVoice, dialogue: dialogue,
            languageRaw: languageRaw ?? defaultExpectedLanguageRaw(for: clip),
            legacyAdopted: false)
        writeAudioFingerprint(
            record,
            to: AppDirectories.clipAudioFingerprintURL(
                clipID: clip.id, under: libraryRoot))
    }

    /// Saves offline audio for one book chapter under `books/<clipID>/audio/<index>.wav`.
    @discardableResult
    func saveChapterAudio(
        wavFileURL: URL,
        clipID: UUID,
        chapterIndex: Int,
        voice: VoiceProfile? = nil,
        expectedText: String? = nil,
        secondVoice: VoiceProfile? = nil,
        dialogue: Bool = false,
        languageRaw: String? = nil
    ) throws -> URL {
        _ = try guardChapterSaveAllowed(
            clipID: clipID, chapterIndex: chapterIndex, expectedText: expectedText)
        guard Self.fileSize(at: wavFileURL) > 0 else {
            throw NSError(
                domain: "PocketVoice", code: 23,
                userInfo: [NSLocalizedDescriptionKey: "Chapter audio file was empty."])
        }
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
        // A stale M4A sibling from an earlier save must not shadow
        // or outlive the WAV just committed.
        try? FileManager.default.removeItem(
            at: AppDirectories.chapterAudioURL(
                clipID: clipID, index: chapterIndex, ext: "m4a", under: libraryRoot))
        stampChapterAudioFingerprint(
            clipID: clipID, chapterIndex: chapterIndex, audioURL: dest,
            voice: voice, expectedText: expectedText,
            secondVoice: secondVoice, dialogue: dialogue, languageRaw: languageRaw)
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
        paragraphTimings: [ParagraphTiming]? = nil,
        voice: VoiceProfile? = nil,
        expectedText: String? = nil,
        secondVoice: VoiceProfile? = nil,
        dialogue: Bool = false,
        languageRaw: String? = nil
    ) async throws -> URL {
        _ = try guardChapterSaveAllowed(
            clipID: clipID, chapterIndex: chapterIndex, expectedText: expectedText)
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
            // Deleted/edited during export: do not resurrect its
            // audio folder or stamp audio for superseded text.
            do {
                _ = try guardChapterSaveAllowed(
                    clipID: clipID, chapterIndex: chapterIndex,
                    expectedText: expectedText)
            } catch {
                try? FileManager.default.removeItem(at: staging)
                throw error
            }
            if FileManager.default.fileExists(atPath: m4aDest.path) {
                _ = try FileManager.default.replaceItemAt(m4aDest, withItemAt: staging)
            } else {
                try FileManager.default.moveItem(at: staging, to: m4aDest)
            }
            try? FileManager.default.removeItem(at: wavDest)
            stampChapterAudioFingerprint(
                clipID: clipID, chapterIndex: chapterIndex, audioURL: m4aDest,
                voice: voice, expectedText: expectedText,
                secondVoice: secondVoice, dialogue: dialogue,
                languageRaw: languageRaw)
            if let paragraphTimings {
                saveChapterTimings(paragraphTimings, clipID: clipID, chapterIndex: chapterIndex)
            }
            refreshBookAudioBytes(for: clipID)
            recomputeDownloadedBytes()
            return m4aDest
        } catch {
            try? FileManager.default.removeItem(at: staging)
            // Cancellation is terminal too: falling back to WAV
            // after the caller cancelled resurrects audio the
            // user just cancelled/deleted.
            if error is CancellationError || Task.isCancelled {
                throw CancellationError()
            }
            // Deletion/text-change guards are terminal, not an AAC
            // failure: falling back to WAV would resurrect audio
            // the guard just refused.
            if (error as NSError).domain == "PocketVoice",
               [24, 25].contains((error as NSError).code) {
                throw error
            }
            let fallback = try saveChapterAudio(
                wavFileURL: wavFileURL, clipID: clipID, chapterIndex: chapterIndex,
                voice: voice, expectedText: expectedText,
                secondVoice: secondVoice, dialogue: dialogue,
                languageRaw: languageRaw)
            if let paragraphTimings {
                saveChapterTimings(paragraphTimings, clipID: clipID, chapterIndex: chapterIndex)
            }
            return fallback
        }
    }

    func saveChapterTimings(_ timings: [ParagraphTiming], clipID: UUID, chapterIndex: Int) {
        guard clip(withID: clipID) != nil else { return }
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
        let sidecar = AppDirectories.chapterAudioFingerprintURL(
            clipID: clipID, index: chapterIndex, under: libraryRoot)
        try? FileManager.default.removeItem(at: sidecar)
        audioFingerprintCache.removeValue(forKey: sidecar.path)
        chapterAudioRevision &+= 1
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
    func downloadedChapterAudio(
        for clip: LibraryClip,
        expectedVoice: VoiceProfile? = nil
    ) -> [(chapter: BookChapter, url: URL)] {
        _ = chapterAudioRevision
        guard let stored = self.clip(withID: clip.id),
              let chapters = stored.chapters, !chapters.isEmpty else { return [] }
        // Export-only existence semantics (dialogue chapters
        // export too); never use this list for playback, which
        // must assert dialogue via savedChapterAudioURL (F11).
        return chapters.compactMap { chapter in
            guard let audioURL = savedChapterAudioURLImpl(
                clipID: stored.id, chapterIndex: chapter.index,
                expectedVoice: expectedVoice, existenceOnly: true) else {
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
        guard clip(withID: clipID) != nil,
              !isDeletionPending(clipID: clipID, kind: .clip),
              !isDeletionPending(clipID: clipID, kind: .download)
        else { return (0, 0) }
        // Only fingerprint-validated (or legacy-adopted) chapters
        // compress: converting wrong-voice/stale WAV and restamping
        // it would launder it into a trusted download.
        let wavChapters = wavChapterAudioURLs(for: clipID).filter {
            savedChapterAudioURLImpl(
                clipID: clipID, chapterIndex: $0.chapterIndex,
                existenceOnly: true) == $0.url
        }
        guard !wavChapters.isEmpty else { return (0, 0) }
        var converted = 0
        var savedBytes: Int64 = 0
        for item in wavChapters {
            if Task.isCancelled { break }
            let priorRecord = loadAudioFingerprint(
                at: AppDirectories.chapterAudioFingerprintURL(
                    clipID: clipID, index: item.chapterIndex, under: libraryRoot)).record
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
                // Restamp for the converted file, preserving the
                // validated record's text/voice identity.
                if var record = priorRecord {
                    record.audioFilename = dest.lastPathComponent
                    record.audioByteCount = Self.fileSize(at: dest)
                    record.audioContentHash = Self.audioContentHash(at: dest)
                    writeAudioFingerprint(
                        record,
                        to: AppDirectories.chapterAudioFingerprintURL(
                            clipID: clipID, index: item.chapterIndex,
                            under: libraryRoot))
                } else {
                    stampChapterAudioFingerprint(
                        clipID: clipID, chapterIndex: item.chapterIndex,
                        audioURL: dest, voice: nil, expectedText: nil,
                        secondVoice: nil, dialogue: false, languageRaw: nil)
                }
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
        paragraphTimings: [ParagraphTiming]? = nil,
        expectedText: String? = nil,
        secondVoice: VoiceProfile? = nil,
        dialogue: Bool = false,
        languageRaw: String? = nil
    ) async throws -> LibraryClip? {
        // Serialize attaches per clip: concurrent attaches must not
        // last-writer-win with the loser's metadata surviving.
        while inFlightAttachClipIDs.contains(clipID) {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard let current = clips.first(where: { $0.id == clipID }),
              !isDeletionPending(clipID: clipID, kind: .clip),
              !isDeletionPending(clipID: clipID, kind: .download) else {
            return nil
        }
        // Audio generated for pre-edit text must not attach to edited
        // text. Callers pass the generation snapshot; without one we
        // at least pin the text seen at entry.
        let pinnedText = expectedText ?? current.text
        guard current.text == pinnedText else { return nil }
        inFlightAttachClipIDs.insert(clipID)
        defer { inFlightAttachClipIDs.remove(clipID) }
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

        if Task.isCancelled {
            try? FileManager.default.removeItem(at: staging)
            throw CancellationError()
        }
        guard let idx = clips.firstIndex(where: { $0.id == clipID }),
              clips[idx].text == pinnedText,
              !isDeletionPending(clipID: clipID, kind: .clip),
              !isDeletionPending(clipID: clipID, kind: .download) else {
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
        // New audio invalidates old timings even when the new
        // render supplied none (restoreDownloadAsync already
        // assigns unconditionally).
        clips[idx].paragraphTimings = paragraphTimings
        noteClipsMutated()
        fileSizes[clipID] = size
        recomputeDownloadedBytes()
        guard save() else {
            Self.rollbackCommittedFile(destination: destination, backup: backup)
            clips[idx] = previousClip
            noteClipsMutated()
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
        stampClipAudioFingerprint(
            clip: clips[idx], audioURL: destination, text: pinnedText,
            voice: voice, secondVoice: secondVoice, dialogue: dialogue,
            languageRaw: languageRaw)
        chapterAudioRevision &+= 1
        LiveReaderDiskStore().removeAll(clipID: clipID)
        return clips[idx]
    }

    // MARK: - Phased deletion (commit-first, prune, files last)

    /// Phase 1 of clip deletion: record the tombstone, then commit
    /// the metadata removal. No files are deleted here. The caller
    /// (AppState) must prune playback/queue/resume/annotations and
    /// only then call `finishDeletion`, so generation is cancelled
    /// before its files/checkpoints disappear and cannot recreate
    /// them. Returns nil when nothing was committed (unknown clip,
    /// tombstone could not be recorded, or metadata save rolled
    /// back) — in that case playback/queue must remain untouched.
    @discardableResult
    func beginDeleteClip(_ clip: LibraryClip) -> LibraryDeletionTombstone? {
        guard let index = clips.firstIndex(where: { $0.id == clip.id }) else {
            return nil
        }
        reloadDeletionTombstonesIfChanged()
        guard !deletionTombstonesLoadFailed else {
            errorMessage = "That item could not be deleted safely because pending deletions could not be read, so nothing was changed."
            return nil
        }
        let stored = clips[index]
        var tombstone = deletionTombstones.first {
            $0.clipID == stored.id && $0.kind == .clip
        } ?? LibraryDeletionTombstone(
            clipID: stored.id, kind: .clip, phase: .intent,
            isBook: stored.isBook, audioFilename: stored.filename,
            coverFilename: stored.coverFilename,
            documentIDs: [
                ReaderBookmarkStore.documentID(for: stored),
                ReaderBookmarkStore.legacyDocumentID(for: stored),
            ])
        tombstone.phase = .intent
        tombstone.updatedAt = Date()
        upsertDeletionTombstone(tombstone)
        guard persistDeletionTombstones() else {
            removeDeletionTombstone(clipID: stored.id, kind: .clip)
            errorMessage = "That item could not be deleted safely, so nothing was changed."
            return nil
        }
        let removed = clips.remove(at: index)
        noteClipsMutated(structural: true)
        guard save() else {
            clips.insert(removed, at: min(index, clips.count))
            noteClipsMutated(structural: true)
            removeDeletionTombstone(clipID: stored.id, kind: .clip)
            // If clearing the intent cannot persist, recovery sees
            // intent + clip present and treats it as aborted.
            persistDeletionTombstones()
            return nil
        }
        recordImportTombstones(for: removed)
        tombstone.phase = .committed
        tombstone.updatedAt = Date()
        upsertDeletionTombstone(tombstone)
        // Best effort: intent + clip absent already classifies as
        // committed on recovery, so a failed phase flip cannot
        // resurrect the clip.
        persistDeletionTombstones()
        fileSizes.removeValue(forKey: removed.id)
        bookAudioBytes.removeValue(forKey: removed.id)
        unreadableExternalTextIDs.remove(removed.id)
        lastChapterProgressSaveAt.removeValue(forKey: removed.id)
        chapterSearchCache = chapterSearchCache.filter {
            !$0.key.hasPrefix("\(removed.id.uuidString)|")
        }
        chapterAudioRevision &+= 1
        recomputeDownloadedBytes()
        return tombstone
    }

    /// Phase 1 of download deletion: record the tombstone, then
    /// commit `isDownloaded = false` (books included, as the commit
    /// marker). No audio files are deleted here; the caller prunes
    /// playback/queue first, then calls `finishDeletion`. While
    /// the tombstone is pending the audio does not count as
    /// downloaded and saves for the clip are refused, so a failed
    /// or crashed cleanup cannot resurrect the download.
    @discardableResult
    func beginDeleteDownload(_ clip: LibraryClip) -> LibraryDeletionTombstone? {
        guard let stored = clips.first(where: { $0.id == clip.id }) else { return nil }
        reloadDeletionTombstonesIfChanged()
        guard !deletionTombstonesLoadFailed else {
            errorMessage = "That download could not be deleted safely because pending deletions could not be read, so nothing was changed."
            return nil
        }
        if let existing = deletionTombstones.first(where: {
            $0.clipID == stored.id && $0.kind == .download
        }), isDeletionPending(clipID: stored.id, kind: .download) {
            return existing
        }
        var tombstone = LibraryDeletionTombstone(
            clipID: stored.id, kind: .download, phase: .intent,
            isBook: stored.isBook, audioFilename: stored.filename,
            coverFilename: nil, documentIDs: [])
        upsertDeletionTombstone(tombstone)
        guard persistDeletionTombstones() else {
            removeDeletionTombstone(clipID: stored.id, kind: .download)
            errorMessage = "That download could not be deleted safely, so nothing was changed."
            return nil
        }
        let committed = update(stored.id) { clip in
            clip.isDownloaded = false
            if !clip.isBook {
                clip.lastPosition = 0
                clip.paragraphTimings = nil
            }
        }
        guard committed else {
            removeDeletionTombstone(clipID: stored.id, kind: .download)
            persistDeletionTombstones()
            return nil
        }
        tombstone.phase = .committed
        tombstone.updatedAt = Date()
        upsertDeletionTombstone(tombstone)
        persistDeletionTombstones()
        chapterAudioRevision &+= 1
        recomputeDownloadedBytes()
        return tombstone
    }

    /// Final phase: delete files/checkpoints/caches and verify
    /// each is gone, clearing the tombstone only when everything
    /// is removed. Callers must prune queue/playback/resume/
    /// annotations BEFORE this (files last); on failure the
    /// tombstone remains and `pendingDeletions()` retries it on
    /// next launch/foreground/delete/enqueue. Returns true when
    /// no cleanup remains owed for this tombstone.
    @discardableResult
    func finishDeletion(_ tombstone: LibraryDeletionTombstone) -> Bool {
        reloadDeletionTombstonesIfChanged()
        guard deletionTombstones.contains(where: {
            $0.clipID == tombstone.clipID && $0.kind == tombstone.kind
        }) else {
            return true
        }
        // A clip present under this ID after a clip deletion is a
        // restored/re-imported clip, not the deleted one: never
        // delete its files from a stale tombstone.
        if tombstone.kind == .clip, clip(withID: tombstone.clipID) != nil {
            removeDeletionTombstone(clipID: tombstone.clipID, kind: .clip)
            persistDeletionTombstones()
            return true
        }
        let fm = FileManager.default
        var leftovers: [String] = []
        func removeAndVerify(_ url: URL?) {
            guard let url else { return }
            try? fm.removeItem(at: url)
            if fm.fileExists(atPath: url.path) {
                leftovers.append(url.path)
            }
        }
        let isRealLibrary = libraryRoot == AppDirectories.library
        switch tombstone.kind {
        case .clip:
            if let filename = tombstone.audioFilename {
                removeAndVerify(
                    Self.containedFileURL(filename: filename, under: libraryRoot))
            }
            removeAndVerify(AppDirectories.clipAudioFingerprintURL(
                clipID: tombstone.clipID, under: libraryRoot))
            removeAndVerify(AppDirectories.clipTextURL(
                for: tombstone.clipID, under: libraryRoot))
            removeAndVerify(Self.pendingSidecarURL(
                clipID: tombstone.clipID, libraryRoot: libraryRoot))
            removeAndVerify(AppDirectories.bookDirectory(
                for: tombstone.clipID, under: libraryRoot))
            if let cover = tombstone.coverFilename {
                if !CoverArt.deleteCover(filename: cover, under: libraryRoot) {
                    leftovers.append("cover:\(cover)")
                }
            }
            // Cache stores are global (keyed by clip UUID), so clean
            // them regardless of library root; only reader-resume is
            // real-library state. Guarding all three silently left
            // caches behind for non-real roots and reported success.
            if !GenerationCheckpointStore().removeAll(clipID: tombstone.clipID) {
                leftovers.append("generation-checkpoints")
            }
            if !LiveReaderDiskStore().removeAll(clipID: tombstone.clipID) {
                leftovers.append("live-reader-cache")
            }
            if isRealLibrary, !ReaderResumeStore().clearBook(tombstone.clipID) {
                leftovers.append("reader-resume")
            }
        case .download:
            if tombstone.isBook {
                removeAndVerify(AppDirectories.bookAudioDirectory(
                    for: tombstone.clipID, under: libraryRoot))
            } else {
                if let filename = tombstone.audioFilename {
                    removeAndVerify(
                        Self.containedFileURL(filename: filename, under: libraryRoot))
                }
                removeAndVerify(AppDirectories.clipAudioFingerprintURL(
                    clipID: tombstone.clipID, under: libraryRoot))
            }
            if !GenerationCheckpointStore().removeAll(clipID: tombstone.clipID) {
                leftovers.append("generation-checkpoints")
            }
            // Live-reader sentences must go too: otherwise a
            // finishing reader session could promote them back
            // into the download the user just deleted.
            if !LiveReaderDiskStore().removeAll(clipID: tombstone.clipID) {
                leftovers.append("live-reader-cache")
            }
        }
        fileSizes.removeValue(forKey: tombstone.clipID)
        bookAudioBytes.removeValue(forKey: tombstone.clipID)
        chapterAudioRevision &+= 1
        recomputeDownloadedBytes()
        guard leftovers.isEmpty else {
            NSLog("LibraryStore.finishDeletion: %d item(s) could not be removed for clip %@ (%@)",
                  leftovers.count, tombstone.clipID.uuidString,
                  tombstone.kind.rawValue)
            errorMessage = tombstone.kind == .clip
                ? "That item was deleted, but some of its files could not be removed yet. Cleanup will retry automatically."
                : "That download was deleted, but some of its files could not be removed yet. Cleanup will retry automatically."
            return false
        }
        removeDeletionTombstone(clipID: tombstone.clipID, kind: tombstone.kind)
        guard persistDeletionTombstones() else {
            // Files are gone but the tombstone could not be
            // cleared; retry is idempotent and will clear it.
            errorMessage = "Deletion cleanup will retry automatically."
            return false
        }
        return true
    }

    /// Retries file removal for every pending tombstone. The
    /// caller must already have pruned queue/playback/resume/
    /// annotations for these clips (AppState does); store-only
    /// callers with no queue to prune may call this directly.
    @discardableResult
    func finishPendingDeletionsAfterPrune() -> Bool {
        var allFinished = true
        for tombstone in pendingDeletions() {
            if !finishDeletion(tombstone) {
                allFinished = false
            }
        }
        return allFinished
    }

    /// Deletes the clip and its audio file entirely. Acts only on
    /// stored state: deleting a clip the store does not hold (e.g.
    /// while metadata is preserved after a corrupt load) must not
    /// delete files from a stale passed-in value. Store-only
    /// convenience (begin + finish); AppState uses the phased API
    /// so queue/playback pruning happens before file deletion.
    /// Returns true once the metadata delete committed, even when
    /// file cleanup is tombstoned for retry.
    @discardableResult
    func delete(_ clip: LibraryClip) -> Bool {
        guard let tombstone = beginDeleteClip(clip) else { return false }
        finishDeletion(tombstone)
        return true
    }

    /// Deletes only the downloaded audio, keeping the clip (and its
    /// text) in the library so it can be regenerated later.
    /// Store-only convenience (begin + finish); AppState uses the
    /// phased API. Returns true once the download deletion
    /// committed (audio no longer counts/serves as downloaded),
    /// even when file cleanup is tombstoned for retry; false when
    /// nothing was committed.
    @discardableResult
    func deleteDownload(_ clip: LibraryClip) -> Bool {
        guard let tombstone = beginDeleteDownload(clip) else { return false }
        finishDeletion(tombstone)
        return true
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
        author: String? = nil,
        intentToken: Int? = nil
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

        // In-flight registry: two simultaneous imports of the same book
        // must not both pass dedupe before either inserts. The check
        // and insert below are synchronous on the main actor.
        let identityKeys = Self.bookIdentityKeys(
            title: resolvedTitle, sourceURL: resolvedSource,
            sourceKind: sourceKind, chapters: nonEmpty)
        let importKey = identityKeys[0]
        if inFlightBookImportKeys.contains(importKey) {
            while inFlightBookImportKeys.contains(importKey) {
                try Task.checkCancellation()
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            if let outcome = bookImportOutcomes[importKey],
               let importedID = outcome {
                // Leader imported it. Return that clip, or fail if
                // it was deleted meanwhile: re-importing here would
                // resurrect a clip the user just deleted (HxI).
                guard let existing = clips.first(where: { $0.id == importedID }) else {
                    throw NSError(
                        domain: "PocketVoice", code: 22,
                        userInfo: [NSLocalizedDescriptionKey: "That book was deleted while it was importing, so it was not added again."]
                    )
                }
                return (existing, false)
            }
            // Leader failed/cancelled: retry as the new leader.
            return try await addBookAsync(
                title: title, sourceURL: sourceURL, sourceKind: sourceKind,
                chapters: chapters, voice: voice, sourcePDFURL: sourcePDFURL,
                author: author, intentToken: intentToken
            )
        }
        inFlightBookImportKeys.insert(importKey)
        bookImportOutcomes.removeValue(forKey: importKey)
        defer { inFlightBookImportKeys.remove(importKey) }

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
            bookImportOutcomes[importKey] = existing.id
            return (existing, false)
        }

        // HxI tombstone: extraction started before the user deleted
        // this book, so committing now would resurrect it. Outcome
        // is failure (not the deleted clip) so a waiter re-evaluates
        // with its own intent token.
        if isImportTombstoned(keys: identityKeys, intentToken: intentToken) {
            bookImportOutcomes[importKey] = .some(nil)
            throw Self.deletedImportError()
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
            // Cancelled while staging off-main: do not commit.
            try Task.checkCancellation()
            // Delete may have landed while chapters staged off-main.
            if isImportTombstoned(keys: identityKeys, intentToken: intentToken) {
                throw Self.deletedImportError()
            }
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
            noteClipsMutated(structural: true)
            guard save() else {
                clips.removeAll { $0.id == clipID }
                noteClipsMutated(structural: true)
                try? fm.removeItem(at: finalDir)
                throw NSError(
                    domain: "PocketVoice",
                    code: 21,
                    userInfo: [NSLocalizedDescriptionKey: errorMessage ?? "Could not save book metadata."]
                )
            }
            bookImportOutcomes[importKey] = clipID
            return (clip, true)
        } catch {
            bookImportOutcomes[importKey] = .some(nil)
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
        paragraphTimings: [ParagraphTiming]? = nil,
        expectedText: String? = nil,
        secondVoice: VoiceProfile? = nil,
        dialogue: Bool = false,
        languageRaw: String? = nil
    ) async throws -> Bool {
        while inFlightAttachClipIDs.contains(clip.id) {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard let current = clips.first(where: { $0.id == clip.id }),
              !isDeletionPending(clipID: clip.id, kind: .clip),
              !isDeletionPending(clipID: clip.id, kind: .download) else {
            return false
        }
        let pinnedText = expectedText ?? current.text
        guard current.text == pinnedText else { return false }
        inFlightAttachClipIDs.insert(clip.id)
        defer { inFlightAttachClipIDs.remove(clip.id) }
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

        if Task.isCancelled {
            try? FileManager.default.removeItem(at: staging)
            throw CancellationError()
        }
        guard let stillPresent = clips.first(where: { $0.id == current.id }),
              stillPresent.text == pinnedText,
              !isDeletionPending(clipID: clip.id, kind: .clip),
              !isDeletionPending(clipID: clip.id, kind: .download) else {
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
                    $0.hasCustomVoice = true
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
                    noteClipsMutated()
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
            if let updated = self.clip(withID: stillPresent.id) {
                stampClipAudioFingerprint(
                    clip: updated, audioURL: destination, text: pinnedText,
                    voice: voice, secondVoice: secondVoice, dialogue: dialogue,
                    languageRaw: languageRaw)
            }
            chapterAudioRevision &+= 1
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
    func restoreDownload(
        _ clip: LibraryClip,
        wavFileURL: URL,
        voice: VoiceProfile? = nil,
        expectedText: String? = nil,
        languageRaw: String? = nil
    ) throws -> Bool {
        guard let current = clips.first(where: { $0.id == clip.id }),
              expectedText == nil || current.text == expectedText,
              !isDeletionPending(clipID: clip.id, kind: .clip),
              !isDeletionPending(clipID: clip.id, kind: .download) else {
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
                if let voice {
                    $0.voiceName = voice.name
                    $0.voiceID = voice.isCloned ? voice.id : nil
                    $0.voicePresetID = voice.presetID
                    $0.hasCustomVoice = true
                }
            }
            guard saved else {
                Self.rollbackCommittedFile(destination: destination, backup: backup)
                fileSizes[current.id] = previousSize
                if let idx = clips.firstIndex(where: { $0.id == current.id }) {
                    clips[idx].filename = previousFilename
                    clips[idx].isDownloaded = previousDownloaded
                    clips[idx].durationSeconds = previousDuration
                    noteClipsMutated()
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
            if let updated = self.clip(withID: current.id) {
                stampClipAudioFingerprint(
                    clip: updated, audioURL: destination,
                    text: expectedText ?? current.text,
                    voice: voice, languageRaw: languageRaw)
            }
            chapterAudioRevision &+= 1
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
        let clamped = min(4, max(0.5, rate))
        if update(clipID, { $0.preferredRate = clamped }) {
            recordResumeBookVoice(clipID: clipID, speed: Double(clamped))
        }
    }

    func setPreferredVoice(clipID: UUID, voice: VoiceProfile) {
        let updated = update(clipID) {
            $0.voiceName = voice.name
            $0.voiceID = voice.isCloned ? voice.id : nil
            $0.voicePresetID = voice.presetID
            $0.hasCustomVoice = true
        }
        if updated {
            // Per-book last voice in the resume envelope too, so it
            // survives even if clips.json is recovered from backup.
            recordResumeBookVoice(
                clipID: clipID,
                voiceKey: VoiceStore.favouriteKey(for: voice)
            )
        }
    }

    func setPreferredLanguage(clipID: UUID, language: SpeechLanguage?) {
        if update(clipID, { $0.preferredLanguageRaw = language?.rawValue }) {
            recordResumeBookVoice(clipID: clipID, languageRaw: language?.rawValue)
        }
    }

    /// Converts a stored WAV clip to compact M4A/AAC in place.
    /// Commits clips.json before deleting the source WAV to avoid data loss.
    func convertToM4A(_ clip: LibraryClip, beforeCommit: ((String) -> Void)? = nil) async throws {
        guard !convertingIDs.contains(clip.id) else { return }
        guard let current = clips.first(where: { $0.id == clip.id }),
              current.isDownloaded,
              current.filename.lowercased().hasSuffix(".wav"),
              // Only validated audio converts: restamping stale
              // wrong-voice WAV as M4A would launder it.
              validatedClipAudioURL(for: current) != nil,
              let source = Self.containedFileURL(filename: current.filename, under: libraryRoot) else { return }
        let priorRecord = loadAudioFingerprint(
            at: AppDirectories.clipAudioFingerprintURL(
                clipID: current.id, under: libraryRoot)).record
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
            noteClipsMutated()
            fileSizes[current.id] = outputSize
            guard save() else {
                clips[index].filename = originalFilename
                noteClipsMutated()
                fileSizes[current.id] = previousSize
                recomputeDownloadedBytes()
                try? FileManager.default.removeItem(at: destination)
                throw NSError(domain: "PocketVoice", code: 7,
                              userInfo: [NSLocalizedDescriptionKey: errorMessage ?? "Could not save M4A metadata."])
            }
            Self.removeContainedFile(filename: originalFilename, under: libraryRoot)
            if var record = priorRecord {
                record.audioFilename = newName
                record.audioByteCount = Self.fileSize(at: destination)
                record.audioContentHash = Self.audioContentHash(at: destination)
                writeAudioFingerprint(
                    record,
                    to: AppDirectories.clipAudioFingerprintURL(
                        clipID: current.id, under: libraryRoot))
            } else if let updated = self.clip(withID: current.id) {
                stampClipAudioFingerprint(
                    clip: updated, audioURL: destination,
                    text: updated.text, voice: nil)
            }
            chapterAudioRevision &+= 1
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
            noteClipsMutated()
            // Synchronous resume mirror; the clips.json save below
            // is debounced and a force-close would lose it.
            let sentence = libraryRoot == AppDirectories.library
                ? (ReaderResumeStore().state(forBook: clipID)?.sentenceIndex ?? 0) : 0
            recordResumePosition(
                clipID: clipID, chapterIndex: nil, sentence: sentence,
                audioPositionSeconds: position
            )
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
        // Any saved audio file is for the old text, downloaded flag
        // or not; its fingerprint would (correctly) never validate
        // again, so remove file + sidecar rather than orphan them.
        let staleAudioFilename: String? = existing.filename
        let ok = update(clipID) { clip in
            clip.text = trimmed
            clip.textEditedAt = Date()
            // Stale duration/position/timings describe the old
            // text even when isDownloaded was already false.
            clip.isDownloaded = false
            clip.durationSeconds = nil
            clip.lastPosition = 0
            clip.isCompleted = false
            clip.paragraphTimings = nil
        }
        if ok {
            unreadableExternalTextIDs.remove(clipID)
            GenerationCheckpointStore().removeAll(clipID: clipID)
            LiveReaderDiskStore().removeAll(clipID: clipID)
        }
        if ok, let staleAudioFilename {
            Self.removeContainedFile(filename: staleAudioFilename, under: libraryRoot)
            let sidecar = AppDirectories.clipAudioFingerprintURL(
                clipID: clipID, under: libraryRoot)
            try? FileManager.default.removeItem(at: sidecar)
            audioFingerprintCache.removeValue(forKey: sidecar.path)
            fileSizes.removeValue(forKey: clipID)
            chapterAudioRevision &+= 1
            recomputeDownloadedBytes()
        }
        return ok
    }

    @discardableResult
    private func update(_ id: UUID, _ mutate: (inout LibraryClip) -> Void) -> Bool {
        guard let index = clips.firstIndex(where: { $0.id == id }) else { return false }
        let previous = clips[index]
        mutate(&clips[index])
        noteClipsMutated()
        if save() {
            // Narrator/text/download-state changes invalidate
            // fingerprint-validated stats cached by views.
            let current = clips[index]
            if current.voiceID != previous.voiceID
                || current.voicePresetID != previous.voicePresetID
                || current.voiceName != previous.voiceName
                || current.hasCustomVoice != previous.hasCustomVoice
                || current.collectionID != previous.collectionID
                || current.preferredLanguageRaw != previous.preferredLanguageRaw
                || current.text != previous.text
                || current.isDownloaded != previous.isDownloaded
                || current.filename != previous.filename {
                chapterAudioRevision &+= 1
            }
            return true
        }
        if let currentIndex = clips.firstIndex(where: { $0.id == id }) {
            clips[currentIndex] = previous
            noteClipsMutated()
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

    /// Rebuilds the size caches from disk. This runs synchronously in
    /// `load()` so a freshly loaded store never reports nil file sizes
    /// or zero downloaded bytes for audio already on disk; the former
    /// async refresh also dropped its result entirely when the clip
    /// set changed before it landed, leaving the caches empty until
    /// the next mutation.
    private func refreshFileSizes() {
        let computed = Self.computeFileSizes(clips: clips, libraryRoot: libraryRoot)
        fileSizes = computed.sizes
        bookAudioBytes = computed.bookSizes
        recomputeDownloadedBytes()
    }

    private nonisolated static func computeFileSizes(
        clips: [LibraryClip], libraryRoot: URL
    ) -> (sizes: [UUID: Int64], bookSizes: [UUID: Int64]) {
        var sizes: [UUID: Int64] = [:]
        var bookSizes: [UUID: Int64] = [:]
        for clip in clips {
            if clip.isBook {
                let dir = AppDirectories.bookAudioDirectory(for: clip.id, under: libraryRoot)
                let total = directoryAudioBytes(at: dir)
                if total > 0 {
                    bookSizes[clip.id] = total
                }
            } else if clip.isDownloaded,
                      let fileURL = containedFileURL(filename: clip.filename, under: libraryRoot),
                      let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value {
                sizes[clip.id] = size
            }
        }
        return (sizes, bookSizes)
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
        let perfToken = PerfSignpost.begin(.storeLoad)
        defer { PerfSignpost.end(perfToken) }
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
        var seenClipIDs: Set<UUID> = []
        for var clip in decoded {
            // Duplicate clip IDs break every first-match mutator.
            guard seenClipIDs.insert(clip.id).inserted else {
                didMigrate = true
                continue
            }
            if var chapters = clip.chapters {
                var seenChapterIndices: Set<Int> = []
                let deduped = chapters
                    .filter { seenChapterIndices.insert($0.index).inserted }
                    .sorted { $0.index < $1.index }
                if deduped != chapters {
                    chapters = deduped
                    clip.chapters = chapters
                    didMigrate = true
                }
            }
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
                let pending = Self.pendingSidecarURL(clipID: clip.id, libraryRoot: root)
                // Promote a staged sidecar only when the committed
                // metadata fingerprint references it (crash between
                // clips.json commit and sidecar rename). A pending file
                // the metadata does not reference was never committed.
                if let fingerprint = clip.externalTextFingerprint,
                   let pendingData = try? Data(contentsOf: pending),
                   let pendingText = String(data: pendingData, encoding: .utf8),
                   Self.textFingerprint(pendingText) == fingerprint {
                    try? FileManager.default.removeItem(at: sidecar)
                    try? FileManager.default.moveItem(at: pending, to: sidecar)
                } else if FileManager.default.fileExists(atPath: pending.path),
                          clip.externalTextFingerprint != nil {
                    try? FileManager.default.removeItem(at: pending)
                }
                if let textData = try? Data(contentsOf: sidecar),
                   let text = String(data: textData, encoding: .utf8) {
                    clip.text = text
                } else {
                    unreadableExternalTextIDs.insert(clip.id)
                }
            } else if !clip.isBook && !clip.hasExternalText && clip.text.count > Self.externalTextThreshold {
                if Self.writeVerifiedTextSidecar(clip.text, clipID: clip.id, libraryRoot: root) {
                    clip.hasExternalText = true
                    clip.externalTextFingerprint = Self.textFingerprint(clip.text)
                    didMigrate = true
                }
            }
            hydrated.append(clip)
        }
        clips = hydrated.sorted { $0.createdAt > $1.createdAt }
        noteClipsMutated(structural: true)
        refreshFileSizes()
        if didMigrate {
            save()
        }
    }

    nonisolated static func textFingerprint(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x0000_0100_0000_01b3
        }
        return String(format: "%016llx-%d", hash, text.utf8.count)
    }

    nonisolated static func pendingSidecarURL(clipID: UUID, libraryRoot: URL) -> URL {
        AppDirectories.clipTextURL(for: clipID, under: libraryRoot)
            .appendingPathExtension("pending")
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

    /// Result of preparing clips for persistence: DTOs plus the
    /// sidecar side-effects that must happen only *after* clips.json
    /// commits. Deleting/overwriting a sidecar before commit loses the
    /// only copy of the text when the metadata save then fails.
    nonisolated struct PreparedClips {
        var clips: [LibraryClip]
        var pendingSidecars: [(staging: URL, destination: URL)] = []
        var deletions: [URL] = []

        /// Applies staged sidecar renames and deletions. Call only
        /// after the metadata save succeeded.
        func commitSidecars() {
            let fm = FileManager.default
            for pending in pendingSidecars {
                try? fm.removeItem(at: pending.destination)
                try? fm.moveItem(at: pending.staging, to: pending.destination)
            }
            for url in deletions {
                try? fm.removeItem(at: url)
            }
        }

        /// Discards staged sidecars after a failed metadata save; the
        /// previously committed sidecars remain untouched.
        func discardPending() {
            for pending in pendingSidecars {
                try? FileManager.default.removeItem(at: pending.staging)
            }
        }
    }

    nonisolated static func prepareClipsForPersistence(
        _ snapshot: [LibraryClip],
        libraryRoot: URL,
        protectedExternalIDs: Set<UUID> = []
    ) -> PreparedClips {
        var prepared = PreparedClips(clips: [])
        prepared.clips.reserveCapacity(snapshot.count)
        for var clip in snapshot {
            guard !clip.isBook else {
                prepared.clips.append(clip)
                continue
            }
            let sidecar = AppDirectories.clipTextURL(for: clip.id, under: libraryRoot)
            let pending = pendingSidecarURL(clipID: clip.id, libraryRoot: libraryRoot)
            if clip.text.count > externalTextThreshold {
                let utf8 = Data(clip.text.utf8)
                let alreadySynced = (try? Data(contentsOf: sidecar)) == utf8
                if alreadySynced {
                    clip.hasExternalText = true
                    clip.externalTextFingerprint = textFingerprint(clip.text)
                    clip.text = ""
                    prepared.deletions.append(pending)
                } else if writeVerifiedTextFile(clip.text, to: pending) {
                    // Stage, don't overwrite: the committed sidecar
                    // stays valid until clips.json (with the new
                    // fingerprint) has landed.
                    clip.hasExternalText = true
                    clip.externalTextFingerprint = textFingerprint(clip.text)
                    clip.text = ""
                    prepared.pendingSidecars.append((staging: pending, destination: sidecar))
                } else {
                    clip.hasExternalText = false
                    clip.externalTextFingerprint = nil
                }
            } else if clip.hasExternalText {
                if clip.text.isEmpty && protectedExternalIDs.contains(clip.id) {
                    // Sidecar failed to load (e.g. partial restore or transient I/O error):
                    // preserve the pointer and leave any existing sidecar file untouched.
                    prepared.clips.append(clip)
                    continue
                }
                clip.hasExternalText = false
                clip.externalTextFingerprint = nil
                // Deferred until after commit (see PreparedClips).
                prepared.deletions.append(sidecar)
                prepared.deletions.append(pending)
            }
            prepared.clips.append(clip)
        }
        return prepared
    }

    private nonisolated static func writeVerifiedTextFile(_ text: String, to url: URL) -> Bool {
        let utf8 = Data(text.utf8)
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try utf8.write(to: url, options: .atomic)
            return (try? Data(contentsOf: url)) == utf8
        } catch {
            return false
        }
    }

    /// Schedules a debounced background write of `clips.json` off the main actor.
    func scheduleSave(debounceSeconds: Double = 2.0) {
        hasPendingSave = true
        pendingSaveTask?.cancel()
        let safeDebounce = debounceSeconds.isFinite ? min(60, max(0.05, debounceSeconds)) : 2.0
        let delayNs = UInt64(safeDebounce * 1_000_000_000)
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
            // I10 refuse-overwrite (see VoiceStore.save).
            errorMessage = "Your library could not be loaded, so changes can't be saved safely. The existing file was preserved."
            return
        }
        let snapshot = clips
        let dest = metadataURL
        let root = libraryRoot
        let protectedIDs = unreadableExternalTextIDs
        saveQueue.async {
            let prepared = Self.prepareClipsForPersistence(snapshot, libraryRoot: root, protectedExternalIDs: protectedIDs)
            do {
                try ResilientJSONStore.save(prepared.clips, to: dest)
                prepared.commitSidecars()
            } catch {
                prepared.discardPending()
                Task { @MainActor [weak self] in
                    self?.errorMessage = "Your library could not be saved: \(error.localizedDescription)"
                }
            }
        }
    }

    @discardableResult
    private func save() -> Bool {
        let perfToken = PerfSignpost.begin(.storeSave, count: clips.count)
        defer { PerfSignpost.end(perfToken) }
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        hasPendingSave = false
        if loadFailed {
            errorMessage = "Your library could not be loaded, so changes can't be saved safely. The existing file was preserved."
            return false
        }
        let snapshot = clips
        let dest = metadataURL
        let root = libraryRoot
        let protectedIDs = unreadableExternalTextIDs
        var saveError: Error?
        saveQueue.sync {
            let prepared = Self.prepareClipsForPersistence(snapshot, libraryRoot: root, protectedExternalIDs: protectedIDs)
            do {
                try ResilientJSONStore.save(prepared.clips, to: dest)
                prepared.commitSidecars()
            } catch {
                prepared.discardPending()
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

    /// Schema version written to a sidecar (`<file>.schema.json`) on
    /// every save. The payload format itself stays the legacy raw JSON
    /// (other readers/tests decode it directly), but a file written by
    /// a newer build is refused-and-preserved instead of being treated
    /// as corrupt and rolled back from an older .bak.
    nonisolated static let schemaVersion = 1

    nonisolated static func backupURL(for url: URL) -> URL {
        URL(fileURLWithPath: url.path + ".bak")
    }

    nonisolated static func schemaURL(for url: URL) -> URL {
        URL(fileURLWithPath: url.path + ".schema.json")
    }

    nonisolated static func declaredSchemaVersion(for url: URL) -> Int? {
        guard let data = try? Data(contentsOf: schemaURL(for: url)),
              let decoded = try? JSONDecoder().decode([String: Int].self, from: data) else {
            return nil
        }
        return decoded["schemaVersion"]
    }

    /// True when the file must be preserved untouched by this build:
    /// a future schema sidecar, a present-but-unreadable sidecar
    /// (version unknown, not legacy), or a future envelope payload
    /// even when its sidecar is missing/corrupt. I10.
    nonisolated static func isPreservedFutureSchema(at url: URL) -> Bool {
        if FileManager.default.fileExists(atPath: schemaURL(for: url).path) {
            guard let version = declaredSchemaVersion(for: url) else { return true }
            if version > schemaVersion { return true }
        }
        if let data = try? Data(contentsOf: url),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let version = object["schemaVersion"] as? Int,
           version > schemaVersion {
            return true
        }
        return false
    }

    nonisolated static func load<T: Decodable>(from url: URL, label: String) -> LoadResult<T> {
        let fm = FileManager.default
        let bakURL = backupURL(for: url)
        let primaryExists = fm.fileExists(atPath: url.path)
        let backupExists = fm.fileExists(atPath: bakURL.path)
        guard primaryExists || backupExists else { return .missing }

        if isPreservedFutureSchema(at: url) {
            return .failed("\(label.capitalized) was written by a newer version of Pocket Reader and was preserved unchanged.")
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var primaryError: Error?
        if primaryExists {
            do {
                let data = try Data(contentsOf: url)
                // A future envelope payload is preserved, not recovered over.
                if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let version = object["schemaVersion"] as? Int,
                   version > schemaVersion {
                    return .failed("\(label.capitalized) was written by a newer version of Pocket Reader and was preserved unchanged.")
                }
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

    nonisolated static func save<T: Codable>(_ value: T, to url: URL, prettyPrinted: Bool = false) throws {
        if isPreservedFutureSchema(at: url) {
            throw NSError(
                domain: "PocketVoice", code: 30,
                userInfo: [NSLocalizedDescriptionKey: "This file was written by a newer version and was preserved unchanged."]
            )
        }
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
           let existing = try? Data(contentsOf: url) {
            // Only a schema-valid primary may replace the backup;
            // parseable-but-corrupt JSON must not destroy the .bak.
            let validator = JSONDecoder()
            validator.dateDecodingStrategy = .iso8601
            if (try? validator.decode(T.self, from: existing)) != nil {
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
        }
        try data.write(to: url, options: .atomic)
        if let schemaData = try? JSONEncoder().encode(["schemaVersion": schemaVersion]) {
            try? schemaData.write(to: schemaURL(for: url), options: .atomic)
        }
    }
}

/// Preserves a corrupt store file as `<name>.corrupt-<stamp>-<suffix>.json`.
/// Identical content is preserved once (repeated loads of the same
/// corrupt file must not mint unbounded copies) and at most three
/// generations per store are retained.
func backupCorruptFile(at url: URL) -> Bool {
    let fm = FileManager.default
    guard fm.fileExists(atPath: url.path) else { return true }
    let directory = url.deletingLastPathComponent()
    let base = url.deletingPathExtension().lastPathComponent
    let prefix = "\(base).corrupt-"
    let existing = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    let corruptCopies = existing.filter { $0.lastPathComponent.hasPrefix(prefix) }
    if let data = try? Data(contentsOf: url) {
        for copy in corruptCopies where (try? Data(contentsOf: copy)) == data {
            return true
        }
    }
    let stamp = Int(Date().timeIntervalSince1970)
    let suffix = UUID().uuidString.prefix(8)
    let backup = directory.appendingPathComponent("\(prefix)\(stamp)-\(suffix).json")
    do {
        try fm.copyItem(at: url, to: backup)
    } catch {
        return false
    }
    // Cap retained generations, oldest first.
    let sorted = (corruptCopies + [backup]).sorted {
        let lhs = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        let rhs = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        return lhs < rhs
    }
    for stale in sorted.dropLast(3) {
        try? fm.removeItem(at: stale)
    }
    return true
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

    nonisolated static let maxEntries = 500
    nonisolated static let maxWordCharacters = 80
    nonisolated static let maxSpokenCharacters = 200

    nonisolated static func sanitized(_ raw: [PronunciationEntry]) -> [PronunciationEntry] {
        var seen = Set<String>()
        var result: [PronunciationEntry] = []
        for entry in raw {
            if result.count >= maxEntries { break }
            let word = entry.word.trimmingCharacters(in: .whitespacesAndNewlines)
            let spoken = entry.spoken.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !word.isEmpty, !spoken.isEmpty,
                  word.count <= maxWordCharacters,
                  spoken.count <= maxSpokenCharacters else { continue }
            let key = word.lowercased()
            guard seen.insert(key).inserted else { continue }
            result.append(PronunciationEntry(id: entry.id, word: word, spoken: spoken))
        }
        return result
    }

    /// Single-pass replacement over the original text: O(text + matches)
    /// instead of one `replaceSubrange` (whole-string copy) per match
    /// on the synthesis path.
    nonisolated static func applying(
        regex: NSRegularExpression, map: [String: String], to text: String
    ) -> String {
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !matches.isEmpty else { return text }
        var result = ""
        result.reserveCapacity(text.count)
        var cursor = text.startIndex
        for match in matches {
            guard let range = Range(match.range, in: text),
                  range.lowerBound >= cursor,
                  let replacement = map[text[range].lowercased()] else { continue }
            result += text[cursor..<range.lowerBound]
            result += replacement
            cursor = range.upperBound
        }
        result += text[cursor...]
        return result
    }

    init(fileURL: URL = AppDirectories.documents.appendingPathComponent("pronunciations.json")) {
        self.url = fileURL
        load()
    }

    func add(word: String, spoken: String) {
        let w = word.trimmingCharacters(in: .whitespacesAndNewlines)
        let s = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !w.isEmpty, !s.isEmpty,
              w.count <= Self.maxWordCharacters,
              s.count <= Self.maxSpokenCharacters else { return }
        let previous = entries
        entries.removeAll { $0.word.localizedCaseInsensitiveCompare(w) == .orderedSame }
        // Enforce the load-time cap on write too, or the 501st
        // entry silently vanishes on next launch (sanitized()).
        guard entries.count < Self.maxEntries else {
            entries = previous
            errorMessage = "Pronunciation dictionary is full (\(Self.maxEntries) entries)."
            return
        }
        entries.append(PronunciationEntry(word: w, spoken: s))
        entries.sort { $0.word.localizedCaseInsensitiveCompare($1.word) == .orderedAscending }
        rebuildRegexCache()
        if !save() {
            entries = previous
            rebuildRegexCache()
        }
        GenerationSettingsEpoch.bump()
    }

    func delete(_ entry: PronunciationEntry) {
        let previous = entries
        entries.removeAll { $0.id == entry.id }
        rebuildRegexCache()
        if !save() {
            entries = previous
            rebuildRegexCache()
        }
        GenerationSettingsEpoch.bump()
    }

    func apply(to text: String) -> String {
        guard !entries.isEmpty, let re = cachedRegex else { return text }
        return Self.applying(regex: re, map: cachedMap, to: text)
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
            errorMessage = "Pronunciations could not be loaded, so changes can't be saved safely. The existing file was preserved."
            return false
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
        while index < text.endIndex, out.count < 500 {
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
        var out: [(snippet: String, fraction: Double)] = []
        var start = text.startIndex
        while out.count < 20, let r = text.range(of: trimmed, options: .caseInsensitive, range: start..<text.endIndex) {
            let lo = text.index(r.lowerBound, offsetBy: -40, limitedBy: text.startIndex) ?? text.startIndex
            let hi = text.index(r.upperBound, offsetBy: 40, limitedBy: text.endIndex) ?? text.endIndex
            let fraction = min(1.0, max(0.0, Double(text.distance(from: text.startIndex, to: r.lowerBound)) / Double(text.count)))
            out.append((snippet: String(text[lo..<hi]).replacingOccurrences(of: "\n", with: " "), fraction: fraction))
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
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        let basePath = sourceRoot.standardizedFileURL.path
        let destBasePath = destRoot.standardizedFileURL.path
        var copied = 0
        for case let fileURL as URL in enumerator {
            let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
            // Never follow symlinks out of the source tree, and
            // never write through one in the destination tree: a
            // restored/backup tree is not fully trusted input.
            guard values.isRegularFile == true,
                  values.isSymbolicLink != true else { continue }
            let fullPath = fileURL.standardizedFileURL.path
            guard fullPath.hasPrefix(basePath + "/") else { continue }
            let relPath = String(fullPath.dropFirst(basePath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !relPath.isEmpty,
                  !relPath.split(separator: "/").contains("..") else { continue }
            let destURL = destRoot.appendingPathComponent(relPath)
            guard destURL.standardizedFileURL.path.hasPrefix(destBasePath + "/") else {
                continue
            }
            try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? destURL.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
                try fm.removeItem(at: destURL)
            }
            if fm.fileExists(atPath: destURL.path) {
                let destValues = try? destURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let sameSize = destValues?.fileSize == values.fileSize
                let destNewerOrEqual: Bool = {
                    guard let srcDate = values.contentModificationDate,
                          let dstDate = destValues?.contentModificationDate else { return sameSize }
                    return dstDate >= srcDate
                }()
                // Skip only when the destination is at least as new;
                // a same-size but newer source must still copy, or
                // edited chapter text never reaches the backup.
                // Same size + same mtime can still differ (mtime
                // granularity), so compare bytes before skipping.
                if sameSize && destNewerOrEqual {
                    if (try? Data(contentsOf: fileURL))
                        == (try? Data(contentsOf: destURL)) {
                        continue
                    }
                    // Differing bytes always copy, even when the
                    // destination mtime is newer (clock skew / restore).
                }
                if !sameSize && destNewerOrEqual,
                   let srcDate = values.contentModificationDate,
                   let dstDate = destValues?.contentModificationDate,
                   dstDate > srcDate {
                    continue
                }
            }
            // Stage then replace: remove-then-copy loses the
            // destination if the process dies between the two.
            let staged = destURL.deletingLastPathComponent()
                .appendingPathComponent(".\(UUID().uuidString).tmp")
            do {
                try fm.copyItem(at: fileURL, to: staged)
                if fm.fileExists(atPath: destURL.path) {
                    _ = try fm.replaceItemAt(destURL, withItemAt: staged)
                } else {
                    try fm.moveItem(at: staged, to: destURL)
                }
            } catch {
                try? fm.removeItem(at: staged)
                throw error
            }
            copied += 1
        }
        return copied
    }
}
