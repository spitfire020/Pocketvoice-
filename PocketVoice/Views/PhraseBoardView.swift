import SwiftUI

/// Saved phrases spoken in the selected (cloned) voice, grouped by category.
/// Accessibility phrase board: large tap targets, works offline.
struct SavedPhrase: Identifiable, Codable, Equatable {
    var id = UUID()
    var text: String
    var category: String

    init(id: UUID = UUID(), text: String, category: String) {
        self.id = id
        self.text = text
        self.category = category
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        text = try container.decode(String.self, forKey: .text)
        category = try container.decodeIfPresent(String.self, forKey: .category) ?? "Everyday"
    }
}

@Observable
@MainActor
final class PhraseStore {
    private(set) var phrases: [SavedPhrase] = []
    private(set) var loadFailed = false
    var errorMessage: String?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let key: String
    private var backupKey: String { "\(key).corruptBackup" }

    private static var defaultPhrases: [SavedPhrase] {
        [
            SavedPhrase(text: "Hello, nice to meet you.", category: "Greetings"),
            SavedPhrase(text: "Please give me a moment.", category: "Everyday"),
            SavedPhrase(text: "I need help, please.", category: "Help"),
            SavedPhrase(text: "Thank you very much.", category: "Greetings"),
        ]
    }

    init(defaults: UserDefaults = .standard, key: String = "savedPhrases") {
        self.defaults = defaults
        self.key = key
        if let data = defaults.data(forKey: key) {
            do {
                phrases = try JSONDecoder().decode([SavedPhrase].self, from: data)
                loadFailed = false
            } catch {
                loadFailed = true
                if defaults.object(forKey: backupKey) == nil {
                    defaults.set(data, forKey: backupKey)
                }
                phrases = Self.defaultPhrases
                errorMessage = "Could not load saved phrases; existing data was preserved."
            }
        } else if defaults.object(forKey: key) != nil {
            loadFailed = true
            phrases = Self.defaultPhrases
            errorMessage = "Could not load saved phrases; existing data was preserved."
        } else {
            phrases = Self.defaultPhrases
            loadFailed = false
        }
    }
    static let maxCharacters = 500
    static let maxCategoryCharacters = 40

    var categories: [String] { Array(Set(phrases.map(\.category))).sorted() }
    func add(text: String, category: String) {
        // Block before mutating: save() refuses while loadFailed,
        // so mutating first left memory showing a phrase disk
        // never stored (and recovery later saved it silently).
        guard !loadFailed else {
            errorMessage = "Could not load saved phrases; existing data was preserved and changes were not saved."
            return
        }
        let t = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxCharacters))
        let c = String(category.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxCategoryCharacters))
        guard !t.isEmpty else { return }
        let resolvedCategory: String
        if c.isEmpty {
            resolvedCategory = "Everyday"
        } else if let existing = categories.first(where: { $0.localizedCaseInsensitiveCompare(c) == .orderedSame }) {
            resolvedCategory = existing
        } else {
            resolvedCategory = c
        }
        let previous = phrases
        phrases.append(SavedPhrase(text: t, category: resolvedCategory))
        if !save() { phrases = previous }
    }
    func delete(_ phrase: SavedPhrase) {
        guard !loadFailed else {
            errorMessage = "Could not load saved phrases; existing data was preserved and changes were not saved."
            return
        }
        let previous = phrases
        phrases.removeAll { $0.id == phrase.id }
        if !save() { phrases = previous }
    }

    /// Explicit recovery from corrupt saved data: the corrupt payload
    /// stays under the backup key, current (default/edited) phrases
    /// become the saved set, and saving works again.
    func recoverFromCorruptData() {
        guard loadFailed else { return }
        loadFailed = false
        errorMessage = nil
        if !save() {
            // Recovery did not persist; stay in the blocked state
            // rather than pretending saving works again.
            loadFailed = true
        }
    }

    var corruptBackupText: String? {
        guard loadFailed, let data = defaults.data(forKey: backupKey) else { return nil }
        return String(data: data, encoding: .utf8)
    }
    @discardableResult
    private func save() -> Bool {
        guard !loadFailed else {
            errorMessage = "Could not load saved phrases; existing data was preserved and changes were not saved."
            return false
        }
        do {
            let data = try JSONEncoder().encode(phrases)
            defaults.set(data, forKey: key)
            errorMessage = nil
            return true
        } catch {
            errorMessage = "Saved phrases could not be saved: \(error.localizedDescription)"
            return false
        }
    }
}

