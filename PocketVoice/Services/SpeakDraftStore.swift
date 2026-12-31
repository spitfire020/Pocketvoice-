import Foundation

/// Persisted Speak editor draft. `importedTitle`/`importedSourceURL` carry
/// the article metadata (including from an extracted source) so a restored
/// draft still saves to the Library with its title and origin.
struct SpeakDraft: Codable, Equatable {
    /// Envelope version; absent in legacy drafts (= 1). A future
    /// version is preserved untouched, never quarantined/overwritten
    /// by an older build that cannot decode its fields.
    var schemaVersion: Int = 1
    var text: String
    var urlText: String
    var importedTitle: String?
    var importedSourceURL: String?
    var updatedAt: Date

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, text, urlText, importedTitle, importedSourceURL, updatedAt
    }

    init(
        schemaVersion: Int = 1,
        text: String,
        urlText: String,
        importedTitle: String? = nil,
        importedSourceURL: String? = nil,
        updatedAt: Date
    ) {
        self.schemaVersion = schemaVersion
        self.text = text
        self.urlText = urlText
        self.importedTitle = importedTitle
        self.importedSourceURL = importedSourceURL
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        urlText = try container.decodeIfPresent(String.self, forKey: .urlText) ?? ""
        importedTitle = try container.decodeIfPresent(String.self, forKey: .importedTitle)
        importedSourceURL = try container.decodeIfPresent(String.self, forKey: .importedSourceURL)
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt)
            ?? Date(timeIntervalSince1970: 0)
    }

    var isEmpty: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (importedTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            && (importedSourceURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }
}

/// File-backed draft persistence: one JSON file in Application Support,
/// written atomically and debounced so typing does not hit disk per
/// keystroke. An empty draft deletes the file, so Clear (and undoing a
/// clear, which re-saves) needs no special casing at call sites.
@MainActor
final class SpeakDraftStore {
    private let fileURL: URL
    private let debounceNanoseconds: UInt64
    private var pendingTask: Task<Void, Never>?

    /// - Parameter directory: injectable for tests; defaults to
    ///   Application Support/PocketVoice.
    init(directory: URL? = nil, debounceSeconds: Double = 0.6) {
        let support = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let base = directory ?? support.appendingPathComponent("PocketVoice", isDirectory: true)
        fileURL = base.appendingPathComponent("speak-draft.json")
        let safeDebounce = debounceSeconds.isFinite ? min(60, max(0, debounceSeconds)) : 0.6
        debounceNanoseconds = UInt64(safeDebounce * 1_000_000_000)
    }

    private var backupURL: URL {
        URL(fileURLWithPath: fileURL.path + ".bak")
    }

    func load() -> SpeakDraft? {
        // Future schema that this build cannot even decode must be
        // preserved, not quarantined as corrupt (I10). Peek at the
        // version before attempting a full decode.
        if Self.peekSchemaVersion(at: fileURL) ?? 1 > 1 { return nil }
        if let draft = Self.decodeDraft(at: fileURL) {
            // Future schema: preserve exactly as-is.
            guard draft.schemaVersion <= 1 else { return nil }
            return draft.isEmpty ? nil : draft
        }
        // Corrupt primary: preserve it (capped, one generation) instead
        // of silently overwriting it on the next save, then fall back
        // to the previous good draft.
        if FileManager.default.fileExists(atPath: fileURL.path) {
            let corrupt = URL(fileURLWithPath: fileURL.path + ".corrupt")
            try? FileManager.default.removeItem(at: corrupt)
            try? FileManager.default.moveItem(at: fileURL, to: corrupt)
        }
        guard Self.peekSchemaVersion(at: backupURL) ?? 1 <= 1,
              let backup = Self.decodeDraft(at: backupURL),
              backup.schemaVersion <= 1, !backup.isEmpty else {
            return nil
        }
        return backup
    }

    /// Schema version from the raw JSON envelope, readable even
    /// when a future draft's other fields no longer decode here.
    private nonisolated static func peekSchemaVersion(at url: URL) -> Int? {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else { return nil }
        return object["schemaVersion"] as? Int
    }

    private nonisolated static func decodeDraft(at url: URL) -> SpeakDraft? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(SpeakDraft.self, from: data)
    }

    /// Debounced save; each call replaces the pending one.
    func scheduleSave(_ draft: SpeakDraft) {
        pendingTask?.cancel()
        let url = fileURL
        let delay = debounceNanoseconds
        pendingTask = Task {
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }
            guard !Task.isCancelled else { return }
            Self.write(draft, to: url)
        }
    }

    /// Immediate save (e.g. when the editor disappears).
    func flush(_ draft: SpeakDraft) {
        pendingTask?.cancel()
        pendingTask = nil
        Self.write(draft, to: fileURL)
    }

    /// Immediate delete (Clear). Also cancels any pending debounced save so
    /// a queued write cannot resurrect the cleared draft.
    func clear() {
        pendingTask?.cancel()
        pendingTask = nil
        // Never delete a future-schema draft from an older build.
        guard Self.peekSchemaVersion(at: fileURL) ?? 1 <= 1 else { return }
        try? FileManager.default.removeItem(at: fileURL)
        try? FileManager.default.removeItem(at: backupURL)
    }

    private nonisolated static func write(_ draft: SpeakDraft, to url: URL) {
        // Never overwrite a future-schema draft with an older shape,
        // including one this build cannot decode at all.
        if peekSchemaVersion(at: url) ?? 1 > 1 { return }
        if let existing = decodeDraft(at: url), existing.schemaVersion > 1 {
            return
        }
        let backup = URL(fileURLWithPath: url.path + ".bak")
        if draft.isEmpty {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: backup)
            return
        }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            // Rotate the previous *valid* draft to .bak before replacing
            // it, so a torn/corrupt primary can recover one step back.
            if decodeDraft(at: url) != nil {
                try? FileManager.default.removeItem(at: backup)
                try? FileManager.default.copyItem(at: url, to: backup)
            }
            let data = try JSONEncoder().encode(draft)
            try data.write(to: url, options: .atomic)
        } catch {
            // Draft persistence is best-effort; never block the editor.
        }
    }
}
