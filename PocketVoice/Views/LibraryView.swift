import SwiftUI
import UniformTypeIdentifiers

/// Saved clips for offline listening. Generation is on-device, so "offline"
/// here is explicit storage management: downloaded clips are WAV files in
/// the app's Documents folder, badged and counted, and play with no network.
struct LibraryView: View {
    @EnvironmentObject private var appState: AppState

    enum Filter: String, CaseIterable {
        case all = "All"
        case offline = "Offline"
        case favourites = "Favourites"
    }

    enum SortOrder: String, CaseIterable {
        case newest = "Newest first"
        case oldest = "Oldest first"
        case title = "Title"
        case longest = "Longest first"
    }

    @State private var filter: Filter = .all
    @State private var sortOrder: SortOrder = .newest
    @State private var searchText = ""
    @State private var clipToRename: LibraryClip?
    @State private var renameText = ""
    @State private var clipToExport: LibraryClip?
    @State private var regeneratingID: UUID?
    @State private var errorMessage: String?

    private var visibleClips: [LibraryClip] {
        var clips = appState.libraryStore.clips
        switch filter {
        case .all: break
        case .offline: clips = clips.filter(\.isDownloaded)
        case .favourites: clips = clips.filter(\.isFavourite)
        }
        if !searchText.isEmpty {
            clips = clips.filter {
                $0.displayTitle.localizedCaseInsensitiveContains(searchText)
                    || $0.text.localizedCaseInsensitiveContains(searchText)
                    || $0.voiceName.localizedCaseInsensitiveContains(searchText)
            }
        }
        switch sortOrder {
        case .newest: clips.sort { $0.createdAt > $1.createdAt }
        case .oldest: clips.sort { $0.createdAt < $1.createdAt }
        case .title: clips.sort { $0.displayTitle.localizedCaseInsensitiveCompare($1.displayTitle) == .orderedAscending }
        case .longest: clips.sort { ($0.durationSeconds ?? 0) > ($1.durationSeconds ?? 0) }
        }
        return clips
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        storageCard

                        Picker("Filter", selection: $filter) {
                            ForEach(Filter.allCases, id: \.self) { option in
                                Text(option.rawValue).tag(option)
                            }
                        }
                        .pickerStyle(.segmented)
                        .accessibilityLabel("Library filter")

                        if let errorMessage {
                            ErrorBanner(message: errorMessage)
                        }

                        if visibleClips.isEmpty {
                            Card {
                                EmptyStateView(
                                    systemImage: filter == .favourites ? "star.fill" : "folder.fill",
                                    title: emptyTitle,
                                    message: emptyMessage
                                )
                            }
                        } else {
                            ForEach(visibleClips) { clip in
                                clipCard(clip)
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
                    .padding(.bottom, 96)
                }
            }
            .navigationTitle("Library")
            .searchable(text: $searchText, prompt: "Search clips")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("Sort by", selection: $sortOrder) {
                            ForEach(SortOrder.allCases, id: \.self) { option in
                                Text(option.rawValue).tag(option)
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down")
                    }
                    .accessibilityLabel("Sort clips")
                }
            }
            .alert("Rename clip", isPresented: Binding(
                get: { clipToRename != nil },
                set: { if !$0 { clipToRename = nil } }
            )) {
                TextField("Title", text: $renameText)
                Button("Save") {
                    if let clipToRename {
                        appState.libraryStore.rename(clipToRename, to: renameText)
                    }
                    clipToRename = nil
                }
                Button("Cancel", role: .cancel) { clipToRename = nil }
            }
            .fileExporter(
                isPresented: Binding(
                    get: { clipToExport != nil },
                    set: { if !$0 { clipToExport = nil } }
                ),
                document: clipToExport.map { WAVFileDocument(url: appState.libraryStore.url(for: $0)) },
                contentType: .wav,
                defaultFilename: clipToExport?.displayTitle ?? "PocketVoice clip"
            ) { _ in
                clipToExport = nil
            }
        }
    }

    private var emptyTitle: String {
        switch filter {
        case .all: return "Nothing saved yet"
        case .offline: return "No offline clips"
        case .favourites: return "No favourites yet"
        }
    }

    private var emptyMessage: String {
        switch filter {
        case .all: return "Generate speech in Speak, then save it here for offline listening."
        case .offline: return "Clips you save for offline listening will appear here and play with no network."
        case .favourites: return "Tap the star on a clip to keep it here."
        }
    }

    private var storageCard: some View {
        Card {
            HStack(spacing: 12) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.title2)
                    .foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Offline listening")
                        .font(.system(.headline, design: .rounded))
                    Text("\(appState.libraryStore.clips.filter(\.isDownloaded).count) clips downloaded · \(formattedBytes(appState.libraryStore.downloadedBytes)) on this phone. Once the model is downloaded, the whole app works offline.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
        }
    }

    private func clipCard(_ clip: LibraryClip) -> some View {
        let url = appState.libraryStore.url(for: clip)
        let isCurrent = appState.player.playingKey == clip.id.uuidString
        return Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 12) {
                    VoiceAvatar(name: clip.voiceName, size: 42)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(clip.displayTitle)
                            .font(.system(.headline, design: .rounded))
                            .lineLimit(2)
                        Text(clipMeta(clip))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer()
                    Button {
                        appState.libraryStore.toggleFavourite(clip)
                    } label: {
                        Image(systemName: clip.isFavourite ? "star.fill" : "star")
                            .foregroundStyle(clip.isFavourite ? .yellow : .secondary)
                    }
                    .accessibilityLabel(clip.isFavourite ? "Remove from favourites" : "Add to favourites")
                }

                if isCurrent && appState.player.isPlaying {
                    WaveformView(isActive: true, barCount: 24)
                        .frame(maxWidth: .infinity)
                        .transition(.opacity)
                }

                HStack(spacing: 8) {
                    if clip.isDownloaded {
                        Label("Offline", systemImage: "arrow.down.circle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.green.opacity(0.12), in: Capsule())
                    } else {
                        Label("Not downloaded", systemImage: "icloud.slash")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.secondary.opacity(0.12), in: Capsule())
                    }
                    if clip.lastPosition > 5 && clip.isDownloaded {
                        Text("Resume at \(timeString(clip.lastPosition))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(formattedBytes(appState.libraryStore.fileSize(of: clip)))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 10) {
                    if clip.isDownloaded {
                        Button {
                            appState.player.toggle(
                                url: url,
                                key: clip.id.uuidString,
                                title: clip.displayTitle,
                                subtitle: clip.voiceName,
                                startAt: clip.lastPosition
                            )
                            Task { await fillDurationIfNeeded(clip) }
                        } label: {
                            Label(
                                isCurrent && appState.player.isPlaying ? "Pause" : "Play",
                                systemImage: isCurrent && appState.player.isPlaying ? "pause.fill" : "play.fill"
                            )
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.accent)
                    } else {
                        Button {
                            Task { await regenerate(clip) }
                        } label: {
                            if regeneratingID == clip.id {
                                ProgressView()
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                            } else {
                                Label("Download again", systemImage: "arrow.down.circle")
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.accent)
                        .disabled(regeneratingID != nil)
                    }

                    Menu {
                        if clip.isDownloaded {
                            Button {
                                appState.player.playNext(.init(
                                    url: url,
                                    key: clip.id.uuidString,
                                    title: clip.displayTitle,
                                    subtitle: clip.voiceName
                                ))
                            } label: {
                                Label("Play next", systemImage: "text.line.first.and.arrowtriangle.forward")
                            }
                            Button {
                                appState.player.enqueue(.init(
                                    url: url,
                                    key: clip.id.uuidString,
                                    title: clip.displayTitle,
                                    subtitle: clip.voiceName
                                ))
                            } label: {
                                Label("Add to queue", systemImage: "list.bullet")
                            }
                            ShareLink(item: url) {
                                Label("Share audio", systemImage: "square.and.arrow.up")
                            }
                            Button {
                                clipToExport = clip
                            } label: {
                                Label("Save to Files", systemImage: "folder")
                            }
                        }
                        Button {
                            renameText = clip.displayTitle
                            clipToRename = clip
                        } label: {
                            Label("Rename", systemImage: "pencil")
                        }
                        if clip.isDownloaded {
                            Button(role: .destructive) {
                                if isCurrent { appState.player.stop() }
                                appState.libraryStore.deleteDownload(clip)
                            } label: {
                                Label("Delete downloaded copy", systemImage: "arrow.down.circle.dotted")
                            }
                        }
                        Button(role: .destructive) {
                            if isCurrent { appState.player.stop() }
                            appState.libraryStore.delete(clip)
                        } label: {
                            Label("Delete clip", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.title3)
                            .foregroundStyle(Theme.accent)
                            .padding(.horizontal, 6)
                    }
                    .accessibilityLabel("More actions for \(clip.displayTitle)")
                }
            }
        }
        .animation(.easeInOut(duration: 0.25), value: isCurrent)
    }

    private func clipMeta(_ clip: LibraryClip) -> String {
        var parts = [clip.voiceName, clip.createdAt.formatted(date: .abbreviated, time: .shortened)]
        if let duration = clip.durationSeconds {
            parts.append(timeString(duration))
        }
        if let sourceURL = clip.sourceURL, let host = URL(string: sourceURL)?.host {
            parts.append(host)
        }
        return parts.joined(separator: " · ")
    }

    private func fillDurationIfNeeded(_ clip: LibraryClip) async {
        guard clip.durationSeconds == nil,
              let seconds = await audioDuration(of: appState.libraryStore.url(for: clip)) else {
            return
        }
        appState.libraryStore.setDuration(clip, seconds: seconds)
    }

    /// Regenerates a deleted download from the stored text and voice.
    private func regenerate(_ clip: LibraryClip) async {
        errorMessage = nil
        regeneratingID = clip.id
        defer { regeneratingID = nil }
        let voice = appState.voiceStore.allVoices.first(where: { $0.name == clip.voiceName })
            ?? PresetVoices.defaultVoice
        do {
            let wavData = try await appState.engine.synthesizeLong(text: clip.text, voice: voice) { _, _ in }
            try appState.libraryStore.restoreDownload(clip, wavData: wavData)
        } catch {
            errorMessage = "Couldn't regenerate this clip: \(error.localizedDescription)"
        }
    }

    private func formattedBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func timeString(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// FileDocument wrapper so clips can be saved to Files via fileExporter.
struct WAVFileDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.wav] }

    var data: Data

    init(url: URL) {
        data = (try? Data(contentsOf: url)) ?? Data()
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
