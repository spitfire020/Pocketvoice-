import SwiftUI

struct AboutView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    var isSheet = false
    @AppStorage("libraryAudioFormat") private var libraryAudioFormatRaw = LibraryAudioFormat.wav.rawValue
    @AppStorage("voicePolishPreset") private var voicePolishRaw = VoicePolishPreset.natural.rawValue
    @State private var autoCopySharedText = false
    @State private var cacheCleared = false
    @State private var voicesBytes: Int64 = 0
    @State private var tempBytes: Int64 = 0
    @State private var synthesisCacheBytes: Int64 = 0
    @State private var newWord = ""
    @State private var newSpoken = ""
    @State private var showAddPronunciation = false
    @State private var showDiagnostics = false
    @State private var showAttribution = false
    @State private var previewingID: UUID?
    @State private var previewTask: Task<Void, Never>?
    @State private var previewError: String?
    private enum DictField { case word, spoken }
    @FocusState private var dictFocus: DictField?
    @AppStorage(AppearanceMode.storageKey) private var appearanceModeRaw = AppearanceMode.system.rawValue
    @AppStorage(PaperTextureMode.storageKey) private var paperTextureModeRaw = PaperTextureMode.page.rawValue
    @AppStorage("iCloudSyncEnabled") private var iCloudSyncEnabled = false
    @AppStorage("iCloudLastSync") private var iCloudLastSync: Double = 0
    @State private var iCloudStatus: String?
    @State private var iCloudSyncing = false
    @State private var iCloudContainerURL: URL?
    @State private var iCloudChecked = false
    @State private var pendingPrecision: TTSEngine.ModelPrecision?

    private static let autoCopyKey = "autoCopySharedText"

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if !isSheet && horizontalSizeClass != .regular {
                            Button {
                                appState.selectedTab = .home
                            } label: {
                                Label("Home", systemImage: "chevron.left")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Theme.accentText)
                                    .frame(minHeight: Theme.minTouchTarget)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Back to Home")
                        }
                        HStack(alignment: .center, spacing: 12) {
                            PageHeader(eyebrow: "Pocket Reader · Preferences", title: "Settings")
                            if isSheet {
                                Button("Done") { dismiss() }
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(Theme.backgroundColor)
                                    .padding(.horizontal, 16)
                                    .frame(minHeight: 38)
                                    .background(Theme.textPrimary, in: Capsule())
                                    .buttonStyle(PressableButtonStyle())
                                    .accessibilityLabel("Close Settings")
                            }
                        }
                        appCard
                        appearanceCard
                        storageCard
                        safariShareCard
                        pronunciationCard
                        iCloudSyncCard
                        privacyCard
                        diagnosticsCard
                        attributionCard
                    }
                    .padding(.horizontal, Theme.screenMargin)
                    .padding(.top, isSheet ? 16 : 8)
                    .padding(.bottom, 28)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .navigationTitle("Settings")
            .toolbar(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { dictFocus = nil }
                }
            }
            .onAppear {
                autoCopySharedText = Self.readAutoCopyPreference()
                Task { await refreshStorage() }
            }
            .task {
                let container = await Task.detached(priority: .utility) {
                    FileManager.default.url(forUbiquityContainerIdentifier: nil)
                }.value
                iCloudContainerURL = container
                iCloudChecked = true
            }
            .onDisappear {
                previewTask?.cancel()
                previewTask = nil
                previewingID = nil
            }
            .onChange(of: appState.selectedTab) { _, tab in
                if tab == .about {
                    autoCopySharedText = Self.readAutoCopyPreference()
                    Task { await refreshStorage() }
                }
            }
            .onChange(of: appState.voiceStore.clonedVoices.count) { _, _ in
                Task { await refreshStorage() }
            }
            .onChange(of: appState.libraryStore.downloadedBytes) { _, _ in
                Task { await refreshStorage() }
            }
            .confirmationDialog(
                "Switch speech model?",
                isPresented: Binding(
                    get: { pendingPrecision != nil },
                    set: { if !$0 { pendingPrecision = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let precision = pendingPrecision {
                    Button("Switch model (~\(precision.approximateMB) MB)") {
                        pendingPrecision = nil
                        Self.clearVoicePreviewsCache()
                        Task { await appState.engine.setPrecision(precision) }
                    }
                }
                Button("Cancel", role: .cancel) { pendingPrecision = nil }
            } message: {
                if let precision = pendingPrecision {
                    Text("Switching to \(precision.title) downloads approximately \(precision.approximateMB) MB if not already cached on this device.")
                }
            }
        }
    }

    private static func readAutoCopyPreference() -> Bool {
        if let group = AppGroupResolver.defaults {
            return group.bool(forKey: autoCopyKey)
        }
        return false
    }

    private static func writeAutoCopyPreference(_ enabled: Bool) {
        if let group = AppGroupResolver.defaults {
            group.set(enabled, forKey: autoCopyKey)
        }
    }

    private static func clearVoicePreviewsCache() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        try? FileManager.default.removeItem(at: caches.appendingPathComponent("VoicePreviews", isDirectory: true))
    }

    // MARK: - Brand Card

    private var appCard: some View {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        return Card(style: .hero) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Theme.surfaceColor)
                        .frame(width: 56, height: 56)
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(Theme.hairline, lineWidth: 0.9)
                        )
                    Image(systemName: "waveform")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(Theme.accentColor)
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text("Pocket Reader")
                            .font(.system(.title3, design: .serif).weight(.bold))
                        StatusPill(title: "v\(version)")
                    }
                    Text("On-device English speech & voice cloning with Pocket TTS.")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                }
                Spacer()
            }
        }
    }

    // MARK: - Appearance (single design system)

    private var appearanceCard: some View {
        Card(style: .standard) {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Appearance")
                        .font(Theme.headlineFont).foregroundStyle(Theme.textPrimary)
                    Text("Paper Reader · Cream in light, charcoal in dark, amber accent.")
                        .font(.caption).foregroundStyle(Theme.textSecondary)
                }

                HStack(spacing: 10) {
                    ForEach(AppearanceMode.allCases) { mode in
                        let selected = appearanceModeRaw == mode.rawValue
                        Button {
                            appearanceModeRaw = mode.rawValue
                        } label: {
                            VStack(spacing: 6) {
                                appearanceThumbnail(for: mode)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 52)
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .strokeBorder(selected ? Theme.accentColor : Theme.hairline,
                                                          lineWidth: selected ? 2 : 0.9)
                                    )
                                Text(mode.title)
                                    .font(.caption.weight(selected ? .bold : .medium))
                                    .foregroundStyle(selected ? Theme.accentText : Theme.textSecondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(mode.title) appearance")
                        .accessibilityAddTraits(selected ? [.isSelected] : [])
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Page texture")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.textSecondary)
                    HStack(spacing: 8) {
                        ForEach(PaperTextureMode.allCases) { texture in
                            let selected = paperTextureModeRaw == texture.rawValue
                            Button {
                                paperTextureModeRaw = texture.rawValue
                            } label: {
                                VStack(spacing: 5) {
                                    textureSwatch(for: texture)
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 32)
                                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                .strokeBorder(selected ? Theme.accentColor : Theme.hairline,
                                                              lineWidth: selected ? 2 : 0.9)
                                        )
                                    Text(texture.title)
                                        .font(.caption2.weight(selected ? .bold : .medium))
                                        .foregroundStyle(selected ? Theme.accentText : Theme.textSecondary)
                                        .lineLimit(1)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(texture.title) page texture")
                            .accessibilityAddTraits(selected ? [.isSelected] : [])
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func appearanceThumbnail(for mode: AppearanceMode) -> some View {
        let cream = Color(red: 250/255, green: 246/255, blue: 239/255)
        let charcoal = Color(red: 22/255, green: 20/255, blue: 17/255)
        let ink = Color(red: 28/255, green: 25/255, blue: 23/255)
        let creamInk = Color(red: 245/255, green: 239/255, blue: 230/255)
        let amber = Color(red: 217/255, green: 119/255, blue: 6/255)

        ZStack {
            switch mode {
            case .light:
                cream
            case .dark:
                charcoal
            case .system:
                HStack(spacing: 0) {
                    cream
                    charcoal
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                Capsule()
                    .fill(mode == .dark ? creamInk : ink)
                    .frame(width: 28, height: 3.5)
                Capsule()
                    .fill(amber)
                    .frame(width: 42, height: 3.5)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
        }
        .accessibilityHidden(true)
    }

    private func textureSwatch(for mode: PaperTextureMode) -> some View {
        let isDark = colorScheme == .dark
        let base = isDark
            ? Color(red: 26/255, green: 23/255, blue: 20/255)
            : Color(red: 250/255, green: 246/255, blue: 239/255)
        return ZStack {
            base
            switch mode {
            case .page:
                Image(uiImage: isDark ? PaperTextureCache.pageDarkTile : PaperTextureCache.pageLightTile)
                    .resizable(resizingMode: .tile)
                    .blendMode(isDark ? .softLight : .multiply)
                    .opacity(isDark ? 0.85 : 1.0)
            case .linen:
                Image(uiImage: isDark ? PaperTextureCache.linenDarkTile : PaperTextureCache.linenLightTile)
                    .resizable(resizingMode: .tile)
                    .blendMode(isDark ? .softLight : .multiply)
                    .opacity(isDark ? 0.85 : 1.0)
            case .subtle:
                Image(uiImage: isDark ? PaperTextureCache.pageDarkTile : PaperTextureCache.pageLightTile)
                    .resizable(resizingMode: .tile)
                    .blendMode(isDark ? .softLight : .multiply)
                    .opacity(isDark ? 0.35 : 0.45)
            case .flat:
                EmptyView()
            }
        }
        .accessibilityHidden(true)
    }

    // MARK: - Audio, Model & Storage


    // MARK: - iCloud Sync

    /// iCloud Documents sync for library metadata/clips, cloned voices,
    /// bookmarks, and pronunciation dictionary. Requires the iCloud
    /// entitlement (paid Apple Developer Program); under free sideload
    /// signing the ubiquity container is unavailable and this degrades
    /// to an explanatory status instead of failing.
    private var iCloudSyncCard: some View {
        Card(style: .standard) {
            VStack(alignment: .leading, spacing: 12) {
                SectionTitle(
                    title: "iCloud backup",
                    subtitle: "Back up library, cloned voices, bookmarks, and dictionary to iCloud Drive."
                )
                Toggle("Back up to iCloud", isOn: $iCloudSyncEnabled)
                    .disabled(!iCloudChecked || iCloudContainerURL == nil)
                    .tint(Theme.accentColor)
                    .onChange(of: iCloudSyncEnabled) { _, enabled in
                        if enabled { Task { await runICloudSync() } }
                    }
                if !iCloudChecked {
                    Label("Checking iCloud availability…", systemImage: "icloud")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                } else if iCloudContainerURL == nil {
                    Label("iCloud isn't available in this build. It needs the paid Apple Developer Program iCloud entitlement; free sideload signing can't provision it. Your data stays on this iPhone.",
                          systemImage: "icloud.slash")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                } else {
                    HStack {
                        Button {
                            Task { await runICloudSync() }
                        } label: {
                            if iCloudSyncing {
                                ProgressView().controlSize(.small)
                            } else {
                                Label("Back up now", systemImage: "arrow.triangle.2.circlepath.icloud")
                            }
                        }
                        .buttonStyle(.bordered)
                        .disabled(iCloudSyncing || !iCloudSyncEnabled)
                        Spacer()
                        if iCloudLastSync > 0 {
                            Text("Last backed up \(Date(timeIntervalSince1970: iCloudLastSync).formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption)
                                .foregroundStyle(Theme.textSecondary)
                        }
                    }
                }
                if let iCloudStatus {
                    Text(iCloudStatus)
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                }
            }
        }
    }

    private func runICloudSync() async {
        guard let container = iCloudContainerURL else {
            iCloudStatus = "Unavailable: needs paid Developer iCloud entitlement."
            return
        }
        iCloudSyncing = true
        defer { iCloudSyncing = false }
        let hasClips = !appState.libraryStore.clips.isEmpty
        let hasVoices = !appState.voiceStore.clonedVoices.isEmpty
        let hasPronunciations = !appState.pronunciationStore.entries.isEmpty
        let libraryDir = AppDirectories.library
        let voicesDir = AppDirectories.voices
        let documentsDir = AppDirectories.documents
        let result: Result<Int, Error> = await Task.detached(priority: .utility) {
            let fm = FileManager.default
            let remote = container.appendingPathComponent("Documents/PocketVoiceSync", isDirectory: true)
            let sources: [(local: URL, name: String, hasData: Bool)] = [
                (libraryDir.appendingPathComponent("clips.json"), "clips.json", hasClips),
                (voicesDir.appendingPathComponent("voices.json"), "voices.json", hasVoices),
                (documentsDir.appendingPathComponent("pronunciations.json"), "pronunciations.json", hasPronunciations),
                (documentsDir.appendingPathComponent("reader-bookmarks.json"), "reader-bookmarks.json", Self.hasNonEmptyBookmarksJSON(at: documentsDir.appendingPathComponent("reader-bookmarks.json"))),
            ]
            do {
                try fm.createDirectory(at: remote, withIntermediateDirectories: true)
                var copied = 0
                for source in sources where fm.fileExists(atPath: source.local.path) {
                    let dest = remote.appendingPathComponent(source.name)
                    if !source.hasData && fm.fileExists(atPath: dest.path) {
                        continue
                    }
                    let data = try Data(contentsOf: source.local)
                    try data.write(to: dest, options: .atomic)
                    copied += 1
                }
                // Audio + cloned voice data files (.bin), one folder each.
                let folders: [(dir: URL, name: String, extensions: Set<String>)] = [
                    (libraryDir, "LibraryAudio", ["wav", "m4a"]),
                    (voicesDir, "VoiceFiles", ["wav", "m4a", "bin"]),
                ]
                for folder in folders {
                    let destDir = remote.appendingPathComponent(folder.name, isDirectory: true)
                    try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
                    for file in (try? fm.contentsOfDirectory(at: folder.dir, includingPropertiesForKeys: nil)) ?? []
                    where !file.lastPathComponent.hasPrefix(".")
                        && folder.extensions.contains(file.pathExtension.lowercased()) {
                        let dest = destDir.appendingPathComponent(file.lastPathComponent)
                        if !fm.fileExists(atPath: dest.path) {
                            try fm.copyItem(at: file, to: dest)
                            copied += 1
                        }
                    }
                }
                return .success(copied)
            } catch {
                return .failure(error)
            }
        }.value
        switch result {
        case .success(let copied):
            iCloudLastSync = Date().timeIntervalSince1970
            iCloudStatus = "Backed up \(copied) item\(copied == 1 ? "" : "s") to iCloud."
        case .failure(let error):
            iCloudStatus = "Backup failed: \(error.localizedDescription)"
        }
    }

    private nonisolated static func hasNonEmptyBookmarksJSON(at url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        return object.values.contains { value in
            if let array = value as? [Any] { return !array.isEmpty }
            return true
        }
    }

    private var storageCard: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        return Card {
            VStack(alignment: .leading, spacing: 14) {
                SectionTitle(
                    title: "Audio, model & storage",
                    subtitle: "Once downloaded, everything runs offline."
                )

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        storageRow(
                            icon: "cpu.fill",
                            title: "Pocket TTS model",
                            detail: modelDetail,
                            accent: accent
                        )
                        modelStorageAction
                    }
                    if appState.engine.modelState == .preparing,
                       let progress = appState.engine.downloadProgress {
                        ProgressView(value: progress).tint(Theme.accentColor)
                        Text("\(Int((progress * Double(appState.engine.precision.approximateMB)).rounded())) of ~\(appState.engine.precision.approximateMB) MB")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Theme.textSecondary)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Model size & precision")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.textSecondary)
                    PaperSegmentedPicker(
                        options: TTSEngine.ModelPrecision.allCases.map {
                            (value: $0, title: $0.shortTitle, systemImage: String?.none)
                        },
                        selection: Binding(
                            get: { appState.engine.precision },
                            set: { newValue in
                                if newValue != appState.engine.precision {
                                    pendingPrecision = newValue
                                }
                            }))
                    .disabled(appState.engine.modelState == .loading || appState.engine.modelState == .preparing)
                }

                Toggle(isOn: Binding(
                    get: { appState.engine.useCompatibilityComputeUnits },
                    set: { enabled in
                        Task { await appState.engine.setCompatibilityComputeUnits(enabled) }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Compatibility mode")
                            .font(.subheadline)
                        Text("Skips Neural Engine if generation stalls or fails.")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                .tint(accent)
                .disabled(appState.engine.modelState == .loading || appState.engine.modelState == .preparing)

                Divider().overlay(Theme.hairline)

                VStack(alignment: .leading, spacing: 6) {
                    Text("Voice expressiveness")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.textSecondary)
                    PaperSegmentedPicker(
                        options: TTSEngine.Expressiveness.allCases.map {
                            (value: $0, title: $0.title, systemImage: String?.none)
                        },
                        selection: Binding(
                            get: { appState.engine.expressiveness },
                            set: { newValue in
                                appState.engine.expressiveness = newValue
                                Self.clearVoicePreviewsCache()
                            }))
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Studio voice polish (on save)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.textSecondary)
                    PaperSegmentedPicker(
                        options: VoicePolishPreset.allCases.map {
                            (value: $0, title: $0.title, systemImage: String?.none)
                        },
                        selection: Binding(
                            get: { VoicePolishPreset(rawValue: voicePolishRaw) ?? .natural },
                            set: { voicePolishRaw = $0.rawValue }))
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Library audio format")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.textSecondary)
                    PaperSegmentedPicker(
                        options: LibraryAudioFormat.allCases.map {
                            (value: $0, title: $0.title, systemImage: String?.none)
                        },
                        selection: Binding(
                            get: { LibraryAudioFormat(rawValue: libraryAudioFormatRaw) ?? .wav },
                            set: { libraryAudioFormatRaw = $0.rawValue }))
                }

                Divider().overlay(Theme.hairline)

                storageRow(
                    icon: "arrow.down.circle.fill",
                    title: "Offline library",
                    detail: "\(appState.libraryStore.clips.filter(\.isDownloaded).count) clips · \(PocketFormatters.bytes(appState.libraryStore.downloadedBytes))",
                    accent: accent
                )
                storageRow(
                    icon: "person.wave.2.fill",
                    title: "Cloned voices",
                    detail: "\(appState.voiceStore.clonedVoices.count) voices · \(PocketFormatters.bytes(voicesBytes))",
                    accent: accent
                )
                storageRow(
                    icon: "tray.fill",
                    title: "Temporary files & cache",
                    detail: PocketFormatters.bytes(tempBytes + synthesisCacheBytes),
                    accent: accent
                )

                Button {
                    Task { await clearTemporaryFiles() }
                } label: {
                    Label(cacheCleared ? "Temporary files cleared" : "Clear temporary files & cache",
                          systemImage: cacheCleared ? "checkmark" : "trash")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
                .tint(accent)
                .disabled(cacheCleared && tempBytes == 0 && synthesisCacheBytes == 0)
            }
        }
    }

    // MARK: - Safari Share & Shortcuts

    private var safariShareCard: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        let hasAppGroup = AppGroupResolver.defaults != nil
        return Card {
            VStack(alignment: .leading, spacing: 10) {
                SectionTitle(
                    title: "Safari Share & Shortcuts",
                    subtitle: "Extracts rendered page text and title — never just a raw URL."
                )
                Toggle(isOn: Binding(
                    get: { hasAppGroup ? autoCopySharedText : false },
                    set: { newValue in
                        guard hasAppGroup else { return }
                        autoCopySharedText = newValue
                        Self.writeAutoCopyPreference(newValue)
                    }
                )) {
                    Text("Also copy shared webpage text to clipboard")
                        .font(.subheadline)
                }
                .tint(accent)
                .disabled(!hasAppGroup)
                if !hasAppGroup {
                    Label("Unavailable in this build: sharing this preference requires a provisioned App Group (paid Apple Developer signing).",
                          systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                }
                Text("On iOS 18+, Share Extensions cannot force-open their app. Pocket Reader posts a tappable notification when allowed. For 1-tap Safari launch, build a Shortcut: Get Details of Safari Web Page (Body) → Pocket Reader: Read Text.")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
    }

    // MARK: - Pronunciation Dictionary

    private var pronunciationCard: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        let entries = appState.pronunciationStore.entries
        let shape = RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
        return Card {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    SectionTitle(
                        title: "Pronunciation dictionary",
                        subtitle: "Custom spoken spellings used in every generation."
                    )
                    Spacer()
                    if !entries.isEmpty {
                        Button(showAddPronunciation ? "Close" : "Add") {
                            withAnimation { showAddPronunciation.toggle() }
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.accentText)
                        .frame(minWidth: Theme.minTouchTarget, minHeight: Theme.minTouchTarget)
                    }
                }

                ForEach(entries) { entry in
                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(entry.word).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.textPrimary).lineLimit(2)
                            Text("sounds like “\(entry.spoken)”").font(.caption).foregroundStyle(Theme.textSecondary)
                        }
                        Spacer()
                        Button { preview(entry) } label: {
                            Group {
                                if previewingID == entry.id { ProgressView().controlSize(.small) } else { Image(systemName: "play.circle.fill") }
                            }
                            .foregroundStyle(accent)
                            .frame(minWidth: Theme.minTouchTarget, minHeight: Theme.minTouchTarget)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Preview \(entry.word)")
                        Button(role: .destructive) { deletePronunciation(entry) } label: {
                            Image(systemName: "trash")
                                .font(.caption)
                                .foregroundStyle(Theme.danger)
                                .frame(minWidth: Theme.minTouchTarget, minHeight: Theme.minTouchTarget)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Delete \(entry.word)")
                    }
                }

                if let previewError {
                    ErrorBanner(message: previewError)
                }

                if entries.isEmpty {
                    Text("No pronunciations yet. Add a word below and Pocket Reader will say it your way.")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                }
                if entries.isEmpty || showAddPronunciation {
                    VStack(spacing: 8) {
                        TextField("Word or name", text: $newWord)
                            .focused($dictFocus, equals: .word)
                            .submitLabel(.next)
                            .onSubmit { dictFocus = .spoken }
                            .accessibilityLabel("Word or name")
                            .paperField()
                        TextField("Sounds like", text: $newSpoken)
                            .focused($dictFocus, equals: .spoken)
                            .accessibilityLabel("Sounds like")
                            .submitLabel(.done)
                            .onSubmit {
                                if !newWord.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !newSpoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    appState.pronunciationStore.add(word: newWord, spoken: newSpoken)
                                    Self.clearVoicePreviewsCache()
                                    newWord = ""
                                    newSpoken = ""
                                    showAddPronunciation = false
                                    dictFocus = nil
                                }
                            }
                            .paperField()
                        PrimaryButton(
                            title: "Add pronunciation",
                            systemImage: "plus.circle.fill",
                            isEnabled: !newWord.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !newSpoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ) {
                            appState.pronunciationStore.add(word: newWord, spoken: newSpoken)
                            Self.clearVoicePreviewsCache()
                            newWord = ""
                            newSpoken = ""
                            showAddPronunciation = false
                            dictFocus = nil
                        }
                    }
                }
            }
        }
    }

    // MARK: - Privacy, Diagnostics & Attribution

    private var privacyCard: some View {
        Card(style: .subtle) {
            VStack(alignment: .leading, spacing: 8) {
                Label("Private & on-device", systemImage: "lock.shield.fill")
                    .font(.system(.subheadline, design: .serif).weight(.bold))
                    .foregroundStyle(Theme.success(for: colorScheme))
                Text("No account, no backend, no analytics. Only the one-time model download and URLs you explicitly extract touch the network. Only clone voices you own or have permission to use.")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var diagnosticsCard: some View {
        Card(style: .subtle) {
            DisclosureGroup("Advanced diagnostics", isExpanded: $showDiagnostics) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(diagnosticsText)
                        .font(.caption.monospaced())
                        .foregroundStyle(Theme.textSecondary)
                        .textSelection(.enabled)
                        .padding(.top, 6)
                    ShareLink(item: diagnosticsText) {
                        Label("Export diagnostics", systemImage: "square.and.arrow.up")
                            .font(.subheadline.weight(.semibold))
                    }
                }
            }
            .tint(Theme.adaptiveAccent(for: colorScheme))
        }
    }

    private var attributionCard: some View {
        Card(style: .subtle) {
            DisclosureGroup("Attribution & licences", isExpanded: $showAttribution) {
                VStack(alignment: .leading, spacing: 10) {
                    attributionRow(
                        title: "Pocket TTS by Kyutai",
                        detail: "Model weights licensed CC BY 4.0 (kyutai.org). Preset voices are CC BY 4.0 or CC0 recordings."
                    )
                    attributionRow(
                        title: "FluidAudio",
                        detail: "On-device CoreML runtime by Fluid Inference, Apache License 2.0 (github.com/FluidInference/FluidAudio)."
                    )
                    attributionRow(
                        title: "Your audio",
                        detail: "Speech you generate with your own cloned voice is yours to use, subject to the licences above."
                    )
                }
                .padding(.top, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .tint(Theme.adaptiveAccent(for: colorScheme))
        }
    }

    private func attributionRow(title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.subheadline.weight(.semibold))
            Text(detail).font(.caption).foregroundStyle(Theme.textSecondary)
        }
    }

    // MARK: - Helpers

    private func deletePronunciation(_ entry: PronunciationEntry) {
        if previewingID == entry.id {
            previewTask?.cancel()
            previewTask = nil
            previewingID = nil
        }
        let key = "pronunciation-preview-\(entry.id.uuidString)"
        if appState.player.playingKey == key {
            appState.player.stop(persistPosition: false)
        }
        appState.pronunciationStore.delete(entry)
        Self.clearVoicePreviewsCache()
    }

    private func preview(_ entry: PronunciationEntry) {
        previewTask?.cancel()
        previewError = nil
        let targetID = entry.id
        let voice = appState.selectedVoice
        previewingID = targetID
        previewTask = Task {
            defer {
                if previewingID == targetID {
                    previewingID = nil
                }
            }
            do {
                let data = try await appState.engine.synthesize(text: entry.word, voice: voice)
                try Task.checkCancellation()
                guard previewingID == targetID else { return }
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("pron-preview-\(targetID.uuidString).wav")
                try data.write(to: url, options: .atomic)
                appState.player.play(
                    url: url,
                    key: "pronunciation-preview-\(targetID.uuidString)",
                    title: entry.word,
                    text: entry.spoken
                )
            } catch is CancellationError {
                return
            } catch {
                if previewingID == targetID {
                    previewError = TTSEngine.friendlyMessage(for: error)
                }
            }
        }
    }

    private var modelDetail: String {
        switch appState.engine.modelState {
        case .ready:
            return "\(appState.engine.precision.title) · ready offline"
        case .notPrepared:
            return appState.engine.isCachedOnDisk
                ? "\(appState.engine.precision.shortTitle) · cached on device"
                : "\(appState.engine.precision.shortTitle) · not downloaded"
        case .preparing:
            return appState.engine.downloadPhaseText.isEmpty
                ? "Downloading \(appState.engine.precision.shortTitle)…"
                : appState.engine.downloadPhaseText
        case .loading:
            return "Loading CoreML models…"
        case .failed:
            return "Download failed — tap Retry"
        }
    }

    @ViewBuilder
    private var modelStorageAction: some View {
        switch appState.engine.modelState {
        case .ready:
            StatusPill(title: "Ready")
        case .notPrepared:
            Button(appState.engine.isCachedOnDisk ? "Load" : "Download") {
                Task { await appState.engine.prepare() }
            }
            .font(.caption.weight(.bold))
            .foregroundStyle(Theme.accentText)
            .padding(.horizontal, 12)
            .frame(minHeight: 32)
            .background(Theme.accentColor.opacity(0.14), in: Capsule())
            .buttonStyle(PressableButtonStyle())
        case .preparing, .loading:
            Button("Cancel", role: .destructive) {
                appState.engine.cancelPrepare()
            }
            .font(.caption.weight(.semibold))
            .frame(minHeight: 32)
        case .failed:
            Button("Retry") {
                Task { await appState.engine.prepare() }
            }
            .font(.caption.weight(.bold))
            .foregroundStyle(Theme.accentText)
            .padding(.horizontal, 12)
            .frame(minHeight: 32)
            .background(Theme.accentColor.opacity(0.14), in: Capsule())
            .buttonStyle(PressableButtonStyle())
        }
    }

    private func storageRow(icon: String, title: String, detail: String, accent: Color) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(accent)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.subheadline.weight(.medium))
                Text(detail).font(.caption).foregroundStyle(Theme.textSecondary)
            }
            Spacer()
        }
        .accessibilityElement(children: .combine)
    }

    private var diagnosticsText: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let errors = UserDefaults.standard.stringArray(forKey: "recentErrors") ?? []
        let freeText = TTSEngine.freeStorageBytes().map { PocketFormatters.bytes($0) } ?? "Unknown"
        return [
            "Pocket Reader diagnostics",
            "App: \(version) (\(build))",
            "Theme: \(ThemeManager.shared.palette.rawValue)",
            "App group: \(AppGroupResolver.diagnosticDescription)",
            "Model state: \(String(describing: appState.engine.modelState))",
            "Precision: \(appState.engine.precision.title)",
            "Free storage: \(freeText)",
            "Library: \(appState.libraryStore.clips.count) clips, \(PocketFormatters.bytes(appState.libraryStore.downloadedBytes)) downloaded",
            "Cloned voices: \(appState.voiceStore.clonedVoices.count), \(PocketFormatters.bytes(voicesBytes))",
            "Temporary files & cache: \(PocketFormatters.bytes(tempBytes + synthesisCacheBytes))",
            "Recent errors:",
            errors.isEmpty ? "None recorded" : errors.joined(separator: " | ")
        ].joined(separator: " | ")
    }

    private func refreshStorage() async {
        let voicesURL = AppDirectories.voices
        let tempURL = FileManager.default.temporaryDirectory
        let (vBytes, tBytes, cBytes) = await Task.detached(priority: .utility) {
            (directoryBytes(at: voicesURL), directoryBytes(at: tempURL), TTSEngine.synthesisCacheBytes())
        }.value
        voicesBytes = vBytes
        tempBytes = tBytes
        synthesisCacheBytes = cBytes
        if tBytes > 0 || cBytes > 0 {
            cacheCleared = false
        }
    }

    private func clearTemporaryFiles() async {
        let protectedPaths = appState.protectedTempURLs.map { $0.standardizedFileURL.path }
        let temp = FileManager.default.temporaryDirectory
        let cacheDir = TTSEngine.synthesisCacheDirectory.standardizedFileURL.path
        let cacheProtected = protectedPaths.contains { $0 == cacheDir || $0.hasPrefix(cacheDir + "/") || cacheDir.hasPrefix($0 + "/") }
        await Task.detached(priority: .utility) {
            if let contents = try? FileManager.default.contentsOfDirectory(at: temp, includingPropertiesForKeys: nil) {
                for url in contents {
                    let path = url.standardizedFileURL.path
                    let isProtected = protectedPaths.contains { $0 == path || $0.hasPrefix(path + "/") || path.hasPrefix($0 + "/") }
                    if !isProtected {
                        try? FileManager.default.removeItem(at: url)
                    }
                }
            }
            if !cacheProtected {
                TTSEngine.clearSynthesisCache()
            }
        }.value
        await refreshStorage()
        cacheCleared = true
    }
}

private func directoryBytes(at url: URL) -> Int64 {
    guard let enumerator = FileManager.default.enumerator(
        at: url,
        includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]
    ) else { return 0 }
    var total: Int64 = 0
    for case let fileURL as URL in enumerator {
        if let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
           values.isRegularFile == true {
            total += Int64(values.fileSize ?? 0)
        }
    }
    return total
}
