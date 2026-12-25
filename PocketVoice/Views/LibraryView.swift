import SwiftUI
import UniformTypeIdentifiers

/// Saved clips for offline listening with scannable podcast-style rows,
/// native swipe actions, and an inline storage summary.
struct LibraryView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme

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

    /// Resumable clips surfaced first so continuing is one tap.
    private var continueClips: [LibraryClip] {
        guard filter == .all, searchText.isEmpty else { return [] }
        return visibleClips.filter { clip in
            guard clip.isDownloaded, clip.lastPosition > 5 else { return false }
            if let duration = clip.durationSeconds, duration > 0 {
                return clip.lastPosition < duration - 5
            }
            return true
        }
    }

    private var mainClips: [LibraryClip] {
        let continueIDs = Set(continueClips.map(\.id))
        return visibleClips.filter { !continueIDs.contains($0.id) }
    }

    private var downloadedCount: Int {
        appState.libraryStore.clips.filter(\.isDownloaded).count
    }

    private var libraryMenu: some View {
        Menu {
            if !downloadedVisibleClips.isEmpty {
                Section("Queue") {
                    Button { playAll(downloadedVisibleClips) } label: {
                        Label("Play all (\(downloadedVisibleClips.count))", systemImage: "play.circle")
                    }
                    Button { queueAll(downloadedVisibleClips) } label: {
                        Label("Queue all (\(downloadedVisibleClips.count))", systemImage: "text.badge.plus")
                    }
                }
            }
            Picker("Sort by", selection: $sortOrder) {
                ForEach(SortOrder.allCases, id: \.self) { option in
                    Text(option.rawValue).tag(option)
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.semibold))
                .foregroundStyle(Theme.textPrimary)
                .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                .background(Theme.surfaceColor, in: Circle())
                .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 0.75))
                .contentShape(Circle())
        }
        .accessibilityLabel("Queue and sort clips")
    }

    var body: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        NavigationStack {
            ZStack {
                AppBackground()
                List {
                    Section {
                        ZStack(alignment: .topTrailing) {
                            PageHeader(eyebrow: "PocketVoice", title: "Library")
                            libraryMenu
                        }
                        Picker("Filter", selection: $filter) {
                            ForEach(Filter.allCases, id: \.self) { option in
                                Text(option.rawValue).tag(option)
                            }
                        }
                        .pickerStyle(.segmented)
                        .sensoryFeedback(.selection, trigger: filter)
                        .accessibilityLabel("Library filter")

                        HStack(spacing: 8) {
                            StatusPill(
                                title: "\(downloadedCount) offline · \(PocketFormatters.bytes(appState.libraryStore.downloadedBytes))",
                                systemImage: "arrow.down.circle.fill",
                                tint: accent
                            )
                            Spacer()
                            if downloadedVisibleClips.count > 1 {
                                Button {
                                    playAll(downloadedVisibleClips)
                                } label: {
                                    Label("Play all", systemImage: "play.fill")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(accent)
                                        .padding(.horizontal, 12)
                                        .frame(minHeight: Theme.minTouchTarget)
                                        .background(accent.opacity(colorScheme == .dark ? 0.16 : 0.10), in: Capsule())
                                }
                                .buttonStyle(PressableButtonStyle())
                                .accessibilityLabel("Play all \(downloadedVisibleClips.count) offline clips")
                            }
                            Text("\(visibleClips.count) \(visibleClips.count == 1 ? "clip" : "clips")")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(Theme.secondaryText(for: colorScheme))
                        }
                        .padding(.top, 2)

                        if let noticeMessage {
                            HStack(spacing: 10) {
                                Image(systemName: "info.circle.fill")
                                    .foregroundStyle(accent)
                                Text(noticeMessage)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button {
                                    self.noticeMessage = nil
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Dismiss notice")
                            }
                            .padding(12)
                            .background(accent.opacity(colorScheme == .dark ? 0.14 : 0.09), in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                        }

                        if let errorMessage {
                            ErrorBanner(message: errorMessage)
                        }
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 6, leading: 20, bottom: 6, trailing: 20))

                    if visibleClips.isEmpty {
                        Card(style: .standard) {
                            if filter != .all || !searchText.isEmpty {
                                EmptyStateView(
                                    systemImage: !searchText.isEmpty ? "magnifyingglass" : (filter == .favourites ? "star" : "arrow.down.circle"),
                                    title: emptyTitle,
                                    message: emptyMessage,
                                    actionTitle: "Show all clips"
                                ) {
                                    filter = .all
                                    searchText = ""
                                }
                            } else {
                                EmptyStateView(
                                    systemImage: "books.vertical",
                                    title: emptyTitle,
                                    message: emptyMessage,
                                    actionTitle: "Add something to listen to"
                                ) {
                                    appState.selectedTab = .add
                                }
                            }
                        }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 8, leading: 20, bottom: 8, trailing: 20))
                    } else {
                        if !continueClips.isEmpty {
                            Section {
                                ForEach(continueClips) { clip in
                                    clipListRow(clip, accent: accent)
                                }
                            } header: {
                                sectionHeader("Continue listening")
                            }
                        }
                        Section {
                            ForEach(mainClips) { clip in
                                clipListRow(clip, accent: accent)
                            }
                        } header: {
                            if !continueClips.isEmpty {
                                sectionHeader("All clips")
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("Library")
            .searchable(text: $searchText, prompt: "Search clips")
            .toolbar(.hidden, for: .navigationBar)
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
        case .all: return "Listen to something from Add, then save it here for offline listening."
        case .offline: return "Clips you save for offline listening appear here and play with no network."
        case .favourites: return "Swipe or tap the star on any clip to keep it close."
        }
    }

    private var downloadedVisibleClips: [LibraryClip] {
        visibleClips.filter(\.isDownloaded)
    }

    private func queueItem(for clip: LibraryClip) -> AudioPlayer.QueueItem {
        AudioPlayer.QueueItem(
            url: appState.libraryStore.url(for: clip),
            key: clip.id.uuidString,
            title: clip.displayTitle,
            subtitle: clip.voiceName,
            text: clip.text,
            preferredRate: clip.preferredRate,
            paragraphTimings: clip.paragraphTimings
        )
    }

    private func enqueuePlayNext(_ clip: LibraryClip) {
        if !appState.player.playNext(queueItem(for: clip)) {
            errorMessage = appState.player.errorMessage
        }
    }

    private func playAll(_ clips: [LibraryClip]) {
        guard !clips.isEmpty else { return }
        errorMessage = nil
        // Play-all always starts at the beginning of the first playable
        // clip; tapping a clip still resumes from its saved position.
        // Missing/corrupt files are skipped, never stalled on.
        let result = appState.player.playQueue(clips.map(queueItem(for:)))
        let playable = clips.count - result.skipped
        if result.started {
            noticeMessage = playable == 1
                ? "Playing 1 clip."
                : "Playing \(playable) clips in order."
            if result.skipped > 0 {
                noticeMessage = (noticeMessage ?? "")
                    + " Skipped \(result.skipped) unreadable \(result.skipped == 1 ? "clip" : "clips")."
            }
        } else {
            noticeMessage = nil
            errorMessage = appState.player.errorMessage
                ?? "None of these clips could be played."
        }
    }

    private func queueAll(_ clips: [LibraryClip]) {
        guard !clips.isEmpty else { return }
        let existingKeys = Set(appState.player.queue.map(\.key) + (appState.player.playingKey.map { [$0] } ?? []))
        var added = 0
        var skipped = 0
        for clip in clips where !existingKeys.contains(clip.id.uuidString) {
            if appState.player.enqueue(queueItem(for: clip)) {
                added += 1
            } else {
                skipped += 1
            }
        }
        if added == 0 && skipped == 0 {
            noticeMessage = "All visible clips are already queued."
        } else if added == 0 {
            noticeMessage = "Skipped \(skipped) unreadable \(skipped == 1 ? "clip" : "clips")."
        } else {
            noticeMessage = added == 1
                ? "Added 1 clip to the queue."
                : "Added \(added) clips to the queue."
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(Theme.headlineFont)
            .foregroundStyle(Theme.textPrimary)
            .textCase(nil)
            .padding(.top, 6)
            .accessibilityAddTraits(.isHeader)
    }

    private func clipListRow(_ clip: LibraryClip, accent: Color) -> some View {
        clipRow(clip, accent: accent)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 5, leading: 20, bottom: 5, trailing: 20))
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                Button {
                    appState.libraryStore.toggleFavourite(clip)
                } label: {
                    Label(clip.isFavourite ? "Unstar" : "Star",
                          systemImage: clip.isFavourite ? "star.slash" : "star.fill")
                }
                .tint(Theme.elevatedColor)
                if clip.isDownloaded {
                    Button {
                        enqueuePlayNext(clip)
                    } label: {
                        Label("Next", systemImage: "text.line.first.and.arrowtriangle.forward")
                    }
                    .tint(accent)
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button(role: .destructive) {
                    clipToDelete = clip
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
    }

    private func clipRow(_ clip: LibraryClip, accent: Color) -> some View {
        let url = appState.libraryStore.url(for: clip)
        let isCurrent = appState.player.playingKey == clip.id.uuidString
        let isPlayingThis = isCurrent && appState.player.isPlaying
        let isConverting = appState.libraryStore.convertingIDs.contains(clip.id)
        let isRegenerating = regeneratingID == clip.id
        let isBusy = isConverting || isRegenerating
        let isM4A = clip.filename.lowercased().hasSuffix(".m4a")

        return Card(style: isCurrent ? .hero : .standard, padding: 12) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    // Leading circular play / download button.
                    Button {
                        if clip.isDownloaded {
                            guard !isConverting else { return }
                            appState.player.toggle(
                                url: url,
                                key: clip.id.uuidString,
                                title: clip.displayTitle,
                                subtitle: clip.voiceName,
                                startAt: clip.lastPosition,
                                text: clip.text,
                                preferredRate: clip.preferredRate,
                                paragraphTimings: clip.paragraphTimings
                            )
                            Task { await fillDurationIfNeeded(clip) }
                        } else {
                            Task { await regenerate(clip) }
                        }
                    } label: {
                        ZStack {
                            Circle()
                                .fill(isPlayingThis ? Theme.accentColor : Theme.coverColor(seed: clip.displayTitle))
                                .frame(width: 48, height: 48)
                                .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 0.75))
                            if isBusy {
                                ProgressView().controlSize(.small).tint(isPlayingThis ? .white : accent)
                            } else if clip.isDownloaded {
                                Image(systemName: isPlayingThis ? "pause.fill" : "play.fill")
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(isPlayingThis ? Theme.onAccent : Color.white)
                            } else {
                                Image(systemName: "arrow.down")
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(accent)
                            }
                        }
                    }
                    .buttonStyle(PressableButtonStyle())
                    .disabled(isConverting || (!clip.isDownloaded && regeneratingID != nil))
                    .accessibilityLabel(clip.isDownloaded ? (isPlayingThis ? "Pause \(clip.displayTitle)" : "Play \(clip.displayTitle)") : "Download \(clip.displayTitle)")

                    // Whole row: downloaded opens the player; not
                    // downloaded regenerates (no hunting for the icon).
                    Button {
                        guard !isConverting else { return }
                        if !clip.isDownloaded {
                            Task { await regenerate(clip) }
                            return
                        }
                        if !isCurrent {
                            appState.player.play(
                                url: url,
                                key: clip.id.uuidString,
                                title: clip.displayTitle,
                                subtitle: clip.voiceName,
                                startAt: clip.lastPosition,
                                text: clip.text,
                                preferredRate: clip.preferredRate,
                                paragraphTimings: clip.paragraphTimings
                            )
                            Task { await fillDurationIfNeeded(clip) }
                        }
                        appState.presentPlayer = true
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 5) {
                                Text(clip.displayTitle)
                                    .font(.system(.subheadline, design: .serif).weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                if clip.isFavourite {
                                    Image(systemName: "star.fill")
                                        .font(.caption2)
                                        .foregroundStyle(Theme.accentColor)
                                }
                            }
                            Text(clipMeta(clip))
                                .font(.caption)
                                .foregroundStyle(Theme.secondaryText(for: colorScheme))
                                .lineLimit(1)
                            HStack(spacing: 6) {
                                if clip.isDownloaded {
                                    StatusPill(title: isM4A ? "M4A" : "Offline", systemImage: "arrow.down.circle.fill", tint: Theme.success(for: colorScheme))
                                } else {
                                    StatusPill(title: "Not downloaded", systemImage: "icloud.slash", tint: Theme.secondaryText(for: colorScheme))
                                }
                                if clip.lastPosition > 1 && clip.isDownloaded {
                                    Text("Resume \(PocketFormatters.time(clip.lastPosition))")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(accent)
                                }
                                if let size = appState.libraryStore.fileSize(of: clip) {
                                    Text(PocketFormatters.bytes(size))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(Theme.secondaryText(for: colorScheme))
                                }
                            }
                            .padding(.top, 2)
                        }
                        .frame(maxWidth: .infinity, minHeight: Theme.minTouchTarget, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(clip.isDownloaded
                        ? "\(clip.displayTitle), \(clipMeta(clip))"
                        : "\(clip.displayTitle), not downloaded")
                    .accessibilityHint(clip.isDownloaded
                        ? "Opens the full player"
                        : "Regenerates this clip for offline listening")

                    Menu {
                        clipMenuContent(clip: clip, url: url, isBusy: isBusy, isConverting: isConverting)
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.secondaryText(for: colorScheme))
                            .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("More actions for \(clip.displayTitle)")
                }

                if clip.isDownloaded, clip.lastPosition > 1, let duration = clip.durationSeconds, duration > 0 {
                    let fraction = min(max(clip.lastPosition / duration, 0), 1)
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Theme.hairline)
                            Capsule()
                                .fill(Theme.accentColor)
                                .frame(width: max(0, geo.size.width * CGFloat(fraction)))
                        }
                    }
                    .frame(height: 2.5)
                    .accessibilityLabel("Playback progress \(Int((fraction * 100).rounded())) percent")
                }
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .strokeBorder(isCurrent ? accent.opacity(0.55) : .clear, lineWidth: 1.25)
        )
        .animation(.easeInOut(duration: 0.2), value: isCurrent)
    }

    @ViewBuilder
    private func clipMenuContent(clip: LibraryClip, url: URL, isBusy: Bool, isConverting: Bool) -> some View {
        Button {
            appState.libraryStore.toggleFavourite(clip)
        } label: {
            Label(clip.isFavourite ? "Unfavourite" : "Favourite", systemImage: clip.isFavourite ? "star.slash" : "star")
        }
        if clip.isDownloaded {
            Button {
                enqueuePlayNext(clip)
            } label: {
                Label("Play next", systemImage: "text.line.first.and.arrowtriangle.forward")
            }
            .disabled(isBusy)
            Button {
                if appState.player.enqueue(.init(
                    url: url,
                    key: clip.id.uuidString,
                    title: clip.displayTitle,
                    subtitle: clip.voiceName,
                    text: clip.text,
                    preferredRate: clip.preferredRate,
                    paragraphTimings: clip.paragraphTimings
                )) {
                    // queued
                } else {
                    errorMessage = appState.player.errorMessage
                }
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
    }

    private func clipMeta(_ clip: LibraryClip) -> String {
        var parts = [clip.voiceName]
        if let duration = clip.durationSeconds {
            parts.append(PocketFormatters.time(duration))
        }
        if let domain = PocketFormatters.cleanDomain(from: clip.sourceURL) {
            parts.append(domain)
        } else {
            parts.append(clip.createdAt.formatted(date: .abbreviated, time: .omitted))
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
        if clip.voiceID == nil && clip.voicePresetID == nil,
           let match = appState.voiceStore.allVoices.first(where: { $0.name == clip.voiceName }) {
            return (match, false)
        }
        return (PresetVoices.defaultVoice, true)
    }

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
