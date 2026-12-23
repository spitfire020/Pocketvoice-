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
        guard !t.isEmpty else { return }
        phrases.append(SavedPhrase(text: t, category: category.isEmpty ? "Everyday" : category))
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
    @State private var errorMessage: String?

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 14) {
                SectionTitle(title: "Phrase board",
                             subtitle: "Tap a phrase to speak it in \(appState.selectedVoice.name).")
                ForEach(store.categories, id: \.self) { category in
                    Text(category).font(.caption.weight(.bold)).foregroundStyle(.secondary)
                    ForEach(store.phrases.filter { $0.category == category }) { phrase in
                        HStack {
                            Button { speak(phrase) } label: {
                                HStack {
                                    Image(systemName: speakingID == phrase.id ? "waveform" : "play.circle.fill")
                                    Text(phrase.text).multilineTextAlignment(.leading)
                                    Spacer()
                                }
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            }
                            .buttonStyle(.bordered).tint(Theme.accent)
                            Button(role: .destructive) { store.delete(phrase) } label: { Image(systemName: "trash") }
                                .accessibilityLabel("Delete phrase")
                        }
                    }
                }
                TextField("New phrase", text: $newText)
                    .padding(10)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                HStack {
                    TextField("Category", text: $newCategory)
                        .padding(10)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                    Button("Add") { store.add(text: newText, category: newCategory); newText = "" }
                        .buttonStyle(.borderedProminent).tint(Theme.accent)
                        .disabled(newText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if let errorMessage { ErrorBanner(message: errorMessage) }
            }
        }
    }

    private func speak(_ phrase: SavedPhrase) {
        speakingID = phrase.id; errorMessage = nil
        Task {
            defer { speakingID = nil }
            do {
                let wav = try await appState.engine.synthesize(text: phrase.text, voice: appState.selectedVoice)
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("phrase-\(phrase.id.uuidString).wav")
                try wav.write(to: url, options: .atomic)
                appState.player.play(url: url, key: "phrase-\(phrase.id.uuidString)", title: phrase.text)
            } catch { errorMessage = error.localizedDescription }
        }
    }
}
