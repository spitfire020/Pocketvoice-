import SwiftUI

struct VoicesView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme

    enum Segment: String, CaseIterable {
        case voices = "Voices"
        case phrases = "Phrases"
    }

    @State private var segment: Segment = .voices
    @State private var searchText = ""
    @State private var previewingKey: String?
    @State private var previewTask: Task<Void, Never>?
    @State private var errorMessage: String?
    @State private var voiceToDelete: VoiceProfile?

    private let previewSentence = "Hello! This is how I sound reading your text aloud."

    private var filteredCloned: [VoiceProfile] {
        filterVoices(appState.voiceStore.clonedVoices)
    }

    private var filteredFavourites: [VoiceProfile] {
        filterVoices(appState.voiceStore.favouriteVoices)
    }

    private var filteredPresets: [VoiceProfile] {
        filterVoices(PresetVoices.all)
    }

    private func filterVoices(_ voices: [VoiceProfile]) -> [VoiceProfile] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return voices }
        return voices.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        Picker("Section", selection: $segment) {
                            ForEach(Segment.allCases, id: \.self) { option in
                                Text(option.rawValue).tag(option)
                            }
                        }
                        .pickerStyle(.segmented)
                        .sensoryFeedback(.selection, trigger: segment)
                        .accessibilityLabel("Switch between voices and phrase board")

                        if let errorMessage {
                            ErrorBanner(message: errorMessage)
                        }

                        if segment == .phrases {
                            PhraseBoardView()
                                .transition(.opacity)
                        } else {
                            if !filteredFavourites.isEmpty {
                                SectionTitle(
                                    title: "Favourites",
                                    subtitle: "Your starred voices, ready to use."
                                )
                                .padding(.top, 4)
                                ForEach(filteredFavourites) { voice in
                                    voiceCard(voice, accent: accent)
                                }
                            }

                            SectionTitle(
                                title: "My cloned voices",
                                subtitle: appState.voiceStore.clonedVoices.isEmpty
                                    ? "Clone your voice in the Clone tab."
                                    : "Stored privately on this phone."
                            )
                            .padding(.top, 4)

                            if appState.voiceStore.clonedVoices.isEmpty && searchText.isEmpty {
                                Card(style: .subtle) {
                                    VStack(spacing: 12) {
                                        EmptyStateView(
                                            systemImage: "person.wave.2.fill",
                                            title: "No cloned voices yet",
                                            message: "Record 5–10 seconds in the Clone tab to create a private voice on-device."
                                        )
                                        PrimaryButton(
                                            title: "Clone a voice",
                                            systemImage: "mic.fill"
                                        ) {
                                            appState.selectedTab = .clone
                                        }
                                        .frame(maxWidth: 220)
                                        .padding(.bottom, 8)
                                    }
                                }
                            } else if filteredCloned.isEmpty && !searchText.isEmpty {
                                Text("No cloned voices match “\(searchText)”.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                ForEach(filteredCloned) { voice in
                                    voiceCard(voice, accent: accent)
                                }
                            }

                            SectionTitle(
                                title: "Preset voices",
                                subtitle: "\(PresetVoices.all.count) English voices included with Pocket TTS."
                            )
                            .padding(.top, 6)

                            if filteredPresets.isEmpty {
                                Text("No preset voices match “\(searchText)”.")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .padding(.vertical, 8)
                            } else {
                                ForEach(filteredPresets) { voice in
                                    voiceCard(voice, accent: accent)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                    .animation(.easeInOut(duration: 0.2), value: segment)
                }
            }
            .navigationTitle(segment == .voices ? "Voices" : "Phrases")
            .searchable(text: $searchText, prompt: "Search voices")
            .scrollDismissesKeyboard(.interactively)
            .onDisappear {
                previewTask?.cancel()
                previewTask = nil
                previewingKey = nil
            }
            .confirmationDialog(
                "Delete this cloned voice?",
                isPresented: Binding(
                    get: { voiceToDelete != nil },
                    set: { if !$0 { voiceToDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Delete voice and its clips", role: .destructive) {
                    if let voiceToDelete {
                        let clipsToDelete = appState.libraryStore.clips.filter { $0.voiceID == voiceToDelete.id }
                        for clip in clipsToDelete {
                            appState.deleteClip(clip)
                        }
                    }
                    deleteVoice()
                }
                Button("Delete voice only", role: .destructive) { deleteVoice() }
                Button("Cancel", role: .cancel) { voiceToDelete = nil }
            } message: {
                Text("The reference recording and cloned voice data will be removed from this phone.")
            }
        }
    }

    private func deleteVoice() {
        if let voiceToDelete {
            let key = previewKey(for: voiceToDelete)
            if previewingKey == key {
                previewTask?.cancel()
                previewTask = nil
                previewingKey = nil
            }
            if appState.player.playingKey == key { appState.player.stop() }
            let cacheURL = previewCacheURL(for: key, createDirectory: false)
            if FileManager.default.fileExists(atPath: cacheURL.path) {
                try? FileManager.default.removeItem(at: cacheURL)
            }
            if appState.isSelected(voiceToDelete) { appState.select(PresetVoices.defaultVoice) }
            appState.voiceStore.delete(voiceToDelete)
        }
        voiceToDelete = nil
    }

    private func previewKey(for voice: VoiceProfile) -> String {
        "voice-preview-\(voice.presetID ?? voice.id.uuidString)"
    }

    private func previewCacheURL(for key: String, createDirectory: Bool = true) -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = caches.appendingPathComponent("VoicePreviews", isDirectory: true)
        if createDirectory {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            AppDirectories.excludeFromBackup(dir)
        }
        return dir.appendingPathComponent("\(key).wav")
    }

    private func voiceCard(_ voice: VoiceProfile, accent: Color) -> some View {
        let selected = appState.isSelected(voice)
        let key = previewKey(for: voice)
        let isPlayingThis = appState.player.isPlaying && appState.player.playingKey == key
        let isLoadingThis = previewingKey == key
        let isFav = appState.voiceStore.isFavourite(voice)

        return Card(style: selected ? .hero : .standard, padding: 12) {
            HStack(spacing: 12) {
                VoiceAvatar(name: voice.name, size: 44, isCloned: voice.isCloned)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(voice.name)
                            .font(.system(.headline, design: .rounded).weight(.semibold))
                            .lineLimit(1)
                        if selected {
                            StatusPill(title: "Active", systemImage: "checkmark", tint: Theme.success(for: colorScheme))
                        }
                    }
                    Text(voice.isCloned ? "Cloned · on-device" : "Preset · English")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 4)

                Button {
                    startPreview(voice, key: key)
                } label: {
                    ZStack {
                        Circle()
                            .fill(accent.opacity(colorScheme == .dark ? 0.18 : 0.11))
                            .frame(width: 38, height: 38)
                        if isLoadingThis {
                            ProgressView().controlSize(.small).tint(accent)
                        } else {
                            Image(systemName: isPlayingThis ? "stop.fill" : "play.fill")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(accent)
                        }
                    }
                    .frame(minWidth: 40, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isLoadingThis ? "Cancel preview for \(voice.name)" : (isPlayingThis ? "Stop preview for \(voice.name)" : "Preview \(voice.name)"))

                Button {
                    appState.voiceStore.toggleFavourite(voice)
                } label: {
                    Image(systemName: isFav ? "star.fill" : "star")
                        .font(.body)
                        .foregroundStyle(isFav ? Color.yellow : Color.secondary)
                        .frame(width: 32, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .sensoryFeedback(.selection, trigger: isFav)
                .accessibilityLabel(isFav ? "Remove \(voice.name) from favourites" : "Add \(voice.name) to favourites")

                if !selected {
                    Button {
                        appState.select(voice)
                    } label: {
                        Text("Use")
                            .foregroundStyle(Theme.palette.primaryButtonForeground(for: colorScheme))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(accent)
                    .accessibilityLabel("Use \(voice.name) as the active voice")
                }
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .strokeBorder(selected ? accent.opacity(0.65) : Color.clear, lineWidth: 1.5)
        )
        .contentShape(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
        .onTapGesture {
            if !selected {
                appState.select(voice)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityAction(named: Text(selected ? "Selected" : "Use \(voice.name)")) {
            if !selected {
                appState.select(voice)
            }
        }
        .contextMenu {
            Button {
                appState.select(voice)
            } label: {
                Label("Use voice", systemImage: "checkmark.circle")
            }
            Button {
                startPreview(voice, key: key)
            } label: {
                Label(isPlayingThis ? "Stop preview" : "Preview voice", systemImage: isPlayingThis ? "stop.circle" : "play.circle")
            }
            Button {
                appState.voiceStore.toggleFavourite(voice)
            } label: {
                Label(isFav ? "Unfavourite" : "Favourite", systemImage: isFav ? "star.slash" : "star")
            }
            if voice.isCloned {
                Button(role: .destructive) {
                    voiceToDelete = voice
                } label: {
                    Label("Delete voice", systemImage: "trash")
                }
            }
        }
    }

    private func startPreview(_ voice: VoiceProfile, key: String) {
        let wasSynthesizingSame = previewingKey == key
        previewTask?.cancel()
        previewTask = nil
        if wasSynthesizingSame {
            previewingKey = nil
            return
        }
        if appState.player.isPlaying && appState.player.playingKey == key {
            previewingKey = nil
            appState.player.stop()
            return
        }
        errorMessage = nil
        let cachedURL = previewCacheURL(for: key)
        if FileManager.default.fileExists(atPath: cachedURL.path) {
            appState.player.play(url: cachedURL, key: key, title: "\(voice.name) preview", text: previewSentence)
            return
        }
        previewingKey = key
        previewTask = Task {
            await preview(voice, key: key, cacheURL: cachedURL)
        }
    }

    private func preview(_ voice: VoiceProfile, key: String, cacheURL: URL) async {
        defer {
            if previewingKey == key {
                previewingKey = nil
            }
        }
        do {
            let wavData = try await appState.engine.synthesize(text: previewSentence, voice: voice)
            try Task.checkCancellation()
            guard previewingKey == key else { return }
            if voice.isCloned && !appState.voiceStore.clonedVoices.contains(where: { $0.id == voice.id }) {
                return
            }
            try wavData.write(to: cacheURL, options: .atomic)
            appState.player.play(url: cacheURL, key: key, title: "\(voice.name) preview", text: previewSentence)
        } catch is CancellationError {
            return
        } catch {
            if previewingKey == key {
                errorMessage = TTSEngine.friendlyMessage(for: error)
            }
        }
    }
}
