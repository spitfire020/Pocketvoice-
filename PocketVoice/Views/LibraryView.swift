import SwiftUI
import UniformTypeIdentifiers

/// Saved clips for offline listening. Generation is on-device, so "offline"
/// here is explicit storage management: downloaded clips are WAV files in
/// the app's Documents folder, badged and counted, and play with no network.
struct LibraryView: View {
    @Environment(AppState.self) private var appState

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
    @State private var clipToDelete: LibraryClip?
    @State private var errorMessage: String?
    @State private var noticeMessage: String?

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
                    || ($0.sourceTitle?.localizedCaseInsensitiveContains(searchText) ?? false)
                    || ($0.sourceURL?.localizedCaseInsensitiveContains(searchText) ?? false)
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
                    LazyVStack(alignment: .leading, spacing: 16) {
                        storageCard

                        Picker("Filter", selection: $filter) {
                            ForEach(Filter.allCases, id: \.self) { option in
                                Text(option.rawValue).tag(option)
                            }
                        }
                        .pickerStyle(.segmented)
                        .accessibilityLabel("Library filter")

                        if let noticeMessage {
                            HStack(spacing: 10) {
                                Image(systemName: "info.circle.fill")
                                    .foregroundStyle(Theme.accent)
                                Text(noticeMessage)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button {
                                    self.noticeMessage = nil
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                        .frame(minWidth: 44, minHeight: 44)
                                        .contentShape(Rectangle())
                                }
                                .accessibilityLabel("Dismiss notice")
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Theme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                        }

                        if let errorMessage {
                            ErrorBanner(message: errorMessage)
                        }

                        if visibleClips.isEmpty {
                            Card {
                                VStack(spacing: 12) {
                                    EmptyStateView(
                                        systemImage: !searchText.isEmpty ? "magnifyingglass" : (filter == .favourites ? "star.fill" : "folder.fill"),
                                        title: emptyTitle,
                                        message: emptyMessage
                                    )
                                    if filter != .all || !searchText.isEmpty {
                                        Button("Show all clips") {
                                            filter = .all
                                            searchText = ""
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .tint(Theme.accent)
                                        .padding(.bottom, 12)
                                    } else {
                                        Button("Generate speech") {
                                            appState.selectedTab = .speak
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .tint(Theme.accent)
                                        .padding(.bottom, 12)
                                    }
                                }
                            }
                        } else {
                            ForEach(visibleClips) { clip in
                                clipCard(clip)
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
                    .padding(.bottom, 24)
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
            .confirmationDialog(
                "Delete this clip?",
                isPresented: Binding(
                    get: { clipToDelete != nil },
                    set: { if !$0 { clipToDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Delete clip", role: .destructive) {
                    if let clipToDelete {
                        appState.deleteClip(clipToDelete)
                    }
                    clipToDelete = nil
                }
                Button("Cancel", role: .cancel) { clipToDelete = nil }
            } message: {
                Text("This removes the saved text and offline audio from your library.")
            }
            .fileExporter(
                isPresented: Binding(
                    get: { clipToExport != nil },
                    set: { if !$0 { clipToExport = nil } }
                ),
                document: clipToExport.map { WAVFileDocument(url: appState.libraryStore.url(for: $0)) },
                contentType: clipToExport?.filename.lowercased().hasSuffix(".m4a") == true ? .mpeg4Audio : .wav,
                defaultFilename: sanitizedFilename(clipToExport?.displayTitle ?? "PocketVoice clip")
            ) { result in
                if case .failure(let error) = result {
                    errorMessage = "Could not save file: \(error.localizedDescription)"
                }
                clipToExport = nil
            }
        }
    }

    private var emptyTitle: String {
        if !searchText.isEmpty { return "No matching clips" }
        switch filter {
        case .all: return "Nothing saved yet"
        case .offline: return "No offline clips"
        case .favourites: return "No favourites yet"
        }
    }

    private var emptyMessage: String {
        if !searchText.isEmpty { return "Try a different search term or clear your filter." }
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
        let isConverting = appState.libraryStore.convertingIDs.contains(clip.id)
        let isRegenerating = regeneratingID == clip.id
        let isBusy = isConverting || isRegenerating
        return Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 12) {
                    VoiceAvatar(name: clip.voiceName, size: 42, isCloned: clip.voiceID != nil)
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
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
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
                    if clip.lastPosition > 1 && clip.isDownloaded {
                        Text("Resume at \(timeString(clip.lastPosition))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let size = appState.libraryStore.fileSize(of: clip) {
                        Text(formattedBytes(size))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                if clip.isDownloaded, clip.lastPosition > 1, let duration = clip.durationSeconds, duration > 0 {
                    ProgressView(value: min(clip.lastPosition, duration), total: duration)
                        .tint(Theme.accent)
                        .accessibilityLabel("Playback progress \(Int((min(clip.lastPosition, duration) / duration * 100).rounded())) percent")
                }

                HStack(spacing: 10) {
                    if clip.isDownloaded {
                        Button {
                            appState.player.toggle(
                                url: url,
                                key: clip.id.uuidString,
                                title: clip.displayTitle,
                                subtitle: clip.voiceName,
                                startAt: clip.lastPosition,
                                text: clip.text,
                                preferredRate: clip.preferredRate
                            )
                            Task { await fillDurationIfNeeded(clip) }
                        } label: {
                            if isConverting {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.small)
                                    Text("Converting…")
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                            } else {
                                Label(
                                    isCurrent && appState.player.isPlaying ? "Pause" : "Play",
                                    systemImage: isCurrent && appState.player.isPlaying ? "pause.fill" : "play.fill"
                                )
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.accent)
                        .disabled(isConverting)
                    } else {
                        Button {
                            Task { await regenerate(clip) }
                        } label: {
                            if isRegenerating {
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
                                    subtitle: clip.voiceName,
                                    text: clip.text,
                                    preferredRate: clip.preferredRate
                                ))
                            } label: {
                                Label("Play next", systemImage: "text.line.first.and.arrowtriangle.forward")
                            }
                            .disabled(isBusy)
                            Button {
                                appState.player.enqueue(.init(
                                    url: url,
                                    key: clip.id.uuidString,
                                    title: clip.displayTitle,
                                    subtitle: clip.voiceName,
                                    text: clip.text,
                                    preferredRate: clip.preferredRate
                                ))
                            } label: {
                                Label("Add to queue", systemImage: "list.bullet")
                            }
                            .disabled(isBusy)
                            ShareLink(item: url) {
                                Label("Share audio", systemImage: "square.and.arrow.up")
                            }
                            .disabled(isBusy)
                            if clip.filename.lowercased().hasSuffix(".wav") {
                                Button {
                                    errorMessage = nil
                                    noticeMessage = nil
                                    Task {
                                        do {
                                            try await appState.convertClipToM4A(clip)
                                            noticeMessage = "Converted to compact M4A."
                                        } catch {
                                            errorMessage = "M4A conversion failed: \(error.localizedDescription)"
                                        }
                                    }
                                } label: {
                                    Label(isConverting ? "Converting…" : "Convert to M4A (compact)", systemImage: "arrow.down.circle")
                                }
                                .disabled(isBusy)
                            }
                            Button {
                                clipToExport = clip
                            } label: {
                                Label("Save to Files", systemImage: "folder")
                            }
                            .disabled(isBusy)
                        }
                        Button {
                            renameText = clip.displayTitle
                            clipToRename = clip
                        } label: {
                            Label("Rename", systemImage: "pencil")
                        }
                        if clip.isDownloaded {
                            Button(role: .destructive) {
                                appState.deleteClipDownload(clip)
                            } label: {
                                Label("Delete downloaded copy", systemImage: "arrow.down.circle.dotted")
                            }
                            .disabled(isBusy)
                        }
                        Button(role: .destructive) {
                            clipToDelete = clip
                        } label: {
                            Label("Delete clip", systemImage: "trash")
                        }
                        .disabled(isBusy)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.title3)
                            .foregroundStyle(Theme.accent)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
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

    private func resolveVoice(for clip: LibraryClip) -> (voice: VoiceProfile, usedFallback: Bool) {
        if let presetID = clip.voicePresetID,
           let preset = PresetVoices.all.first(where: { $0.presetID == presetID }) {
            return (preset, false)
        }
        if let voiceID = clip.voiceID,
           let cloned = appState.voiceStore.clonedVoices.first(where: { $0.id == voiceID }) {
            return (cloned, false)
        }
        // Fallback by name only for legacy clips created before voiceID/voicePresetID were saved.
        if clip.voiceID == nil && clip.voicePresetID == nil,
           let match = appState.voiceStore.allVoices.first(where: { $0.name == clip.voiceName }) {
            return (match, false)
        }
        return (PresetVoices.defaultVoice, true)
    }

    /// Regenerates a deleted download from the stored text and original voice.
    private func regenerate(_ clip: LibraryClip) async {
        errorMessage = nil
        noticeMessage = nil
        regeneratingID = clip.id
        defer { regeneratingID = nil }
        let resolved = resolveVoice(for: clip)
        do {
            let synthesis = try await appState.engine.synthesizeLong(text: clip.text, voice: resolved.voice) { _, _ in }
            defer {
                if !synthesis.fromCache {
                    try? FileManager.default.removeItem(at: synthesis.url)
                }
            }
            let restored = try appState.libraryStore.restoreDownload(clip, wavFileURL: synthesis.url)
            if restored && LibraryAudioFormat.preferred == .m4a {
                try await appState.convertClipToM4A(clip)
            }
            if restored && resolved.usedFallback {
                noticeMessage = "The original voice “\(clip.voiceName)” is no longer available, so this clip was regenerated with \(resolved.voice.name)."
            }
        } catch is CancellationError {
            return
        } catch {
            errorMessage = "Couldn't regenerate this clip: \(error.localizedDescription)"
        }
    }

    private func sanitizedFilename(_ raw: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/:\\?%*|\"<>").union(.controlCharacters)
        let cleaned = raw
            .components(separatedBy: forbidden)
            .joined(separator: "-")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        if cleaned.isEmpty { return "PocketVoice clip" }
        return String(cleaned.prefix(80))
    }

    private func formattedBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func timeString(_ seconds: TimeInterval) -> String {
        let safe = seconds.isFinite ? max(0, seconds) : 0
        let total = Int(safe.rounded())
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// FileDocument wrapper so clips (WAV or M4A) can be saved to Files via fileExporter.
struct WAVFileDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.wav, .mpeg4Audio] }

    var url: URL?
    var data: Data?

    init(url: URL) {
        self.url = url
    }

    init(configuration: ReadConfiguration) throws {
        guard let contents = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        data = contents
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        if let data {
            return FileWrapper(regularFileWithContents: data)
        }
        guard let url else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try FileWrapper(url: url, options: .immediate)
    }
}
