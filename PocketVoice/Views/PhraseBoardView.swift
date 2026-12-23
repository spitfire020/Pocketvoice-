import SwiftUI

/// Saved phrases spoken in the selected (cloned) voice, grouped by category.
/// Accessibility phrase board: large tap targets, works offline.
struct SavedPhrase: Identifiable, Codable, Equatable {
    var id = UUID()
    var text: String
    var category: String
}

@Observable
@MainActor
final class PhraseStore {
    private(set) var phrases: [SavedPhrase] = []
    private let key = "savedPhrases"
    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([SavedPhrase].self, from: data) {
            phrases = decoded
        } else {
            phrases = [
                SavedPhrase(text: "Hello, nice to meet you.", category: "Greetings"),
                SavedPhrase(text: "Please give me a moment.", category: "Everyday"),
                SavedPhrase(text: "I need help, please.", category: "Help"),
                SavedPhrase(text: "Thank you very much.", category: "Greetings"),
            ]
        }
    }
    var categories: [String] { Array(Set(phrases.map(\.category))).sorted() }
    func add(text: String, category: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let c = category.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        let resolvedCategory: String
        if c.isEmpty {
            resolvedCategory = "Everyday"
        } else if let existing = categories.first(where: { $0.localizedCaseInsensitiveCompare(c) == .orderedSame }) {
            resolvedCategory = existing
        } else {
            resolvedCategory = c
        }
        phrases.append(SavedPhrase(text: t, category: resolvedCategory))
        save()
    }
    func delete(_ phrase: SavedPhrase) { phrases.removeAll { $0.id == phrase.id }; save() }
    private func save() {
        if let data = try? JSONEncoder().encode(phrases) { UserDefaults.standard.set(data, forKey: key) }
    }
}

struct PhraseBoardView: View {
    @Environment(AppState.self) private var appState
    @State private var store = PhraseStore()
    @State private var newText = ""
    @State private var newCategory = "Everyday"
    @State private var speakingID: UUID?
    @State private var speakTask: Task<Void, Never>?
    @State private var errorMessage: String?
    @FocusState private var isFieldFocused: Bool

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 14) {
                SectionTitle(title: "Phrase board",
                             subtitle: "Tap a phrase to speak it in \(appState.selectedVoice.name).")
                ForEach(store.categories, id: \.self) { category in
                    Text(category).font(.caption.weight(.bold)).foregroundStyle(.secondary)
                    ForEach(store.phrases.filter { $0.category == category }) { phrase in
                        let key = "phrase-\(phrase.id.uuidString)"
                        let isPlayingThis = appState.player.playingKey == key && appState.player.isPlaying
                        HStack {
                            Button { speak(phrase) } label: {
                                HStack {
                                    if speakingID == phrase.id {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Image(systemName: isPlayingThis ? "stop.circle.fill" : "play.circle.fill")
                                    }
                                    Text(phrase.text).multilineTextAlignment(.leading)
                                    Spacer()
                                }
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            }
                            .buttonStyle(.bordered).tint(Theme.accent)
                            .accessibilityLabel(speakingID == phrase.id ? "Generating \(phrase.text)" : (isPlayingThis ? "Stop \(phrase.text)" : "Speak \(phrase.text)"))
                            Button(role: .destructive) { deletePhrase(phrase) } label: {
                                Image(systemName: "trash")
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel("Delete \(phrase.text)")
                        }
                    }
                }
                TextField("New phrase", text: $newText)
                    .focused($isFieldFocused)
                    .padding(10)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                HStack {
                    TextField("Category", text: $newCategory)
                        .focused($isFieldFocused)
                        .padding(10)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                    Button("Add") {
                        store.add(text: newText, category: newCategory)
                        newText = ""
                        isFieldFocused = false
                    }
                    .buttonStyle(.borderedProminent).tint(Theme.accent)
                    .disabled(newText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if let errorMessage { ErrorBanner(message: errorMessage) }
            }
        }
        .onDisappear {
            speakTask?.cancel()
            speakTask = nil
            speakingID = nil
        }
    }

    private func deletePhrase(_ phrase: SavedPhrase) {
        let key = "phrase-\(phrase.id.uuidString)"
        if speakingID == phrase.id {
            speakTask?.cancel()
            speakTask = nil
            speakingID = nil
        }
        appState.player.removeFromQueue(key: key)
        if appState.player.playingKey == key {
            appState.player.stop(persistPosition: false)
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("phrase-\(phrase.id.uuidString).wav")
        try? FileManager.default.removeItem(at: url)
        store.delete(phrase)
    }

    private func speak(_ phrase: SavedPhrase) {
        let key = "phrase-\(phrase.id.uuidString)"
        if appState.player.playingKey == key && appState.player.isPlaying {
            appState.player.stop(persistPosition: false)
            return
        }
        speakTask?.cancel()
        speakingID = phrase.id
        errorMessage = nil
        let targetID = phrase.id
        let voice = appState.selectedVoice
        speakTask = Task {
            defer {
                if speakingID == targetID {
                    speakingID = nil
                }
            }
            do {
                let wav = try await appState.engine.synthesize(text: phrase.text, voice: voice)
                try Task.checkCancellation()
                guard speakingID == targetID else { return }
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("phrase-\(targetID.uuidString).wav")
                try wav.write(to: url, options: .atomic)
                appState.player.play(url: url, key: key, title: phrase.text, text: phrase.text)
            } catch is CancellationError {
                return
            } catch {
                if speakingID == targetID {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}
