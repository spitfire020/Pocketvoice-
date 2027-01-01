import SwiftUI
import UIKit

enum SpeakPresentation {
    case tab
    case composer
}

struct SpeakView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss

    let presentation: SpeakPresentation
    let seed: ComposeSeed?

    @State private var scrollToEditorRequest = 0
    @State private var text = ""
    @State private var isGenerating = false
    @State private var generationTask: Task<Void, Never>?
    @State private var activeGenerationID: UUID?
    @State private var chunkProgress: (done: Int, total: Int)?
    @State private var generationProgress: TTSEngine.GenerationProgress?
    @State private var activeGenerationText = ""
    @State private var importedTitle: String?
    @State private var importedSourceURL: String?
    @State private var isSavingToLibrary = false
    @State private var resultScrubPosition: Double?
    @State private var resultScrubActive = false
    @State private var generatedURL: URL?
    @State private var generatedText = ""
    @State private var generatedVoiceName = ""
    @State private var generatedVoiceID: UUID?
    @State private var generatedVoicePresetID: String?
    @State private var generatedVoiceIsCloned = false
    @State private var generatedSourceURL: String?
    @State private var generatedSourceTitle: String?
    @State private var generatedSourceDomain: String?
    @State private var generatedParagraphTimings: [ParagraphTiming]?
    @State private var savedToLibrary = false
    @State private var savedClipID: UUID?
    @State private var errorMessage: String?
    @State private var retryAction: (() -> Void)?
    @State private var noticeMessage: String?
    @State private var undoDraft: SpeakDraftSnapshot?
    @State private var undoClearTask: Task<Void, Never>?
    @State private var draftStore = SpeakDraftStore()
    @State private var didRestoreDraft = false
    @FocusState private var focusedField: SpeakFocusField?
    @AppStorage("streamWhileGenerating") private var streamWhileGenerating = true
    @AppStorage("voiceSpeed") private var voiceSpeed = 1.0
    @AppStorage("voicePitch") private var voicePitch = 0.0
    @AppStorage("dialogueMode") private var dialogueMode = false
    @AppStorage("dialogueVoiceKey") private var dialogueVoiceKey = ""
    @AppStorage("voicePolishPreset") private var voicePolishRaw = VoicePolishPreset.natural.rawValue
    /// Timestamp of the reader global-default snapshot Speak last
    /// applied/saved, so a newer last-played reader voice is
    /// adopted here but an explicit Speak change is not undone.
    @AppStorage("readerGlobalDefaultAppliedAt") private var readerGlobalDefaultAppliedAt = 0.0
    private enum ActiveSheet: Identifiable {
        case controls

        var id: String { "controls" }
    }
    private struct GenerationSignature: Equatable {
        let text: String
        let voiceKey: String
        let secondVoiceKey: String
        let speed: Double
        let pitch: Double
        let dialogue: Bool
        let expressiveness: TTSEngine.Expressiveness
        let polish: VoicePolishPreset
        let language: SpeechLanguage
        let pronunciationRules: [String]
    }
    @State private var activeSheet: ActiveSheet?
    @State private var generatedSignature: GenerationSignature?

    private let maxCharacters = ArticleExtractor.maxCharacters
    private let maxComposerCharacters = ArticleExtractor.maxArticleCharacters
    private let previewSpeeds: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0, 3.5, 4.0]
    private let starterPrompts = SpeakStarterPrompt.defaults

    init(presentation: SpeakPresentation = .composer, seed: ComposeSeed? = nil) {
        self.presentation = presentation
        self.seed = seed
        _text = State(initialValue: seed?.text ?? "")
        _savedClipID = State(initialValue: seed?.editingClipID)
    }

    private var isEditingExistingClip: Bool {
        seed?.editingClipID != nil
    }

    private var activeSourceTitle: String? {
        importedTitle
    }

    private var activeSourceURLString: String? {
        importedSourceURL
    }

    private var activeSourceDomain: String? {
        PocketFormatters.cleanDomain(from: importedSourceURL)
    }

    private var selectedPolish: VoicePolishPreset {
        VoicePolishPreset(rawValue: voicePolishRaw) ?? .natural
    }

    private var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var voiceControls: VoiceControls {
        VoiceControls(speed: voiceSpeed, pitchSemitones: voicePitch)
    }

    private var usesVoiceControls: Bool {
        !voiceControls.isDefault || dialogueMode || SpeechMarkup.containsMarkup(trimmedText)
    }

    private var currentGenerationSignature: GenerationSignature {
        let voiceRules = appState.voiceStore.tuning(for: appState.selectedVoice).pronunciations
        let globalRules = appState.pronunciationStore.entries
        let combinedRules = (globalRules + voiceRules).map { "\($0.word)=\($0.spoken)" }
        return GenerationSignature(
            text: trimmedText,
            voiceKey: voiceKey(for: appState.selectedVoice),
            secondVoiceKey: dialogueMode ? voiceKey(for: resolvedDialogueVoice) : "",
            speed: voiceSpeed,
            pitch: voicePitch,
            dialogue: dialogueMode,
            expressiveness: appState.engine.expressiveness,
            polish: selectedPolish,
            language: appState.engine.language,
            pronunciationRules: combinedRules
        )
    }

    private var isResultMatchingCurrentInputs: Bool {
        generatedURL != nil && generatedSignature == currentGenerationSignature
    }

    private var shouldShowStickyGenerateBar: Bool {
        if isGenerating { return true }
        guard !trimmedText.isEmpty else { return false }
        // Step out of the way when the generated clip matches all current inputs so NowPlayingBar doesn't stack.
        if isResultMatchingCurrentInputs {
            return false
        }
        return true
    }

    private func voiceKey(for voice: VoiceProfile) -> String {
        VoiceStore.favouriteKey(for: voice)
    }

    private var resolvedDialogueVoice: VoiceProfile {
        if let preset = PresetVoices.all.first(where: { $0.presetID == dialogueVoiceKey }) {
            return preset
        }
        if let uuid = UUID(uuidString: dialogueVoiceKey),
           let cloned = appState.voiceStore.clonedVoices.first(where: { $0.id == uuid }) {
            return cloned
        }
        return PresetVoices.all.first(where: { $0.presetID != appState.selectedVoice.presetID })
            ?? PresetVoices.all[1]
    }

    private var activeSpeakPlayerKey: String {
        savedClipID?.uuidString ?? "speak-preview"
    }

    private var isSpeakPreviewLoaded: Bool {
        guard let generatedURL else { return false }
        if appState.player.playingKey == "speak-preview" && appState.player.currentURL == generatedURL {
            return true
        }
        if let savedClipID, appState.player.playingKey == savedClipID.uuidString {
            return true
        }
        return false
    }

    private var isSpeakPreviewPlaying: Bool {
        isSpeakPreviewLoaded && appState.player.isPlaying
    }

    private var sentenceProgress: Double? {
        guard isSpeakPreviewLoaded,
              appState.player.duration.isFinite,
              appState.player.currentTime.isFinite,
              appState.player.duration > 0 else { return nil }
        return min(1, max(0, appState.player.currentTime / appState.player.duration))
    }

    private var liveSentenceProgress: Double? {
        guard appState.liveStream.isActive else { return nil }
        let estimated = max(appState.liveStream.estimatedDuration, generationProgress?.estimatedTotalAudioSeconds ?? 0)
        guard estimated.isFinite, estimated > 0 else { return nil }
        return min(1, max(0, appState.liveStream.elapsedSeconds / estimated))
    }

    // MARK: - Body
    // Split into `scrollContent`, its sections and three modifier
    // groups below so each piece type-checks as its own expression
    // instead of one ~330-line `body` (type-checker timeout /
    // exit 65). Behaviour and modifier order are unchanged:
    // navigation chrome first, then presentations, then lifecycle
    // observers, all inside the `NavigationStack` as before.

    var body: some View {
        NavigationStack {
            lifecycleModifiers(
                presentationModifiers(
                    navigationChromeModifiers(speakRoot)))
        }
    }

    private var speakRoot: some View {
        ZStack {
            AppBackground()
            scrollContent
        }
    }

    // MARK: Scroll content

    private var scrollContent: some View {
        ScrollViewReader { proxy in
            ScrollView {
                scrollSections
            }
            .onChange(of: scrollToEditorRequest) { _, _ in
                withAnimation { proxy.scrollTo("editorCard", anchor: .top) }
            }
            .onChange(of: generatedURL) { _, newValue in
                if newValue != nil {
                    withAnimation { proxy.scrollTo("generatedResult", anchor: .bottom) }
                }
            }
            .onChange(of: isSpeakPreviewLoaded) { _, loaded in
                if loaded {
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 120_000_000)
                        withAnimation { proxy.scrollTo("generatedResult", anchor: .bottom) }
                    }
                }
            }
        }
    }

    private var scrollSections: some View {
        VStack(alignment: .leading, spacing: 14) {
            if presentation == .tab {
                createHeader
            }
            ModelStatusView()
            editorCard.id("editorCard")
            topVoiceAndControlsRow
            undoSection
            generationSection
            resultSection
            noticeSection
            errorSection
        }
        .padding(.horizontal, Theme.screenMargin)
        .padding(.top, 8)
        .padding(.bottom, 28)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: generatedURL)
        .animation(.easeInOut(duration: 0.22), value: isGenerating)
        .animation(.easeInOut(duration: 0.2), value: undoDraft != nil)
    }

    private var createHeader: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("COMPOSER")
                        .font(.caption2.weight(.bold)).tracking(1.4)
                        .foregroundStyle(Theme.accentText)
                    Text("Write")
                        .font(.system(size: 34, weight: .semibold, design: .serif))
                        .foregroundStyle(Theme.textPrimary)
                }
                Spacer(minLength: 4)
                SettingsGearButton(isActive: appState.presentSettings) { appState.openSettings() }
            }
            Text("Write from scratch, paste a note, or tap a starter below.")
                .font(.subheadline)
                .foregroundStyle(Theme.textSecondary)
        }
    }

    // Each section below is a single (possibly conditional) card,
    // listed directly in the `VStack` above, so its spacing applies
    // between cards exactly as when they were written inline.
    private var editorCard: some View {
        SpeakEditorCard(
            text: $text,
            focusedField: $focusedField,
            wordCountSummary: wordCountSummary,
            activeSourceTitle: activeSourceTitle,
            activeSourceDomain: activeSourceDomain,
            hasExtractedSource: false,
            isResultMatchingText: isResultMatchingCurrentInputs,
            maxCharacters: maxCharacters,
            starterPrompts: starterPrompts,
            onPaste: { pasteFromClipboard() },
            onClear: { clearDraftWithUndo() },
            onApplyStarter: { applyStarterPrompt($0) }
        )
    }

    @ViewBuilder
    private var undoSection: some View {
        if undoDraft != nil {
            SpeakUndoBanner(
                onUndo: { restoreUndoDraft() },
                onDismiss: {
                    undoClearTask?.cancel()
                    withAnimation { self.undoDraft = nil }
                }
            )
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }

    @ViewBuilder
    private var generationSection: some View {
        if isGenerating || appState.liveStream.isActive {
            SpeakGenerationCard(
                isGenerating: isGenerating,
                chunkProgress: chunkProgress,
                generationProgress: generationProgress,
                activeGenerationText: activeGenerationText,
                liveSentenceProgress: liveSentenceProgress,
                onCancelGeneration: { generationTask?.cancel() }
            )
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private var resultSection: some View {
        if let generatedURL {
            SpeakResultCard(
                url: generatedURL,
                generatedText: generatedText,
                generatedVoiceName: generatedVoiceName,
                generatedVoiceIsCloned: generatedVoiceIsCloned,
                generatedSourceTitle: generatedSourceTitle,
                generatedSourceDomain: generatedSourceDomain,
                generatedParagraphTimings: generatedParagraphTimings,
                isSpeakPreviewLoaded: isSpeakPreviewLoaded,
                isSpeakPreviewPlaying: isSpeakPreviewPlaying,
                sentenceProgress: sentenceProgress,
                savedToLibrary: savedToLibrary,
                isSavingToLibrary: isSavingToLibrary,
                previewSpeeds: previewSpeeds,
                scrubPosition: $resultScrubPosition,
                scrubActive: $resultScrubActive,
                onTapSentence: { fraction in
                    playGenerated(url: generatedURL, fromFraction: fraction)
                },
                onTogglePlay: {
                    appState.player.toggle(
                        url: resolvedGeneratedURL(fallback: generatedURL),
                        key: activeSpeakPlayerKey,
                        title: generatedSourceTitle ?? "Generated speech · \(generatedVoiceName)",
                        subtitle: generatedVoiceName,
                        text: generatedText,
                        paragraphTimings: generatedParagraphTimings
                    )
                },
                onOpenPlayer: {
                    if !isSpeakPreviewLoaded {
                        appState.player.play(
                            url: resolvedGeneratedURL(fallback: generatedURL),
                            key: activeSpeakPlayerKey,
                            title: generatedSourceTitle ?? "Generated speech · \(generatedVoiceName)",
                            subtitle: generatedVoiceName,
                            text: generatedText,
                            paragraphTimings: generatedParagraphTimings
                        )
                    }
                    appState.openNowPlayingInReader()
                },
                onSave: { saveToLibrary(url: generatedURL) }
            )
            .id("generatedResult")
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    @ViewBuilder
    private var noticeSection: some View {
        if let noticeMessage {
            SpeakNoticeBanner(message: noticeMessage) {
                self.noticeMessage = nil
            }
        }
    }

    @ViewBuilder
    private var errorSection: some View {
        if let errorMessage {
            ErrorBanner(
                message: errorMessage,
                actionTitle: retryAction == nil ? nil : "Try again",
                action: retryAction
            )
        }
    }

    // MARK: Modifier groups

    private func navigationChromeModifiers<Content: View>(
        _ content: Content
    ) -> some View {
        content
            .safeAreaInset(edge: .bottom) {
                stickyGenerateBar
            }
            .navigationTitle(isEditingExistingClip ? "Edit Text" : (dialogueMode ? "Write & Dialogue" : "Write"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(presentation == .tab ? .hidden : .visible, for: .navigationBar)
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                if presentation == .composer {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                            .foregroundStyle(Theme.textSecondary)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button((!isEditingExistingClip && usesVoiceControls) ? "Save Text" : "Save") { saveComposerTextAndDismiss() }
                            .fontWeight(.semibold)
                            .foregroundStyle(Theme.accentText)
                            .disabled(trimmedText.isEmpty || text.count > maxComposerCharacters)
                    }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { focusedField = nil }
                }
            }
    }

    private var stickyGenerateBar: some View {
        SpeakStickyGenerateBar(
            isVisible: shouldShowStickyGenerateBar,
            isGenerating: isGenerating,
            generationProgress: generationProgress,
            streamWhileGenerating: streamWhileGenerating,
            usesVoiceControls: usesVoiceControls,
            compactEstimate: compactEstimate,
            shortEstimate: shortEstimate,
            canGenerate: !trimmedText.isEmpty && text.count <= maxComposerCharacters,
            onCancel: { generationTask?.cancel() },
            onGenerate: {
                focusedField = nil
                startGeneration()
            }
        )
    }

    private func presentationModifiers<Content: View>(
        _ content: Content
    ) -> some View {
        content
            .sheet(item: $activeSheet) { sheet in
                sheetContent(for: sheet)
            }
    }

    @ViewBuilder
    private func sheetContent(for sheet: ActiveSheet) -> some View {
        switch sheet {
        case .controls:
            controlsSheet
        }
    }

    private var controlsSheet: some View {
        SpeakControlsSheet(
            voiceSpeed: $voiceSpeed,
            voicePitch: $voicePitch,
            dialogueMode: $dialogueMode,
            dialogueVoiceKey: $dialogueVoiceKey,
            voicePolishRaw: $voicePolishRaw,
            streamWhileGenerating: $streamWhileGenerating,
            usesVoiceControls: usesVoiceControls,
            resolvedDialogueVoice: resolvedDialogueVoice,
            voiceKeyProvider: voiceKey(for:),
            onInsertMarkup: { snippet in appendSnippet(snippet) }
        )
        .environment(appState)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func lifecycleModifiers<Content: View>(
        _ content: Content
    ) -> some View {
        content
            .onAppear { handleAppear() }
            .onDisappear { handleDisappear() }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active && !isEditingExistingClip {
                    draftStore.flush(currentDraft)
                }
            }
            .onChange(of: text) { _, newValue in
                handleTextChange(newValue)
            }
            .onChange(of: importedTitle) { _, _ in
                if !isEditingExistingClip { draftStore.scheduleSave(currentDraft) }
            }
            .onChange(of: importedSourceURL) { _, _ in
                if !isEditingExistingClip { draftStore.scheduleSave(currentDraft) }
            }
            .onChange(of: appState.selectedVoiceKey) { _, _ in
                saveSpeakSettingsAsGlobalDefault()
            }
            .onChange(of: voiceSpeed) { _, _ in saveSpeakSettingsAsGlobalDefault() }
            .onChange(of: voicePitch) { _, _ in saveSpeakSettingsAsGlobalDefault() }
            .onChange(of: dialogueMode) { _, _ in saveSpeakSettingsAsGlobalDefault() }
            .onChange(of: dialogueVoiceKey) { _, _ in saveSpeakSettingsAsGlobalDefault() }
            .sensoryFeedback(.success, trigger: savedToLibrary) { _, newValue in newValue }
    }

    /// Last voice/settings played in the reader is the global
    /// default: adopt it in Speak when it is newer than the
    /// snapshot Speak last applied or explicitly saved. This is
    /// what makes a reader voice change survive a force-close
    /// even when the next session starts from Speak.
    private func applyGlobalReaderDefaultIfNeeded() {
        let store = ReaderResumeStore()
        guard let global = store.globalDefaultSettings,
              let updatedAt = store.globalDefaultUpdatedAt,
              updatedAt.timeIntervalSince1970 > readerGlobalDefaultAppliedAt,
              let resolved = global.resolvedSettings(
                presetVoices: PresetVoices.all,
                clonedVoices: appState.voiceStore.clonedVoices)
        else { return }
        readerGlobalDefaultAppliedAt = updatedAt.timeIntervalSince1970
        appState.select(resolved.settings.voice)
        voiceSpeed = resolved.settings.controls.speed
        voicePitch = resolved.settings.controls.pitchSemitones
        dialogueMode = resolved.settings.dialogue
        dialogueVoiceKey = voiceKey(for: resolved.settings.secondVoice)
        appState.engine.expressiveness = resolved.settings.expressiveness
    }

    /// An explicit Speak voice/settings change becomes the new
    /// global default (newer than any reader snapshot), so
    /// applying the reader default on appear never undoes it.
    /// No-op when Speak already matches the stored default (e.g.
    /// the change came from applying it above).
    private func saveSpeakSettingsAsGlobalDefault() {
        let snapshot = ReaderResumeSettings(
            settings: LiveReaderSettings(
                voice: appState.selectedVoice,
                secondVoice: resolvedDialogueVoice,
                controls: voiceControls,
                expressiveness: appState.engine.expressiveness,
                dialogue: dialogueMode),
            playbackRate: appState.liveReader.playbackRate)
        let store = ReaderResumeStore()
        if let global = store.globalDefaultSettings,
           global.voiceKey == snapshot.voiceKey,
           global.secondVoiceKey == snapshot.secondVoiceKey,
           global.speed == snapshot.speed,
           global.pitchSemitones == snapshot.pitchSemitones,
           global.dialogue == snapshot.dialogue,
           global.expressivenessRaw == snapshot.expressivenessRaw {
            return
        }
        if store.saveGlobalDefault(snapshot),
           let updatedAt = store.globalDefaultUpdatedAt {
            readerGlobalDefaultAppliedAt = updatedAt.timeIntervalSince1970
        }
    }

    /// Explicit Speak settings are the newest intent for this
    /// document: record them as the session's exact settings
    /// (preserving its saved position) and as the global default,
    /// then resume from the durable record's sentence when the
    /// text still matches. Returns the resume sentence to open at.
    private func speakResumeSentence(
        clipID: UUID,
        chapterIndex: Int?,
        text: String,
        fallback: Int,
        settings: LiveReaderSettings
    ) -> Int {
        let store = ReaderResumeStore()
        let key = GenerationStorage.liveReaderIdentity(
            clipID: clipID, chapterIndex: chapterIndex, text: text)
        let snapshot = ReaderResumeSettings(
            settings: settings,
            playbackRate: appState.liveReader.playbackRate)
        let record = store.record(for: key)
        if record != nil {
            store.updateSettings(sessionKey: key, settings: snapshot)
        } else {
            store.saveGlobalDefault(snapshot)
        }
        if let updatedAt = store.globalDefaultUpdatedAt {
            readerGlobalDefaultAppliedAt = updatedAt.timeIntervalSince1970
        }
        guard let record,
              let saved = record.validatedPosition(
                textHash: GenerationStorage.textHash(text),
                sentenceCount: LiveReaderPlayer.sentences(for: text).count)
        else { return fallback }
        return saved.sentenceIndex
    }

    private func handleAppear() {
        applyGlobalReaderDefaultIfNeeded()
        if !isEditingExistingClip {
            restoreDraftIfNeeded()
        }
        appState.onSaveActiveSpeak = {
            guard isResultMatchingCurrentInputs, let url = generatedURL else { return nil }
            return await saveToLibraryAsync(url: url)
        }
        if UserDefaults.standard.bool(forKey: "hasSeenOnboarding"),
           appState.engine.modelState == .notPrepared {
            Task { await appState.engine.prepare() }
        }
    }

    private func handleDisappear() {
        undoClearTask?.cancel()
        appState.onSaveActiveSpeak = nil
        if !isEditingExistingClip {
            draftStore.flush(currentDraft)
        }
    }

    private func handleTextChange(_ newValue: String) {
        if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            importedTitle = nil
            importedSourceURL = nil
        }
        if !isEditingExistingClip {
            draftStore.scheduleSave(currentDraft)
        }
    }

    private func saveComposerTextAndDismiss() {
        focusedField = nil
        let finalText = trimmedText
        guard !finalText.isEmpty, text.count <= maxComposerCharacters else { return }
        if let editingID = seed?.editingClipID {
            if appState.libraryStore.updateText(clipID: editingID, text: finalText) {
                appState.importCoordinator.notice = "Updated text in Library."
                dismiss()
            } else {
                errorMessage = "Couldn't update that Library clip."
            }
        } else if let added = autoAddToLibrary(
            text: finalText,
            title: activeSourceTitle,
            sourceURL: activeSourceURLString
        ) {
            draftStore.clear()
            appState.importCoordinator.notice = added.isNew ? "Saved to Library." : "Already in Library."
            appState.selectedTab = .library
            dismiss()
        } else {
            errorMessage = "Couldn't save to Library."
        }
    }


    // MARK: - Continue listening

    private var continueClip: LibraryClip? {
        let downloaded = appState.libraryStore.clips
            .filter { appState.libraryStore.hasDownloadedClipAudioForExistence($0) }
            .sorted { $0.createdAt > $1.createdAt }
        let resumable = downloaded.first { clip in
            guard clip.lastPosition > 5 else { return false }
            if let duration = clip.durationSeconds, duration > 0 {
                return clip.lastPosition < duration - 5
            }
            return true
        }
        return resumable ?? downloaded.first
    }

    /// Dispatcher only: each branch is a separate subview below so the
    /// two large card bodies type-check independently instead of as one
    /// `@ViewBuilder` conditional (type-checker timeout / exit 65).
    @ViewBuilder
    private var continueListeningCard: some View {
        if let last = appState.lastDocumentSummary, last.sentence > 0,
           !appState.hasLiveReaderSession {
            // Smart resume: pick the book up exactly where it
            // stopped, in the exact voice last played (durable
            // resume record), not the global Speak voice.
            let record = ReaderResumeStore().lastRecord
            let matchesLastDocument = record.map {
                $0.clipID != nil && $0.clipID == appState.lastDocumentClip?.id
                    || $0.title == last.title
            } ?? false
            let resumable = (record?.finished == false && matchesLastDocument)
                ? record : nil
            ResumeDocumentCard(
                title: last.title,
                sentence: resumable?.sentenceIndex ?? last.sentence,
                voiceName: resumable.flatMap { record in
                    (PresetVoices.all + appState.voiceStore.clonedVoices).first {
                        VoiceStore.favouriteKey(for: $0) == record.settings.voiceKey
                    }?.name
                } ?? appState.selectedVoice.name,
                onResume: { _ = appState.resumeLastDocumentIfNeeded(autoplay: true) }
            )
        } else if let clip = continueClip, appState.player.playingKey != clip.id.uuidString {
            ContinueClipCard(
                clip: clip,
                subtitle: continueSubtitle(clip),
                onPlay: { openPlayer in playContinueClip(clip, openPlayer: openPlayer) }
            )
        }
    }

    private func continueSubtitle(_ clip: LibraryClip) -> String {
        var parts = [clip.voiceName]
        if let duration = clip.durationSeconds, duration > 0 {
            let remaining = max(0, duration - clip.lastPosition)
            parts.append(clip.lastPosition > 5
                ? "\(PocketFormatters.time(remaining)) left"
                : PocketFormatters.time(duration))
        }
        return parts.joined(separator: " · ")
    }

    private func playContinueClip(_ clip: LibraryClip, openPlayer: Bool) {
        appState.openLibraryClip(clip)
        _ = openPlayer
    }

    private func restoreUndoDraft() {
        guard let undoDraft else { return }
        undoClearTask?.cancel()
        withAnimation {
            text = undoDraft.text
            importedTitle = undoDraft.importedTitle
            importedSourceURL = undoDraft.importedSourceURL
            self.undoDraft = nil
        }
    }

    // MARK: - Top Voice & Controls Row

    private var topVoiceAndControlsRow: some View {
        let shape = Capsule()
        return HStack(spacing: 10) {
            Menu {
                Section("Preset voices") {
                    ForEach(PresetVoices.all) { voice in
                        Button {
                            appState.select(voice)
                        } label: {
                            if appState.isSelected(voice) {
                                Label(voice.name, systemImage: "checkmark")
                            } else {
                                Text(voice.name)
                            }
                        }
                    }
                }
                if !appState.voiceStore.clonedVoices.isEmpty {
                    Section("My cloned voices") {
                        ForEach(appState.voiceStore.clonedVoices) { voice in
                            Button {
                                appState.select(voice)
                            } label: {
                                if appState.isSelected(voice) {
                                    Label(voice.name, systemImage: "checkmark")
                                } else {
                                    Text(voice.name)
                                }
                            }
                        }
                    }
                }
                Section {
                    Button {
                        appState.selectedTab = .clone
                    } label: {
                        Label("Clone a voice…", systemImage: "waveform.badge.plus")
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    AcousticVoiceOrb(
                        name: appState.selectedVoice.name,
                        size: 30,
                        isCloned: appState.selectedVoice.isCloned,
                        isActive: true
                    )
                    VStack(alignment: .leading, spacing: 0) {
                        Text(appState.selectedVoice.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                        Text("\(appState.engine.expressiveness.title) · \(PocketFormatters.speed(appState.player.playbackRate))")
                            .font(.caption2)
                            .foregroundStyle(Theme.secondaryText(for: colorScheme))
                            .lineLimit(1)
                    }
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.secondaryText(for: colorScheme))
                        .padding(.leading, 2)
                }
                .padding(.leading, 6)
                .padding(.trailing, 12)
                .padding(.vertical, 6)
                .frame(minHeight: 44)
                .background(Theme.palette.surface(for: .standard, scheme: colorScheme), in: shape)
                .overlay(shape.strokeBorder(Theme.hairlineBorder(for: .standard, scheme: colorScheme), lineWidth: 0.75))
            }
            .tint(.primary)
            .accessibilityLabel("Voice: \(appState.selectedVoice.name). Tap to change.")

            Spacer(minLength: 4)

            Button {
                activeSheet = .controls
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.subheadline.weight(.semibold))
                    Text("Controls")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(usesVoiceControls ? Theme.adaptiveAccent(for: colorScheme) : .primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(minHeight: 44)
                .background(
                    usesVoiceControls
                        ? Theme.adaptiveAccent(for: colorScheme).opacity(colorScheme == .dark ? 0.18 : 0.11)
                        : Theme.palette.surface(for: .standard, scheme: colorScheme),
                    in: shape
                )
                .overlay(
                    shape.strokeBorder(
                        usesVoiceControls
                            ? Theme.adaptiveAccent(for: colorScheme).opacity(0.32)
                            : Color.clear,
                        lineWidth: 0.75
                    )
                )
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel("Open voice and audio controls")
        }
    }

    // MARK: - Helpers & Actions

    private func resolvedGeneratedURL(fallback: URL) -> URL {
        savedClipID.flatMap { id in
            appState.libraryStore.clips.first(where: { $0.id == id }).map(appState.libraryStore.url(for:))
        } ?? fallback
    }

    private var compactEstimate: String {
        let words = trimmedText.split(whereSeparator: { $0.isWhitespace }).count
        guard words > 0 else { return "Ready" }
        let minutes = Double(words) / 150.0
        return minutes < 1 ? "<1 min" : "~\(Int(minutes.rounded())) min"
    }

    private var shortEstimate: String {
        let words = trimmedText.split(whereSeparator: { $0.isWhitespace }).count
        guard words > 0 else { return "Ready" }
        let minutes = Double(words) / 150.0
        return minutes < 1 ? "<1 min listen" : "~\(Int(minutes.rounded())) min listen"
    }

    private var wordCountSummary: String {
        let words = trimmedText.split(whereSeparator: { $0.isWhitespace }).count
        guard words > 0 else { return "Ready to speak" }
        return "\(words.formatted()) \(words == 1 ? "word" : "words") · \(shortEstimate)"
    }

    private func appendSnippet(_ snippet: String) {
        if text.isEmpty || text.hasSuffix(" ") || text.hasSuffix("\n") {
            text += snippet
        } else {
            text += " " + snippet
        }
    }

    private func applyStarterPrompt(_ prompt: SpeakStarterPrompt) {
        clearGeneratedResult()
        undoDraft = nil
        undoClearTask?.cancel()
        withAnimation {
            text = prompt.text
            importedTitle = nil
            importedSourceURL = nil
            if prompt.enableDialogue {
                dialogueMode = true
            }
            errorMessage = nil
            retryAction = nil
            noticeMessage = nil
        }
    }

    private func clearDraftWithUndo() {
        let snapshot = SpeakDraftSnapshot(
            text: text,
            urlText: "",
            extractedSource: nil,
            importedTitle: importedTitle,
            importedSourceURL: importedSourceURL
        )
        generationTask?.cancel()
        clearGeneratedResult()
        undoClearTask?.cancel()
        if !isEditingExistingClip {
            draftStore.clear()
        }
        withAnimation {
            text = ""
            importedTitle = nil
            importedSourceURL = nil
            activeGenerationText = ""
            errorMessage = nil
            retryAction = nil
            noticeMessage = nil
            undoDraft = snapshot.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : snapshot
        }
        undoClearTask = Task {
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation { undoDraft = nil }
            }
        }
    }

    /// Editor convenience: pastes clipboard text directly into the composer
    /// without auto-saving to Library (saving happens on Save / Listen).
    private func pasteFromClipboard() {
        guard UIPasteboard.general.hasStrings,
              let rawPasted = UIPasteboard.general.string else {
            retryAction = nil
            errorMessage = "Clipboard is empty — copy some text first."
            return
        }
        let pasted = rawPasted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pasted.isEmpty else {
            retryAction = nil
            errorMessage = "Clipboard is empty — copy some text first."
            return
        }
        errorMessage = nil
        retryAction = nil
        undoDraft = nil
        undoClearTask?.cancel()
        clearGeneratedResult()

        let finalRaw: String
        var notices: [String] = []
        if SubtitleParser.looksLikeSubtitles(pasted) {
            let parsed = SubtitleParser.parse(pasted)
            guard !parsed.text.isEmpty else {
                errorMessage = "No readable text was found in those subtitles."
                return
            }
            finalRaw = parsed.text
            notices.append(contentsOf: parsed.warnings)
        } else {
            finalRaw = pasted
        }

        let wasTruncated = finalRaw.count > maxComposerCharacters
        let finalText = String(finalRaw.prefix(maxComposerCharacters))
        if wasTruncated {
            notices.append("Pasted text was shortened to \(maxComposerCharacters.formatted()) characters.")
        }
        withAnimation {
            text = finalText
            noticeMessage = notices.isEmpty ? nil : notices.joined(separator: " ")
        }
    }

    @discardableResult
    private func autoAddToLibrary(
        text: String,
        title: String?,
        sourceURL: String?
    ) -> (clip: LibraryClip, isNew: Bool)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count > maxCharacters {
            let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let chapterPrefix = cleanTitle.flatMap { $0.isEmpty ? nil : $0 } ?? "Part"
            let chapters = DocumentImporter.splitOversizedChapter(
                title: chapterPrefix,
                text: trimmed,
                sourceRef: nil,
                limit: maxCharacters
            )
            guard let result = try? appState.libraryStore.addBook(
                title: title,
                sourceURL: sourceURL,
                sourceKind: sourceURL != nil ? .article : .text,
                chapters: chapters,
                voice: appState.selectedVoice
            ) else {
                return nil
            }
            savedClipID = result.clip.id
            savedToLibrary = appState.libraryStore.isClipAudioDownloaded(result.clip)
            return result
        }
        guard let result = appState.libraryStore.addOrFindText(
            text: text,
            voice: appState.selectedVoice,
            sourceURL: sourceURL,
            sourceTitle: title
        ) else {
            return nil
        }
        savedClipID = result.clip.id
        savedToLibrary = appState.libraryStore.isClipAudioDownloaded(result.clip)
        return result
    }

    private func playGenerated(url: URL, fromFraction fraction: Double) {
        let title = generatedSourceTitle ?? "Generated speech · \(generatedVoiceName)"
        if isSpeakPreviewLoaded, appState.player.duration > 0 {
            appState.player.seek(to: fraction * appState.player.duration)
            if !appState.player.isPlaying {
                appState.player.resume()
            }
        } else {
            let effectiveSpeed = usesVoiceControls ? max(0.5, voiceSpeed) : 1.0
            let estimatedDuration = max(1, Double(generatedText.count) / (14.0 * effectiveSpeed))
            appState.player.play(
                url: resolvedGeneratedURL(fallback: url),
                key: activeSpeakPlayerKey,
                title: title,
                subtitle: generatedVoiceName,
                startAt: fraction * estimatedDuration,
                text: generatedText,
                paragraphTimings: generatedParagraphTimings
            )
        }
    }

    private func startGeneration() {
        // Live mode is the sentence-level reader player: tap-to-seek,
        // highlighting from played position, settings apply to unplayed
        // sentences. Non-live generation keeps the batch path (Save/Share).
        // Route streaming playback (including voice speed/pitch controls and
        // dialogue mode, which `LiveReaderPlayer` applies per sentence) through
        // the unified LiveReaderView. Only inline emphasis markup or explicit
        // offline batch mode falls back to batch synthesis.
        let hasInlineMarkup = SpeechMarkup.containsMarkup(trimmedText)
        if streamWhileGenerating && !hasInlineMarkup {
            focusedField = nil
            generationTask?.cancel()
            appState.liveStream.stop()
            errorMessage = nil
            retryAction = nil
            // Resolve the clip first and surface failures: the draft
            // is only cleared once the reader actually opens, and an
            // editing failure never opens the old text silently.
            let clipToOpen: LibraryClip
            if let editingID = seed?.editingClipID {
                guard appState.libraryStore.updateText(clipID: editingID, text: trimmedText),
                      let clip = appState.libraryStore.clips.first(where: { $0.id == editingID }) else {
                    errorMessage = "Couldn't update that Library clip. Your text is still here."
                    return
                }
                savedClipID = editingID
                clipToOpen = clip
            } else if let clip = autoAddToLibrary(
                text: trimmedText,
                title: activeSourceTitle,
                sourceURL: activeSourceURLString
            )?.clip {
                clipToOpen = clip
            } else {
                errorMessage = "Couldn't save to Library, so listening didn't start. Your draft is still here."
                return
            }
            let readerSettings = LiveReaderSettings(
                voice: appState.selectedVoice,
                secondVoice: resolvedDialogueVoice,
                controls: voiceControls,
                expressiveness: appState.engine.expressiveness,
                dialogue: dialogueMode
            )
            let isEditing = seed?.editingClipID != nil
            let draft = draftStore
            // Durable resume + explicit-settings recording, resolved
            // before opening so the reader's fresh-session restore
            // sees Speak's explicit voice/settings and the exact
            // last played sentence for this book/clip.
            let speakResume: (chapterIndex: Int?, sentence: Int) = {
                let clip = clipToOpen
                if clip.isBook, let chapters = clip.chapters, !chapters.isEmpty {
                    let chapterIndex = min(
                        max(0, clip.currentChapterIndex ?? 0), chapters.count - 1)
                    let chapterText = (try? appState.libraryStore.chapterText(
                        clipID: clip.id, chapterIndex: chapterIndex)) ?? ""
                    return (chapterIndex, speakResumeSentence(
                        clipID: clip.id,
                        chapterIndex: chapterIndex,
                        text: chapterText,
                        fallback: chapters[chapterIndex].lastSentence,
                        settings: readerSettings))
                }
                let fallback: Int = {
                    guard clip.lastPosition > 0,
                          let duration = clip.durationSeconds, duration > 0 else { return 0 }
                    return LiveReaderPlayer.sentenceIndex(
                        forAudioFraction: min(1, clip.lastPosition / duration),
                        in: LiveReaderPlayer.sentences(for: clip.text),
                        paragraphTimings: clip.paragraphTimings
                    )
                }()
                return (nil, speakResumeSentence(
                    clipID: clip.id,
                    chapterIndex: nil,
                    text: clip.text,
                    fallback: fallback,
                    settings: readerSettings))
            }()
            // Always open through openLiveReader with the explicit
            // Speak settings (voice, second voice, speed/pitch,
            // dialogue, expressiveness) — including books and
            // default controls. openLibraryClip would substitute the
            // clip's preferred voice/rate/language and drop them.
            // Polish, language, and pronunciation are engine/store
            // globals read at generation/save time, so they carry
            // over without a settings field.
            let openUnified: @MainActor () -> Void = { [appState, speakResume] in
                let clip = clipToOpen
                let voiceForSave = readerSettings.voice
                if clip.isBook, let chapters = clip.chapters, !chapters.isEmpty {
                    let chapterIndex = min(
                        max(0, clip.currentChapterIndex ?? 0), chapters.count - 1)
                    let chapterText = (try? appState.libraryStore.chapterText(
                        clipID: clip.id, chapterIndex: chapterIndex)) ?? ""
                    appState.openLiveReader(
                        text: chapterText,
                        title: clip.displayTitle,
                        settings: readerSettings,
                        clipID: clip.id,
                        chapterIndex: chapterIndex,
                        resumeSentence: speakResume.sentence,
                        onSave: { fileURL in
                            Task { @MainActor [weak appState] in
                                defer { try? FileManager.default.removeItem(at: fileURL) }
                                guard let appState else { return }
                                // The assembled file is for the chapter
                                // that was opened, not wherever the
                                // reader has navigated since; saving
                                // under the live index (and stamping
                                // that chapter's text) mislabels audio.
                                do {
                                    _ = try await appState.libraryStore.saveChapterAudioAsM4AAsync(
                                        wavFileURL: fileURL,
                                        clipID: clip.id,
                                        chapterIndex: chapterIndex,
                                        disclosureVoiceName: voiceForSave.isCloned ? voiceForSave.name : nil,
                                        voice: voiceForSave,
                                        expectedText: chapterText,
                                        secondVoice: readerSettings.secondVoice,
                                        dialogue: readerSettings.dialogue,
                                        languageRaw: appState.engine.language.rawValue
                                    )
                                    appState.importCoordinator.notice = "Saved offline audio for Chapter \(chapterIndex + 1)."
                                } catch {
                                    appState.importCoordinator.errorMessage = "Couldn't save chapter audio: \(error.localizedDescription)"
                                }
                            }
                        }
                    )
                } else {
                    appState.openLiveReader(
                        text: clip.text,
                        title: clip.displayTitle,
                        settings: readerSettings,
                        clipID: clip.id,
                        resumeSentence: speakResume.sentence,
                        onSave: { fileURL in
                            Task { @MainActor [weak appState] in
                                defer { try? FileManager.default.removeItem(at: fileURL) }
                                guard let appState else { return }
                                do {
                                    try await appState.libraryStore.attachAudioAsync(
                                        to: clip.id,
                                        wavFileURL: fileURL,
                                        voice: voiceForSave,
                                        expectedText: clip.text,
                                        secondVoice: readerSettings.secondVoice,
                                        dialogue: readerSettings.dialogue,
                                        languageRaw: appState.engine.language.rawValue
                                    )
                                    appState.importCoordinator.notice = "Saved offline audio for \u{201C}\(clip.displayTitle)\u{201D}."
                                } catch {
                                    appState.importCoordinator.errorMessage = "Couldn't save audio: \(error.localizedDescription)"
                                }
                            }
                        }
                    )
                }
                if !isEditing {
                    draft.clear()
                }
            }
            if presentation == .composer {
                let state = appState
                dismiss()
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    // Don't hijack an intervening presentation; the
                    // clip is saved and the draft is kept.
                    guard !state.presentLiveReader,
                          state.importCoordinator.activeSheet == nil else {
                        state.importCoordinator.notice = "Saved to Library. Open it there to listen."
                        return
                    }
                    openUnified()
                }
            } else {
                openUnified()
            }
            return
        }
        if let editingID = seed?.editingClipID {
            guard appState.libraryStore.updateText(clipID: editingID, text: trimmedText) else {
                errorMessage = "Couldn't update that Library clip. Your text is still here."
                return
            }
            savedClipID = editingID
        }
        generationTask?.cancel()
        appState.liveStream.stop()
        retryAction = nil
        noticeMessage = nil
        let runID = UUID()
        activeGenerationID = runID
        generationTask = Task {
            await generate(runID: runID)
        }
    }

    private func clearGeneratedResult(stopLiveStream: Bool = true) {
        if stopLiveStream && appState.liveStream.isActive {
            appState.liveStream.stop()
        }
        if appState.player.playingKey == "speak-preview" || (savedClipID != nil && appState.player.playingKey == savedClipID?.uuidString) {
            appState.player.stop()
        }
        if let generatedURL {
            let parent = generatedURL.deletingLastPathComponent()
            if parent.lastPathComponent.hasPrefix("share-") {
                try? FileManager.default.removeItem(at: parent)
            } else {
                try? FileManager.default.removeItem(at: generatedURL)
            }
        }
        generatedURL = nil
        generatedSignature = nil
        appState.activeSpeakURL = nil
        generatedText = ""
        generatedVoiceName = ""
        generatedVoiceID = nil
        generatedVoicePresetID = nil
        generatedVoiceIsCloned = false
        generatedSourceURL = nil
        generatedSourceTitle = nil
        generatedSourceDomain = nil
        generatedParagraphTimings = nil
        savedToLibrary = false
        savedClipID = nil
        resultScrubPosition = nil
        resultScrubActive = false
    }

    private func makeShareableTempURL(title: String?, text: String, voiceName: String) throws -> URL {
        let rawTitle: String
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            rawTitle = title
        } else {
            let words = text.split(whereSeparator: { $0.isWhitespace }).prefix(6).joined(separator: " ")
            rawTitle = words.isEmpty ? "Pocket Reader - \(voiceName)" : "\(words) - \(voiceName)"
        }
        let forbidden = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let cleaned = rawTitle
            .components(separatedBy: forbidden)
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = cleaned.isEmpty ? "Pocket Reader" : String(cleaned.prefix(64))
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("share-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(baseName).wav")
    }

    private var currentDraft: SpeakDraft {
        SpeakDraft(
            text: text,
            urlText: "",
            importedTitle: activeSourceTitle,
            importedSourceURL: activeSourceURLString,
            updatedAt: Date()
        )
    }

    private func restoreDraftIfNeeded() {
        guard !didRestoreDraft else { return }
        didRestoreDraft = true
        guard text.isEmpty, let draft = draftStore.load() else { return }
        text = String(draft.text.prefix(maxComposerCharacters))
        importedTitle = draft.importedTitle
        importedSourceURL = draft.importedSourceURL
        noticeMessage = "Restored your draft."
    }

    private func generate(runID: UUID) async {
        errorMessage = nil
        retryAction = nil
        savedToLibrary = false
        isGenerating = true
        generationProgress = nil
        chunkProgress = nil
        let inputText = trimmedText
        let runSignature = currentGenerationSignature
        activeGenerationText = inputText
        let voice = appState.selectedVoice
        let secondVoice = resolvedDialogueVoice
        let sourceTitle = activeSourceTitle
        let sourceURLString = activeSourceURLString
        let sourceDomain = activeSourceDomain
        BackgroundGeneration.shared.begin(title: sourceTitle ?? "Generated speech")
        defer {
            if activeGenerationID == runID {
                isGenerating = false
                chunkProgress = nil
                generationProgress = nil
                generationTask = nil
                activeGenerationID = nil
            }
        }

        let streamTitle = sourceTitle ?? "Generated speech · \(voice.name)"
        let wantsStream = streamWhileGenerating && !usesVoiceControls
        let initialEstimate = max(1.0, Double(inputText.count) / 14.0)

        var didStartStream = false
        var measuredParagraphTimings: [ParagraphTiming]?
        do {
            let synthesis: (url: URL, fromCache: Bool)
            if usesVoiceControls {
                synthesis = try await appState.engine.synthesizeControlled(
                    text: inputText,
                    voices: [voice, secondVoice],
                    controls: voiceControls,
                    dialogue: dialogueMode,
                    progress: { done, total in
                        guard activeGenerationID == runID else { return }
                        chunkProgress = (done, total)
                    },
                    onDetailedProgress: { progress in
                        guard activeGenerationID == runID else { return }
                        generationProgress = progress
                    }
                )
            } else {
                synthesis = try await appState.engine.synthesizeLong(
                    text: inputText,
                    voice: voice,
                    progress: { done, total in
                        guard activeGenerationID == runID else { return }
                        chunkProgress = (done, total)
                    },
                    onDetailedProgress: { progress in
                        guard activeGenerationID == runID else { return }
                        generationProgress = progress
                        if didStartStream {
                            appState.liveStream.updateEstimatedDuration(progress.estimatedTotalAudioSeconds)
                        }
                    },
                    onStreamStart: wantsStream ? {
                        guard activeGenerationID == runID else { return false }
                        appState.player.stop(supersedingPreview: true)
                        // Exactly one audio owner: a playing or
                        // buffering reader must not keep playing (or
                        // auto-resume) under the live stream. Pause
                        // (not stop) preserves its place/session.
                        if appState.liveReader.isPlaybackRequested
                            || appState.liveReader.isPlaying {
                            appState.liveReader.pause()
                        }
                        didStartStream = appState.liveStream.start(
                            title: streamTitle,
                            subtitle: voice.name,
                            estimatedDuration: initialEstimate
                        )
                        return didStartStream
                    } : nil,
                    onFrame: wantsStream ? { (samples: [Float]) in
                        guard activeGenerationID == runID, didStartStream else { return }
                        appState.liveStream.enqueue(samples: samples)
                    } : nil,
                    onParagraphTimings: { timings in
                        measuredParagraphTimings = timings
                    },
                    checkpointID: GenerationStorage.checkpointIdentity(
                        clipID: nil, chapterIndex: nil, text: inputText
                    ),
                    voiceProvider: { voice }
                )
            }
            var moved = false
            defer {
                if !moved && !synthesis.fromCache {
                    try? FileManager.default.removeItem(at: synthesis.url)
                }
            }
            guard !Task.isCancelled, activeGenerationID == runID else {
                throw CancellationError()
            }
            let url = try makeShareableTempURL(
                title: sourceTitle,
                text: inputText,
                voiceName: voice.name
            )
            do {
                let fromCache = synthesis.fromCache
                let sourceFile = synthesis.url
                let isCloned = voice.isCloned
                let voiceName = voice.name
                try await Task.detached(priority: .userInitiated) {
                    try? FileManager.default.removeItem(at: url)
                    if fromCache {
                        try FileManager.default.copyItem(at: sourceFile, to: url)
                    } else {
                        try FileManager.default.moveItem(at: sourceFile, to: url)
                    }
                    if isCloned {
                        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                        if size <= 25_000_000, let raw = try? Data(contentsOf: url) {
                            let disclosed = CloneSafety.addingDisclosure(to: raw, voiceName: voiceName)
                            if disclosed != raw {
                                try disclosed.write(to: url, options: .atomic)
                            }
                        } else {
                            // Streaming disclosure: cloned WAVs over the
                            // in-memory threshold must not ship undisclosed.
                            CloneSafety.addingDisclosure(toFileAt: url, voiceName: voiceName)
                        }
                    }
                }.value
                if !fromCache {
                    moved = true
                }
            } catch {
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                throw error
            }
            guard !Task.isCancelled, activeGenerationID == runID else {
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                throw CancellationError()
            }
            if didStartStream {
                appState.liveStream.finishScheduling()
            }
            let existingClipID = savedClipID
            clearGeneratedResult(stopLiveStream: !didStartStream)
            generatedURL = url
            generatedSignature = runSignature
            BackgroundGeneration.shared.finish(success: true)
            appState.activeSpeakURL = url
            generatedText = inputText
            generatedVoiceName = voice.name
            generatedVoiceID = voice.isCloned ? voice.id : nil
            generatedVoicePresetID = voice.presetID
            generatedVoiceIsCloned = voice.isCloned
            generatedSourceURL = sourceURLString
            generatedSourceTitle = sourceTitle
            generatedSourceDomain = sourceDomain
            generatedParagraphTimings = measuredParagraphTimings
            savedClipID = existingClipID
            // Automatically save generated audio to Library (upgrading any
            // text-only entry created on import/paste/extract).
            await saveToLibraryAsync(url: url)
        } catch is CancellationError {
            if activeGenerationID == runID {
                appState.liveStream.stop()
                BackgroundGeneration.shared.finish(success: false)
            }
            return
        } catch {
            if activeGenerationID == runID {
                appState.liveStream.stop()
                BackgroundGeneration.shared.finish(success: false)
                let message = TTSEngine.friendlyMessage(for: error)
                errorMessage = message
                retryAction = trimmedText.isEmpty ? nil : { startGeneration() }
                TTSEngine.logError(message)
            }
        }
    }

    private func handleLiveReaderSave(_ fileURL: URL) {
        do {
            let url = try makeShareableTempURL(
                title: activeSourceTitle,
                text: trimmedText,
                voiceName: appState.selectedVoice.name
            )
            // Move the streamed file; never load a long article into RAM.
            do {
                try FileManager.default.moveItem(at: fileURL, to: url)
            } catch {
                try FileManager.default.copyItem(at: fileURL, to: url)
                try? FileManager.default.removeItem(at: fileURL)
            }
            let existingClipID = savedClipID
            let savedSignature = currentGenerationSignature
            clearGeneratedResult()
            generatedURL = url
            generatedSignature = savedSignature
            appState.activeSpeakURL = url
            generatedText = trimmedText
            generatedVoiceName = appState.selectedVoice.name
            generatedVoiceID = appState.selectedVoice.isCloned ? appState.selectedVoice.id : nil
            generatedVoicePresetID = appState.selectedVoice.presetID
            generatedVoiceIsCloned = appState.selectedVoice.isCloned
            generatedSourceURL = activeSourceURLString
            generatedSourceTitle = activeSourceTitle
            generatedSourceDomain = activeSourceDomain
            savedToLibrary = false
            savedClipID = existingClipID
            saveToLibrary(url: url)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func saveToLibrary(url: URL) {
        Task { @MainActor in
            _ = await saveToLibraryAsync(url: url)
        }
    }

    private func saveToLibraryAsync(url: URL) async -> LibraryClip? {
        let textSnapshot = generatedText
        let trimmedSnapshot = textSnapshot.trimmingCharacters(in: .whitespacesAndNewlines)
        let voiceNameSnapshot = generatedVoiceName
        let voiceIDSnapshot = generatedVoiceID
        let voicePresetIDSnapshot = generatedVoicePresetID
        if savedToLibrary,
           let savedClipID,
           let existing = appState.libraryStore.clips.first(where: { $0.id == savedClipID }),
           existing.text.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedSnapshot,
           appState.libraryStore.isClipAudioDownloaded(existing),
           existing.voiceName == voiceNameSnapshot,
           existing.voiceID == voiceIDSnapshot,
           existing.voicePresetID == voicePresetIDSnapshot {
            savedToLibrary = true
            return existing
        }
        guard !isSavingToLibrary else { return nil }
        isSavingToLibrary = true
        defer { isSavingToLibrary = false }
        let sourceURLSnapshot = generatedSourceURL
        let sourceTitleSnapshot = generatedSourceTitle
        let timingsSnapshot = generatedParagraphTimings
        let voiceSnapshot: VoiceProfile
        if let voicePresetIDSnapshot,
           let preset = PresetVoices.all.first(where: { $0.presetID == voicePresetIDSnapshot }) {
            voiceSnapshot = preset
        } else if let voiceIDSnapshot,
                  let cloned = appState.voiceStore.clonedVoices.first(where: { $0.id == voiceIDSnapshot }) {
            voiceSnapshot = cloned
        } else {
            voiceSnapshot = appState.selectedVoice
        }
        do {
            let clip: LibraryClip
            // Match an auto-added text-only entry (by savedClipID when text still matches,
            // or deduplicated text/source) and attach the generated WAV instead of duplicating.
            let targetID: UUID?
            if let savedClipID,
               let existing = appState.libraryStore.clips.first(where: { $0.id == savedClipID }),
               existing.text.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedSnapshot {
                targetID = savedClipID
            } else {
                targetID = appState.libraryStore.addOrFindText(
                    text: textSnapshot,
                    voice: voiceSnapshot,
                    sourceURL: sourceURLSnapshot,
                    sourceTitle: sourceTitleSnapshot
                )?.clip.id
            }
            if let targetID,
               let updated = try await appState.libraryStore.attachAudioAsync(
                to: targetID,
                wavFileURL: url,
                voice: voiceSnapshot,
                paragraphTimings: timingsSnapshot,
                languageRaw: appState.engine.language.rawValue
            ) {
                clip = updated
            } else {
                clip = try await appState.libraryStore.addAsync(
                    wavFileURL: url,
                    text: textSnapshot,
                    voiceName: voiceNameSnapshot,
                    voiceID: voiceIDSnapshot,
                    voicePresetID: voicePresetIDSnapshot,
                    sourceURL: sourceURLSnapshot,
                    sourceTitle: sourceTitleSnapshot,
                    preferredRate: nil,
                    paragraphTimings: timingsSnapshot
                )
            }
            savedToLibrary = true
            savedClipID = clip.id
            if appState.player.playingKey == "speak-preview" && appState.player.currentURL == url {
                let savedURL = appState.libraryStore.url(for: clip)
                appState.player.handoffKey(
                    to: clip.id.uuidString,
                    url: savedURL,
                    paragraphTimings: clip.paragraphTimings
                )
            }
            if appState.player.playingKey != clip.id.uuidString {
                do {
                    try await appState.convertClipToM4A(clip)
                } catch {
                    let message = "Saved as WAV, but M4A conversion failed: \(error.localizedDescription)"
                    retryAction = nil
                    errorMessage = message
                    TTSEngine.logError(message)
                }
            }
            return clip
        } catch {
            retryAction = nil
            errorMessage = "Could not save to library: \(error.localizedDescription)"
            return nil
        }
    }
}

// MARK: - Continue listening cards
// Split out of `SpeakView.continueListeningCard`: standalone subviews with
// explicit inputs, so each card body is type-checked on its own.

private struct ContinueCoverTile: View {
    let title: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .semibold, design: .serif))
                .foregroundStyle(Theme.onCover).lineLimit(5)
            Spacer(minLength: 0)
            Image(systemName: "book.fill").foregroundStyle(Theme.onCover.opacity(0.85))
        }
        .padding(9)
        .frame(width: 84, height: 122, alignment: .topLeading)
        .background(Theme.coverGradient(seed: title),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(Theme.hairline, lineWidth: 0.75))
            .accessibilityHidden(true)
    }
}

