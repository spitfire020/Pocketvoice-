import Foundation

/// Persisted Speak editor draft. `importedTitle`/`importedSourceURL` carry
/// the article metadata (including from an extracted source) so a restored
/// draft still saves to the Library with its title and origin.
struct SpeakDraft: Codable, Equatable {
    var text: String
    var urlText: String
    var importedTitle: String?
    var importedSourceURL: String?
    var updatedAt: Date

    var isEmpty: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
        let base = directory ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PocketVoice", isDirectory: true)
        fileURL = base.appendingPathComponent("speak-draft.json")
        debounceNanoseconds = UInt64(max(0, debounceSeconds) * 1_000_000_000)
    }

    func load() -> SpeakDraft? {
        guard let data = try? Data(contentsOf: fileURL),
              let draft = try? JSONDecoder().decode(SpeakDraft.self, from: data),
              !draft.isEmpty else {
            return nil
        }
        return draft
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
        try? FileManager.default.removeItem(at: fileURL)
    }

    private nonisolated static func write(_ draft: SpeakDraft, to url: URL) {
        if draft.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(draft)
            try data.write(to: url, options: .atomic)
        } catch {
            // Draft persistence is best-effort; never block the editor.
        }
    }
}
