import Foundation

/// A voice the user can speak with: either a Pocket TTS preset or a clone
/// created on this device.
struct VoiceProfile: Identifiable, Codable, Equatable, Hashable {
    enum Kind: String, Codable {
        case preset
        case cloned

        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Kind(rawValue: raw) ?? .preset
        }
    }

    var id: UUID
    var name: String
    var kind: Kind
    /// Pocket TTS preset identifier, e.g. "alba". Nil for cloned voices.
    var presetID: String?
    /// File name (inside Documents/Voices) of the reference recording. Cloned only.
    var referenceFilename: String?
    /// File name (inside Documents/Voices) of the saved PocketTtsVoiceData. Cloned only.
    var voiceDataFilename: String?
    var createdAt: Date
    /// Present only for Voice Studio designed voices (stored as clones so
    /// every existing playback/cache path works unchanged). Optional so
    /// voices.json written by older builds still decodes.
    var designedRecipe: DesignedVoiceRecipe? = nil

    init(
        id: UUID,
        name: String,
        kind: Kind,
        presetID: String? = nil,
        referenceFilename: String? = nil,
        voiceDataFilename: String? = nil,
        createdAt: Date = Date(timeIntervalSince1970: 0),
        designedRecipe: DesignedVoiceRecipe? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.presetID = presetID
        self.referenceFilename = referenceFilename
        self.voiceDataFilename = voiceDataFilename
        self.createdAt = createdAt
        self.designedRecipe = designedRecipe
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try container.decode(String.self, forKey: .name)
        presetID = try container.decodeIfPresent(String.self, forKey: .presetID)
        referenceFilename = try container.decodeIfPresent(String.self, forKey: .referenceFilename)
        voiceDataFilename = try container.decodeIfPresent(String.self, forKey: .voiceDataFilename)
        designedRecipe = try container.decodeIfPresent(DesignedVoiceRecipe.self, forKey: .designedRecipe)
        if let rawKind = try? container.decode(String.self, forKey: .kind),
           let decodedKind = Kind(rawValue: rawKind) {
            kind = decodedKind
        } else {
            kind = (referenceFilename != nil || voiceDataFilename != nil || designedRecipe != nil) ? .cloned : .preset
        }
        createdAt = (try? container.decodeIfPresent(Date.self, forKey: .createdAt)) ?? Date(timeIntervalSince1970: 0)
    }

    var isCloned: Bool { kind == .cloned }
    var isDesigned: Bool { designedRecipe != nil }
    /// Designed voices ship as permanent presets (like the default
    /// voices) but their conditioning comes from a bundled reference
    /// recording, so synthesis routes them through the clone-data
    /// path internally. No audition/generate/save step exists in
    /// the app; selecting one is exactly like selecting Alba.
    var usesCloneConditioning: Bool { isCloned || designedRecipe != nil }
    var toneDescription: String {
        if let designedRecipe { return "Designed · \(designedRecipe.character)" }
        return isCloned ? "Custom clone" : PresetVoices.tone(for: self)
    }

    static func preset(id: String, name: String) -> VoiceProfile {
        // Deterministic UUIDs are not needed; presets are rebuilt each launch
        // and matched by presetID, so a fresh UUID is fine.
        VoiceProfile(
            id: UUID(),
            name: name,
            kind: .preset,
            presetID: id,
            referenceFilename: nil,
            voiceDataFilename: nil,
            createdAt: Date(timeIntervalSince1970: 0)
        )
    }
}

/// Commercially usable Pocket TTS preset voices (CC BY 4.0 or CC0 recordings).
/// The upstream `cosette` (Expresso) and `jean` (EARS) voices are
/// CC BY-NC 4.0 (non-commercial) and are deliberately excluded, as are
/// `daan`, `juergen`, and `rafael`, whose recording licence Kyutai does
/// not state. Full per-voice licence manifest: `docs/VOICE_LICENCES.md`.
enum PresetVoices {
    /// Every permanent narrator: the 22 upstream Pocket TTS presets
    /// plus the 8 designed voices, bundled like default voices.
    static let all: [VoiceProfile] = upstream + DesignedVoices.presetProfiles

    static let upstream: [VoiceProfile] = [
        .preset(id: "alba", name: "Alba"),
        .preset(id: "anna", name: "Anna"),
        .preset(id: "azelma", name: "Azelma"),
        .preset(id: "bill_boerst", name: "Bill Boerst"),
        .preset(id: "caro_davy", name: "Caro Davy"),
        .preset(id: "charles", name: "Charles"),
        .preset(id: "eponine", name: "Eponine"),
        .preset(id: "estelle", name: "Estelle"),
        .preset(id: "eve", name: "Eve"),
        .preset(id: "fantine", name: "Fantine"),
        .preset(id: "george", name: "George"),
        .preset(id: "giovanni", name: "Giovanni"),
        .preset(id: "jane", name: "Jane"),
        .preset(id: "lola", name: "Lola"),
        .preset(id: "javert", name: "Javert"),
        .preset(id: "marius", name: "Marius"),
        .preset(id: "mary", name: "Mary"),
        .preset(id: "michael", name: "Michael"),
        .preset(id: "paul", name: "Paul"),
        .preset(id: "peter_yearsley", name: "Peter Yearsley"),
        .preset(id: "stuart_bell", name: "Stuart Bell"),
        .preset(id: "vera", name: "Vera"),
    ]