private struct ContinuePlayButton: View {
    let accessibilityLabel: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "play.fill")
                .font(.title3.weight(.semibold))
                .foregroundStyle(Theme.backgroundColor)
                .frame(width: 48, height: 48)
                .background(Theme.textPrimary, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel(accessibilityLabel)
    }
}

private struct ResumeDocumentCard: View {
    let title: String
    let sentence: Int
    let voiceName: String
    let onResume: () -> Void

    var body: some View {
        Card(style: .hero, padding: 16) {
            HStack(spacing: 12) {
                ContinueCoverTile(title: title)
                VStack(alignment: .leading, spacing: 3) {
                    Text("CONTINUE READING")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.accentText)
                    Text(title)
                        .font(Theme.headlineFont)
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(2)
                    Text("Sentence \(sentence + 1) · \(voiceName)")
                        .font(.caption).foregroundStyle(Theme.textSecondary)
                }
                Spacer(minLength: 0)
                ContinuePlayButton(
                    accessibilityLabel: "Resume \(title) from sentence \(sentence + 1)",
                    action: onResume
                )
            }
        }
    }
}

private struct ContinueClipCard: View {
    let clip: LibraryClip
    let subtitle: String
    /// `true` opens the full player after starting playback.
    let onPlay: (Bool) -> Void

