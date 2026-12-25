import SwiftUI

/// Voice picker modelled on the reference sheet: search + language chip,
/// "Voices" title with a list/grid toggle, and a 3-column grid of large
/// circular avatars. First tap previews a voice, second tap selects it.
///
/// Used in the reader settings sheet (selection applies from the next
/// unplayed sentence via the caller's `onSelect`) and in the Voices tab.
/// Avatars are initials on gradient orbs — no photos.
struct VoicePickerGrid: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme

    /// Currently selected voice (reader settings voice, or the app voice).
    let selected: VoiceProfile
    /// Called when the user confirms a voice (second tap).
    let onSelect: (VoiceProfile) -> Void
    /// Called by the "Add custom voice" tile.
    let onAddCustom: () -> Void
    /// Called just before a preview starts (reader pauses playback).
    var onPreviewStart: (() -> Void)? = nil
    /// Optional delete action for cloned voices (Voices tab).
    var onDelete: ((VoiceProfile) -> Void)? = nil
    /// Hide the "Voices" title where a navigation title already shows it.
    var showsTitle = true

    @AppStorage("voicePickerLayout") private var layoutRaw = Layout.grid.rawValue
    @State private var searchText = ""
    @State private var favouritesOnly = false
    /// Voice whose preview has been started; tapping it again selects it.
    @State private var previewedKey: String?
    @State private var previewingKey: String?
    @State private var previewTask: Task<Void, Never>?
    @State private var errorMessage: String?

    private let previewSentence = "Hello! This is how I sound reading your text aloud."

    enum Layout: String {
        case grid
        case list
    }

    private var layout: Layout {
        Layout(rawValue: layoutRaw) ?? .grid
    }

    private var accent: Color { Theme.adaptiveAccent(for: colorScheme) }

    private var allVoices: [VoiceProfile] {
        appState.voiceStore.clonedVoices + PresetVoices.all
    }

    private var filteredVoices: [VoiceProfile] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return allVoices.filter { voice in
            if favouritesOnly && !appState.voiceStore.isFavourite(voice) {
                return false
            }
            return query.isEmpty || voice.name.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            searchRow
            headerRow
            Text("Tap to preview. Tap again to select.")
                .font(.subheadline)
                .foregroundStyle(Theme.secondaryText(for: colorScheme))

            if let errorMessage {
                ErrorBanner(message: errorMessage)
            }

            if filteredVoices.isEmpty {
                Text(emptyMessage)
                    .font(.subheadline)
                    .foregroundStyle(Theme.secondaryText(for: colorScheme))
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 24)
            } else if layout == .grid {
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 3),
                    spacing: 22
                ) {
                    addCustomTile
                    ForEach(filteredVoices) { voice in
                        gridTile(voice)
                    }
                }
            } else {
                LazyVStack(spacing: 4) {
                    addCustomRow
                    ForEach(filteredVoices) { voice in
                        listRow(voice)
                    }
                }
            }
        }
        .onDisappear {
            previewTask?.cancel()
            previewTask = nil
            previewingKey = nil
        }
    }

    private var emptyMessage: String {
        if favouritesOnly {
            return "No favourite voices yet. Long-press a voice to favourite it."
        }
        return "No voices match \u{201C}\(searchText)\u{201D}."
    }

    // MARK: - Search + language

    private var searchRow: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search voices", text: $searchText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 46)
            .background(Color(.secondarySystemFill), in: Capsule())

            Menu {
                Button {
                } label: {
                    Label("English", systemImage: "checkmark")
                }
                Text("More languages coming soon")
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "globe")
                    Text("English")
                        .font(.body.weight(.semibold))
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.bold))
                }
                .padding(.horizontal, 14)
                .frame(height: 46)
                .background(Color(.secondarySystemFill), in: Capsule())
                .foregroundStyle(Color.primary)
            }
            .accessibilityLabel("Language, English")
            .accessibilityHint("Only English voices are available")
        }
    }

    // MARK: - Header

    private var headerRow: some View {
        HStack(spacing: 12) {
            if showsTitle {
                Text("Voices")
                    .font(.title2.weight(.bold))
                    .accessibilityAddTraits(.isHeader)
            }
            Spacer()
            Button {
                favouritesOnly.toggle()
            } label: {
                Image(systemName: favouritesOnly ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    .font(.title3)
                    .foregroundStyle(favouritesOnly ? accent : Color.secondary)
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Favourites only")
            .accessibilityValue(favouritesOnly ? "On" : "Off")

            HStack(spacing: 2) {
                layoutButton(.list, systemImage: "list.bullet", label: "List layout")
                layoutButton(.grid, systemImage: "square.grid.2x2.fill", label: "Grid layout")
            }
            .padding(3)
            .background(Color(.secondarySystemFill), in: Capsule())
        }
    }

    private func layoutButton(_ option: Layout, systemImage: String, label: String) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                layoutRaw = option.rawValue
            }
        } label: {
            Image(systemName: systemImage)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(layout == option ? Color.primary : Color.secondary)
                .frame(width: 42, height: 34)
                .background(
                    layout == option ? Color(.systemBackground) : Color.clear,
                    in: Capsule()
                )
                .shadow(color: .black.opacity(layout == option ? 0.12 : 0), radius: 3, y: 1)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(layout == option ? [.isSelected] : [])
    }

    // MARK: - Tiles

    private var addCustomTile: some View {
        Button {
            onAddCustom()
        } label: {
            VStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(Color.primary)
                        .frame(width: 92, height: 92)
                    Image(systemName: "plus")
                        .font(.system(size: 34, weight: .medium))
                        .foregroundStyle(Color(.systemBackground))
                }
                Text("Add custom voice")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text("Clone your voice")
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryText(for: colorScheme))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Add custom voice")
        .accessibilityHint("Opens the Clone tab")
    }

    private func gridTile(_ voice: VoiceProfile) -> some View {
        let state = tileState(for: voice)
        return Button {
            handleTap(voice)
        } label: {
            VStack(spacing: 8) {
                ZStack(alignment: .bottomTrailing) {
                    VoiceAvatar(name: voice.name, size: 92, isCloned: voice.isCloned)
                        .overlay(
                            Circle().strokeBorder(
                                state == .selected ? accent : Color.primary.opacity(0.08),
                                lineWidth: state == .selected ? 2.5 : 1
                            )
                        )
                    badge(for: state)
                        .offset(x: 4, y: 4)
                }
                .overlay(alignment: .topLeading) {
                    if appState.voiceStore.isFavourite(voice) {
                        Image(systemName: "star.fill")
                            .font(.caption)
                            .foregroundStyle(.yellow)
                            .padding(5)
                            .background(Color(.systemBackground), in: Circle())
                            .offset(x: -4, y: -4)
                    }
                }
                Text(voice.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text(caption(for: voice, state: state))
                    .font(.caption)
                    .foregroundStyle(state == .selected ? accent : Theme.secondaryText(for: colorScheme))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel(for: voice, state: state))
        .accessibilityHint(accessibilityHint(for: state))
        .accessibilityAddTraits(state == .selected ? [.isSelected] : [])
        .contextMenu { contextMenuItems(for: voice) }
    }

    private var addCustomRow: some View {
        Button {
            onAddCustom()
        } label: {
            HStack(spacing: 14) {
                ZStack {
                    Circle()
                        .fill(Color.primary)
                        .frame(width: 52, height: 52)
                    Image(systemName: "plus")
                        .font(.title3.weight(.medium))
                        .foregroundStyle(Color(.systemBackground))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Add custom voice")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Color.primary)
                    Text("Clone your voice")
                        .font(.caption)
                        .foregroundStyle(Theme.secondaryText(for: colorScheme))
                }
                Spacer()
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Add custom voice")
        .accessibilityHint("Opens the Clone tab")
    }

    private func listRow(_ voice: VoiceProfile) -> some View {
        let state = tileState(for: voice)
        return Button {
            handleTap(voice)
        } label: {
            HStack(spacing: 14) {
                ZStack(alignment: .bottomTrailing) {
                    VoiceAvatar(name: voice.name, size: 52, isCloned: voice.isCloned)
                        .overlay(
                            Circle().strokeBorder(
                                state == .selected ? accent : Color.primary.opacity(0.08),
                                lineWidth: state == .selected ? 2.5 : 1
                            )
                        )
                    badge(for: state, size: 22)
                        .offset(x: 3, y: 3)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(voice.name)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(Color.primary)
                            .lineLimit(1)
                        if appState.voiceStore.isFavourite(voice) {
                            Image(systemName: "star.fill")
                                .font(.caption2)
                                .foregroundStyle(.yellow)
                        }
                    }
                    Text(caption(for: voice, state: state))
                        .font(.caption)
                        .foregroundStyle(state == .selected ? accent : Theme.secondaryText(for: colorScheme))
                }
                Spacer()
                if voice.isCloned {
                    Text("Cloned")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color(.secondarySystemFill), in: Capsule())
                        .foregroundStyle(Theme.secondaryText(for: colorScheme))
                }
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel(for: voice, state: state))
        .accessibilityHint(accessibilityHint(for: state))
        .accessibilityAddTraits(state == .selected ? [.isSelected] : [])
        .contextMenu { contextMenuItems(for: voice) }
    }

    @ViewBuilder
    private func contextMenuItems(for voice: VoiceProfile) -> some View {
        Button {
            onSelect(voice)
            previewedKey = nil
        } label: {
            Label("Use voice", systemImage: "checkmark.circle")
        }
        Button {
            appState.voiceStore.toggleFavourite(voice)
        } label: {
            Label(
                appState.voiceStore.isFavourite(voice) ? "Unfavourite" : "Favourite",
                systemImage: appState.voiceStore.isFavourite(voice) ? "star.slash" : "star"
            )
        }
        if voice.isCloned, let onDelete {
            Button(role: .destructive) {
                onDelete(voice)
            } label: {
                Label("Delete voice", systemImage: "trash")
            }
        }
    }

    // MARK: - State

    private enum TileState {
        case selected
        case previewing
        case previewed
        case idle
    }

    private func isSelected(_ voice: VoiceProfile) -> Bool {
        if let presetID = voice.presetID {
            return presetID == selected.presetID
        }
        return voice.id == selected.id
    }

    private func tileState(for voice: VoiceProfile) -> TileState {
        if isSelected(voice) { return .selected }
        let key = previewKey(for: voice)
        if previewingKey == key
            || (appState.player.isPlaying && appState.player.playingKey == key) {
            return .previewing
        }
        if previewedKey == key { return .previewed }
        return .idle
    }

    private func caption(for voice: VoiceProfile, state: TileState) -> String {
        switch state {
        case .selected: return "Selected"
        case .previewing, .previewed: return "Tap again to select"
        case .idle: return voice.isCloned ? "Cloned · tap to preview" : "Tap to preview"
        }
    }

    @ViewBuilder
    private func badge(for state: TileState, size: CGFloat = 30) -> some View {
        ZStack {
            Circle()
                .fill(Color(.systemBackground))
                .shadow(color: .black.opacity(0.18), radius: 3, y: 1)
            switch state {
            case .selected:
                Image(systemName: "checkmark.seal.fill")
                    .foregroundStyle(accent)
            case .previewing:
                Image(systemName: "speaker.wave.2.fill")
                    .foregroundStyle(Color.primary)
            case .previewed, .idle:
                Image(systemName: "play.fill")
                    .foregroundStyle(Color.primary)
            }
        }
        .font(.system(size: size * 0.52, weight: .bold))
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private func accessibilityLabel(for voice: VoiceProfile, state: TileState) -> String {
        let kind = voice.isCloned ? "cloned voice" : "preset voice"
        switch state {
        case .selected: return "\(voice.name), \(kind), selected"
        case .previewing: return "\(voice.name), \(kind), previewing"
        case .previewed: return "\(voice.name), \(kind), previewed"
        case .idle: return "\(voice.name), \(kind)"
        }
    }

    private func accessibilityHint(for state: TileState) -> String {
        switch state {
        case .selected: return "Double tap to preview"
        case .previewing, .previewed: return "Double tap to select this voice"
        case .idle: return "Double tap to preview"
        }
    }

    // MARK: - Tap / preview

    private func handleTap(_ voice: VoiceProfile) {
        let key = previewKey(for: voice)
        if !isSelected(voice), previewedKey == key {
            // Second tap: select. Stop any preview still playing.
            previewTask?.cancel()
            previewTask = nil
            previewingKey = nil
            previewedKey = nil
            if appState.player.playingKey == key {
                appState.player.stop()
            }
            onSelect(voice)
            AccessibilityAnnouncer.announce("\(voice.name) selected")
            return
        }
        previewedKey = key
        startPreview(voice, key: key)
    }

    private func previewKey(for voice: VoiceProfile) -> String {
        "voice-preview-\(voice.presetID ?? voice.id.uuidString)"
    }

    private func previewCacheURL(for key: String) -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = caches.appendingPathComponent("VoicePreviews", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        AppDirectories.excludeFromBackup(dir)
        return dir.appendingPathComponent("\(key).wav")
    }

    private func startPreview(_ voice: VoiceProfile, key: String) {
        previewTask?.cancel()
        previewTask = nil
        errorMessage = nil
        onPreviewStart?()
        let cachedURL = previewCacheURL(for: key)
        if FileManager.default.fileExists(atPath: cachedURL.path) {
            previewingKey = key
            appState.player.play(url: cachedURL, key: key, title: "\(voice.name) preview", text: previewSentence)
            if appState.player.playingKey != key || !appState.player.isPlaying {
                // Cached file unreadable/silent: regenerate instead of
                // leaving a tap that appears to do nothing.
                previewingKey = key
                previewTask = Task { await preview(voice, key: key, cacheURL: cachedURL) }
            }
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
                // Let the next tap retry the preview instead of selecting.
                if previewedKey == key {
                    previewedKey = nil
                }
            }
        }
    }
}