    /// Tone & pace profiles derived from measured pitch (Hz), speaking rate (wpm),
    /// and source corpus (audiobook reading vs VCTK studio speech).
    private static let toneProfiles: [String: (full: String, short: String)] = [
        "alba": ("Lower-pitched · Brisk", "Brisk"),
        "anna": ("Warm · Measured", "Warm"),
        "azelma": ("High · Crisp", "Crisp"),
        "bill_boerst": ("Baritone · Storytelling", "Baritone"),
        "caro_davy": ("Warm · Storytelling", "Warm"),
        "charles": ("Very deep · Brisk", "Very deep"),
        "eponine": ("Mellow · Balanced", "Mellow"),
        "estelle": ("French narrator", "French"),
        "eve": ("Light · Brisk", "Light"),
        "fantine": ("Clear · Lively", "Clear"),
        "george": ("Baritone · Brisk", "Baritone"),
        "giovanni": ("Italian narrator", "Italian"),
        "jane": ("Bright · Lively", "Bright"),
        "lola": ("Spanish narrator", "Spanish"),
        "javert": ("Very deep · Unhurried", "Unhurried"),
        "marius": ("Baritone · Energetic", "Energetic"),
        "mary": ("Clear · Smooth", "Smooth"),
        "michael": ("Deep · Brisk", "Deep"),
        "paul": ("Warm baritone · Steady", "Warm"),
        "peter_yearsley": ("Deep · Lively reader", "Deep"),
        "stuart_bell": ("Steady · Unhurried reader", "Steady"),
        "vera": ("Balanced · Brisk", "Brisk"),
        "designed-warm-storyteller": ("Designed · Warm Storyteller", "Warm"),
        "designed-calm-historian": ("Designed · Calm Historian", "Calm"),
        "designed-deep-documentarian": ("Designed · Deep Documentarian", "Deep"),
        "designed-bright-companion": ("Designed · Bright Companion", "Bright"),
        "designed-serene-guide": ("Designed · Serene Guide", "Serene"),
        "designed-bold-adventurer": ("Designed · Bold Adventurer", "Bold"),
        "designed-gentle-poet": ("Designed · Gentle Poet", "Gentle"),
        "designed-youthful-spark": ("Designed · Youthful Spark", "Youthful"),
    ]

    static func tone(for voice: VoiceProfile) -> String {
        guard let id = voice.presetID, let profile = toneProfiles[id] else {
            return voice.isCloned ? "Custom clone" : "English voice"
        }
        return profile.full
    }

    static func shortTone(for voice: VoiceProfile) -> String {
        guard let id = voice.presetID, let profile = toneProfiles[id] else {
            return voice.isCloned ? "Cloned" : "Preset"
        }
        return profile.short
    }

    /// Recording licence per preset ID, mirroring `docs/VOICE_LICENCES.md`.
    /// Only CC0 / CC BY 4.0 voices may be listed in `all`.
    static let licences: [String: String] = [
        "alba": "CC BY 4.0", "anna": "CC BY 4.0", "azelma": "CC BY 4.0",
        "bill_boerst": "CC0", "caro_davy": "CC0", "charles": "CC BY 4.0",
        "eponine": "CC BY 4.0", "estelle": "CC0", "eve": "CC BY 4.0",
        "fantine": "CC BY 4.0", "george": "CC BY 4.0", "giovanni": "CC0",
        "jane": "CC BY 4.0", "javert": "CC0", "lola": "CC0",
        "marius": "CC0", "mary": "CC BY 4.0", "michael": "CC BY 4.0",
        "paul": "CC BY 4.0", "peter_yearsley": "CC0", "stuart_bell": "CC0",
        "vera": "CC BY 4.0",
        // Designed voices inherit their seed recording's licence.
        "designed-warm-storyteller": "CC0",
        "designed-calm-historian": "CC BY 4.0",
        "designed-deep-documentarian": "CC BY 4.0",
        "designed-bright-companion": "CC BY 4.0",
        "designed-serene-guide": "CC BY 4.0",
        "designed-bold-adventurer": "CC0",
        "designed-gentle-poet": "CC BY 4.0",
        "designed-youthful-spark": "CC BY 4.0",
    ]

    /// Upstream pack voices deliberately excluded: non-commercial or
    /// licence not stated by Kyutai. Never add these to `all`.
    static let excludedIDs: Set<String> = ["cosette", "jean", "daan", "juergen", "rafael"]

    /// Every preset ships a pre-rendered preview: upstream voices as
    /// `VoicePreviews/` files (estelle/giovanni/lola embedded in the
    /// binary like the designed voices), so no preview is ever
    /// synthesised on first tap.
    static let bundledPreviewIDs: Set<String> = [
        "alba", "anna", "azelma", "bill_boerst", "caro_davy", "charles",
        "eponine", "estelle", "eve", "fantine", "george", "giovanni",
        "jane", "javert", "lola", "marius",
        "mary", "michael", "paul", "peter_yearsley", "stuart_bell", "vera",
        // Designed voices: preview doubles as the bundled reference
        // recording the engine conditions on — no in-app generation.
        "designed-warm-storyteller", "designed-calm-historian",
        "designed-deep-documentarian", "designed-bright-companion",
        "designed-serene-guide", "designed-bold-adventurer",
        "designed-gentle-poet", "designed-youthful-spark",
    ]

    static let previewSentence = "Hello! This is how I sound reading your text aloud."

    /// Looks up a pre-rendered AAC voice preview shipped inside `VoicePreviews/` in the app bundle.
    static func bundledPreviewURL(for voice: VoiceProfile, bundle: Bundle = .main) -> URL? {
        guard !voice.isCloned, let id = voice.presetID, !id.isEmpty else { return nil }
        // Designed presets ship their recording embedded in the
        // binary (DesignedVoicePreviews); upstream presets ship
        // preview files in VoicePreviews/.
        // Route by embedded presence, not recipe: Estelle/Giovanni/
        // Lola ship embedded like the designed voices but have no
        // recipe, and no VoicePreviews/ file exists for them.
        if DesignedVoicePreviews.base64ByPresetID[id] != nil {
            return DesignedVoicePreviews.url(forPresetID: id)
        }
        return bundle.url(forResource: "preview_\(id)", withExtension: "m4a", subdirectory: "VoicePreviews")
    }

    /// Bundled reference recording for a designed preset voice.
    /// Same shipped file as its preview; the engine encodes it once
    /// internally and caches the conditioning like a default voice.
    static func bundledDesignedReferenceURL(
        for voice: VoiceProfile, bundle: Bundle = .main
    ) -> URL? {
        guard voice.designedRecipe != nil else { return nil }
        return bundledPreviewURL(for: voice, bundle: bundle)
    }

    static var defaultVoice: VoiceProfile { all[0] }
}

