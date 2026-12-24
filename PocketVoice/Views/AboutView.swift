import SwiftUI

struct AboutView: View {
    @Environment(AppState.self) private var appState
    @AppStorage("libraryAudioFormat") private var libraryAudioFormatRaw = LibraryAudioFormat.wav.rawValue
    @AppStorage("voicePolishPreset") private var voicePolishRaw = VoicePolishPreset.natural.rawValue
    @State private var autoCopySharedText = false
    @State private var cacheCleared = false
    @State private var voicesBytes: Int64 = 0
    @State private var tempBytes: Int64 = 0
    @State private var synthesisCacheBytes: Int64 = 0
    @State private var newWord = ""
    @State private var newSpoken = ""
    @State private var previewingID: UUID?
    @State private var previewTask: Task<Void, Never>?
    @State private var previewError: String?
    @FocusState private var isDictFocused: Bool

    private static let appGroupID = "group.com.vignesh.pocketvoice"
    private static let autoCopyKey = "autoCopySharedText"

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        appCard
                        ModelStatusView()
                        safariShareCard
                        diagnosticsCard
                        pronunciationCard
                        storageCard
                        privacyCard
                        attributionCard
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
                    .padding(.bottom, 24)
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
        if FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) != nil,
           let group = UserDefaults(suiteName: appGroupID) {
            return group.bool(forKey: autoCopyKey)
        }
        return false
    }

    private static func writeAutoCopyPreference(_ enabled: Bool) {
        if FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) != nil,
           let group = UserDefaults(suiteName: appGroupID) {
            group.set(enabled, forKey: autoCopyKey)
        }
    }

    private static func clearVoicePreviewsCache() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        try? FileManager.default.removeItem(at: caches.appendingPathComponent("VoicePreviews", isDirectory: true))
    }

    private var safariShareCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                SectionTitle(
                    title: "Safari Share & Shortcuts",
                    subtitle: "Share from Safari copies the rendered page text and title (even on logged-in pages)."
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
                .tint(Theme.accent)
                Text("On iOS 18+, Apple prevents Share Extensions from force-opening their app. PocketVoice posts a tappable notification instead (when allowed). For instant 1-tap launch from Safari's Share Sheet, create an Apple Shortcut: Get Details of Safari Web Page (Body) → PocketVoice: Read Text.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var appCard: some View {
        Card {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Theme.gradient)
                        .frame(width: 60, height: 60)
                    Image(systemName: "waveform")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.white)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text("PocketVoice")
                        .font(.system(.title3, design: .rounded).weight(.bold))
                    Text("English text-to-speech and voice cloning, fully on-device with Pocket TTS.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
        }
    }

    private var pronunciationCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                SectionTitle(title: "Pronunciation dictionary", subtitle: "Names and words are spoken the way you write them here, in every generation.")
                ForEach(appState.pronunciationStore.entries) { entry in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(entry.word).font(.subheadline.weight(.semibold))
                            Text("sounds like \(entry.spoken)").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button { preview(entry) } label: {
                            Group {
                                if previewingID == entry.id { ProgressView() } else { Image(systemName: "play.circle") }
                            }
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Preview \(entry.word)")
                        Button(role: .destructive) { deletePronunciation(entry) } label: {
                            Image(systemName: "trash")
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Delete \(entry.word)")
                    }
                }
                if let previewError {
                    ErrorBanner(message: previewError)
                }
                TextField("Word or name", text: $newWord)
                    .textFieldStyle(.roundedBorder)
                    .focused($isDictFocused)
                TextField("Sounds like", text: $newSpoken)
                    .textFieldStyle(.roundedBorder)
                    .focused($isDictFocused)
                Button("Add pronunciation") {
                    appState.pronunciationStore.add(word: newWord, spoken: newSpoken)
                    Self.clearVoicePreviewsCache()
                    newWord = ""
                    newSpoken = ""
                    isDictFocused = false
                }
                .buttonStyle(.borderedProminent).tint(Theme.accent)
                .disabled(newWord.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || newSpoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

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

    private var storageCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                SectionTitle(
                    title: "Storage, audio & model",
                    subtitle: "Once the model is downloaded, the whole app works offline."
                )
                storageRow(
                    icon: "cpu.fill",
                    title: "Pocket TTS model",
                    detail: modelDetail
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
                    .accessibilityLabel("Model precision")
                    Text("Compact (int8) saves ~217 MB and uses less RAM. Full (fp16) preserves maximum prosody fidelity on newer iPhones.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Toggle(isOn: Binding(
                    get: { appState.engine.useCompatibilityComputeUnits },
                    set: { enabled in
                        Task { await appState.engine.setCompatibilityComputeUnits(enabled) }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Compatibility mode (skip Neural Engine)")
                            .font(.subheadline)
                        Text("Enable if generation stalls or fails to load on your device.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .tint(Theme.accent)
                .disabled(appState.engine.modelState == .loading || appState.engine.modelState == .preparing)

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
                    Text("Natural (0.3) matches Kyutai's recommended setting. Expressive and Lively add more inflection.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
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
                    Text("Natural adds gentle rumble filtering and loudness leveling; Warm adds subtle vocal fullness.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Library audio format")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Picker("Library audio format", selection: Binding(
                        get: { LibraryAudioFormat(rawValue: libraryAudioFormatRaw) ?? .wav },
                        set: { libraryAudioFormatRaw = $0.rawValue }
                    )) {
                        ForEach(LibraryAudioFormat.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Text("M4A is ~6x smaller. Convert existing clips from Library \u{2192} \u{2026} \u{2192} Convert to M4A. Silence is trimmed and loudness normalised on save.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                storageRow(
                    icon: "arrow.down.circle.fill",
                    title: "Offline library",
                    detail: "\(appState.libraryStore.clips.filter(\.isDownloaded).count) clips · \(formattedBytes(appState.libraryStore.downloadedBytes))"
                )
                storageRow(
                    icon: "person.wave.2.fill",
                    title: "Cloned voices",
                    detail: "\(appState.voiceStore.clonedVoices.count) voices · \(formattedBytes(voicesBytes))"
                )
                storageRow(
                    icon: "tray.fill",
                    title: "Temporary files & cache",
                    detail: formattedBytes(tempBytes + synthesisCacheBytes)
                )
                Button {
                    Task { await clearTemporaryFiles() }
                } label: {
                    Label(cacheCleared ? "Temporary files cleared" : "Clear temporary files & cache",
                          systemImage: cacheCleared ? "checkmark" : "trash")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.bordered)
                .tint(Theme.accent)
                .disabled(cacheCleared && tempBytes == 0 && synthesisCacheBytes == 0)
                Text("Clearing temporary files skips active previews, recordings, and in-flight generations, and never deletes your library, cloned voices, or the downloaded model.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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

    private func storageRow(icon: String, title: String, detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(Theme.accent)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .accessibilityElement(children: .combine)
    }

    private var diagnosticsText: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let errors = UserDefaults.standard.stringArray(forKey: "recentErrors") ?? []
        let freeText = TTSEngine.freeStorageBytes().map { formattedBytes($0) } ?? "Unknown"
        return [
            "PocketVoice diagnostics",
            "App: \(version) (\(build))",
            "Model state: \(String(describing: appState.engine.modelState))",
            "Precision: \(appState.engine.precision.title)",
            "Free storage: \(freeText)",
            "Library: \(appState.libraryStore.clips.count) clips, \(formattedBytes(appState.libraryStore.downloadedBytes)) downloaded",
            "Cloned voices: \(appState.voiceStore.clonedVoices.count), \(formattedBytes(voicesBytes))",
            "Temporary files & cache: \(formattedBytes(tempBytes + synthesisCacheBytes))",
            "Recent errors:",
            errors.isEmpty ? "None recorded" : errors.joined(separator: " | ")
        ].joined(separator: " | ")
    }

    private var diagnosticsCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                SectionTitle(title: "Diagnostics")
                Text(diagnosticsText)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                ShareLink(item: diagnosticsText) {
                    Label("Export diagnostics", systemImage: "square.and.arrow.up")
                }
            }
        }
    }

    private var privacyCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                SectionTitle(title: "Privacy")
                Text("No account, no backend, no analytics, no API keys. Text, voice samples, cloned voices, and generated audio stay on this phone. The only network use is the one-time model download and pages you explicitly extract text from.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text("Only clone voices you own or have permission to use, and don't present generated audio as a genuine recording of a real person.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var attributionCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                SectionTitle(title: "Attribution & licences")
                attributionRow(
                    title: "Pocket TTS by Kyutai",
                    detail: "Model weights licensed CC BY 4.0. PocketVoice is built on Kyutai's Pocket TTS (kyutai.org). Preset voices are CC BY 4.0 or CC0 recordings; the non-commercial upstream voices are not included."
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
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func attributionRow(title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.subheadline.weight(.semibold))
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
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

    private func formattedBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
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
