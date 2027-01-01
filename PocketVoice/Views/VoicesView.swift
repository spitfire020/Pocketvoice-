import SwiftUI

struct VoicesView: View {
    @Environment(AppState.self) private var appState

    enum Segment: String, CaseIterable {
        case voices = "Voices"
        case phrases = "Phrases"
    }

    @AppStorage("voicePickerLayout") private var layoutRaw = VoicePickerGrid.Layout.grid.rawValue
    @State private var segment: Segment = .voices
    @State private var compareMode = false
    @State private var showSearch = false
    @State private var voiceToDelete: VoiceProfile?
    @State private var studioVoice: VoiceProfile?
    @State private var isPreviewingActive = false
    @State private var designedBusyIDs: Set<String> = []
    @State private var designedError: String?
    @State private var voicesError: String?
    @State private var designedReferenceCache: [String: Data] = [:]
    @State private var designedAuditionTask: Task<Void, Never>?
    @State private var designedAuditionID: String?
    @State private var activePreviewTask: Task<Void, Never>?
    @State private var phraseStore = PhraseStore()
    @ScaledMetric(relativeTo: .largeTitle) private var headerTitleSize: CGFloat = 36

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        voicesHeader

                        PaperSegmentedPicker(
                            options: [
                                (value: Segment.voices, title: "Narrators", systemImage: String?.some("waveform")),
                                (value: Segment.phrases, title: "Phrase Board", systemImage: String?.some("text.quote")),
                            ],
                            selection: $segment
                        )
                        .accessibilityLabel("Voices view mode")