/// A designed voice recipe: a licensed preset seed spoke a fixed passage,
/// the reference was pitch/tempo/EQ transformed at design time and the
/// result ships in the bundle as a permanent preset voice. The app
/// never generates or saves designed voices; it only encodes the
/// bundled reference internally, exactly like loading a default voice.
/// Pocket TTS conditioning frames are content-entangled and FluidAudio
/// exposes no supported embedding/KV blending API, so DSP-variant recipes
/// are the safe shipped route; true prompt blending stays R&D.
struct DesignedVoiceRecipe: Codable, Equatable, Hashable, Identifiable {
    var id: String
    var name: String
    var character: String
    var seedPresetID: String
    var seedName: String
    var licence: String
    /// Varispeed pitch shift; formants move with it, which is the character change.
    var pitchSemitones: Double
    /// Additional pace factor applied with the pitch shift (1 = unchanged).
    var paceFactor: Double
    /// -1 (dark/warm) ... +1 (bright), one-pole EQ blend.
    var brightness: Double

    var seedVoice: VoiceProfile? {
        PresetVoices.all.first { $0.presetID == seedPresetID }
    }
    var isLicenceClean: Bool {
        !PresetVoices.excludedIDs.contains(seedPresetID)
            && PresetVoices.licences[seedPresetID] == licence
            && (licence == "CC0" || licence == "CC BY 4.0")
            && seedVoice != nil
    }
    init(
        id: String, name: String, character: String, seedPresetID: String,
        seedName: String, licence: String, pitchSemitones: Double,
        paceFactor: Double, brightness: Double
    ) {
        self.id = id
        self.name = name
        self.character = character
        self.seedPresetID = seedPresetID
        self.seedName = seedName
        self.licence = licence
        self.pitchSemitones = pitchSemitones
        self.paceFactor = paceFactor
        self.brightness = brightness
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        character = try container.decode(String.self, forKey: .character)
        seedPresetID = try container.decode(String.self, forKey: .seedPresetID)
        seedName = try container.decode(String.self, forKey: .seedName)
        licence = try container.decode(String.self, forKey: .licence)
        let rawPitch = try container.decode(Double.self, forKey: .pitchSemitones)
        pitchSemitones = rawPitch.isFinite ? min(12, max(-12, rawPitch)) : 0
        let rawPace = try container.decode(Double.self, forKey: .paceFactor)
        paceFactor = rawPace.isFinite ? min(2, max(0.5, rawPace)) : 1
        let rawBrightness = try container.decode(Double.self, forKey: .brightness)
        brightness = rawBrightness.isFinite ? min(1, max(-1, rawBrightness)) : 0
    }

    /// Stable cache/audition key: any recipe change busts cached audio.
    var cacheKey: String {
        "designed-v1|\(id)|\(seedPresetID)|\(pitchSemitones)|\(paceFactor)|\(brightness)"
    }
}

enum DesignedVoices {
    static let referencePassage =
        "The morning light came slowly over the hills, and the whole valley " +
        "seemed to hold its breath. She opened the old book, smiled at the " +
        "first familiar line, and began to read aloud."
    static let auditionSentence = "Hello. I am your new narrator, ready to read your next book aloud."

    /// Permanent preset profiles, selectable exactly like the
    /// upstream default voices. Deterministic IDs keep selection,
    /// favourites, tunings and cached conditioning stable across
    /// launches; there is no generate/save step and nothing is
    /// written to the user's voice store.
    static var presetProfiles: [VoiceProfile] {
        all.map { recipe in
            VoiceProfile(
                id: deterministicID(for: recipe.id),
                name: recipe.name,
                kind: .preset,
                presetID: "designed-\(recipe.id)",
                referenceFilename: nil,
                voiceDataFilename: nil,
                createdAt: Date(timeIntervalSince1970: 0),
                designedRecipe: recipe)
        }
    }

    static func deterministicID(for recipeID: String) -> UUID {
        // FNV-1a over a namespaced string, expanded to 16 bytes.
        var bytes: [UInt8] = []
        var hash: UInt64 = 14695981039346656037
        for byte in "pocketreader-designed-\(recipeID)".utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        for i in 0..<16 {
            hash ^= UInt64(i &+ 1) &* 0x9E3779B97F4A7C15
            hash &*= 1099511628211
            bytes.append(UInt8(truncatingIfNeeded: hash >> 32))
        }
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3],
                           bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11],
                           bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    static let all: [DesignedVoiceRecipe] = [
        .init(id: "warm-storyteller", name: "Rowan", character: "Warm Storyteller",
              seedPresetID: "caro_davy", seedName: "Caro Davy", licence: "CC0",
              pitchSemitones: -1.5, paceFactor: 0.97, brightness: -0.4),
        .init(id: "calm-historian", name: "Ellis", character: "Calm Historian",
              seedPresetID: "paul", seedName: "Paul", licence: "CC BY 4.0",
              pitchSemitones: -2.0, paceFactor: 0.95, brightness: -0.3),
        .init(id: "deep-documentarian", name: "Marcus", character: "Deep Documentarian",
              seedPresetID: "charles", seedName: "Charles", licence: "CC BY 4.0",
              pitchSemitones: -2.5, paceFactor: 0.98, brightness: -0.5),
        .init(id: "bright-companion", name: "Mira", character: "Bright Companion",
              seedPresetID: "jane", seedName: "Jane", licence: "CC BY 4.0",
              pitchSemitones: 1.5, paceFactor: 1.02, brightness: 0.5),
        .init(id: "serene-guide", name: "Noor", character: "Serene Guide",
              seedPresetID: "mary", seedName: "Mary", licence: "CC BY 4.0",
              pitchSemitones: -1.0, paceFactor: 0.94, brightness: -0.2),
        .init(id: "bold-adventurer", name: "Diego", character: "Bold Adventurer",
              seedPresetID: "marius", seedName: "Marius", licence: "CC0",
              pitchSemitones: -1.0, paceFactor: 1.04, brightness: 0.3),
        .init(id: "gentle-poet", name: "Wren", character: "Gentle Poet",
              seedPresetID: "anna", seedName: "Anna", licence: "CC BY 4.0",
              pitchSemitones: 1.0, paceFactor: 0.95, brightness: 0.2),
        .init(id: "youthful-spark", name: "Kiko", character: "Youthful Spark",
              seedPresetID: "eve", seedName: "Eve", licence: "CC BY 4.0",
              pitchSemitones: 2.5, paceFactor: 1.03, brightness: 0.6),
    ]
}

