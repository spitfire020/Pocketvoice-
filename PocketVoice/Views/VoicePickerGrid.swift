import SwiftUI

/// Voice picker: search + language chip and a 3-column grid of large
/// circular avatars. Tapping a tile selects immediately; the small play
/// badge previews without changing the selection.
///
/// Used in the reader settings sheet (selection applies from the next
/// unplayed sentence via the caller's `onSelect`) and in the Voices tab.
/// Avatars are initials on gradient orbs — no photos.
struct VoicePickerGrid: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme

    /// Currently selected voice (reader settings voice, or the app voice).
    let selected: VoiceProfile
    /// Called immediately when a tile/row is tapped.
    let onSelect: (VoiceProfile) -> Void
    /// Called by the "Add custom voice" tile.
    let onAddCustom: () -> Void
    /// Called just before a preview starts (reader pauses playback).
    var onPreviewStart: (() -> Void)? = nil
    /// Optional delete action for cloned voices (Voices tab).
    var onDelete: ((VoiceProfile) -> Void)? = nil
    /// Hide the "Voices" title where a navigation title already shows it.
    var showsTitle = true

    @AppStorage("voicePickerLayout") private var layoutRaw = Layout.carousel.rawValue
    @State private var searchText = ""
    @State private var favouritesOnly = false
    @State private var previewingKey: String?
    /// A/B audition: pick two voices, hear the same sentence in both.
    @State private var compareMode = false
    @State private var compareA: VoiceProfile?
    @State private var compareB: VoiceProfile?
    @State private var previewTask: Task<Void, Never>?
    @State private var errorMessage: String?

    private let previewSentence = "Hello! This is how I sound reading your text aloud."

    enum Layout: String {
        case carousel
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
            HStack(spacing: 10) {
                Text(compareMode
                     ? "Tap two voices to compare A and B."
                     : "Tap a voice to select it. Use the play badge to preview.")
                    .font(.subheadline)
                    .foregroundStyle(Theme.secondaryText(for: colorScheme))
                Spacer(minLength: 0)
                Button {
                    compareMode.toggle()
                    if !compareMode { compareA = nil; compareB = nil }
                } label: {
                    Label(compareMode ? "Done" : "Compare A/B",
                          systemImage: "arrow.left.arrow.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(compareMode ? Theme.accentColor : Theme.textPrimary)
                        .padding(.horizontal, 12)
                        .frame(minHeight: Theme.minTouchTarget)
                        .background(Theme.elevatedColor, in: Capsule())
                        .overlay(Capsule().strokeBorder(
                            compareMode ? Theme.accentColor.opacity(0.5) : Theme.hairline,
                            lineWidth: 0.75))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(compareMode ? "Exit voice compare" : "Compare two voices")
            }
            if compareMode {
                compareBar
            }

            if let errorMessage {
                ErrorBanner(message: errorMessage)
            }

            if filteredVoices.isEmpty {
                EmptyStateView(
                    systemImage: "person.2.wave.2",
                    title: favouritesOnly ? "No favourite voices" : "No matching voices",
                    message: emptyMessage,
                    actionTitle: favouritesOnly ? "Show all voices" : "Clear search"
                ) {
                    favouritesOnly = false
                    searchText = ""
                }
            } else if layout == .carousel {
                carousel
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
            return "Long-press a voice to favourite it, or show every voice."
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
                            .foregroundStyle(Theme.textSecondary)
                            .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 46)
            .background(Theme.elevatedColor, in: Capsule())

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
                .background(Theme.elevatedColor, in: Capsule())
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
                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Favourites only")
            .accessibilityValue(favouritesOnly ? "On" : "Off")

            HStack(spacing: 2) {
                layoutButton(.carousel, systemImage: "circle.circle", label: "Orb carousel layout")
                layoutButton(.list, systemImage: "list.bullet", label: "List layout")
                layoutButton(.grid, systemImage: "square.grid.2x2.fill", label: "Grid layout")
            }
            .padding(3)
            .background(Theme.elevatedColor, in: Capsule())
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
                .frame(width: 44, height: 38)
                .background(
                    layout == option ? Theme.surfaceColor : Color.clear,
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

    /// Orb carousel: large ambient orbs you flick through one-thumb;
    /// tap selects, play badge previews. Selected orb is ringed amber.
    private var carousel: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 20) {
                addCustomTile.frame(width: 132)
                ForEach(filteredVoices) { voice in
                    carouselTile(voice)
                }
            }
            .scrollTargetLayout()
            .padding(.horizontal, 4)
            .padding(.vertical, 6)
        }
        .scrollTargetBehavior(.viewAligned)
        .accessibilityLabel("Voice carousel")
    }

    private func carouselTile(_ voice: VoiceProfile) -> some View {
        let state = tileState(for: voice)
        return VStack(spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                Button { handleSelect(voice) } label: {
                    VoiceAvatar(name: voice.name, size: 124, isCloned: voice.isCloned)
                        .overlay(
                            Circle().strokeBorder(
                                state == .selected ? Theme.accentColor : Theme.hairline,
                                lineWidth: state == .selected ? 3 : 0.75
                            )
                        )
                        .scaleEffect(state == .selected ? 1.04 : 1)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(accessibilityLabel(for: voice, state: state))
                .accessibilityHint("Selects this voice immediately")
                .accessibilityAddTraits(state == .selected ? [.isSelected] : [])
                previewBadge(voice, state: state, size: 36)
                    .offset(x: 6, y: 6)
            }
            Button { handleSelect(voice) } label: {
                VStack(spacing: 2) {
                    Text(voice.name)
                        .font(.headline)
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    Text(caption(for: voice, state: state))
                        .font(.caption)
                        .foregroundStyle(state == .selected ? Theme.accentColor : Theme.textSecondary)
                }
                .frame(maxWidth: .infinity, minHeight: Theme.minTouchTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHidden(true)
        }
        .frame(width: 132)
        .contextMenu { contextMenuItems(for: voice) }
    }

    private var addCustomTile: some View {
        Button {
            onAddCustom()
        } label: {
            VStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(Theme.elevatedColor)
                        .frame(width: 92, height: 92)
                        .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 0.75))
                    Image(systemName: "plus")
                        .font(.system(size: 34, weight: .medium))
                        .foregroundStyle(Theme.accentColor)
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
        return VStack(spacing: 8) {
            ZStack(alignment: .bottomTrailing) {
                Button { handleSelect(voice) } label: {
                    VoiceAvatar(name: voice.name, size: 92, isCloned: voice.isCloned)
                        .overlay(
                            Circle().strokeBorder(
                                state == .selected ? Theme.accentColor : Theme.hairline,
                                lineWidth: state == .selected ? 2.5 : 0.75
                            )
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(accessibilityLabel(for: voice, state: state))
                .accessibilityHint("Selects this voice immediately")
                .accessibilityAddTraits(state == .selected ? [.isSelected] : [])
                previewBadge(voice, state: state)
                    .offset(x: 6, y: 6)
            }
            .overlay(alignment: .topLeading) {
                if appState.voiceStore.isFavourite(voice) {
                    Image(systemName: "star.fill")
                        .font(.caption)
                        .foregroundStyle(Theme.textPrimary)
                        .padding(5)
                        .background(Theme.surfaceColor, in: Circle())
                        .offset(x: -4, y: -4)
                        .accessibilityHidden(true)
                }
            }
            Button { handleSelect(voice) } label: {
                VStack(spacing: 2) {
                    Text(voice.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text(caption(for: voice, state: state))
                        .font(.caption)
                        .foregroundStyle(state == .selected ? Theme.accentColor : Theme.textSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .frame(maxWidth: .infinity, minHeight: Theme.minTouchTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity)
        .contextMenu { contextMenuItems(for: voice) }
    }

    /// Play badge: previews without selecting. 44pt touch target.
    private func previewBadge(_ voice: VoiceProfile, state: TileState, size: CGFloat = 32) -> some View {
        Button { handlePreview(voice) } label: {
            ZStack {
                Circle()
                    .fill(state == .previewing ? Theme.accentColor : Theme.elevatedColor)
                    .frame(width: size, height: size)
                    .overlay(Circle().strokeBorder(
                        state == .selected ? Theme.accentColor : Theme.hairline,
                        lineWidth: state == .selected ? 1.5 : 0.75))
                Image(systemName: state == .previewing ? "speaker.wave.2.fill" : "play.fill")
                    .font(.system(size: size * 0.42, weight: .bold))
                    .foregroundStyle(state == .previewing ? Theme.onAccent : Theme.accentColor)
            }
            .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(state == .previewing
            ? "Stop previewing \(voice.name)" : "Preview \(voice.name)")
        .accessibilityHint("Plays a sample without selecting")
    }

    private var addCustomRow: some View {
        Button {
            onAddCustom()
        } label: {
            HStack(spacing: 14) {
                ZStack {
                    Circle()
                        .fill(Theme.elevatedColor)
                        .frame(width: 52, height: 52)
                        .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 0.75))
                    Image(systemName: "plus")
                        .font(.title3.weight(.medium))
                        .foregroundStyle(Theme.accentColor)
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
        return HStack(spacing: 14) {
            ZStack(alignment: .bottomTrailing) {
                Button { handleSelect(voice) } label: {
                    VoiceAvatar(name: voice.name, size: 52, isCloned: voice.isCloned)
                        .overlay(
                            Circle().strokeBorder(
                                state == .selected ? Theme.accentColor : Theme.hairline,
                                lineWidth: state == .selected ? 2.5 : 0.75
                            )
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(accessibilityLabel(for: voice, state: state))
                .accessibilityHint("Selects this voice immediately")
                .accessibilityAddTraits(state == .selected ? [.isSelected] : [])
                previewBadge(voice, state: state, size: 24)
                    .offset(x: 8, y: 8)
            }
            Button { handleSelect(voice) } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(voice.name)
                                .font(.body.weight(.semibold))
                                .foregroundStyle(Theme.textPrimary)
                                .lineLimit(1)
                            if appState.voiceStore.isFavourite(voice) {
                                Image(systemName: "star.fill")
                                    .font(.caption2)
                                    .foregroundStyle(Theme.textPrimary)
                            }
                        }
                        Text(caption(for: voice, state: state))
                            .font(.caption)
                            .foregroundStyle(state == .selected ? Theme.accentColor : Theme.textSecondary)
                    }
                    Spacer()
                    if voice.isCloned {
                        Text("Cloned")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Theme.elevatedColor, in: Capsule())
                            .foregroundStyle(Theme.textSecondary)
                    }
                    if state == .selected {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Theme.accentColor)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: Theme.minTouchTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHidden(true)
        }
        .padding(.vertical, 6)
        .contextMenu { contextMenuItems(for: voice) }
    }

    @ViewBuilder
    private func contextMenuItems(for voice: VoiceProfile) -> some View {
        Button {
            handleSelect(voice)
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
        case idle
    }

    private func isSelected(_ voice: VoiceProfile) -> Bool {
        if let presetID = voice.presetID {
            return presetID == selected.presetID
        }
        return voice.id == selected.id
    }

    private func tileState(for voice: VoiceProfile) -> TileState {
        let key = previewKey(for: voice)
        if previewingKey == key
            || (appState.player.isPlaying && appState.player.playingKey == key) {
            return .previewing
        }
        if isSelected(voice) { return .selected }
        return .idle
    }

    private func caption(for voice: VoiceProfile, state: TileState) -> String {
        switch state {
        case .selected: return "Selected"
        case .previewing: return "Previewing…"
        case .idle: return voice.isCloned ? "Cloned" : "Preset"
        }
    }

    private func accessibilityLabel(for voice: VoiceProfile, state: TileState) -> String {
        let kind = voice.isCloned ? "cloned voice" : "preset voice"
        switch state {
        case .selected: return "\(voice.name), \(kind), selected"
        case .previewing: return "\(voice.name), \(kind), previewing"
        case .idle: return "\(voice.name), \(kind)"
        }
    }

    // MARK: - Tap / preview

    /// Tile tap selects immediately (reader: applies from the next
    /// unplayed sentence, sheet auto-closes, playback auto-resumes).
    /// In compare mode, taps assign A then B instead.
    private func handleSelect(_ voice: VoiceProfile) {
        if compareMode {
            if compareA == nil || compareA?.id == voice.id && compareB == nil {
                compareA = voice
                AccessibilityAnnouncer.announce("Voice A: \(voice.name). Tap another voice for B.")
            } else if compareB == nil || compareB?.id == voice.id {
                compareB = voice
                AccessibilityAnnouncer.announce("Voice B: \(voice.name). Play A and B to compare.")
            } else {
                compareA = compareB
                compareB = voice
            }
            return
        }
        stopPreview()
        onSelect(voice)
        AccessibilityAnnouncer.announce("\(voice.name) selected")
    }

    private var compareBar: some View {
        Card(style: .hero, padding: 14) {
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    compareSlot(label: "A", voice: compareA)
                    Image(systemName: "arrow.left.arrow.right")
                        .foregroundStyle(Theme.textSecondary)
                        .accessibilityHidden(true)
                    compareSlot(label: "B", voice: compareB)
                }
                Text("\u{201C}\(previewSentence)\u{201D}")
                    .font(.system(.caption, design: .serif).italic())
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
            }
        }
    }

    private func compareSlot(label: String, voice: VoiceProfile?) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Text(label)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Theme.onAccent)
                    .frame(width: 22, height: 22)
                    .background(Theme.accentColor, in: Circle())
                Text(voice?.name ?? "Tap a voice")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(voice == nil ? Theme.textSecondary : Theme.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                Button {
                    if let voice { startPreview(voice, key: previewKey(for: voice)) }
                } label: {
                    Label("Play \(label)", systemImage: "play.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .frame(maxWidth: .infinity, minHeight: Theme.minTouchTarget)
                        .background(Theme.elevatedColor, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(voice == nil)
                .opacity(voice == nil ? 0.45 : 1)
                .accessibilityLabel(voice == nil ? "Play voice \(label)" : "Play voice \(label), \(voice!.name)")
                Button {
                    if let voice {
                        compareMode = false
                        compareA = nil
                        compareB = nil
                        stopPreview()
                        onSelect(voice)
                        AccessibilityAnnouncer.announce("\(voice.name) selected")
                    }
                } label: {
                    Text("Use \(label)")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Theme.onAccent)
                        .frame(maxWidth: .infinity, minHeight: Theme.minTouchTarget)
                        .background(Theme.accentColor, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(voice == nil)
                .opacity(voice == nil ? 0.45 : 1)
                .accessibilityLabel(voice == nil ? "Use voice \(label)" : "Use voice \(label), \(voice!.name)")
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// Play badge previews only; tapping again stops the preview.
    private func handlePreview(_ voice: VoiceProfile) {
        let key = previewKey(for: voice)
        if previewingKey == key || appState.player.playingKey == key {
            stopPreview()
            return
        }
        startPreview(voice, key: key)
    }

    private func stopPreview() {
        previewTask?.cancel()
        previewTask = nil
        if let previewingKey, appState.player.playingKey == previewingKey {
            appState.player.stop()
        }
        previewingKey = nil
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
            }
        }
    }
}