struct PhraseBoardView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    /// Owned by VoicesView so segment switches do not destroy it.
    var store: PhraseStore
    @State private var selectedCategory: String? = nil
    @State private var showAddSheet = false
    @State private var newText = ""
    @State private var newCategory = "Everyday"
    @State private var speakingID: UUID?
    @State private var speakTask: Task<Void, Never>?
    @State private var speakGeneration = 0
    @State private var errorMessage: String?
    @State private var phraseToDelete: SavedPhrase?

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
                AcousticVoiceOrb(name: appState.selectedVoice.name, size: 32, isCloned: appState.selectedVoice.isCloned, isActive: true)
                HStack(spacing: 3) {
                    Text("Speaking as")
                        .foregroundStyle(Theme.textSecondary)
                    Text(appState.selectedVoice.name)
                        .fontWeight(.bold)
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    Text("· offline")
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }
                .font(.subheadline)
                Spacer()
                Button {
                    showAddSheet = true
                } label: {
                    Label("Add", systemImage: "plus")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Theme.backgroundColor)
                        .padding(.horizontal, 14)
                        .frame(minHeight: Theme.minTouchTarget)
                        .background(Theme.textPrimary, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel("Add a phrase")
            }

            if !store.categories.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        Button {
                            selectedCategory = nil
                        } label: {
                            Text("All")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(selectedCategory == nil ? Theme.backgroundColor : Theme.textPrimary)
                                .padding(.horizontal, 14)
                                .frame(minHeight: Theme.minTouchTarget)
                                .background(selectedCategory == nil ? Theme.textPrimary : Theme.elevatedColor, in: Capsule())
                                .overlay(Capsule().strokeBorder(selectedCategory == nil ? Color.clear : Theme.hairline, lineWidth: 0.75))
                        }
                        .buttonStyle(.plain)
                        ForEach(store.categories, id: \.self) { category in
                            let active = selectedCategory == category
                            Button {
                                selectedCategory = active ? nil : category
                            } label: {
                                Text(category)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(active ? Theme.backgroundColor : Theme.textPrimary)
                                    .padding(.horizontal, 14)
                                    .frame(minHeight: Theme.minTouchTarget)
                                    .background(active ? Theme.textPrimary : Theme.elevatedColor, in: Capsule())
                                    .overlay(Capsule().strokeBorder(active ? Color.clear : Theme.hairline, lineWidth: 0.75))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            if let message = errorMessage ?? store.errorMessage {
                ErrorBanner(message: message)
            }
            if store.loadFailed {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Saved phrases could not be loaded. The original data is backed up; start fresh to save phrases again.")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                    HStack(spacing: 10) {
                        Button("Keep backup & start fresh") {
                            store.recoverFromCorruptData()
                        }
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Theme.accentText)
                        .frame(minHeight: Theme.minTouchTarget)
                        if let backup = store.corruptBackupText {
                            ShareLink(item: backup) {
                                Label("Export backup", systemImage: "square.and.arrow.up")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Theme.accentText)
                                    .frame(minHeight: Theme.minTouchTarget)
                            }
                        }
                    }
                }
                .padding(12)
                .background(Theme.surfaceColor, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 0.75))
            }
            if visiblePhrases.isEmpty {
                EmptyStateView(
                    systemImage: "text.bubble",
                    title: "No phrases here",
                    message: "Save phrases you can speak with a single tap, offline.",
                    actionTitle: selectedCategory == nil ? "Add a phrase" : "Show all phrases"
                ) {
                    if selectedCategory == nil { showAddSheet = true }
                    else { selectedCategory = nil }
                }
                .padding(.vertical, 20)
            } else {
                LazyVGrid(columns: gridColumns, spacing: 10) {
                    ForEach(visiblePhrases) { phrase in
                        phraseTile(phrase, accent: accent)
                    }
                }
            }

            Text("Long-press any phrase to delete.")
                .font(.caption2)
                .foregroundStyle(Theme.textSecondary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.top, 2)
        }
        .sensoryFeedback(.selection, trigger: speakingID)
        .sheet(isPresented: $showAddSheet) {
            addPhraseSheet(accent: accent)
                .presentationDetents([.medium, .large])
                .paperSheet()
                .presentationDragIndicator(.visible)
        }
        .confirmationDialog(
            "Delete this phrase?",
            isPresented: Binding(
                get: { phraseToDelete != nil },
                set: { if !$0 { phraseToDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete phrase", role: .destructive) {
                if let phraseToDelete { deletePhrase(phraseToDelete) }
                phraseToDelete = nil
            }
            Button("Cancel", role: .cancel) { phraseToDelete = nil }
        } message: {
            Text(phraseToDelete?.text ?? "")
        }
        .onDisappear {
            speakGeneration += 1
            speakTask?.cancel()
            speakTask = nil
            // Stop phrase audio this board started; cancelling the
            // synthesis task alone leaves shared-player audio playing.
            if let speakingID,
               appState.player.playingKey == "phrase-\(speakingID.uuidString)" {
                appState.player.stop(persistPosition: false)
            }
            speakingID = nil
        }
        .onChange(of: appState.selectedTab) { _, tab in
            if tab != .voices {
                speakGeneration += 1
            speakTask?.cancel()
                speakTask = nil
                if let speakingID,
                   appState.player.playingKey == "phrase-\(speakingID.uuidString)" {
                    appState.player.stop(persistPosition: false)
                }
                speakingID = nil
            }
        }
    }

    private func phraseTile(_ phrase: SavedPhrase, accent: Color) -> some View {
        let key = "phrase-\(phrase.id.uuidString)"
        let isPlayingThis = appState.player.playingKey == key && appState.player.isPlaying
        let isLoading = speakingID == phrase.id

        return Card(style: isPlayingThis ? .hero : .standard, padding: 15) {
            Button {
                speak(phrase)
            } label: {
                HStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .fill(isPlayingThis ? accent : accent.opacity(colorScheme == .dark ? 0.18 : 0.11))
                            .frame(width: 46, height: 46)
                        if isLoading {
                            ProgressView().controlSize(.small).tint(isPlayingThis ? Theme.onAccent : Theme.accentText)
                        } else {
                            Image(systemName: isPlayingThis ? "stop.fill" : "play.fill")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(isPlayingThis ? Theme.onAccent : accent)
                                .offset(x: isPlayingThis ? 0 : 1)
                        }
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(phrase.text)
                            .font(.system(.headline, design: .serif).weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .multilineTextAlignment(.leading)
                        Text(isPlayingThis ? "\(phrase.category) · Speaking…" : phrase.category)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(isPlayingThis ? Theme.accentText : Theme.textSecondary)
                    }
                    Spacer(minLength: 4)
                    if isPlayingThis {
                        MiniVoiceWaveform(seed: phrase.text, isActive: true, isPlaying: true)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isLoading ? "Generating \(phrase.text)" : (isPlayingThis ? "Stop \(phrase.text)" : "Speak \(phrase.text)"))
        }
        .overlay(
            RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .strokeBorder(isPlayingThis ? accent.opacity(0.65) : .clear, lineWidth: 1.5)
        )
        .contextMenu {
            Button(role: .destructive) {
                phraseToDelete = phrase
            } label: {
                Label("Delete phrase", systemImage: "trash")
            }
        }
        .accessibilityAction(named: "Delete phrase") {
            phraseToDelete = phrase
        }
    }

    private func addPhraseSheet(accent: Color) -> some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    TextField("Phrase to speak", text: $newText, axis: .vertical)
                        .lineLimit(2...4)
                        .accessibilityLabel("Phrase to speak")
                        .paperField()
                    let trimmedCount = newText.trimmingCharacters(in: .whitespacesAndNewlines).count
                    Text("\(trimmedCount)/\(PhraseStore.maxCharacters)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(trimmedCount > PhraseStore.maxCharacters ? Theme.danger : Theme.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    TextField("Category (e.g. Greetings, Work)", text: $newCategory)
                        .accessibilityLabel("Category")
                        .paperField()
                    PrimaryButton(
                        title: "Save phrase",
                        systemImage: "plus.circle.fill",
                        isEnabled: trimmedCount > 0 && trimmedCount <= PhraseStore.maxCharacters
                    ) {
                        // Blocked store (loadFailed): keep the sheet
                        // and the typed text instead of discarding it.
                        guard !store.loadFailed else {
                            store.add(text: newText, category: newCategory)
                            return
                        }
                        store.add(text: newText, category: newCategory)
                        selectedCategory = nil
                        newText = ""
                        newCategory = "Everyday"
                        showAddSheet = false
                    }
                    Spacer()
                }
                .padding(20)
                }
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
        // Blocked store: do not stop playback/remove files for a
        // delete that will be refused.
        guard !store.loadFailed else {
            store.delete(phrase)
            errorMessage = store.errorMessage
            return
        }
        let key = "phrase-\(phrase.id.uuidString)"
        if speakingID == phrase.id {
            speakGeneration += 1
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
        if store.phrases.contains(where: { $0.id == phrase.id }) {
            errorMessage = "That phrase could not be deleted. Try again."
        }
        if let selectedCategory, !store.categories.contains(selectedCategory) {
            self.selectedCategory = nil
        }
    }

    private func speak(_ phrase: SavedPhrase) {
        let key = "phrase-\(phrase.id.uuidString)"
        if speakingID == phrase.id {
            speakGeneration += 1
            speakTask?.cancel()
            speakTask = nil
            speakingID = nil
            return
        }
        if appState.player.playingKey == key {
            if appState.player.isPlaying {
                appState.player.stop(persistPosition: false)
            } else {
                appState.player.resume()
            }
            return
        }
        speakGeneration += 1
            speakTask?.cancel()
        speakingID = phrase.id
        errorMessage = nil
        let targetID = phrase.id
        let voice = appState.selectedVoice
        let generation = speakGeneration
        speakTask = Task {
            defer {
                if generation == speakGeneration, speakingID == targetID {
                    speakingID = nil
                }
            }
            do {
                let wav = try await appState.engine.synthesize(text: phrase.text, voice: voice)
                try Task.checkCancellation()
                // Same-phrase restart reuses the ID; generation decides.
                guard generation == speakGeneration, speakingID == targetID,
                      store.phrases.contains(where: { $0.id == targetID }) else { return }
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("phrase-\(targetID.uuidString).wav")
                try wav.write(to: url, options: .atomic)
                appState.player.play(url: url, key: key, title: phrase.text, text: phrase.text)
            } catch is CancellationError {
                return
            } catch {
                if generation == speakGeneration, speakingID == targetID {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}