/// Verified Pocket TTS language packs shipped by FluidAudio v0.18.8 (`v2.1/*`).
/// Sizes reflect compiled fp16 CoreML assets (excluding unused int8/ANE variants).
enum SpeechLanguage: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case english = "en"
    case french = "fr"
    case german = "de"
    case italian = "it"
    case portuguese = "pt"
    case spanish = "es"

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = SpeechLanguage(rawValue: raw) ?? .english
    }

    static let defaultsKey = "selectedSpeechLanguage"

    var id: String { rawValue }

    var codeBadge: String { rawValue.uppercased() }

    var displayName: String {
        switch self {
        case .english: return "English"
        case .french: return "French"
        case .german: return "German"
        case .italian: return "Italian"
        case .portuguese: return "Portuguese"
        case .spanish: return "Spanish"
        }
    }

    var nativeName: String {
        switch self {
        case .english: return "English"
        case .french: return "Français"
        case .german: return "Deutsch"
        case .italian: return "Italiano"
        case .portuguese: return "Português"
        case .spanish: return "Español"
        }
    }

    /// Measured fp16 pack size in MB from `FluidInference/pocket-tts-coreml` (`v2.1`).
    var approximateMB: Int {
        switch self {
        case .english: return 767
        case .french: return 1963
        case .german, .italian, .portuguese, .spanish: return 558
        }
    }

    var sizeLabel: String {
        if approximateMB >= 1000 {
            return String(format: "~%.2f GB", Double(approximateMB) / 1000.0)
        }
        return "~\(approximateMB) MB"
    }

    var is24Layer: Bool { self == .french }
}

struct ClipBookmark: Identifiable, Codable, Equatable, Sendable {
    var id: UUID = UUID()
    var positionSeconds: Double
    var label: String
    var createdAt: Date = Date()

    init(id: UUID = UUID(), positionSeconds: Double, label: String, createdAt: Date = Date()) {
        self.id = id
        self.positionSeconds = positionSeconds
        self.label = label
        self.createdAt = createdAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        let rawPosition = try container.decode(Double.self, forKey: .positionSeconds)
        positionSeconds = rawPosition.isFinite ? min(604_800, max(0, rawPosition)) : 0
        label = try container.decode(String.self, forKey: .label)
        createdAt = (try? container.decodeIfPresent(Date.self, forKey: .createdAt)) ?? Date(timeIntervalSince1970: 0)
    }
}

/// Measured normalized audio bounds (`0...1`) for one paragraph emitted by `PocketTtsSession`.
struct ParagraphTiming: Codable, Equatable, Sendable {
    var paragraphIndex: Int
    var startFraction: Double
    var endFraction: Double

    init(paragraphIndex: Int, startFraction: Double, endFraction: Double) {
        self.paragraphIndex = min(1_000_000, max(0, paragraphIndex))
        self.startFraction = Self.clampFraction(startFraction)
        self.endFraction = max(self.startFraction, Self.clampFraction(endFraction))
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        paragraphIndex = min(1_000_000, max(0, try container.decode(Int.self, forKey: .paragraphIndex)))
        startFraction = Self.clampFraction(try container.decode(Double.self, forKey: .startFraction))
        endFraction = max(startFraction, Self.clampFraction(try container.decode(Double.self, forKey: .endFraction)))
    }

    private static func clampFraction(_ value: Double) -> Double {
        value.isFinite ? min(1, max(0, value)) : 0
    }
}

/// User-created Library collection with optional auto-add domain rules and playback defaults.
struct LibraryCollection: Identifiable, Codable, Equatable, Hashable {
    var id: UUID = UUID()
    var name: String
    var icon: String = "folder.fill"
    var autoAddDomains: [String] = []
    var createdAt: Date = Date()
    /// Optional default narrator preset identifier applied to items without a custom voice override.
    var preferredVoicePresetID: String? = nil
    /// Optional default cloned voice UUID applied to items without a custom voice override.
    var preferredVoiceID: UUID? = nil
    /// Display name for the default narrator.
    var preferredVoiceName: String? = nil
    /// Optional default playback speed (`0.5...4.0`) for items without a per-item override.
    var preferredRate: Float? = nil

    init(
        id: UUID = UUID(),
        name: String,
        icon: String = "folder.fill",
        autoAddDomains: [String] = [],
        createdAt: Date = Date(),
        preferredVoicePresetID: String? = nil,
        preferredVoiceID: UUID? = nil,
        preferredVoiceName: String? = nil,
        preferredRate: Float? = nil
    ) {
        self.id = id
        self.name = name
        self.icon = icon
        self.autoAddDomains = autoAddDomains
        self.createdAt = createdAt
        self.preferredVoicePresetID = preferredVoicePresetID
        self.preferredVoiceID = preferredVoiceID
        self.preferredVoiceName = preferredVoiceName
        self.preferredRate = preferredRate
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try container.decode(String.self, forKey: .name)
        icon = try container.decodeIfPresent(String.self, forKey: .icon) ?? "folder.fill"
        autoAddDomains = try container.decodeIfPresent([String].self, forKey: .autoAddDomains) ?? []
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        preferredVoicePresetID = try container.decodeIfPresent(String.self, forKey: .preferredVoicePresetID)
        preferredVoiceID = try container.decodeIfPresent(UUID.self, forKey: .preferredVoiceID)
        preferredVoiceName = try container.decodeIfPresent(String.self, forKey: .preferredVoiceName)
        let rawRate = try container.decodeIfPresent(Float.self, forKey: .preferredRate)
        preferredRate = rawRate.flatMap { $0.isFinite ? min(4, max(0.5, $0)) : nil }
    }
}

/// One chapter of an imported multi-chapter book (EPUB or PDF).
struct BookChapter: Codable, Equatable, Identifiable, Sendable {
    var index: Int                 // 0-based, also the file name
    var title: String
    var characterCount: Int
    var sourceRef: String?         // EPUB spine href, or "pdf:12-31"
    var needsOCR: Bool = false     // PDF pages whose text layer was thin; OCR lazily on open
    var lastSentence: Int = 0      // per-chapter resume
    var isCompleted: Bool = false
    var id: Int { index }

