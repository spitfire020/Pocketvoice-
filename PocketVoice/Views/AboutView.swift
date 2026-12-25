import SwiftUI

struct AboutView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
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
    @FocusState private var isDictFocused: Bool
    @AppStorage("iCloudSyncEnabled") private var iCloudSyncEnabled = false
    @AppStorage("iCloudLastSync") private var iCloudLastSync: Double = 0
    @State private var iCloudStatus: String?
    @State private var iCloudSyncing = false

    private static let autoCopyKey = "autoCopySharedText"

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        appCard
                        ModelStatusView()
                        appearanceCard
                        iCloudSyncCard
                        storageCard
                        safariShareCard
                        pronunciationCard
                        privacyCard
                        diagnosticsCard
                        attributionCard
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { isDictFocused = false }
                }
            }
            .onAppear {
                autoCopySharedText = Self.readAutoCopyPreference()
                Task { await refreshStorage() }
            }
            .onDisappear {
                previewTask?.cancel()
                previewTask = nil
                previewingID = nil
            }
            .onChange(of: appState.voiceStore.clonedVoices.count) { _, _ in
                Task { await refreshStorage() }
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
                        .fill(Theme.gradient(for: colorScheme))
                        .frame(width: 56, height: 56)
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.28), lineWidth: 0.9)
                        )
                    Image(systemName: "waveform")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(Theme.palette.primaryButtonForeground(for: colorScheme))
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text("PocketVoice")
                            .font(.system(.title3, design: .rounded).weight(.bold))
                        StatusPill(title: "v\(version)")
                    }
                    Text("On-device English speech & voice cloning with Pocket TTS.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
        }
    }

    // MARK: - Live Studio Theme Switcher

    private var appearanceCard: some View {
        Card(style: .standard) {
            VStack(alignment: .leading, spacing: 12) {
                SectionTitle(
                    title: "Studio theme",
                    subtitle: "Switch color atmosphere live across the whole app."
                )
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    ForEach(StudioPalette.allCases) { option in
                        let isSelected = ThemeManager.shared.palette == option
                        let optionAccent = colorScheme == .dark ? option.primaryDark : option.primaryLight
                        let shape = RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
                        Button {
                            withAnimation(.easeInOut(duration: 0.28)) {
                                ThemeManager.shared.palette = option
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Circle()
                                    .fill(option.swatchGradient(for: colorScheme))
                                    .frame(width: 30, height: 30)
                                    .overlay(Circle().strokeBorder(Color.white.opacity(0.32), lineWidth: 0.8))
                                    .overlay {
                                        if isSelected {
                                            Image(systemName: "checkmark")
                                                .font(.caption2.weight(.bold))
                                                .foregroundStyle(option.primaryButtonForeground(for: colorScheme))
                                        }
                                    }
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(option.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(option.tagline)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 10)
                            .background(
                                isSelected
                                    ? optionAccent.opacity(colorScheme == .dark ? 0.18 : 0.10)
                                    : Theme.palette.surface(for: .subtle, scheme: colorScheme),
                                in: shape
                            )
                            .overlay(
                                shape.strokeBorder(
                                    isSelected
                                        ? AnyShapeStyle(optionAccent.opacity(0.55))
                                        : AnyShapeStyle(Theme.hairlineBorder(for: .subtle, scheme: colorScheme)),
                                    lineWidth: isSelected ? 1.25 : 0.7
                                )
                            )
                        }
                        .buttonStyle(PressableButtonStyle())
                        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                    }
                }
            }
        }
        .sensoryFeedback(.selection, trigger: ThemeManager.shared.palette)
    }

    // MARK: - Audio, Model & Storage


    // MARK: - iCloud Sync

    /// iCloud Documents sync for library metadata/clips, cloned voices,
    /// bookmarks, and pronunciation dictionary. Requires the iCloud
    /// entitlement (paid Apple Developer Program); under free sideload
    /// signing the ubiquity container is unavailable and this degrades
    /// to an explanatory status instead of failing.
    private var iCloudContainer: URL? {
        FileManager.default.url(forUbiquityContainerIdentifier: nil)
    }

    private var iCloudSyncCard: some View {
        Card(style: .standard) {
            VStack(alignment: .leading, spacing: 12) {
                SectionTitle(
                    title: "iCloud sync",
                    subtitle: "Sync library, cloned voices, bookmarks, and dictionary across your devices."
                )
                Toggle("Sync with iCloud", isOn: $iCloudSyncEnabled)
                    .onChange(of: iCloudSyncEnabled) { _, enabled in
                        if enabled { Task { await runICloudSync() } }
                    }
                if iCloudContainer == nil {
                    Label("iCloud isn't available in this build. It needs the paid Apple Developer Program iCloud entitlement; free sideload signing can't provision it. Your data stays on this iPhone.",
                          systemImage: "icloud.slash")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    HStack {
                        Button {
                            Task { await runICloudSync() }
                        } label: {
                            if iCloudSyncing {
                                ProgressView().controlSize(.small)
                            } else {
                                Label("Sync now", systemImage: "arrow.triangle.2.circlepath.icloud")
                            }
                        }
                        .buttonStyle(.bordered)
                        .disabled(iCloudSyncing || !iCloudSyncEnabled)
                        Spacer()
                        if iCloudLastSync > 0 {
                            Text("Last synced \(Date(timeIntervalSince1970: iCloudLastSync).formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if let iCloudStatus {
                    Text(iCloudStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func runICloudSync() async {
        guard let container = iCloudContainer else {
            iCloudStatus = "Unavailable: needs paid Developer iCloud entitlement."
            return
        }
        iCloudSyncing = true
        defer { iCloudSyncing = false }
        let fm = FileManager.default
        let remote = container.appendingPathComponent("Documents/PocketVoiceSync", isDirectory: true)
        let sources: [(local: URL, name: String)] = [
            (AppDirectories.library.appendingPathComponent("clips.json"), "clips.json"),
            (AppDirectories.voices.appendingPathComponent("voices.json"), "voices.json"),
            (AppDirectories.documents.appendingPathComponent("pronunciations.json"), "pronunciations.json"),
            (AppDirectories.documents.appendingPathComponent("reader-bookmarks.json"), "reader-bookmarks.json"),
        ]
        do {
            try fm.createDirectory(at: remote, withIntermediateDirectories: true)
            var copied = 0
            for source in sources where fm.fileExists(atPath: source.local.path) {
                let dest = remote.appendingPathComponent(source.name)
                if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                try fm.copyItem(at: source.local, to: dest)
                copied += 1
            }
            // Audio + voice sample files, one folder each.
            for (dir, name) in [(AppDirectories.library, "LibraryAudio"), (AppDirectories.voices, "VoiceFiles")] {
                let destDir = remote.appendingPathComponent(name, isDirectory: true)
                try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
                for file in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
                where ["wav", "m4a"].contains(file.pathExtension.lowercased()) {
                    let dest = destDir.appendingPathComponent(file.lastPathComponent)
                    if !fm.fileExists(atPath: dest.path) {
                        try fm.copyItem(at: file, to: dest)
                        copied += 1
                    }
                }
            }
            iCloudLastSync = Date().timeIntervalSince1970
            iCloudStatus = "Synced \(copied) item\(copied == 1 ? "" : "s") to iCloud."
        } catch {
            iCloudStatus = "Sync failed: \(error.localizedDescription)"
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

                storageRow(
                    icon: "cpu.fill",
                    title: "Pocket TTS model",
                    detail: modelDetail,
                    accent: accent
                )

                VStack(alignment: .leading, spacing: 6) {
                    Text("Model size & precision")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Picker(
                        "Model precision",
                        selection: Binding(
                            get: { appState.engine.precision },
                            set: { newValue in
                                Self.clearVoicePreviewsCache()
                                Task { await appState.engine.setPrecision(newValue) }
                            }
                        )
                    ) {
                        ForEach(TTSEngine.ModelPrecision.allCases) { option in
                            Text(option.shortTitle).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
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
                            .foregroundStyle(.secondary)
                    }
                }
                .tint(accent)
                .disabled(appState.engine.modelState == .loading || appState.engine.modelState == .preparing)

                Divider().opacity(0.4)

                VStack(alignment: .leading, spacing: 6) {
                    Text("Voice expressiveness")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Picker(
                        "Voice expressiveness",
                        selection: Binding(
                            get: { appState.engine.expressiveness },
                            set: { newValue in
                                appState.engine.expressiveness = newValue
                                Self.clearVoicePreviewsCache()
                            }
                        )
                    ) {
                        ForEach(TTSEngine.Expressiveness.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Studio voice polish (on save)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Picker(
                        "Studio voice polish",
                        selection: Binding(
                            get: { VoicePolishPreset(rawValue: voicePolishRaw) ?? .natural },
                            set: { voicePolishRaw = $0.rawValue }
                        )
                    ) {
                        ForEach(VoicePolishPreset.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Library audio format")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Picker("Library audio format", selection: Binding(
                        get: { LibraryAudioFormat(rawValue: libraryAudioFormatRaw) ?? .wav },
                        set: { libraryAudioFormatRaw = $0.rawValue }
                    )) {
                        ForEach(LibraryAudioFormat.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }

                Divider().opacity(0.4)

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
        return Card {
            VStack(alignment: .leading, spacing: 10) {
                SectionTitle(
                    title: "Safari Share & Shortcuts",
                    subtitle: "Extracts rendered page text and title — never just a raw URL."
                )
                Toggle(isOn: Binding(
                    get: { autoCopySharedText },
                    set: { newValue in
                        autoCopySharedText = newValue
                        Self.writeAutoCopyPreference(newValue)
                    }
                )) {
                    Text("Also copy shared webpage text to clipboard")
                        .font(.subheadline)
                }
                .tint(accent)
                Text("On iOS 18+, Share Extensions cannot force-open their app. PocketVoice posts a tappable notification when allowed. For 1-tap Safari launch, build a Shortcut: Get Details of Safari Web Page (Body) → PocketVoice: Read Text.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
                        .foregroundStyle(accent)
                    }
                }

                ForEach(entries) { entry in
                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(entry.word).font(.subheadline.weight(.semibold))
                            Text("sounds like “\(entry.spoken)”").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button { preview(entry) } label: {
                            Group {
                                if previewingID == entry.id { ProgressView().controlSize(.small) } else { Image(systemName: "play.circle.fill") }
                            }
                            .foregroundStyle(accent)
                            .frame(minWidth: 38, minHeight: 38)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Preview \(entry.word)")
                        Button(role: .destructive) { deletePronunciation(entry) } label: {
                            Image(systemName: "trash")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 36, minHeight: 38)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Delete \(entry.word)")
                    }
                }

                if let previewError {
                    ErrorBanner(message: previewError)
                }

                if entries.isEmpty || showAddPronunciation {
                    VStack(spacing: 8) {
                        TextField("Word or name", text: $newWord)
                            .focused($isDictFocused)
                            .submitLabel(.next)
                            .padding(10)
                            .background(Theme.palette.surface(for: .subtle, scheme: colorScheme), in: shape)
                        TextField("Sounds like", text: $newSpoken)
                            .focused($isDictFocused)
                            .submitLabel(.done)
                            .onSubmit {
                                if !newWord.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !newSpoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    appState.pronunciationStore.add(word: newWord, spoken: newSpoken)
                                    Self.clearVoicePreviewsCache()
                                    newWord = ""
                                    newSpoken = ""
                                    showAddPronunciation = false
                                    isDictFocused = false
                                }
                            }
                            .padding(10)
                            .background(Theme.palette.surface(for: .subtle, scheme: colorScheme), in: shape)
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
                            isDictFocused = false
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
                    .font(.system(.subheadline, design: .rounded).weight(.bold))
                    .foregroundStyle(Theme.success(for: colorScheme))
                Text("No account, no backend, no analytics. Only the one-time model download and URLs you explicitly extract touch the network. Only clone voices you own or have permission to use.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
                        .foregroundStyle(.secondary)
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
            Text(detail).font(.caption).foregroundStyle(.secondary)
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
            return "\(appState.engine.precision.title) · managed by FluidAudio"
        case .notPrepared:
            return "\(appState.engine.precision.shortTitle) · not loaded yet"
        case .preparing:
            return "Downloading \(appState.engine.precision.shortTitle)"
        case .loading:
            return "Loading CoreML models…"
        case .failed:
            return "Download failed — tap Retry above"
        }
    }

    private func storageRow(icon: String, title: String, detail: String, accent: Color) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(accent)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.subheadline.weight(.medium))
                Text(detail).font(.caption).foregroundStyle(.secondary)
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
            "PocketVoice diagnostics",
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
        let protectedPaths = appState.protectedTempURLs.map(\.path)
        let temp = FileManager.default.temporaryDirectory
        let cacheDir = TTSEngine.synthesisCacheDirectory.standardizedFileURL.path
        let cacheProtected = protectedPaths.contains { $0 == cacheDir || $0.hasPrefix(cacheDir + "/") }
        await Task.detached(priority: .utility) {
            if let contents = try? FileManager.default.contentsOfDirectory(at: temp, includingPropertiesForKeys: nil) {
                for url in contents {
                    let path = url.standardizedFileURL.path
                    let isProtected = protectedPaths.contains { $0 == path || $0.hasPrefix(path + "/") }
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