    private var isResumable: Bool { clip.lastPosition > 5 }

    private var progressFraction: Double? {
        clip.durationSeconds.flatMap { duration in
            duration > 0 ? min(1, max(0, clip.lastPosition / duration)) : nil
        }
    }

    var body: some View {
        Card(style: .hero, padding: 16) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    ContinueCoverTile(title: clip.displayTitle)
                    ContinuePlayButton(
                        accessibilityLabel: isResumable
                            ? "Resume \(clip.displayTitle) at \(PocketFormatters.time(clip.lastPosition))"
                            : "Play \(clip.displayTitle)",
                        action: { onPlay(false) }
                    )
                    clipTextButton
                }
                if let fraction = progressFraction, isResumable {
                    ContinueProgressBar(fraction: fraction)
                }
            }
        }
    }

    private var clipTextButton: some View {
        Button { onPlay(true) } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(isResumable ? "CONTINUE READING" : "LISTEN AGAIN")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.accentText)
                Text(clip.displayTitle)
                    .font(Theme.headlineFont)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(clip.displayTitle), \(subtitle)")
        .accessibilityHint("Opens the full player")
    }
}

private struct ContinueProgressBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.hairline)
                Capsule().fill(Theme.accentColor)
                    .frame(width: max(0, geo.size.width * CGFloat(fraction)))
            }
        }
        .frame(height: 3)
        .accessibilityLabel("Playback progress \(Int((fraction * 100).rounded())) percent")
    }
}
