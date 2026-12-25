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
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var store = PhraseStore()
    @State private var selectedCategory: String? = nil
    @State private var showAddSheet = false
    @State private var newText = ""
    @State private var newCategory = "Everyday"
    @State private var speakingID: UUID?
    @State private var speakTask: Task<Void, Never>?
    @State private var errorMessage: String?

    private var visiblePhrases: [SavedPhrase] {
        guard let selectedCategory else { return store.phrases }
        return store.phrases.filter { $0.category == selectedCategory }
    }

    private var gridColumns: [GridItem] {
        if horizontalSizeClass == .regular {
            return [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]
        }
        return [GridItem(.flexible())]
    }

    var body: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                VoiceAvatar(name: appState.selectedVoice.name, size: 32, isCloned: appState.selectedVoice.isCloned)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Quick phrases")
                        .font(.system(.headline, design: .serif).weight(.bold))
                    Text("Speaking as \(appState.selectedVoice.name)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    showAddSheet = true
                } label: {
                    Label("Add", systemImage: "plus")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.palette.primaryButtonForeground(for: colorScheme))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(accent)
            }

            if !store.categories.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        QuickActionChip(title: "All", isActive: selectedCategory == nil) {
                            selectedCategory = nil
                        }
                        ForEach(store.categories, id: \.self) { category in
                            QuickActionChip(title: category, isActive: selectedCategory == category) {
                                selectedCategory = (selectedCategory == category) ? nil : category
                            }
                        }
                    }
                }
            }

            if visiblePhrases.isEmpty {
                Card(style: .standard) {
                    EmptyStateView(
                        systemImage: "text.bubble",
                        title: "No phrases here",
                        message: "Save phrases you can speak with a single tap, offline.",
                        actionTitle: "Add a phrase"
                    ) {
                        showAddSheet = true
                    }
                }
            } else {
                LazyVGrid(columns: gridColumns, spacing: 10) {
                    ForEach(visiblePhrases) { phrase in
                        phraseTile(phrase, accent: accent)
                    }
                }
            }

            if let errorMessage {
                ErrorBanner(message: errorMessage)
            }
        }
        .sensoryFeedback(.selection, trigger: speakingID)
        .sheet(isPresented: $showAddSheet) {
            addPhraseSheet(accent: accent)
                .presentationDetents([.fraction(0.42), .medium])
                .presentationDragIndicator(.visible)
        }
        .onDisappear {
            speakTask?.cancel()
            speakTask = nil
            speakingID = nil
        }
    }

    private func phraseTile(_ phrase: SavedPhrase, accent: Color) -> some View {
        let key = "phrase-\(phrase.id.uuidString)"
        let isPlayingThis = appState.player.playingKey == key && appState.player.isPlaying
        let isLoading = speakingID == phrase.id

        return Card(style: isPlayingThis ? .hero : .standard, padding: 14) {
            HStack(spacing: 12) {
                Button {
                    speak(phrase)
                } label: {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .fill(isPlayingThis ? accent : accent.opacity(colorScheme == .dark ? 0.18 : 0.11))
                                .frame(width: 40, height: 40)
                            if isLoading {
                                ProgressView().controlSize(.small).tint(isPlayingThis ? .white : accent)
                            } else {
                                Image(systemName: isPlayingThis ? "stop.fill" : "play.fill")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(isPlayingThis ? Theme.palette.primaryButtonForeground(for: colorScheme) : accent)
                            }
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(phrase.text)
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                            Text(phrase.category)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                    }
                    .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isLoading ? "Generating \(phrase.text)" : (isPlayingThis ? "Stop \(phrase.text)" : "Speak \(phrase.text)"))

                Button(role: .destructive) {
                    deletePhrase(phrase)
                } label: {
                    Image(systemName: "trash")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Delete \(phrase.text)")
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .strokeBorder(isPlayingThis ? accent.opacity(0.6) : .clear, lineWidth: 1.5)
        )
    }

    private func addPhraseSheet(accent: Color) -> some View {
        NavigationStack {
            ZStack {
                AppBackground()
                VStack(alignment: .leading, spacing: 14) {
                    TextField("Phrase to speak", text: $newText, axis: .vertical)
                        .lineLimit(2...4)
                        .padding(12)
                        .background(Theme.palette.surface(for: .standard, scheme: colorScheme), in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                    TextField("Category (e.g. Greetings, Work)", text: $newCategory)
                        .padding(12)
                        .background(Theme.palette.surface(for: .standard, scheme: colorScheme), in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                    PrimaryButton(
                        title: "Save phrase",
                        systemImage: "plus.circle.fill",
                        isEnabled: !newText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ) {
                        store.add(text: newText, category: newCategory)
                        if !newCategory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            selectedCategory = nil
                        }
                        newText = ""
                        showAddSheet = false
                    }
                    Spacer()
                }
                .padding(20)
            }
            .navigationTitle("New phrase")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { showAddSheet = false }
                }
            }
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