    init(
        index: Int,
        title: String,
        characterCount: Int,
        sourceRef: String? = nil,
        needsOCR: Bool = false,
        lastSentence: Int = 0,
        isCompleted: Bool = false
    ) {
        self.index = index
        self.title = title
        self.characterCount = characterCount
        self.sourceRef = sourceRef
        self.needsOCR = needsOCR
        self.lastSentence = lastSentence
        self.isCompleted = isCompleted
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        index = min(100_000, max(0, try container.decode(Int.self, forKey: .index)))
        title = try container.decode(String.self, forKey: .title)
        characterCount = min(50_000_000, max(0, try container.decode(Int.self, forKey: .characterCount)))
        sourceRef = try container.decodeIfPresent(String.self, forKey: .sourceRef)
        needsOCR = try container.decodeIfPresent(Bool.self, forKey: .needsOCR) ?? false
        lastSentence = min(1_000_000, max(0, try container.decodeIfPresent(Int.self, forKey: .lastSentence) ?? 0))
        isCompleted = try container.decodeIfPresent(Bool.self, forKey: .isCompleted) ?? false
    }
}

enum BookSourceKind: String, Codable, Equatable, Sendable {
    case epub
    case pdf
    case article
    case document
    case text

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = BookSourceKind(rawValue: raw) ?? .document
    }
}