                        if segment == .phrases {
                            // Store hoisted above the segment switch so
                            // phrases/speaking state survive toggling.
                            PhraseBoardView(store: phraseStore)
                                .transition(.opacity)
                        } else {
                            cloneHeroBanner
                            activeNarratorStrip
                            designedVoicesSection
                            Text("NARRATORS")
                                .font(.caption2.weight(.bold)).tracking(1.3)
                                .foregroundStyle(Theme.textSecondary)
                                .padding(.top, 2)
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
                                onOpenStudio: { voice in
                                    studioVoice = voice
                                },
                                showsTitle: false,
                                externalCompareMode: $compareMode,
                                externalSearchVisible: showSearch
                                // Product contract: tap previews, tap
                                // again selects (picker default).
                            )
                        }
                    }
                    .padding(.horizontal, Theme.screenMargin)
                    .padding(.top, 8)
                    .padding(.bottom, 24)
                    .animation(.easeInOut(duration: 0.2), value: segment)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .navigationTitle(segment == .voices ? "Voices" : "Phrases")
            .toolbar(.hidden, for: .navigationBar)
            .onDisappear {
                stopVoicesPreviews()
            }
            .onChange(of: appState.selectedTab) { _, tab in
                // Keep-alive tab: onDisappear does not fire on switch.
                if tab != .voices { stopVoicesPreviews() }
            }
            .sheet(item: $studioVoice) { voice in
                VoiceStudioSheet(voice: voice) { updated in
                    studioVoice = updated
                }
                .environment(appState)
            }
            .confirmationDialog(
                "Delete this cloned voice?",
                isPresented: Binding(
                    get: { voiceToDelete != nil },
                    set: { if !$0 { voiceToDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button(deleteClipsTitle, role: .destructive) {
                    // Voice first, verified: deleting clips first meant a
                    // rolled-back voice delete still destroyed the clips.
                    if let voiceToDelete, deleteVoice() {
                        let clipsToDelete = appState.libraryStore.clips.filter { $0.voiceID == voiceToDelete.id }
                        var remaining = 0
                        for clip in clipsToDelete {
                            appState.deleteClip(clip)
                            if appState.libraryStore.clips.contains(where: { $0.id == clip.id }) {
                                remaining += 1
                            }
                        }
                        if remaining > 0 {
                            voicesError = "Voice deleted, but \(remaining) clip\(remaining == 1 ? "" : "s") could not be deleted and remain in your library."
                        }
                    }
                }
                if deleteClipCount > 0 {
                    Button("Delete voice only", role: .destructive) { _ = deleteVoice() }
                }
                Button("Cancel", role: .cancel) { voiceToDelete = nil }
            } message: {
                Text(deleteMessage)
            }
        }
    }

    /// Stops only previews this screen owns (active narrator strip and
    /// designed audition), never another surface's playback.
    private func stopVoicesPreviews() {
        activePreviewTask?.cancel()
        activePreviewTask = nil
        isPreviewingActive = false
        designedAuditionTask?.cancel()
        designedAuditionTask = nil
        if let designedAuditionID,
           appState.player.playingKey == "designed-audition-\(designedAuditionID)" {
            appState.player.stop(persistPosition: false)
        }
        designedAuditionID = nil
        let active = appState.selectedVoice
        let key = activePreviewKey(for: active)
        if appState.player.playingKey == key {
            appState.player.stop(persistPosition: false)
        }
    }

    private var voicesHeader: some View {
        HStack(alignment: .center, spacing: 6) {
            Text("Voices")
                .font(.system(size: headerTitleSize, weight: .semibold, design: .serif))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            if segment == .voices {
                languageMenuPill
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { showSearch.toggle() }
                } label: {
                    Image(systemName: showSearch ? "xmark" : "magnifyingglass")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                        .background(Theme.elevatedColor.opacity(0.75), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel(showSearch ? "Close voice search" : "Search voices")
            }
            Menu {
                if segment == .voices {
                    Picker("Layout", selection: $layoutRaw) {
                        Label("Grid", systemImage: "square.grid.2x2")
                            .tag(VoicePickerGrid.Layout.grid.rawValue)
                        Label("List", systemImage: "list.bullet")
                            .tag(VoicePickerGrid.Layout.list.rawValue)
                        Label("Carousel", systemImage: "circle.circle")
                            .tag(VoicePickerGrid.Layout.carousel.rawValue)
                    }
                    Divider()
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { compareMode.toggle() }
                    } label: {
                        Label(compareMode ? "Exit A/B compare" : "Compare two voices (A/B)",
                              systemImage: "arrow.left.arrow.right")
                    }
                }
                Button {
                    studioVoice = appState.selectedVoice
                } label: {
                    Label("Voice Studio for \(appState.selectedVoice.name)…",
                          systemImage: "slider.horizontal.3")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(compareMode ? Theme.accentText : Theme.textPrimary)
                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Voices options")
        }
    }

    private var languageMenuPill: some View {
        Menu {
            ForEach(SpeechLanguage.allCases) { lang in
                Button {
                    Task { await appState.engine.setLanguage(lang, autoPrepare: true) }
                } label: {
                    let cached = appState.engine.isLanguageCached(lang)
                    let label = cached ? lang.displayName : "\(lang.displayName) (Download)"
                    Label(label, systemImage: appState.engine.language == lang ? "checkmark" : (cached ? "internaldrive" : "arrow.down.circle"))
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(appState.engine.language.codeBadge)
                    .font(.caption.weight(.bold))
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
            }
            .foregroundStyle(Theme.textPrimary)
            .padding(.horizontal, 11)
            .frame(minHeight: Theme.minTouchTarget)
            .background(Theme.surfaceColor, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
        }
        .accessibilityLabel("Speech language: \(appState.engine.language.displayName)")
    }

    private var cloneHeroBanner: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        return Button {
            appState.selectedTab = .clone
        } label: {
            ZStack(alignment: .trailing) {
                // Dark espresso editorial backdrop with golden acoustic waves
                shape.fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.13, green: 0.10, blue: 0.08),
                            Color(red: 0.09, green: 0.07, blue: 0.06)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                Canvas { context, size in
                    let waveCount = 7
                    for i in 0..<waveCount {
                        let phase = Double(i) * 0.42
                        let amp = size.height * (0.14 + Double(i) * 0.042)
                        var path = Path()
                        for x in stride(from: size.width * 0.36, through: size.width, by: 3) {
                            let nx = (x - size.width * 0.36) / (size.width * 0.64)
                            let envelope = sin(nx * .pi)
                            let y = size.height * 0.56 + sin(nx * 9.5 + phase) * amp * envelope
                            if x == size.width * 0.36 {
                                path.move(to: CGPoint(x: x, y: y))
                            } else {
                                path.addLine(to: CGPoint(x: x, y: y))
                            }
                        }
                        let alpha = 0.12 + Double(i) * 0.045
                        context.stroke(
                            path,
                            with: .color(PaperPalette.amberDark.color.opacity(alpha)),
                            lineWidth: 1.0
                        )
                    }
                }
                .clipShape(shape)

                VStack(alignment: .leading, spacing: 8) {
                    Text("Clone Your Voice")
                        .font(.system(size: 24, weight: .semibold, design: .serif))
                        .foregroundStyle(Color(red: 0.96, green: 0.94, blue: 0.90))
                    Text("Record or upload 10 seconds · Private on-device")
                        .font(.caption)
                        .foregroundStyle(Color(red: 0.78, green: 0.74, blue: 0.68))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    HStack(spacing: 6) {
                        Text("Create")
                            .font(.subheadline.weight(.bold))
                        Image(systemName: "arrow.right")
                            .font(.caption.weight(.bold))
                    }
                    .foregroundStyle(Color(red: 0.12, green: 0.09, blue: 0.06))
                    .padding(.horizontal, 16)
                    .frame(minHeight: Theme.minTouchTarget)
                    .background(PaperPalette.amberDark.color, in: Capsule())
                    .padding(.top, 4)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            .frame(minHeight: 140)
            .shadow(color: .black.opacity(0.22), radius: 14, x: 0, y: 8)
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel("Clone Your Voice. Record or upload 10 seconds privately on-device.")
    }

    private var activeNarratorStrip: some View {
        let active = appState.selectedVoice
        let tuning = appState.voiceStore.tuning(for: active)
        let styleTitle = TTSEngine.Expressiveness(rawValue: tuning.stylePresetRaw)?.title ?? "Natural"
        let previewKey = activePreviewKey(for: active)
        let isPlayingActive = appState.player.playingKey == previewKey && appState.player.isPlaying
        return HStack(spacing: 10) {
            AcousticVoiceOrb(name: active.name, size: 32, isCloned: active.isCloned, isActive: true)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(active.name) · \(styleTitle) · \(PocketFormatters.speed(tuning.pace))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                Text("Active narrator")
                    .font(.caption2)
                    .foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 4)
            Button {
                toggleActivePreview(for: active, key: previewKey)
            } label: {
                ZStack {
                    Circle()
                        .fill((isPlayingActive || isPreviewingActive) ? Theme.accentColor : Theme.elevatedColor)
                        .frame(width: 32, height: 32)
                    if isPreviewingActive {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(Theme.onAccent)
                    } else {
                        Image(systemName: isPlayingActive ? "stop.fill" : "play.fill")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(isPlayingActive ? Theme.onAccent : Theme.accentText)
                    }
                }
            }
            .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
            .contentShape(Circle())
            .buttonStyle(.plain)
            .accessibilityLabel((isPlayingActive || isPreviewingActive) ? "Stop preview of \(active.name)" : "Play sample of \(active.name)")
            Button {
                studioVoice = active
            } label: {
                Label("Studio", systemImage: "slider.horizontal.3")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .padding(.horizontal, 12)
                    .frame(minHeight: Theme.minTouchTarget)
                    .background(Theme.surfaceColor, in: Capsule())
                    .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
            }
            .buttonStyle(PressableButtonStyle())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.surfaceColor.opacity(0.65), in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
    }

    /// Preview identity includes every audible input: language,
    /// expressiveness, and per-voice tuning/pronunciations.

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

    private func activePreviewKey(for voice: VoiceProfile) -> String {
        let tuning = appState.voiceStore.tuning(for: voice)
        return "voice-preview-\(VoiceStore.favouriteKey(for: voice))"
            + "-\(appState.engine.language.rawValue)"
            + "-\(appState.engine.expressiveness.rawValue)"
            + "-\(Self.tuningFingerprint(tuning))"
    }

    private func toggleActivePreview(for voice: VoiceProfile, key: String) {
        if isPreviewingActive || (appState.player.playingKey == key && appState.player.isPlaying) {
            activePreviewTask?.cancel()
            activePreviewTask = nil
            isPreviewingActive = false
            if appState.player.playingKey == key {
                appState.player.stop()
            }
            return
        }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = caches.appendingPathComponent("VoicePreviews", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        AppDirectories.excludeFromBackup(dir)
        let cacheURL = dir.appendingPathComponent("\(key).wav")
        let sentence = PresetVoices.previewSentence
        // Bundled previews are the default English/natural rendering;
        // only use one when it matches the current audible settings.
        let tuning = appState.voiceStore.tuning(for: voice)
        let bundledMatchesSettings = appState.engine.language == .english
            && appState.engine.expressiveness == .natural
            && tuning.pace == 1.0
            && (TTSEngine.Expressiveness(rawValue: tuning.stylePresetRaw) ?? .natural) == .natural
            && tuning.pronunciations.isEmpty
        if bundledMatchesSettings, let bundledURL = PresetVoices.bundledPreviewURL(for: voice) {
            appState.player.play(url: bundledURL, key: key, title: "\(voice.name) preview", text: sentence)
            if appState.player.playingKey == key && appState.player.isPlaying {
                return
            }
        }
        if FileManager.default.fileExists(atPath: cacheURL.path) {
            appState.player.play(url: cacheURL, key: key, title: "\(voice.name) preview", text: sentence)
            if appState.player.playingKey == key && appState.player.isPlaying {
                return
            }
        }
        isPreviewingActive = true
        activePreviewTask = Task { @MainActor in
            defer { isPreviewingActive = false }
            do {
                let wav = try await appState.engine.synthesize(text: sentence, voice: voice)
                try Task.checkCancellation()
                try wav.write(to: cacheURL, options: .atomic)
                appState.player.play(url: cacheURL, key: key, title: "\(voice.name) preview", text: sentence)
            } catch {
                return
            }
        }
    }

    // MARK: - Designed voices (Voice Studio)

    private var designedVoicesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("DESIGNED VOICES")
                .font(.caption2.weight(.bold)).tracking(1.3)
                .foregroundStyle(Theme.textSecondary)
            Text("New narrators designed on-device from licensed preset seeds. Audition, then save — the saved voice reads like any clone.")
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
            if let voicesError {
                ErrorBanner(message: voicesError)
            }
            if let designedError {
                ErrorBanner(message: designedError)
            }
            ForEach(DesignedVoices.all) { recipe in
                designedCard(recipe)
            }
        }
    }

    private func designedCard(_ recipe: DesignedVoiceRecipe) -> some View {
        let saved = appState.voiceStore.clonedVoices.first { $0.designedRecipe?.id == recipe.id }
        let busy = designedBusyIDs.contains(recipe.id)
        let auditionKey = "designed-audition-\(recipe.id)"
        let isAuditioning = designedAuditionID == recipe.id
            && appState.player.playingKey == auditionKey && appState.player.isPlaying
        return HStack(spacing: 12) {
            AcousticVoiceOrb(name: recipe.name, size: 44, isCloned: true, isActive: saved.map(appState.isSelected) ?? false)
            VStack(alignment: .leading, spacing: 2) {
                // Name and character on separate lines: the combined
                // single line truncated to "Rowan · Warm St…" at phone
                // width once play + Save buttons took their share.
                Text(recipe.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                Text(recipe.character)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                Text(saved == nil
                     ? "Designed from \(recipe.seedName) · \(recipe.licence)"
                     : "Saved · Designed from \(recipe.seedName) · \(recipe.licence)")
                    .font(.caption2)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .layoutPriority(1)
            Spacer(minLength: 4)
            Button {
                if isAuditioning || (busy && designedAuditionID == recipe.id) {
                    designedAuditionTask?.cancel()
                    designedAuditionTask = nil
                    designedAuditionID = nil
                    if appState.player.playingKey == auditionKey {
                        appState.player.stop(persistPosition: false)
                    }
                } else {
                    designedAuditionID = recipe.id
                    designedAuditionTask = Task { await auditionDesigned(recipe) }
                }
            } label: {
                if busy && !isAuditioning {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: isAuditioning ? "stop.fill" : "play.fill")
                        .font(.caption.weight(.bold))
                }
            }
            .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
            .background(Theme.elevatedColor.opacity(0.75), in: Circle())
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel(isAuditioning
                ? "Stop reference audition of \(recipe.name)"
                : "Audition designed voice \(recipe.name), \(recipe.character), reference transform")
            Button(saved == nil ? "Save" : "Use") {
                if let saved {
                    appState.select(saved)
                } else {
                    // Claim busy synchronously, before spawning the
                    // task: busy was previously inserted inside the
                    // async save, so a double-tap before the task ran
                    // (or the view re-rendered disabled) saved twice.
                    guard designedBusyIDs.insert(recipe.id).inserted else { return }
                    Task { await saveDesigned(recipe, busyAlreadyHeld: true) }
                }
            }
            .font(.caption.weight(.bold))
            .foregroundStyle(Theme.accentText)
            .padding(.horizontal, 14)
            .frame(minHeight: Theme.minTouchTarget)
            .background(Theme.surfaceColor, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
            .buttonStyle(PressableButtonStyle())
            .disabled(busy)
            .accessibilityLabel(saved == nil ? "Save designed voice \(recipe.name)" : "Use saved designed voice \(recipe.name)")
        }
        .padding(12)
        .background(Theme.surfaceColor.opacity(0.65), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.75))
    }

    /// Seed passage -> DSP variant reference WAV. Only the most recent
    /// reference is retained in memory (bounded cache); auditioning or
    /// saving another recipe regenerates instead of holding 8 WAVs.
    private func designedReference(_ recipe: DesignedVoiceRecipe) async throws -> Data {
        if let cached = designedReferenceCache[recipe.cacheKey] { return cached }
        guard recipe.isLicenceClean, let seed = recipe.seedVoice else {
            throw TTSEngine.EngineError.cloneFailed("Designed voice seed is not licence-clean.")
        }
        let seedWAV = try await appState.engine.synthesize(
            text: DesignedVoices.referencePassage, voice: seed)
        try Task.checkCancellation()
        guard let variant = CloneSafety.designedVariantWAV(from: seedWAV, recipe: recipe) else {
            throw TTSEngine.EngineError.cloneFailed("Could not design this voice from its seed sample.")
        }
        designedReferenceCache = [recipe.cacheKey: variant]
        return variant
    }

    private func auditionDesigned(_ recipe: DesignedVoiceRecipe) async {
        designedError = nil
        designedBusyIDs.insert(recipe.id)
        defer {
            designedBusyIDs.remove(recipe.id)
            if designedAuditionID == recipe.id && !Task.isCancelled {
                // Keep ID while audio plays so Stop targets this key;
                // cleared by stop/tab-switch. Generation done here.
            }
        }
        do {
            let wav = try await designedReference(recipe)
            try Task.checkCancellation()
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("designed-audition-\(recipe.id).wav")
            appState.engine.registerActiveTempURL(url)
            try wav.write(to: url, options: .atomic)
            appState.player.play(
                url: url, key: "designed-audition-\(recipe.id)",
                title: "\(recipe.name) reference audition", text: DesignedVoices.referencePassage)
        } catch is CancellationError {
            if designedAuditionID == recipe.id { designedAuditionID = nil }
        } catch {
            if designedAuditionID == recipe.id { designedAuditionID = nil }
            designedError = "Audition failed: \(TTSEngine.friendlyMessage(for: error))"
        }
    }

    private func saveDesigned(
        _ recipe: DesignedVoiceRecipe, busyAlreadyHeld: Bool = false
    ) async {
        // Guard even for non-button callers: a second concurrent
        // save of the same recipe is a no-op, and an already-saved
        // recipe is never duplicated.
        if !busyAlreadyHeld {
            guard designedBusyIDs.insert(recipe.id).inserted else { return }
        }
        defer { designedBusyIDs.remove(recipe.id) }
        guard !appState.voiceStore.clonedVoices.contains(
            where: { $0.designedRecipe?.id == recipe.id }) else { return }
        designedError = nil
        let id = UUID()
        let referenceFilename = "\(id.uuidString)-reference.wav"
        let voiceDataFilename = "\(id.uuidString)-voice.bin"
        let referenceDestination = AppDirectories.voices.appendingPathComponent(referenceFilename)
        let voiceDataDestination = AppDirectories.voices.appendingPathComponent(voiceDataFilename)
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("designed-reference-\(id.uuidString).wav")
        appState.engine.registerActiveTempURL(tempURL)
        defer {
            appState.engine.unregisterActiveTempURL(tempURL)
            try? FileManager.default.removeItem(at: tempURL)
        }
        do {
            let wav = try await designedReference(recipe)
            try wav.write(to: tempURL, options: .atomic)
            AppDirectories.ensureCreated()
            _ = try await Task.detached(priority: .userInitiated) {
                try CloneSafety.prepareReferenceWAV(
                    sourceURL: tempURL, destinationURL: referenceDestination,
                    startSeconds: 0, durationSeconds: 10)
            }.value
            try await appState.engine.cloneVoice(
                referenceURL: referenceDestination, savingTo: voiceDataDestination)
            let voice = VoiceProfile(
                id: id,
                name: appState.voiceStore.uniqueVoiceName(recipe.name),
                kind: .cloned, presetID: nil,
                referenceFilename: referenceFilename,
                voiceDataFilename: voiceDataFilename,
                createdAt: Date(), designedRecipe: recipe)
            appState.voiceStore.add(voice)
            guard appState.voiceStore.clonedVoices.contains(where: { $0.id == id }) else {
                // Silent store rollback: do not select a missing voice
                // or leave its files orphaned.
                try? FileManager.default.removeItem(at: referenceDestination)
                try? FileManager.default.removeItem(at: voiceDataDestination)
                designedError = "\(recipe.name) could not be saved on this device. Try again."
                return
            }
            let versionedDest = TTSEngine.cachedVoiceDataURL(
                for: id, language: appState.engine.language)
            if versionedDest.standardizedFileURL != voiceDataDestination.standardizedFileURL {
                try? FileManager.default.removeItem(at: versionedDest)
                do {
                    try FileManager.default.copyItem(at: voiceDataDestination, to: versionedDest)
                } catch {
                    designedError = "\(recipe.name) saved, but its cached voice data could not be copied: \(error.localizedDescription)"
                }
            }
            // Select the stored voice (its name may have been
            // disambiguated), never a stale local copy.
            appState.select(
                appState.voiceStore.clonedVoices.first(where: { $0.id == id }) ?? voice)
        } catch {
            try? FileManager.default.removeItem(at: referenceDestination)
            try? FileManager.default.removeItem(at: voiceDataDestination)
            designedError = "Saving \(recipe.name) failed: \(TTSEngine.friendlyMessage(for: error))"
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

    @discardableResult
    private func deleteVoice() -> Bool {
        var deleted = false
        if let voiceToDelete {
            appState.voiceStore.delete(voiceToDelete)
            deleted = !appState.voiceStore.clonedVoices.contains(where: { $0.id == voiceToDelete.id })
            if deleted {
                // Prune previews only after the delete is verified:
                // a rolled-back delete must leave the voice fully
                // usable, including its cached previews and any
                // preview currently playing.
                // Picker/active-strip keys are suffixed with language,
                // expressiveness and tuning — stop by voice prefix, and a
                // designed audition for the same recipe.
                let prefix = "voice-preview-\(voiceToDelete.id.uuidString)"
                if let playingKey = appState.player.playingKey,
                   playingKey == prefix || playingKey.hasPrefix(prefix + "-")
                    || (voiceToDelete.designedRecipe.map { playingKey == "designed-audition-\($0.id)" } ?? false) {
                    appState.player.stop(persistPosition: false)
                }
                let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                let previewsDir = caches.appendingPathComponent("VoicePreviews", isDirectory: true)
                if let files = try? FileManager.default.contentsOfDirectory(
                    at: previewsDir, includingPropertiesForKeys: nil) {
                    for file in files where file.lastPathComponent.hasPrefix(prefix) {
                        try? FileManager.default.removeItem(at: file)
                    }
                }
                // Only now reset selection / cancel queue work.
                if appState.isSelected(voiceToDelete) { appState.select(PresetVoices.defaultVoice) }
                appState.handleDeletedClonedVoice(voiceToDelete.id)
            } else {
                voicesError = "\"\(voiceToDelete.name)\" could not be deleted. It is still available; try again."
            }
        }
        voiceToDelete = nil
        return deleted
    }
}

/// Voice Studio: style preset, default pace, A/B audition preview,
/// per-voice pronunciations, rename, and Replace 10 s sample (for clones).
private struct VoiceStudioSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    let voice: VoiceProfile
    var onVoiceUpdated: (VoiceProfile) -> Void

    @State private var nameDraft = ""
    @State private var tuning = VoiceStudioTuning()
    @State private var sampleText = "Good morning. Here is how your narrator sounds on Pocket Reader."
    @State private var compareVoice: VoiceProfile = PresetVoices.defaultVoice
    @State private var newWord = ""
    @State private var newSpoken = ""
    @State private var isPreviewingA = false
    @State private var isPreviewingB = false
    @State private var errorMessage: String?
    @State private var showReplaceSample = false
    @State private var initialTuning = VoiceStudioTuning()
    @State private var previewTask: Task<Void, Never>?
    @State private var previewGeneration = 0
    @State private var rateBeforePreview: Float?

    private var selectedStyle: Binding<TTSEngine.Expressiveness> {
        Binding(
            get: { TTSEngine.Expressiveness(rawValue: tuning.stylePresetRaw) ?? .natural },
            set: { newValue in
                tuning.stylePresetRaw = newValue.rawValue
                if commitTuningVerified(), appState.isSelected(voice) {
                    appState.engine.expressiveness = newValue
                }
            }
        )
    }

    /// setTuning rolls back silently on save failure; local state and
    /// engine/player side-effects must follow stored state, not intent.
    @discardableResult
    private func commitTuningVerified() -> Bool {
        appState.voiceStore.setTuning(tuning, for: voice)
        let stored = appState.voiceStore.tuning(for: voice)
        // Store sanitises pronunciations, so compare audible fields and
        // adopt the stored (sanitised) tuning as local truth.
        let ok = stored.pace == tuning.pace
            && stored.stylePresetRaw == tuning.stylePresetRaw
            && stored.pronunciations == PronunciationStore.sanitized(tuning.pronunciations)
        tuning = stored
        if !ok {
            errorMessage = "Voice settings could not be saved. Try again."
        }
        return ok
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        identityRow
                        if let errorMessage {
                            ErrorBanner(message: errorMessage)
                        }
                        Divider().overlay(Theme.hairline)
                        styleAndPaceSection
                        abPreviewCard
                        Divider().overlay(Theme.hairline)
                        pronunciationSection
                        if voice.isCloned {
                            Button {
                                showReplaceSample = true
                            } label: {
                                Label("Replace 10 s reference sample…", systemImage: "arrow.triangle.2.circlepath")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Theme.accentText)
                                    .frame(maxWidth: .infinity, minHeight: Theme.minTouchTarget)
                                    .background(Theme.surfaceColor, in: Capsule())
                                    .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
                            }
                            .buttonStyle(PressableButtonStyle())
                            .padding(.top, 4)
                        }
                    }
                    .padding(Theme.screenMargin)
                }
            }
            .navigationTitle("Voice Studio")
            .navigationBarTitleDisplayMode(.inline)
            .paperSheet()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        commitNameIfChanged(notifyParent: false)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .foregroundStyle(Theme.accentText)
                }
            }
            .onAppear {
                nameDraft = voice.name
                tuning = appState.voiceStore.tuning(for: voice)
                initialTuning = tuning
                compareVoice = appState.voiceStore.allVoices.first(where: {
                    VoiceStore.favouriteKey(for: $0) != VoiceStore.favouriteKey(for: voice)
                }) ?? PresetVoices.defaultVoice
            }
            .onDisappear {
                commitNameIfChanged(notifyParent: false)
                stopStudioPreview()
            }
            .sheet(isPresented: $showReplaceSample) {
                CloneView(replacingVoice: voice) { updated in
                    showReplaceSample = false
                    nameDraft = updated.name
                    onVoiceUpdated(updated)
                }
                .environment(appState)
            }
        }
        .paperSheet()
    }

    private var identityRow: some View {
        HStack(spacing: 12) {
            AcousticVoiceOrb(
                name: nameDraft.isEmpty ? voice.name : nameDraft,
                size: 54,
                isCloned: voice.isCloned,
                isActive: appState.isSelected(voice)
            )
            VStack(alignment: .leading, spacing: 4) {
                if voice.isCloned {
                    TextField("Voice name", text: $nameDraft)
                        .font(.system(.title3, design: .serif).weight(.semibold))
                        .paperField()
                        .onSubmit { commitNameIfChanged() }
                } else {
                    Text(voice.name)
                        .font(.system(.title3, design: .serif).weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                    Text(voice.toneDescription)
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                }
                Button {
                    commitNameIfChanged()
                    appState.select(voice)
                    appState.player.playbackRate = tuning.pace
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: appState.isSelected(voice) ? "checkmark" : "speaker.wave.2.fill")
                            .font(.caption2.weight(.bold))
                        Text(appState.isSelected(voice) ? "Default narrator" : "Use as default narrator")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(appState.isSelected(voice) ? Theme.success(for: colorScheme) : Theme.accentText)
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
    }

    @Environment(\.colorScheme) private var colorScheme

    private var styleAndPaceSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("STYLE PRESET")
                    .font(.caption2.weight(.bold)).tracking(1.1)
                    .foregroundStyle(Theme.accentText)
                Spacer(minLength: 4)
                if tuning != initialTuning {
                    Button("Revert changes") {
                        tuning = initialTuning
                        if commitTuningVerified(), appState.isSelected(voice) {
                            appState.engine.expressiveness =
                                TTSEngine.Expressiveness(rawValue: tuning.stylePresetRaw) ?? .natural
                            appState.player.playbackRate = tuning.pace
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.accentText)
                    .frame(minHeight: Theme.minTouchTarget)
                }
            }
            PaperSegmentedPicker(
                options: TTSEngine.Expressiveness.allCases.map {
                    (value: $0, title: $0.title, systemImage: String?.none)
                },
                selection: selectedStyle
            )
            .accessibilityLabel("Voice style preset")

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Default pace")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Theme.textPrimary)
                    Spacer()
                    Text(PocketFormatters.speed(tuning.pace))
                        .font(.caption.monospacedDigit().weight(.bold))
                        .foregroundStyle(Theme.accentText)
                }
                Slider(
                    value: Binding(
                        get: { Double(tuning.pace) },
                        set: { newVal in
                            tuning.pace = Float(newVal)
                            if commitTuningVerified(), appState.isSelected(voice) {
                                appState.player.playbackRate = tuning.pace
                            }
                        }
                    ),
                    in: 0.7...1.5,
                    step: 0.05
                )
                .tint(Theme.accentColor)
            }
        }
    }

    private var abPreviewCard: some View {
        let isPlayingA = appState.player.playingKey == "studio-preview-a" && appState.player.isPlaying
        let isPlayingB = appState.player.playingKey == "studio-preview-b" && appState.player.isPlaying
        let voiceKey = VoiceStore.favouriteKey(for: voice)
        let compareCandidates = appState.voiceStore.allVoices.filter {
            VoiceStore.favouriteKey(for: $0) != voiceKey
        }
        return Card(style: .standard, padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                Text("A/B AUDITION")
                    .font(.caption2.weight(.bold)).tracking(1.1)
                    .foregroundStyle(Theme.accentText)
                TextField("Test sentence…", text: $sampleText, axis: .vertical)
                    .lineLimit(2...3)
                    .font(.system(.subheadline, design: .serif))
                    .paperField()
                    .onChange(of: sampleText) { _, newValue in
                        if newValue.count > 240 {
                            sampleText = String(newValue.prefix(240))
                        }
                    }
                Text("\(sampleText.count)/240")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Theme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                HStack(spacing: 8) {
                    Button {
                        if isPlayingA || isPreviewingA {
                            stopStudioPreview()
                        } else {
                            previewTask = Task { await preview(target: voice, isA: true) }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            if isPreviewingA { ProgressView().controlSize(.small).tint(Theme.onAccent) }
                            else { Image(systemName: isPlayingA ? "stop.fill" : "play.fill").font(.caption2.weight(.bold)) }
                            Text(isPlayingA ? "Stop A" : "A · \(voice.name)")
                                .lineLimit(1)
                        }
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Theme.onAccent)
                        .frame(maxWidth: .infinity, minHeight: Theme.minTouchTarget)
                        .background(Theme.accentColor, in: Capsule())
                    }
                    .buttonStyle(PressableButtonStyle())
                    .accessibilityLabel(isPlayingA ? "Stop preview A" : "Play preview A, \(voice.name)")

                    Menu {
                        ForEach(compareCandidates) { candidate in
                            Button {
                                // Replacing B while its preview is
                                // playing/synthesising would orphan
                                // that audio under the new B label.
                                if VoiceStore.favouriteKey(for: candidate)
                                    != VoiceStore.favouriteKey(for: compareVoice),
                                   isPlayingB || isPreviewingB {
                                    stopStudioPreview()
                                }
                                compareVoice = candidate
                            } label: {
                                if VoiceStore.favouriteKey(for: candidate) == VoiceStore.favouriteKey(for: compareVoice) {
                                    Label(candidate.name, systemImage: "checkmark")
                                } else {
                                    Text(candidate.name)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text("B: \(compareVoice.name)")
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.caption2.weight(.semibold))
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .padding(.horizontal, 12)
                        .frame(minHeight: Theme.minTouchTarget)
                        .background(Theme.elevatedColor, in: Capsule())
                        .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
                    }

                    Button {
                        if isPlayingB || isPreviewingB {
                            stopStudioPreview()
                        } else {
                            previewTask = Task { await preview(target: compareVoice, isA: false) }
                        }
                    } label: {
                        ZStack {
                            Circle()
                                .fill(isPlayingB ? Theme.accentColor : Theme.elevatedColor)
                                .frame(width: 44, height: 44)
                                .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 0.75))
                            if isPreviewingB {
                                ProgressView().controlSize(.small).tint(Theme.accentText)
                            } else {
                                Image(systemName: isPlayingB ? "stop.fill" : "play.fill")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(isPlayingB ? Theme.onAccent : Theme.accentText)
                                    .offset(x: isPlayingB ? 0 : 1)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isPlayingB ? "Stop comparison voice \(compareVoice.name)" : "Play comparison voice \(compareVoice.name)")
                }
            }
        }
    }

    private var pronunciationSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("PER-VOICE PRONUNCIATIONS")
                .font(.caption2.weight(.bold)).tracking(1.1)
                .foregroundStyle(Theme.accentText)
            if !tuning.pronunciations.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(tuning.pronunciations.enumerated()), id: \.element.id) { index, entry in
                        HStack(spacing: 8) {
                            Text(entry.word)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Theme.textPrimary)
                            Text("→ “\(entry.spoken)”")
                                .font(.caption)
                                .foregroundStyle(Theme.textSecondary)
                                .lineLimit(1)
                            Spacer()
                            Button(role: .destructive) {
                                tuning.pronunciations.removeAll { $0.id == entry.id }
                                commitTuningVerified()
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                                    .foregroundStyle(Theme.danger)
                                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove pronunciation rule for \(entry.word)")
                        }
                        .padding(.vertical, 4)
                        if index < tuning.pronunciations.count - 1 {
                            Divider().overlay(Theme.hairline)
                        }
                    }
                }
            }
            HStack(spacing: 8) {
                TextField("Word", text: $newWord).paperField()
                TextField("Say as…", text: $newSpoken).paperField()
                Button("Add") {
                    let w = newWord.trimmingCharacters(in: .whitespacesAndNewlines)
                    let s = newSpoken.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !w.isEmpty, !s.isEmpty else { return }
                    tuning.pronunciations.removeAll { $0.word.localizedCaseInsensitiveCompare(w) == .orderedSame }
                    tuning.pronunciations.append(PronunciationEntry(word: w, spoken: s))
                    if commitTuningVerified(),
                       tuning.pronunciations.contains(where: {
                           $0.word.localizedCaseInsensitiveCompare(w) == .orderedSame
                               && $0.spoken == s
                       }) {
                        newWord = ""
                        newSpoken = ""
                    } else {
                        errorMessage = "Pronunciation could not be saved. Your entry is kept above; try again."
                    }
                }
                .font(.caption.weight(.bold))
                .foregroundStyle(Theme.backgroundColor)
                .padding(.horizontal, 14)
                .frame(minHeight: Theme.minTouchTarget)
                .background(Theme.textPrimary, in: Capsule())
            }
        }
    }

    private func commitNameIfChanged(notifyParent: Bool = true) {
        let draft = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard voice.isCloned, !draft.isEmpty, draft != voice.name else { return }
        // Disambiguate duplicates up front so verification compares
        // the exact stored name and the field shows it afterwards.
        let trimmed = appState.voiceStore.uniqueVoiceName(
            draft, excludingID: voice.id)
        appState.voiceStore.rename(voice, to: trimmed)
        guard let updated = appState.voiceStore.clonedVoices.first(where: { $0.id == voice.id }),
              updated.name == trimmed else {
            errorMessage = "Voice name could not be saved. Try again."
            nameDraft = voice.name
            return
        }
        nameDraft = updated.name
        if notifyParent {
            onVoiceUpdated(updated)
        }
    }

    private func stopStudioPreview() {
        previewGeneration += 1
        previewTask?.cancel()
        previewTask = nil
        isPreviewingA = false
        isPreviewingB = false
        if let key = appState.player.playingKey,
           key == "studio-preview-a" || key == "studio-preview-b" {
            appState.player.stop(persistPosition: false)
        }
        if let rateBeforePreview {
            appState.player.playbackRate = rateBeforePreview
            self.rateBeforePreview = nil
        }
    }

    private func preview(target: VoiceProfile, isA: Bool) async {
        let textToSpeak = String(
            sampleText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(240))
        guard !textToSpeak.isEmpty else { return }
        errorMessage = nil
        previewGeneration += 1
        let generation = previewGeneration
        if isA { isPreviewingA = true } else { isPreviewingB = true }
        defer {
            if generation == previewGeneration {
                if isA { isPreviewingA = false } else { isPreviewingB = false }
            }
        }

        let targetTuning = appState.voiceStore.tuning(for: target)
        let styleOverride = TTSEngine.Expressiveness(rawValue: targetTuning.stylePresetRaw)

        do {
            let wav = try await appState.engine.synthesize(
                text: textToSpeak,
                voice: target,
                expressivenessOverride: styleOverride
            )
            try Task.checkCancellation()
            guard generation == previewGeneration,
                  !target.isCloned
                    || appState.voiceStore.clonedVoices.contains(where: { $0.id == target.id })
            else { return }
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("studio-preview-\(isA ? "a" : "b")-\(target.id.uuidString)-\(UUID().uuidString).wav")
            appState.engine.registerActiveTempURL(url)
            try wav.write(to: url, options: .atomic)
            if rateBeforePreview == nil {
                rateBeforePreview = appState.player.playbackRate
            }
            // preferredRate, not a direct rate set: the preview
            // coordinator snapshots the interrupted clip's rate
            // before applying the preview rate, so preview-end
            // (including natural finish) restores the clip's rate.
            appState.player.play(
                url: url,
                key: "studio-preview-\(isA ? "a" : "b")",
                title: target.name,
                subtitle: "Voice Studio preview",
                preferredRate: targetTuning.pace
            )
        } catch is CancellationError {
            return
        } catch {
            if generation == previewGeneration {
                errorMessage = "Preview failed: \(TTSEngine.friendlyMessage(for: error))"
            }
        }
    }
}
