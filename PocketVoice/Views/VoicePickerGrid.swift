import SwiftUI

/// Voice picker: search and a grid of large circular avatars.
/// Tap a voice to hear a sample; tap again to select it (the reference
/// interaction). The play badge previews/stops without selecting.
///
/// Used in the reader settings sheet (selection applies from the next
/// unplayed sentence via the caller's `onSelect`) and in the Voices tab.
/// Avatars are initials on gradient orbs — no photos.
struct VoicePickerGrid: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme

    /// Currently selected voice (reader settings voice, or the app voice).
    let selected: VoiceProfile
    /// Called on the second tap (after preview), or via Use voice.
    let onSelect: (VoiceProfile) -> Void
    /// Called by the "Add custom voice" tile.
    let onAddCustom: () -> Void
    /// Called just before a preview starts (reader pauses playback).
    var onPreviewStart: (() -> Void)? = nil
    /// Optional delete action for cloned voices (Voices tab).
    var onDelete: ((VoiceProfile) -> Void)? = nil
    /// Optional Voice Studio trigger (Voices tab).
    var onOpenStudio: ((VoiceProfile) -> Void)? = nil
    /// Hide the "Voices" title where a navigation title already shows it.
    var showsTitle = true
    /// Optional binding so VoicesView can place the A/B toggle in its top bar.
    var externalCompareMode: Binding<Bool>? = nil
    /// Optional toggle so VoicesView can collapse the search bar until tapped.
    var externalSearchVisible: Bool = true

    @AppStorage("voicePickerLayout") private var layoutRaw = Layout.grid.rawValue
    @State private var searchText = ""
    @State private var favouritesOnly = false
    @State private var toneFilter: ToneFilter = .all
    @State private var synthesizingKey: String?
    @State private var armedKey: String?
    @State private var armedAt: Date?
    /// A/B audition: pick two voices, hear the same sentence in both.
    @State private var internalCompareMode = false
    @State private var compareA: VoiceProfile?
    @State private var compareB: VoiceProfile?
    @State private var previewTask: Task<Void, Never>?
    @State private var previewGeneration = 0
    @State private var armedExpiryTask: Task<Void, Never>?
    /// The only player key this picker instance started; stopPreview
    /// must never stop another surface's preview by prefix.
    @State private var ownPreviewKey: String?
    /// Key of this picker's preview actually audible, which lags
    /// `ownPreviewKey` while a replacement preview synthesises:
    /// stopping then must still stop the audible preview (and
    /// restore the interrupted owner), not orphan it.
    @State private var audiblePreviewKey: String?
    @State private var errorMessage: String?

    enum ToneFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case favourites = "Favourites"
        case calm = "Calm"
        case deep = "Deep"
        case warm = "Warm"
        case bright = "Bright"
        case cloned = "Cloned"

        var id: String { rawValue }

        func matches(_ voice: VoiceProfile, isFavourite: Bool) -> Bool {
            let tone = voice.toneDescription.lowercased()
            switch self {
            case .all: return true
            case .favourites: return isFavourite
            case .cloned: return voice.isCloned
            case .calm:
                return (tone.contains("calm") || tone.contains("unhurried") || tone.contains("measured") || tone.contains("steady") || tone.contains("smooth") || tone.contains("balanced") || tone.contains("serene") || tone.contains("gentle"))
            case .deep:
                return (tone.contains("deep") || tone.contains("baritone") || tone.contains("bold"))
            case .warm:
                return (tone.contains("warm") || tone.contains("mellow") || tone.contains("storytelling"))
            case .bright:
                return (tone.contains("bright") || tone.contains("high") || tone.contains("light") || tone.contains("clear") || tone.contains("lively") || tone.contains("energetic") || tone.contains("crisp") || tone.contains("brisk") || tone.contains("youthful"))
            }
        }
    }

    private var compareMode: Bool {
        get { externalCompareMode?.wrappedValue ?? internalCompareMode }
    }
    private func setCompareMode(_ value: Bool) {
        if let externalCompareMode {
            externalCompareMode.wrappedValue = value
        } else {
            internalCompareMode = value
        }
        if !value { compareA = nil; compareB = nil }
    }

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
        VoicePickerFilter.filtered(
            allVoices,
            query: searchText,
            toneFilter: toneFilter,
            favouritesOnly: favouritesOnly,
            isFavourite: { appState.voiceStore.isFavourite($0) })
    }

    var body: some View {
        let voices = filteredVoices
        return VStack(alignment: .leading, spacing: 12) {
            if showsTitle {
                Text("Voices")
                    .font(Theme.titleFont(.title2))
                    .foregroundStyle(Theme.textPrimary)
                    .accessibilityAddTraits(.isHeader)
            }
            if externalSearchVisible || !searchText.isEmpty || externalCompareMode == nil {
                compactToolbarRow(voiceCount: allVoices.count)
            }
            if externalSearchVisible || !searchText.isEmpty || toneFilter != .all || externalCompareMode == nil {
                toneFilterBar
            }
            if compareMode {
                HStack(spacing: 8) {
                    Text("Tap two voices to compare A and B. Tap a chosen voice again to clear it.")
                        .font(.caption)
                        .foregroundStyle(Theme.secondaryText(for: colorScheme))
                    Spacer(minLength: 0)
                    if compareA != nil || compareB != nil {
                        Button("Clear compare") {
                            stopPreview()
                            compareA = nil
                            compareB = nil
                            AccessibilityAnnouncer.announce("Compare cleared")
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.accentText)
                        .frame(minHeight: Theme.minTouchTarget)
                        .buttonStyle(.plain)
                    }
                    if externalCompareMode == nil {
                        Button {
                            setCompareMode(false)
                        } label: {
                            Label("Done", systemImage: "arrow.left.arrow.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Theme.accentText)
                                .padding(.horizontal, 10)
                                .frame(minHeight: Theme.minTouchTarget)
                                .background(Theme.elevatedColor, in: Capsule())
                                .overlay(Capsule().strokeBorder(Theme.accentColor.opacity(0.5), lineWidth: 0.75))
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Exit voice compare")
                    }
                }
                compareBar
            }

            if let errorMessage {
                ErrorBanner(message: errorMessage)
            }

            if voices.isEmpty {
                addCustomRow
                EmptyStateView(
                    systemImage: "person.2.wave.2",
                    title: favouritesOnly || toneFilter != .all ? "No matching voices" : "No voices found",
                    message: emptyMessage,
                    actionTitle: favouritesOnly || toneFilter != .all ? "Show all voices" : "Clear search"
                ) {
                    favouritesOnly = false
                    toneFilter = .all
                    searchText = ""
                }
            } else if layout == .carousel {
                carousel(voices: voices)
            } else if layout == .grid {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 160), spacing: 12)],
                    spacing: 12
                ) {
                    ForEach(voices) { voice in
                        gridTile(voice)
                    }
                    if externalCompareMode == nil {
                        addCustomTile
                    }
                }
            } else {
                LazyVStack(spacing: 4) {
                    addCustomRow
                    ForEach(voices) { voice in
                        listRow(voice)
                    }
                }
            }
        }
        .keyboardDoneToolbar()
        .onDisappear { stopPreview() }
        .onChange(of: appState.selectedTab) { _, _ in stopPreview() }
        .onChange(of: externalSearchVisible) { _, visible in
            // Closing search clears the query; an active tone filter
            // stays visible in the tone bar.
            if !visible { searchText = "" }
        }
        .onChange(of: compareMode) { _, active in
            if !active {
                stopPreview()
                compareA = nil; compareB = nil
            }
        }
        .onChange(of: appState.voiceStore.clonedVoices) { _, voices in
            let validIDs = Set(voices.map(\.id))
            if let a = compareA, a.isCloned, !validIDs.contains(a.id) {
                stopPreviewIfPreviewing(a)
                compareA = nil
            }
            if let b = compareB, b.isCloned, !validIDs.contains(b.id) {
                stopPreviewIfPreviewing(b)
                compareB = nil
            }
            if let armed = armedKey,
               armed.hasPrefix("voice-preview-"),
               !allVoices.contains(where: { previewKey(for: $0) == armed }) {
                armedKey = nil
            }
        }
    }

    private var emptyMessage: String {
        if favouritesOnly || toneFilter == .favourites {
            return "Long-press a voice to favourite it, or show every voice."
        }
        if toneFilter == .cloned && searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Clone a voice to see it here, or show every voice."
        }
        if toneFilter != .all && searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "No voices match the \(toneFilter.rawValue) filter."
        }
        return "No voices match \u{201C}\(searchText)\u{201D}."
    }

    private var toneFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                ForEach(ToneFilter.allCases) { filter in
                    let isSelected = toneFilter == filter
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            toneFilter = filter
                            favouritesOnly = (filter == .favourites)
                        }
                    } label: {
                        Text(filter.rawValue)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(isSelected ? Theme.backgroundColor : Theme.textPrimary)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 30)
                            .background(
                                isSelected ? Theme.textPrimary : Theme.surfaceColor,
                                in: Capsule()
                            )
                            .overlay(
                                Capsule().strokeBorder(
                                    isSelected ? Color.clear : Theme.hairline,
                                    lineWidth: 0.75
                                )
                            )
                        .frame(minHeight: Theme.minTouchTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Filter by \(filter.rawValue)")
                    .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                }
            }
            .padding(.horizontal, 1)
        }
    }

    // MARK: - Compact Single-Row Search + Filter + Layout Toolbar

    private func compactToolbarRow(voiceCount: Int) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textSecondary)
                TextField("Search \(voiceCount)…", text: $searchText)
                    .font(.subheadline)
                    .foregroundStyle(Theme.textPrimary)
                    .accessibilityLabel("Search voices")
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                            .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                            .contentShape(Circle())
                    }
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 11)
            .frame(minHeight: Theme.minTouchTarget)
            .background(Theme.surfaceColor, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))

            Menu {
                Button {
                    favouritesOnly.toggle()
                    if favouritesOnly {
                        toneFilter = .favourites
                    } else if toneFilter == .favourites {
                        toneFilter = .all
                    }
                } label: {
                    if favouritesOnly {
                        Label("Favourites only", systemImage: "checkmark")
                    } else {
                        Label("Favourites only", systemImage: "heart")
                    }
                }
                Divider()
                Text("Language: \(appState.engine.language.displayName)")
            } label: {
                Image(systemName: favouritesOnly ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(favouritesOnly ? Theme.accentText : Theme.textSecondary)
                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                    .background(Theme.surfaceColor, in: Circle())
                    .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 0.75))
                    .contentShape(Circle())
            }
            .accessibilityLabel("Filter voices")
            .accessibilityValue(favouritesOnly ? "Favourites only" : "All \(appState.engine.language.displayName) voices")

            HStack(spacing: 2) {
                layoutButton(.carousel, systemImage: "circle.circle", label: "Orb carousel layout")
                layoutButton(.list, systemImage: "list.bullet", label: "List layout")
                layoutButton(.grid, systemImage: "square.grid.2x2.fill", label: "Grid layout")
            }
            .padding(2)
            .background(Theme.elevatedColor, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
        }
    }

    private func layoutButton(_ option: Layout, systemImage: String, label: String) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                layoutRaw = option.rawValue
            }
        } label: {
            Image(systemName: systemImage)
                .font(.caption.weight(.semibold))
                .foregroundStyle(layout == option ? Theme.textPrimary : Theme.textSecondary)
                .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                .background(
                    layout == option ? Theme.surfaceColor : Color.clear,
                    in: Capsule()
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(layout == option ? [.isSelected] : [])
    }

    // MARK: - Tiles

    /// Orb carousel: large ambient orbs you flick through one-thumb;
    /// tap selects, play badge previews. Selected orb is ringed amber.
    private func carousel(voices: [VoiceProfile]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 20) {
                addCustomTile.frame(width: 108)
                ForEach(voices) { voice in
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
                    VoiceAvatar(name: voice.name, size: 96, isCloned: voice.isCloned)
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
                .accessibilityHint(tileHint(for: voice, state: state))
                .accessibilityAddTraits(state == .selected ? [.isSelected] : [])
                previewBadge(voice, state: state, size: 36)
                    .offset(x: 6, y: 6)
            }
            .overlay(alignment: .topLeading) {
                if appState.voiceStore.isFavourite(voice) {
                    Image(systemName: "heart.fill")
                        .font(.caption)
                        .foregroundStyle(Theme.accentText)
                        .padding(5)
                        .background(Theme.surfaceColor, in: Circle())
                        .offset(x: -4, y: -4)
                        .accessibilityHidden(true)
                }
            }
            Button { handleSelect(voice) } label: {
                VStack(spacing: 2) {
                    Text(voice.name)
                        .font(.headline)
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    Text(caption(for: voice, state: state))
                        .font(.caption)
                        .foregroundStyle(state == .selected || state == .previewing ? Theme.accentText : Theme.textSecondary)
                }
                .frame(maxWidth: .infinity, minHeight: Theme.minTouchTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHidden(true)
        }
        .frame(width: 108)
        .overlay(alignment: .topTrailing) { compareBadge(for: voice) }
        .contextMenu { contextMenuItems(for: voice) }
    }

    private var addCustomTile: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return Button {
            onAddCustom()
        } label: {
            VStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(Theme.accentColor.opacity(colorScheme == .dark ? 0.16 : 0.12))
                        .frame(width: 52, height: 52)
                    Image(systemName: "plus")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(Theme.accentText)
                }
                VStack(spacing: 2) {
                    Text("Add voice")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    Text("Clone 10s")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.accentText)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 14)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, minHeight: 146)
            .background(Theme.elevatedColor.opacity(0.65), in: shape)
            .overlay(shape.strokeBorder(Theme.hairline, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
            .contentShape(shape)
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel("Add custom voice")
        .accessibilityHint("Opens the Clone tab")
    }

    private func gridTile(_ voice: VoiceProfile) -> some View {
        let state = tileState(for: voice)
        let isSelected = state == .selected
        let isPreviewArmed = state == .previewing
        let key = previewKey(for: voice)
        let isLoading = synthesizingKey == key
        let isPlaying = appState.player.playingKey == key && appState.player.isPlaying
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        return VStack(alignment: .leading, spacing: 10) {
            Button { handleSelect(voice) } label: {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top) {
                        AcousticVoiceOrb(
                            name: voice.name,
                            size: isSelected ? 50 : 48,
                            isCloned: voice.isCloned,
                            isActive: isSelected || isPlaying || isPreviewArmed
                        )
                        Spacer(minLength: 4)
                        if isPreviewArmed {
                            Text("Use")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(Theme.onAccent)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Theme.accentColor, in: Capsule())
                        } else if isSelected {
                            HStack(spacing: 4) {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(Color(red: 0.78, green: 0.50, blue: 0.16))
                                Text("Active")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(colorScheme == .dark ? Theme.accentText : Color(red: 0.52, green: 0.34, blue: 0.12))
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(
                                colorScheme == .dark
                                    ? Theme.accentColor.opacity(0.20)
                                    : Color(red: 0.96, green: 0.91, blue: 0.80),
                                in: Capsule()
                            )
                        } else if appState.voiceStore.isFavourite(voice) {
                            Image(systemName: "heart.fill")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(Theme.accentText)
                                .padding(4)
                        }
                        compareBadge(for: voice)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(voice.name)
                            .font(.system(size: 20, weight: .semibold, design: .serif))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.80)
                        Text(isPreviewArmed
                             ? (isLoading ? "Preparing…" : "Tap again to use")
                             : (voice.isCloned ? "Cloned · Personal" : PresetVoices.shortTone(for: voice)))
                            .font(.system(size: 12, weight: isPreviewArmed ? .semibold : .regular))
                            .foregroundStyle(isPreviewArmed ? Theme.accentText : Theme.textSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(accessibilityLabel(for: voice, state: state))
            .accessibilityHint(tileHint(for: voice, state: state))
            .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            .accessibilityAction(named: "Use voice") { handleUseVoice(voice) }
            .accessibilityAction(named: "Preview") { handlePreview(voice) }
            .accessibilityAction(named: appState.voiceStore.isFavourite(voice) ? "Unfavourite" : "Favourite") {
                toggleFavouriteVerified(voice)
            }

            HStack(alignment: .center, spacing: 6) {
                MiniVoiceWaveform(
                    seed: voice.name,
                    isActive: isSelected || isPreviewArmed,
                    isPlaying: isPlaying,
                    accent: Theme.accentColor
                )
                Spacer(minLength: 4)
                Button {
                    handlePreview(voice)
                } label: {
                    ZStack {
                        Circle()
                            .fill((isSelected || isPlaying || isLoading)
                                  ? Theme.textPrimary
                                  : Theme.elevatedColor)
                            .frame(width: 36, height: 36)
                        if isLoading {
                            ProgressView().controlSize(.mini).tint(Theme.backgroundColor)
                        } else {
                            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle((isSelected || isPlaying) ? Theme.backgroundColor : Theme.textPrimary)
                                .offset(x: isPlaying ? 0 : 1)
                        }
                    }
                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                    .contentShape(Circle())
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel((isLoading || isPlaying) ? "Stop previewing \(voice.name)" : "Preview \(voice.name)")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading)
        .background(Theme.surfaceColor, in: shape)
        .overlay(
            shape.strokeBorder(
                (isSelected || isPreviewArmed) ? Theme.accentColor.opacity(isPreviewArmed ? 0.90 : 0.68) : Theme.hairline.opacity(0.75),
                lineWidth: (isSelected || isPreviewArmed) ? 1.5 : 0.65
            )
        )
        .shadow(
            color: (isSelected || isPreviewArmed)
                ? Theme.accentColor.opacity(colorScheme == .dark ? 0.20 : 0.16)
                : .black.opacity(colorScheme == .dark ? 0.22 : 0.04),
            radius: (isSelected || isPreviewArmed) ? 14 : 8, x: 0, y: 5
        )
        .contextMenu { contextMenuItems(for: voice) }
    }

    /// Play badge: previews without selecting. 44pt touch target.
    private func previewBadge(_ voice: VoiceProfile, state: TileState, size: CGFloat = 32) -> some View {
        let key = previewKey(for: voice)
        let isLoading = synthesizingKey == key
        let isPlaying = appState.player.playingKey == key && appState.player.isPlaying
        return Button { handlePreview(voice) } label: {
            ZStack {
                Circle()
                    .fill((isLoading || isPlaying) ? Theme.accentColor : Theme.elevatedColor)
                    .frame(width: size, height: size)
                    .overlay(Circle().strokeBorder(
                        state == .selected ? Theme.accentColor : Theme.hairline,
                        lineWidth: state == .selected ? 1.5 : 0.75))
                if isLoading {
                    ProgressView().controlSize(.small).tint(Theme.onAccent)
                } else {
                    Image(systemName: isPlaying ? "speaker.wave.2.fill" : "play.fill")
                        .font(.system(size: size * 0.42, weight: .bold))
                        .foregroundStyle(isPlaying ? Theme.onAccent : Theme.accentText)
                }
            }
            .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel((isLoading || isPlaying)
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
                        .foregroundStyle(Theme.textPrimary)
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
        return HStack(spacing: 12) {
            Button { handleSelect(voice) } label: {
                HStack(spacing: 12) {
                    VoiceAvatar(name: voice.name, size: 46, isCloned: voice.isCloned)
                        .overlay(
                            Circle().strokeBorder(
                                state == .selected ? Theme.accentColor : Theme.hairline,
                                lineWidth: state == .selected ? 2.5 : 0.75
                            )
                        )
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(voice.name)
                                .font(.body.weight(.semibold))
                                .foregroundStyle(Theme.textPrimary)
                                .lineLimit(1)
                            if appState.voiceStore.isFavourite(voice) {
                                Image(systemName: "heart.fill")
                                    .font(.caption2)
                                    .foregroundStyle(Theme.accentText)
                            }
                            if state == .selected {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(Theme.accentColor)
                            }
                        }
                        Text(caption(for: voice, state: state))
                            .font(.caption)
                            .foregroundStyle(state == .selected || state == .previewing ? Theme.accentText : Theme.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if voice.isCloned {
                        Text("Cloned")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Theme.elevatedColor, in: Capsule())
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: Theme.minTouchTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(accessibilityLabel(for: voice, state: state))
            .accessibilityHint(tileHint(for: voice, state: state))
            .accessibilityAddTraits(state == .selected ? [.isSelected] : [])

            previewBadge(voice, state: state, size: 32)
        }
        .padding(.vertical, 6)
        .contextMenu { contextMenuItems(for: voice) }
    }

    @ViewBuilder
    private func contextMenuItems(for voice: VoiceProfile) -> some View {
        Button {
            handleUseVoice(voice)
        } label: {
            Label("Use voice", systemImage: "checkmark.circle")
        }
        if let onOpenStudio {
            Button {
                onOpenStudio(voice)
            } label: {
                Label("Voice Studio…", systemImage: "slider.horizontal.3")
            }
        }
        Button {
            toggleFavouriteVerified(voice)
        } label: {
            Label(
                appState.voiceStore.isFavourite(voice) ? "Unfavourite" : "Favourite",
                systemImage: appState.voiceStore.isFavourite(voice) ? "heart.slash" : "heart"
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

    static func isArmedFresh(armedAt: Date?, now: Date = Date()) -> Bool {
        armedAt.map { let age = now.timeIntervalSince($0); return age >= 0 && age < 10 } ?? false
    }

    private var armedIsFresh: Bool {
        Self.isArmedFresh(armedAt: armedAt)
    }

    private func tileState(for voice: VoiceProfile) -> TileState {
        let key = previewKey(for: voice)
        // Same freshness predicate as tap handling, so the tile never
        // says "Tap again" after the armed window has expired.
        if synthesizingKey == key
            || (armedKey == key && armedIsFresh)
            || (appState.player.isPlaying && appState.player.playingKey == key) {
            return .previewing
        }
        if isSelected(voice) { return .selected }
        return .idle
    }

    private func caption(for voice: VoiceProfile, state: TileState) -> String {
        if compareMode {
            if compareA?.id == voice.id { return "Voice A · \(voice.toneDescription)" }
            if compareB?.id == voice.id { return "Voice B · \(voice.toneDescription)" }
        }
        switch state {
        case .selected: return "Selected · \(voice.toneDescription)"
        case .previewing:
            return synthesizingKey == previewKey(for: voice)
                ? "Preparing…" : "Tap again to select"
        case .idle: return voice.toneDescription
        }
    }

    private func tileHint(for voice: VoiceProfile, state: TileState) -> String {
        if compareMode { return "Assigns this voice to compare slot A or B. Tap a chosen voice again to clear it." }
        switch state {
        case .previewing: return "Tap again to select this voice"
        case .selected: return "Plays a sample of the selected voice"
        case .idle: return "Plays a sample. Tap again to select"
        }
    }

    @ViewBuilder
    private func compareBadge(for voice: VoiceProfile) -> some View {
        if compareMode, compareA?.id == voice.id || compareB?.id == voice.id {
            Text(compareA?.id == voice.id ? "A" : "B")
                .font(.caption.weight(.bold))
                .foregroundStyle(Theme.onAccent)
                .frame(width: 24, height: 24)
                .background(Theme.accentColor, in: Circle())
                .overlay(Circle().strokeBorder(Theme.surfaceColor, lineWidth: 1.5))
                .accessibilityHidden(true)
        }
    }

    private func accessibilityLabel(for voice: VoiceProfile, state: TileState) -> String {
        let kind = voice.toneDescription
        switch state {
        case .selected: return "\(voice.name), \(kind), selected"
        case .previewing: return "\(voice.name), \(kind), previewing"
        case .idle: return "\(voice.name), \(kind)"
        }
    }

    // MARK: - Tap / preview

    /// Tile tap previews first; tapping the previewing voice again
    /// selects it (reader: applies from the next unplayed sentence,
    /// sheet auto-closes, playback auto-resumes). In compare mode,
    /// taps assign A then B instead.
    private func handleSelect(_ voice: VoiceProfile) {
        if compareMode {
            if compareA?.id == voice.id {
                // Clearing the slot that is previewing must not
                // leave orphan preview audio playing.
                stopPreviewIfPreviewing(voice)
                compareA = nil
                AccessibilityAnnouncer.announce("Voice A cleared.")
            } else if compareB?.id == voice.id {
                stopPreviewIfPreviewing(voice)
                compareB = nil
                AccessibilityAnnouncer.announce("Voice B cleared.")
            } else if compareA == nil {
                compareA = voice
                AccessibilityAnnouncer.announce("Voice A: \(voice.name). Tap another voice for B.")
            } else if compareB == nil {
                compareB = voice
                AccessibilityAnnouncer.announce("Voice B: \(voice.name). Play A and B to compare.")
            } else {
                // Replacing B orphans the old B voice; stop its
                // preview if that is what is playing/synthesising.
                // A also shifts (old B becomes A): stop A's preview
                // too, or it plays under the wrong slot label.
                stopPreviewIfPreviewing(compareB)
                stopPreviewIfPreviewing(compareA)
                let shifted = compareB
                compareA = shifted
                compareB = voice
                AccessibilityAnnouncer.announce(
                    "Voice A: \(shifted?.name ?? ""). Voice B: \(voice.name).")
            }
            return
        }
        let key = previewKey(for: voice)
        let decision = VoicePickerTapDecision.decide(
            armedKey: armedKey, armedAt: armedAt, key: key,
            synthesizingKey: synthesizingKey,
            playingKey: appState.player.isPlaying
                ? appState.player.playingKey : nil)
        guard decision == .select else {
            armedKey = key
            armedAt = Date()
            armedExpiryTask?.cancel()
            armedExpiryTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard !Task.isCancelled else { return }
                if armedKey == key {
                    armedKey = nil
                    armedAt = nil
                }
            }
            startPreview(voice, key: key)
            AccessibilityAnnouncer.announce(
                "Previewing \(voice.name). Tap again to select.")
            return
        }
        stopPreview()
        onSelect(voice)
        AccessibilityAnnouncer.announce("\(voice.name) selected")
    }

    private func toggleFavouriteVerified(_ voice: VoiceProfile) {
        let wasFavourite = appState.voiceStore.isFavourite(voice)
        appState.voiceStore.toggleFavourite(voice)
        if appState.voiceStore.isFavourite(voice) == wasFavourite {
            errorMessage = "Favourite could not be saved. Try again."
        }
    }

    /// Context-menu / compare "Use" selects directly, no preview gate.
    private func handleUseVoice(_ voice: VoiceProfile) {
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
                let key = voice.map { previewKey(for: $0) }
                let isLoading = key != nil && synthesizingKey == key
                let isPlaying = key != nil && appState.player.playingKey == key && appState.player.isPlaying
                Button {
                    guard let voice else { return }
                    if isLoading || isPlaying {
                        stopPreview()
                    } else if let key {
                        startPreview(voice, key: key)
                    }
                } label: {
                    HStack(spacing: 5) {
                        if isLoading {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: isPlaying ? "stop.fill" : "play.fill")
                        }
                        Text(isPlaying ? "Stop \(label)" : (isLoading ? "Loading…" : "Play \(label)"))
                            .lineLimit(1)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isPlaying ? Theme.onAccent : Theme.textPrimary)
                    .frame(maxWidth: .infinity, minHeight: Theme.minTouchTarget)
                    .background(isPlaying ? Theme.accentColor : Theme.elevatedColor, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(voice == nil)
                .opacity(voice == nil ? 0.45 : 1)
                .accessibilityLabel(voice.map { isPlaying ? "Stop voice \(label), \($0.name)" : "Play voice \(label), \($0.name)" } ?? "Play voice \(label)")
                Button {
                    if let voice {
                        setCompareMode(false)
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
                .accessibilityLabel(voice.map { "Use voice \(label), \($0.name)" } ?? "Use voice \(label)")
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// Play badge previews only; tapping again stops the preview.
    private func handlePreview(_ voice: VoiceProfile) {
        let key = previewKey(for: voice)
        if synthesizingKey == key
            || (appState.player.isPlaying && appState.player.playingKey == key) {
            stopPreview()
            return
        }
        armedKey = nil
        startPreview(voice, key: key)
    }

    /// Stops this picker's preview only when it belongs to `voice`
    /// (compare clear/replace/delete of that slot).
    private func stopPreviewIfPreviewing(_ voice: VoiceProfile?) {
        guard let voice, ownPreviewKey == previewKey(for: voice) else { return }
        stopPreview()
    }

    private func stopPreview() {
        previewGeneration += 1
        previewTask?.cancel()
        previewTask = nil
        armedExpiryTask?.cancel()
        armedExpiryTask = nil
        // Only stop playback this picker started — never another
        // surface's preview that happens to share a key prefix.
        if let playingKey = appState.player.playingKey,
           playingKey == ownPreviewKey || playingKey == audiblePreviewKey {
            appState.player.stop(persistPosition: false)
        }
        ownPreviewKey = nil
        audiblePreviewKey = nil
        synthesizingKey = nil
        armedKey = nil
        armedAt = nil
    }

    /// Cheap render-path identity: no filesystem stats. Includes every
    /// audible input (language, expressiveness, per-voice tuning and
    /// pronunciations, designed recipe). Clone file metadata is folded
    /// into the cache *filename* once per tap in `previewCacheURL`.

    /// Deterministic (FNV-1a) fingerprint — `Hasher` is seeded per
    /// launch, which would orphan cached preview files every relaunch.
    static func tuningFingerprint(_ tuning: VoiceStudioTuning, extra: String = "") -> String {
        var hash: UInt64 = 14695981039346656037
        func mix(_ text: String) {
            for byte in text.utf8 {
                hash ^= UInt64(byte)
                hash &*= 1099511628211
            }
            hash ^= 0xFF
            hash &*= 1099511628211
        }
        mix(String(tuning.pace))
        mix(tuning.stylePresetRaw)
        for entry in tuning.pronunciations {
            mix(entry.word)
            mix(entry.spoken)
        }
        mix(extra)
        return String(hash, radix: 16)
    }

    private func previewKey(for voice: VoiceProfile) -> String {
        let base = VoiceStore.favouriteKey(for: voice)
        let tuning = appState.voiceStore.tuning(for: voice)
        return "voice-preview-\(base)"
            + "-\(appState.engine.language.rawValue)"
            + "-\(appState.engine.expressiveness.rawValue)"
            + "-\(Self.tuningFingerprint(tuning, extra: voice.designedRecipe?.cacheKey ?? ""))"
    }

    private func cloneFileMeta(for voice: VoiceProfile) -> String {
        guard voice.isCloned else { return "" }
        return [voice.voiceDataFilename, voice.referenceFilename].compactMap { name -> String? in
            guard let name, !name.isEmpty else { return nil }
            let fileURL = AppDirectories.voices.appendingPathComponent(name)
            let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = vals?.fileSize ?? 0
            let mtime = Int(vals?.contentModificationDate?.timeIntervalSince1970 ?? 0)
            return "\(size)-\(mtime)"
        }.joined(separator: "_")
    }

    private func previewCacheURL(for voice: VoiceProfile, key: String) -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = caches.appendingPathComponent("VoicePreviews", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        AppDirectories.excludeFromBackup(dir)
        let meta = cloneFileMeta(for: voice)
        let fullKey = meta.isEmpty ? key : "\(key)-\(meta)"
        let safeKey = fullKey.replacingOccurrences(of: "/", with: "_")
        return dir.appendingPathComponent("\(safeKey).wav")
    }

    private func startPreview(_ voice: VoiceProfile, key: String) {
        // Generation token: a same-voice restart reuses the same key, so
        // key equality alone let a cancelled synthesis play/write late.
        previewGeneration += 1
        let generation = previewGeneration
        previewTask?.cancel()
        previewTask = nil
        synthesizingKey = nil
        errorMessage = nil
        ownPreviewKey = key
        onPreviewStart?()
        // Bundled previews are default English/natural only; using one
        // for another language/tuning would sound wrong.
        let tuning = appState.voiceStore.tuning(for: voice)
        let bundledMatchesSettings = appState.engine.language == .english
            && appState.engine.expressiveness == .natural
            && tuning.pace == 1.0
            && (TTSEngine.Expressiveness(rawValue: tuning.stylePresetRaw) ?? .natural) == .natural
            && tuning.pronunciations.isEmpty
        if bundledMatchesSettings, let bundledURL = PresetVoices.bundledPreviewURL(for: voice) {
            appState.player.play(url: bundledURL, key: key, title: "\(voice.name) preview", text: previewSentence)
            if appState.player.playingKey == key && appState.player.isPlaying {
                audiblePreviewKey = key
                return
            }
        }
        let cachedURL = previewCacheURL(for: voice, key: key)
        if FileManager.default.fileExists(atPath: cachedURL.path) {
            appState.player.play(url: cachedURL, key: key, title: "\(voice.name) preview", text: previewSentence)
            if appState.player.playingKey == key && appState.player.isPlaying {
                audiblePreviewKey = key
                return
            }
            // Cached file unreadable/silent: regenerate instead of
            // leaving a tap that appears to do nothing.
        }
        synthesizingKey = key
        previewTask = Task {
            await preview(voice, key: key, cacheURL: cachedURL, generation: generation)
        }
    }

    private func preview(
        _ voice: VoiceProfile, key: String, cacheURL: URL, generation: Int
    ) async {
        defer {
            if generation == previewGeneration, synthesizingKey == key {
                synthesizingKey = nil
            }
        }
        do {
            let wavData = try await appState.engine.synthesize(text: previewSentence, voice: voice)
            try Task.checkCancellation()
            guard generation == previewGeneration, synthesizingKey == key else { return }
            if voice.isCloned && !appState.voiceStore.clonedVoices.contains(where: { $0.id == voice.id }) {
                return
            }
            try wavData.write(to: cacheURL, options: .atomic)
            appState.player.play(url: cacheURL, key: key, title: "\(voice.name) preview", text: previewSentence)
            if appState.player.playingKey == key {
                audiblePreviewKey = key
            }
        } catch is CancellationError {
            return
        } catch {
            if generation == previewGeneration, synthesizingKey == key {
                errorMessage = TTSEngine.friendlyMessage(for: error)
                if armedKey == key { armedKey = nil }
            }
        }
    }
}

// MARK: - Voice picker filtering / tap state (pure)

/// Search + tone + favourites filtering, extracted from the view so
/// the catalogue behaviour (including designed voices, which are
/// presets with a recipe, never clones) is unit testable.
enum VoicePickerFilter {
    static func searchableFields(for voice: VoiceProfile) -> [String] {
        let licence = voice.presetID.flatMap { PresetVoices.licences[$0] } ?? ""
        let designed = voice.designedRecipe
        return [
            voice.name,
            voice.toneDescription,
            voice.presetID ?? "",
            voice.isDesigned
                ? "designed"
                : (voice.isCloned ? "cloned custom personal" : "preset narrator"),
            licence,
            designed?.character ?? "",
            designed?.seedName ?? "",
            designed?.licence ?? "",
        ]
    }

    static func matches(
        _ voice: VoiceProfile,
        query: String,
        toneFilter: VoicePickerGrid.ToneFilter,
        favouritesOnly: Bool,
        isFavourite: Bool
    ) -> Bool {
        if favouritesOnly && !isFavourite { return false }
        if !toneFilter.matches(voice, isFavourite: isFavourite) {
            return false
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        return searchableFields(for: voice).contains {
            $0.localizedCaseInsensitiveContains(trimmed)
        }
    }

    static func filtered(
        _ voices: [VoiceProfile],
        query: String,
        toneFilter: VoicePickerGrid.ToneFilter,
        favouritesOnly: Bool,
        isFavourite: (VoiceProfile) -> Bool
    ) -> [VoiceProfile] {
        voices.filter { voice in
            matches(
                voice, query: query, toneFilter: toneFilter,
                favouritesOnly: favouritesOnly,
                isFavourite: isFavourite(voice))
        }
    }
}

/// Two-tap preview-then-select: the first tap on a voice previews and
/// arms it; a second tap while the arm is fresh (10s), while its
/// preview is synthesising, or while its preview is audible selects
/// it. Any other tap (different voice, expired arm) previews again —
/// it must never select a voice the user has not just heard.
enum VoicePickerTapDecision: Equatable {
    case preview
    case select

    static func decide(
        armedKey: String?,
        armedAt: Date?,
        key: String,
        synthesizingKey: String?,
        playingKey: String?,
        now: Date = Date()
    ) -> VoicePickerTapDecision {
        if armedKey == key,
           VoicePickerGrid.isArmedFresh(armedAt: armedAt, now: now) {
            return .select
        }
        if synthesizingKey == key { return .select }
        if playingKey == key { return .select }
        return .preview
    }
}