/// One generated clip saved in the library.
struct LibraryClip: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var text: String
    var voiceName: String
    /// Original cloned voice UUID (nil for presets or legacy clips).
    var voiceID: UUID?
    /// Original preset voice identifier, e.g. "alba" (nil for clones or legacy clips).
    var voicePresetID: String?
    /// File name inside Documents/Library.
    var filename: String
    var createdAt: Date
    /// Set when the text was extracted from a web page.
    var sourceURL: String?
    var sourceTitle: String?
    /// Custom display title; falls back to sourceTitle / text preview.
    var title: String?
    var isFavourite: Bool = false
    /// True while the WAV file is stored on-device for offline listening.
    /// Deleting the download keeps the metadata (and text) so the clip can
    /// be regenerated later.
    var isDownloaded: Bool = true
    var durationSeconds: Double?
    /// Saved playback position for resume.
    var lastPosition: Double = 0
    /// True once playback finishes the clip naturally (cleared once playing past 5s).
    var isCompleted: Bool = false
    /// Per-document playback speed memory (nil = use current speed).
    var preferredRate: Float?
    var bookmarks: [ClipBookmark] = []
    /// Measured per-paragraph bounds when synthesized via multi-paragraph session.
    var paragraphTimings: [ParagraphTiming]? = nil
    /// Assigned collection ID (manual or auto-assigned by domain rule).
    var collectionID: UUID? = nil
    /// Non-nil for multi-chapter imported books (EPUB / PDF).
    var chapters: [BookChapter]? = nil
    var bookSourceKind: BookSourceKind? = nil
    var currentChapterIndex: Int? = nil
    /// Bibliographic author / byline when the importer found one.
    var author: String? = nil
    /// File name inside Documents/Library/covers. Nil uses the Paper Reader gradient.
    var coverFilename: String? = nil
    /// True once the clip has an explicit narrator (generated audio or user override in the reader).
    /// When false, a clip inside a collection with a default narrator inherits that collection's voice.
    var hasCustomVoice: Bool = false
    /// Optional per-clip/per-book speech language override (`SpeechLanguage.rawValue`).
    var preferredLanguageRaw: String? = nil
    /// True when long non-book clip text is persisted externally under `Documents/Library/texts/<id>.txt`.
    var hasExternalText: Bool = false
    /// Fingerprint of the committed sidecar text. Lets load promote a
    /// staged `.pending` sidecar only when the metadata commit that
    /// references it actually landed (see LibraryStore persistence).
    var externalTextFingerprint: String? = nil
    /// When the text was last edited (F9 legacy-adoption proof:
    /// audio older than this must not be adopted as current-text).
    var textEditedAt: Date? = nil

    var isBook: Bool { chapters?.isEmpty == false }

    var totalChapterCharacters: Int {
        guard let chapters else { return text.count }
        return chapters.reduce(0) { total, chapter in
            let (sum, overflow) = total.addingReportingOverflow(max(0, chapter.characterCount))
            return overflow ? Int.max : sum
        }
    }

    init(
        id: UUID,
        text: String,
        voiceName: String,
        voiceID: UUID? = nil,
        voicePresetID: String? = nil,
        filename: String,
        createdAt: Date,
        sourceURL: String? = nil,
        sourceTitle: String? = nil,
        title: String? = nil,
        isFavourite: Bool = false,
        isDownloaded: Bool = true,
        durationSeconds: Double? = nil,
        lastPosition: Double = 0,
        isCompleted: Bool = false,
        preferredRate: Float? = nil,
        paragraphTimings: [ParagraphTiming]? = nil,
        collectionID: UUID? = nil,
        chapters: [BookChapter]? = nil,
        bookSourceKind: BookSourceKind? = nil,
        currentChapterIndex: Int? = nil,
        author: String? = nil,
        coverFilename: String? = nil,
        hasCustomVoice: Bool = false,
        preferredLanguageRaw: String? = nil,
        hasExternalText: Bool = false,
        externalTextFingerprint: String? = nil,
        textEditedAt: Date? = nil
    ) {
        self.id = id
        self.text = text
        self.voiceName = voiceName
        self.voiceID = voiceID
        self.voicePresetID = voicePresetID
        self.filename = filename
        self.createdAt = createdAt
        self.sourceURL = sourceURL
        self.sourceTitle = sourceTitle
        self.title = title
        self.isFavourite = isFavourite
        self.isDownloaded = isDownloaded
        self.durationSeconds = durationSeconds
        self.lastPosition = lastPosition
        self.isCompleted = isCompleted
        self.preferredRate = preferredRate
        self.paragraphTimings = paragraphTimings
        self.collectionID = collectionID
        self.chapters = chapters
        self.bookSourceKind = bookSourceKind
        self.currentChapterIndex = currentChapterIndex
        self.author = author
        self.coverFilename = coverFilename
        self.hasCustomVoice = hasCustomVoice
        self.preferredLanguageRaw = preferredLanguageRaw
        self.hasExternalText = hasExternalText
        self.externalTextFingerprint = externalTextFingerprint
        self.textEditedAt = textEditedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        text = try container.decode(String.self, forKey: .text)
        voiceName = try container.decode(String.self, forKey: .voiceName)
        voiceID = try container.decodeIfPresent(UUID.self, forKey: .voiceID)
        voicePresetID = try container.decodeIfPresent(String.self, forKey: .voicePresetID)
        filename = try container.decode(String.self, forKey: .filename)
        createdAt = (try? container.decode(Date.self, forKey: .createdAt)) ?? Date(timeIntervalSince1970: 0)
        sourceURL = try container.decodeIfPresent(String.self, forKey: .sourceURL)
        sourceTitle = try container.decodeIfPresent(String.self, forKey: .sourceTitle)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        isFavourite = try container.decodeIfPresent(Bool.self, forKey: .isFavourite) ?? false
        isDownloaded = try container.decodeIfPresent(Bool.self, forKey: .isDownloaded) ?? true
        let rawDuration = try container.decodeIfPresent(Double.self, forKey: .durationSeconds)
        durationSeconds = rawDuration.flatMap { $0.isFinite ? min(604_800, max(0, $0)) : nil }
        let rawPosition = try container.decodeIfPresent(Double.self, forKey: .lastPosition) ?? 0
        lastPosition = rawPosition.isFinite ? min(604_800, max(0, rawPosition)) : 0
        isCompleted = try container.decodeIfPresent(Bool.self, forKey: .isCompleted) ?? false
        let rawRate = try container.decodeIfPresent(Float.self, forKey: .preferredRate)
        preferredRate = rawRate.flatMap { $0.isFinite ? min(4, max(0.5, $0)) : nil }
        bookmarks = try container.decodeIfPresent([ClipBookmark].self, forKey: .bookmarks) ?? []
        paragraphTimings = try container.decodeIfPresent([ParagraphTiming].self, forKey: .paragraphTimings)
        collectionID = try container.decodeIfPresent(UUID.self, forKey: .collectionID)
        chapters = try container.decodeIfPresent([BookChapter].self, forKey: .chapters)
        bookSourceKind = try container.decodeIfPresent(BookSourceKind.self, forKey: .bookSourceKind)
        currentChapterIndex = try container.decodeIfPresent(Int.self, forKey: .currentChapterIndex)
            .map { min(100_000, max(0, $0)) }
        author = try container.decodeIfPresent(String.self, forKey: .author)
        coverFilename = try container.decodeIfPresent(String.self, forKey: .coverFilename)
        hasCustomVoice = try container.decodeIfPresent(Bool.self, forKey: .hasCustomVoice) ?? false
        preferredLanguageRaw = try container.decodeIfPresent(String.self, forKey: .preferredLanguageRaw)
        hasExternalText = try container.decodeIfPresent(Bool.self, forKey: .hasExternalText) ?? false
        externalTextFingerprint = try container.decodeIfPresent(String.self, forKey: .externalTextFingerprint)
        // F9: without decoding this, every relaunch reset the
        // legacy-adoption proof to nil (= allowed), so pre-
        // fingerprint audio for pre-edit text could be adopted
        // as current-text audio after a text edit + relaunch.
        textEditedAt = try container.decodeIfPresent(Date.self, forKey: .textEditedAt)
    }

    var displayTitle: String {
        if let title {
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let sourceTitle {
            let trimmed = sourceTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        // Preview from a bounded prefix only: splitting a whole book's
        // hydrated text per render is wasted work for 60 characters.
        let head = text.prefix(240)
        let singleLine = head.split(whereSeparator: { $0.isNewline || $0.isWhitespace }).joined(separator: " ")
        let preview = singleLine.prefix(60)
        let truncated = preview.count < singleLine.count || text.count > head.count
        return truncated ? preview + "…" : String(preview)
    }

    var isBookFinished: Bool {
        guard let chapters, !chapters.isEmpty else { return false }
        return isCompleted || chapters.allSatisfy(\.isCompleted)
    }

    var isBookInProgress: Bool {
        guard let chapters, !chapters.isEmpty, !isBookFinished else { return false }
        if (currentChapterIndex ?? 0) > 0 { return true }
        return chapters.contains { $0.isCompleted || $0.lastSentence > 0 }
    }

    var bookProgressFraction: Double {
        guard let chapters, !chapters.isEmpty else { return 0 }
        if isBookFinished { return 1.0 }
        let completedCount = chapters.filter(\.isCompleted).count
        // `currentChapterIndex` is a chapter `index`, not an array
        // position: resolve it by identity so sparse/reordered
        // restored metadata cannot point at the wrong chapter.
        let currentPosition = chapters.firstIndex(where: { $0.index == (currentChapterIndex ?? 0) }) ?? 0
        let base = max(completedCount, currentPosition)
        let hasPartial = !chapters[currentPosition].isCompleted && chapters[currentPosition].lastSentence > 0
        let numerator = Double(base) + (hasPartial ? 0.5 : 0.0)
        return min(max(numerator / Double(chapters.count), 0), 0.99)
    }

    var isClipFinished: Bool {
        if isBook { return isBookFinished }
        if isCompleted { return true }
        guard let duration = durationSeconds, duration > 5 else { return false }
        return lastPosition >= duration - 5
    }

    var isClipInProgress: Bool {
        if isBook { return isBookInProgress }
        guard !isCompleted, lastPosition > 5 else { return false }
        if let duration = durationSeconds, duration > 0 {
            return lastPosition < duration - 5
        }
        return true
    }

    var isClipUnplayed: Bool {
        !isClipFinished && !isClipInProgress
    }
}

/// Shared locations inside the app's Documents directory.
enum AppDirectories {
    static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
    }

    /// File holding ad-hoc (non-library) last-reader text, so unbounded
    /// document text never bloats the UserDefaults plist.
    static var lastReaderText: URL {
        documents.appendingPathComponent("last-reader-text.txt")
    }

    /// Durable reader resume envelope (last session, per-book state,
    /// global last voice). A single atomically-written JSON file, so a
    /// force-close cannot leave the scattered UserDefaults keys it
    /// replaces half-updated (see `ReaderResumeStore`).
    static var readerResumeState: URL {
        documents.appendingPathComponent("reader-resume-state.json")
    }

    static var voices: URL { documents.appendingPathComponent("Voices", isDirectory: true) }
    static var library: URL { documents.appendingPathComponent("Library", isDirectory: true) }
    static var books: URL { library.appendingPathComponent("books", isDirectory: true) }
    static var covers: URL { library.appendingPathComponent("covers", isDirectory: true) }
    static var texts: URL { library.appendingPathComponent("texts", isDirectory: true) }

    static func clipTextURL(for clipID: UUID, under libraryRoot: URL = library) -> URL {
        libraryRoot
            .appendingPathComponent("texts", isDirectory: true)
            .appendingPathComponent("\(clipID.uuidString).txt")
    }

    static func bookDirectory(for clipID: UUID, under libraryRoot: URL = library) -> URL {
        libraryRoot
            .appendingPathComponent("books", isDirectory: true)
            .appendingPathComponent(clipID.uuidString, isDirectory: true)
    }

    static func bookChaptersDirectory(for clipID: UUID, under libraryRoot: URL = library) -> URL {
        bookDirectory(for: clipID, under: libraryRoot)
            .appendingPathComponent("chapters", isDirectory: true)
    }

    static func bookAudioDirectory(for clipID: UUID, under libraryRoot: URL = library) -> URL {
        bookDirectory(for: clipID, under: libraryRoot)
            .appendingPathComponent("audio", isDirectory: true)
    }

    static func chapterTextURL(clipID: UUID, index: Int, under libraryRoot: URL = library) -> URL {
        bookChaptersDirectory(for: clipID, under: libraryRoot)
            .appendingPathComponent("\(index).txt")
    }

    static func chapterAudioURL(clipID: UUID, index: Int, ext: String = "wav", under libraryRoot: URL = library) -> URL {
        bookAudioDirectory(for: clipID, under: libraryRoot)
            .appendingPathComponent("\(index).\(ext)")
    }

    static func chapterTimingsURL(clipID: UUID, index: Int, under libraryRoot: URL = library) -> URL {
        bookAudioDirectory(for: clipID, under: libraryRoot)
            .appendingPathComponent("\(index).timings.json")
    }

    /// Fingerprint sidecar for one saved chapter audio file. Lives
    /// beside the audio (`<index>.fingerprint.json`) so book backup /
    /// restore copies it with the chapter it describes.
    static func chapterAudioFingerprintURL(clipID: UUID, index: Int, under libraryRoot: URL = library) -> URL {
        bookAudioDirectory(for: clipID, under: libraryRoot)
            .appendingPathComponent("\(index).fingerprint.json")
    }

    /// Fingerprint sidecar for a non-book clip's saved audio. Keyed by
    /// clip UUID (not audio filename) so WAV->M4A conversion, which
    /// renames the audio, does not orphan the fingerprint.
    static func clipAudioFingerprintURL(clipID: UUID, under libraryRoot: URL = library) -> URL {
        libraryRoot.appendingPathComponent("\(clipID.uuidString).audio-fingerprint.json")
    }

    static func bookSourcePDFURL(for clipID: UUID, under libraryRoot: URL = library) -> URL {
        bookDirectory(for: clipID, under: libraryRoot)
            .appendingPathComponent("source.pdf")
    }

    @discardableResult
    static func ensureCreated() -> Bool {
        let attributes: [FileAttributeKey: Any] = [
            .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
        ]
        var allCreated = true
        for url in [voices, library, books, covers, texts] {
            do {
                try FileManager.default.createDirectory(
                    at: url,
                    withIntermediateDirectories: true,
                    attributes: attributes
                )
                try FileManager.default.setAttributes(attributes, ofItemAtPath: url.path)
            } catch {
                allCreated = false
            }
        }
        return allCreated
    }

    static func excludeFromBackup(_ url: URL) {
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
    }
}

