import SwiftUI

struct VoicesView: View {
    @Environment(AppState.self) private var appState

    enum Segment: String, CaseIterable {
        case voices = "Voices"
        case phrases = "Phrases"
    }

    @State private var segment: Segment = .voices
    @State private var voiceToDelete: VoiceProfile?

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        PageHeader(eyebrow: segment == .voices
                                       ? "Pocket Reader · Your voices" : "Pocket Reader · Quick phrases",
                                   title: segment == .voices ? "Voices" : "Phrases",
                                   showAppearanceToggle: true)
                        PaperSegmentedPicker(
                            options: Segment.allCases.map {
                                (value: $0, title: $0.rawValue, systemImage: String?.none)
                            },
                            selection: $segment)
                        .accessibilityLabel("Switch between voices and phrase board")

                        if segment == .phrases {
                            PhraseBoardView()
                                .transition(.opacity)
                        } else {
                            VoicePickerGrid(
                                selected: appState.selectedVoice,
                                onSelect: { voice in
                                    appState.select(voice)
                                },
                                onAddCustom: {
                                    appState.selectedTab = .clone
                                },
                                onDelete: { voice in
                                    voiceToDelete = voice
                                },
                                showsTitle: false
                            )
                        }
                    }
                    .padding(.horizontal, Theme.screenMargin)
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                    .animation(.easeInOut(duration: 0.2), value: segment)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .navigationTitle(segment == .voices ? "Voices" : "Phrases")
            .toolbar(.hidden, for: .navigationBar)
            .confirmationDialog(
                "Delete this cloned voice?",
                isPresented: Binding(
                    get: { voiceToDelete != nil },
                    set: { if !$0 { voiceToDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button(deleteClipsTitle, role: .destructive) {
                    if let voiceToDelete {
                        let clipsToDelete = appState.libraryStore.clips.filter { $0.voiceID == voiceToDelete.id }
                        for clip in clipsToDelete {
                            appState.deleteClip(clip)
                        }
                    }
                    deleteVoice()
                }
                if deleteClipCount > 0 {
                    Button("Delete voice only", role: .destructive) { deleteVoice() }
                }
                Button("Cancel", role: .cancel) { voiceToDelete = nil }
            } message: {
                Text(deleteMessage)
            }
        }
    }

    private var deleteClipCount: Int {
        guard let voiceToDelete else { return 0 }
        return appState.libraryStore.clips.filter { $0.voiceID == voiceToDelete.id }.count
    }

    private var deleteClipsTitle: String {
        deleteClipCount == 0 ? "Delete voice"
            : "Delete voice and \(deleteClipCount) \(deleteClipCount == 1 ? "clip" : "clips")"
    }

    private var deleteMessage: String {
        deleteClipCount == 0
            ? "The reference recording and cloned voice data will be removed from this phone."
            : "The reference recording, cloned voice data and \(deleteClipCount) saved \(deleteClipCount == 1 ? "clip" : "clips") will be removed from this phone."
    }

    private func deleteVoice() {
        if let voiceToDelete {
            let key = "voice-preview-\(voiceToDelete.id.uuidString)"
            if appState.player.playingKey == key { appState.player.stop() }
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            let cacheURL = caches
                .appendingPathComponent("VoicePreviews", isDirectory: true)
                .appendingPathComponent("\(key).wav")
            if FileManager.default.fileExists(atPath: cacheURL.path) {
                try? FileManager.default.removeItem(at: cacheURL)
            }
            if appState.isSelected(voiceToDelete) { appState.select(PresetVoices.defaultVoice) }
            appState.voiceStore.delete(voiceToDelete)
        }
        voiceToDelete = nil
    }
}
