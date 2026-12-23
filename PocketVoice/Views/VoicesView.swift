import SwiftUI

struct VoicesView: View {
    @Environment(AppState.self) private var appState
    @State private var previewingKey: String?
    @State private var previewTask: Task<Void, Never>?
    @State private var errorMessage: String?
    @State private var voiceToDelete: VoiceProfile?

    private let previewSentence = "Hello! This is how I sound reading your text aloud."

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        if let errorMessage {
                            ErrorBanner(message: errorMessage)
                        }

                        if !appState.voiceStore.favouriteVoices.isEmpty {
                            SectionTitle(
                                title: "Favourites",
                                subtitle: "Your starred voices, ready to use."
                            )
                            ForEach(appState.voiceStore.favouriteVoices) { voice in
                                voiceCard(voice)
                            }
                        }

                        SectionTitle(
                            title: "My cloned voices",
                            subtitle: appState.voiceStore.clonedVoices.isEmpty
                                ? "Clone your voice in the Clone tab."
                                : "Stored only on this phone."
                        )
                        if appState.voiceStore.clonedVoices.isEmpty {
                            Card {
                                VStack(spacing: 12) {
                                    EmptyStateView(
                                        systemImage: "person.wave.2.fill",
                                        title: "No cloned voices yet",
                                        message: "Record 5–10 seconds in the Clone tab and your voice will appear here."
                                    )
                                    Button("Clone a voice") {
                                        appState.selectedTab = .clone
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(Theme.accent)
                                    .padding(.bottom, 12)
                                }
                            }
                        } else {
                            ForEach(appState.voiceStore.clonedVoices) { voice in
                                voiceCard(voice)
                            }
                        }

                        PhraseBoardView()

                        SectionTitle(
                            title: "Preset voices",
                            subtitle: "English voices included with Pocket TTS."
                        )
                        ForEach(PresetVoices.all) { voice in
                            voiceCard(voice)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
                    .padding(.bottom, 24)
                }
            }
            .navigationTitle("Voices")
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
        }
        return dir.appendingPathComponent("\(key).wav")
    }

    private func voiceCard(_ voice: VoiceProfile) -> some View {
        let selected = appState.isSelected(voice)
        let key = previewKey(for: voice)
        let isPlayingThis = appState.player.isPlaying && appState.player.playingKey == key
        let isLoadingThis = previewingKey == key
        return Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    VoiceAvatar(name: voice.name, isCloned: voice.isCloned)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(voice.name)
                            .font(.system(.headline, design: .rounded))
                            .lineLimit(2)
                        Text(voice.isCloned ? "Cloned · on-device" : "Preset · English")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        appState.voiceStore.toggleFavourite(voice)
                    } label: {
                        Image(systemName: appState.voiceStore.isFavourite(voice)
                              ? "star.fill" : "star")
                            .font(.title3)
                            .foregroundStyle(appState.voiceStore.isFavourite(voice)
                                             ? Color.yellow : Color.secondary)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(appState.voiceStore.isFavourite(voice)
                        ? "Remove \(voice.name) from favourites"
                        : "Add \(voice.name) to favourites")
                }

                HStack(spacing: 10) {
                    Button {
                        startPreview(voice, key: key)
                    } label: {
                        HStack(spacing: 6) {
                            if isLoadingThis {
                                ProgressView().controlSize(.small)
                                Text("Loading…")
                            } else {
                                Image(systemName: isPlayingThis ? "stop.circle.fill" : "play.circle.fill")
                                Text(isPlayingThis ? "Stop" : "Preview")
                            }
                        }
                        .font(.subheadline.weight(.medium))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .foregroundStyle(Theme.accent)
                    .accessibilityLabel(isLoadingThis ? "Cancel preview for \(voice.name)" : (isPlayingThis ? "Stop preview for \(voice.name)" : "Preview \(voice.name)"))

                    Spacer()

                    if selected {
                        Label("Active", systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.green)
                    } else {
                        Button("Use") {
                            appState.select(voice)
                        }
                        .buttonStyle(.bordered)
                        .tint(Theme.accent)
                        .accessibilityLabel("Use \(voice.name) as the active voice")
                    }

                    if voice.isCloned {
                        Button(role: .destructive) {
                            voiceToDelete = voice
                        } label: {
                            Image(systemName: "trash")
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Delete \(voice.name)")
                    }
                }
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .stroke(selected ? Theme.accent.opacity(0.6) : Color.clear, lineWidth: 1.5)
        )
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