// MARK: - Share clip / quote card (pure model)

/// Render inputs for the share-sentence card and its plain-text form.
/// A whitespace-only sentence (or an out-of-range current index, which
/// the reader maps to "") must never produce a shareable empty quote,
/// and a blank title must not leave a dangling "— , via" attribution.
struct QuoteShareCard: Equatable {
    /// Upper bound so a pathological "sentence" cannot produce an
    /// unbounded share payload; truncation is marked, never silent.
    static let maxSentenceCharacters = 2_000
    static let maxTitleCharacters = 200

    var sentence: String
    var title: String

    init?(sentence: String, title: String) {
        let cleanSentence = sentence
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !cleanSentence.isEmpty else { return nil }
        self.sentence = cleanSentence.count > Self.maxSentenceCharacters
            ? String(cleanSentence.prefix(Self.maxSentenceCharacters)) + "…"
            : cleanSentence
        let cleanTitle = title
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        self.title = String(cleanTitle.prefix(Self.maxTitleCharacters))
    }

    /// First letter for the card's cover tile; never empty.
    var initial: String {
        title.first.map { String($0).uppercased() } ?? "P"
    }

    var shareText: String {
        title.isEmpty
            ? "\u{201C}\(sentence)\u{201D}\n— via Pocket Reader"
            : "\u{201C}\(sentence)\u{201D}\n— \(title), via Pocket Reader"
    }

    /// "Sentence 3 of 12 · Alba" caption; indices are clamped into
    /// range so a stale current index cannot render "Sentence 0 of 0"
    /// or a position past the end.
    static func positionCaption(
        currentIndex: Int, sentenceCount: Int, voiceName: String
    ) -> String {
        guard sentenceCount > 0 else { return voiceName }
        let clamped = min(max(0, currentIndex), sentenceCount - 1)
        return "Sentence \(clamped + 1) of \(sentenceCount) · \(voiceName)"
    }
}

/// Bounds for sharing one sentence's audio file: the index must be in
/// range, the sentence must be ready (not pending/generating/failed,
/// whose file may be stale), and the file must still exist on disk.
enum SentenceShareSelection {
    static func isShareable(
        index: Int, sentenceCount: Int, isReady: Bool, fileExists: Bool
    ) -> Bool {
        index >= 0 && index < sentenceCount && isReady && fileExists
    }
}

// MARK: - Listening streak (pure day-boundary logic)

/// Day keys and streak counting, extracted from `AppState` so the
/// day-boundary, time-zone and corrupt-store behaviour is unit
/// testable without constructing the whole app state.
enum ListeningStreakLogic {
    static let maxStoredDays = 400
    /// One record call can credit at most 4 hours (a stuck timer or a
    /// restored backup must not mint a day of listening at once).
    static let maxSecondsPerRecord: Double = 14_400

    /// `yyyy-MM-dd` in the given time zone on a pinned Gregorian
    /// calendar, so keys never shift under a non-Gregorian device
    /// calendar. The time zone is the user's local zone by default:
    /// a streak day is a local calendar day.
    static func dayKey(
        for date: Date, timeZone: TimeZone = .current
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    static func isValidDayKey(_ key: String) -> Bool {
        let parts = key.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]), let month = Int(parts[1]),
              let day = Int(parts[2]),
              (1...12).contains(month), (1...31).contains(day), year >= 1
        else { return false }
        // Round-trip through a Gregorian calendar so impossible dates
        // (2027-02-30) are rejected, not just out-of-range fields.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        guard let date = calendar.date(
            from: DateComponents(year: year, month: month, day: day))
        else { return false }
        let roundTrip = calendar.dateComponents([.year, .month, .day], from: date)
        return roundTrip.year == year && roundTrip.month == month
            && roundTrip.day == day
    }

    /// Drops corrupt/future keys and bounds the stored set, keeping
    /// the most recent days. Future keys (clock moved backwards, or a
    /// restored backup from another device) would otherwise sort
    /// last and evict real recent days at the 400-day cap.
    static func sanitizedDays(
        _ days: Set<String>, todayKey: String
    ) -> Set<String> {
        let valid = days.filter { isValidDayKey($0) && $0 <= todayKey }
        return Set(valid.sorted().suffix(maxStoredDays))
    }

    static func sanitizedSecondsByDay(
        _ seconds: [String: Double], todayKey: String
    ) -> [String: Double] {
        var clean: [String: Double] = [:]
        for (key, value) in seconds
        where isValidDayKey(key) && key <= todayKey
            && value.isFinite && value > 0 {
            clean[key] = min(value, 86_400)
        }
        if clean.count > maxStoredDays {
            for oldKey in clean.keys.sorted().prefix(clean.count - maxStoredDays) {
                clean.removeValue(forKey: oldKey)
            }
        }
        return clean
    }

    /// Seconds credited for one record call; nil means "ignore".
    static func creditedSeconds(_ seconds: Double) -> Double? {
        guard seconds.isFinite, seconds > 0 else { return nil }
        return min(seconds, maxSecondsPerRecord)
    }

    /// Consecutive listened days ending today, or yesterday if today
    /// has not been listened to yet (the streak is not broken until
    /// a full day is missed). Day stepping is calendar arithmetic in
    /// the streak time zone, so DST transitions (23/25-hour days)
    /// neither skip nor double-count a day.
    static func currentStreak(
        days: Set<String>, now: Date, timeZone: TimeZone = .current
    ) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var date = now
        if !days.contains(dayKey(for: date, timeZone: timeZone)) {
            guard let yesterday = calendar.date(
                byAdding: .day, value: -1, to: date) else { return 0 }
            date = yesterday
        }
        var count = 0
        while days.contains(dayKey(for: date, timeZone: timeZone)) {
            count += 1
            guard let previous = calendar.date(
                byAdding: .day, value: -1, to: date) else { break }
            date = previous
        }
        return count
    }
}

// MARK: - Language-pack / settings row policy (pure)

/// What a Settings language row may offer. English is the fallback
/// pack and is never deletable from Settings; the active pack cannot
/// be deleted out from under the engine; a busy engine (preparing /
/// loading) disables every mutation.
enum LanguagePackPolicy {
    struct RowState: Equatable {
        var isActive: Bool
        var isDownloaded: Bool
        var showsUse: Bool
        var showsDownload: Bool
        var showsDelete: Bool
        var mutationsEnabled: Bool
    }

    static func rowState(
        language: SpeechLanguage,
        active: SpeechLanguage,
        downloaded: Set<SpeechLanguage>,
        isBusy: Bool
    ) -> RowState {
        let isActive = language == active
        let isDownloaded = downloaded.contains(language)
        return RowState(
            isActive: isActive,
            isDownloaded: isDownloaded,
            showsUse: isDownloaded && !isActive,
            showsDownload: !isDownloaded,
            showsDelete: isDownloaded && !isActive && language != .english,
            mutationsEnabled: !isBusy)
    }

    /// "English · 2/6" summary; the downloaded count can never exceed
    /// the catalogue even if a stale set carries unknown languages
    /// (it cannot by type, but the active language must count as
    /// downloaded once its pack is on disk).
    static func summary(
        active: SpeechLanguage, downloaded: Set<SpeechLanguage>
    ) -> String {
        let known = downloaded.intersection(Set(SpeechLanguage.allCases))
        return "\(active.displayName) · \(known.count)/\(SpeechLanguage.allCases.count)"
    }
}

// MARK: - Auto-play next unread (pure selection)

/// Selection half of "Auto-play next unread": when a session finishes
/// naturally, the next uncompleted, non-converting clip, preferring
/// the finished clip's collection. Queue handling stays in AppState.
enum AutoAdvancePolicy {
    static func nextClip(
        clips: [LibraryClip],
        finishedClipID: UUID?,
        convertingIDs: Set<UUID>,
        enabled: Bool
    ) -> LibraryClip? {
        guard enabled else { return nil }
        let candidates = clips.filter { clip in
            !clip.isCompleted && clip.id != finishedClipID
                && !convertingIDs.contains(clip.id)
        }
        let finishedCollection = finishedClipID
            .flatMap { id in clips.first(where: { $0.id == id })?.collectionID }
        if let collectionID = finishedCollection,
           let sameCollection = candidates.first(
               where: { $0.collectionID == collectionID }) {
            return sameCollection
        }
        return candidates.first
    }
}
