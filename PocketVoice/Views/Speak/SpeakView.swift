import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct SpeakView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase

    @State private var scrollToEditorRequest = 0
    @State private var text = ""
    @State private var urlText = ""
    @State private var showURLField = false
    @State private var isExtracting = false
    @State private var extractTask: Task<Void, Never>?
    @State private var activeExtractID: UUID?
    @State private var extractedSource: ExtractedArticle?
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
    @State private var isImportingText = false
    @State private var isImportingDocument = false
    @State private var importTask: Task<Void, Never>?
    @State private var activeImportID: UUID?
    @FocusState private var focusedField: SpeakFocusField?
    @AppStorage("streamWhileGenerating") private var streamWhileGenerating = true
    @AppStorage("voiceSpeed") private var voiceSpeed = 1.0
    @AppStorage("voicePitch") private var voicePitch = 0.0
    @AppStorage("dialogueMode") private var dialogueMode = false
    @AppStorage("dialogueVoiceKey") private var dialogueVoiceKey = ""
    @AppStorage("voicePolishPreset") private var voicePolishRaw = VoicePolishPreset.natural.rawValue
    private enum ActiveSheet: Identifiable {
        case controls
        case feedImport(initialURL: String?)
        case documentScan

        var id: String {
            switch self {
            case .controls: return "controls"
            case .feedImport(let url): return "feedImport-\(url ?? "")"
            case .documentScan: return "documentScan"
            }
        }
    }
    private struct GenerationSignature: Equatable {
        let text: String
        let voiceKey: String
        let secondVoiceKey: String
        let speed: Double
        let pitch: Double
        let dialogue: Bool
        let expressiveness: TTSEngine.Expressiveness
    }
    @State private var activeSheet: ActiveSheet?
    @State private var generatedSignature: GenerationSignature?
    @State private var subtitleImportOnly = false
    @State private var showYouTubeHelp = false
    @State private var isScanProcessing = false
    @State private var shareAutoListen = false

    private let maxCharacters = ArticleExtractor.maxCharacters
    private static let maxImportBytes = 2_000_000
    private let previewSpeeds: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0, 3.5, 4.0]
    private let starterPrompts = SpeakStarterPrompt.defaults

    private var activeSourceTitle: String? {
        extractedSource?.title ?? importedTitle
    }

    private var activeSourceURLString: String? {
        extractedSource?.sourceURL.absoluteString ?? importedSourceURL
    }

    private var activeSourceDomain: String? {
        extractedSource?.domain ?? PocketFormatters.cleanDomain(from: importedSourceURL)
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
        GenerationSignature(
            text: trimmedText,
            voiceKey: voiceKey(for: appState.selectedVoice),
            secondVoiceKey: dialogueMode ? voiceKey(for: resolvedDialogueVoice) : "",
            speed: voiceSpeed,
            pitch: voicePitch,
            dialogue: dialogueMode,
            expressiveness: appState.engine.expressiveness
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
        voice.presetID ?? voice.id.uuidString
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
            paperHomeHeader
            ModelStatusView()
            continueListeningCard
            browseChips
            libraryShelf
            topVoiceAndControlsRow
            editorCard.id("editorCard")
            shareAutoListenSection
            urlSection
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
        .animation(.easeInOut(duration: 0.22), value: showURLField)
        .animation(.easeInOut(duration: 0.2), value: undoDraft != nil)
    }


    private var greeting: String {
        let h = Calendar.current.component(.hour, from: Date())
        return h < 12 ? "Good morning," : (h < 18 ? "Good afternoon," : "Good evening,")
    }
    private var paperHomeHeader: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "book.fill").foregroundStyle(Theme.backgroundColor)
                    .frame(width: 38, height: 38).background(Theme.textPrimary, in: Circle())
                Text("PocketVoice").font(.system(size: 24, design: .serif))
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
                AppearanceToggleButton()
                Button { appState.selectedTab = .voices } label: {
                    VoiceAvatar(name: appState.selectedVoice.name, size: 38,
                                isCloned: appState.selectedVoice.isCloned)
                        .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                        .contentShape(Circle())
                }.buttonStyle(.plain).accessibilityLabel("Voices")
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(greeting).font(.system(size: 36, design: .serif)).lineLimit(1).minimumScaleFactor(0.8)
                    .foregroundStyle(Theme.textPrimary)
                Text("What are you reading today?")
                    .font(.system(size: 29, design: .serif)).lineLimit(1).minimumScaleFactor(0.75)
                    .foregroundStyle(Theme.textSecondary)
                Text(Date().formatted(.dateTime.weekday(.wide).month(.wide).day()).uppercased())
                    .font(.caption.weight(.semibold)).tracking(1.4)
                    .foregroundStyle(Theme.accentText).padding(.top, 8)
            }
            Button { appState.selectedTab = .library } label: {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Theme.textSecondary)
                    Text("Search books, articles, topics…")
                        .foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Image(systemName: "slider.horizontal.3").foregroundStyle(Theme.textPrimary)
                }
                .padding(.horizontal, 18).frame(height: 52)
                .background(Theme.surfaceColor, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
            }.buttonStyle(.plain).accessibilityLabel("Search your library")
                .accessibilityHint("Opens Library, where search lives")
        }
    }
    private var browseChips: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack { Text("Browse").font(.system(size: 24, design: .serif))
                .foregroundStyle(Theme.textPrimary); Spacer()
                Button("See all ›") { appState.selectedTab = .library }
                    .font(.subheadline).foregroundStyle(Theme.accentText)
                    .frame(minHeight: Theme.minTouchTarget) }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(["All", "In progress", "Finished", "Favourites"], id: \.self) { name in
                        Button {
                            appState.pendingLibraryFilter = name
                            appState.selectedTab = .library
                        } label: {
                            Text(name).font(.subheadline.weight(name == "All" ? .semibold : .regular))
                                .foregroundStyle(name == "All" ? Theme.backgroundColor : Theme.textPrimary)
                                .padding(.horizontal, 16).frame(minHeight: Theme.minTouchTarget)
                                .background(name == "All" ? Theme.textPrimary : Theme.surfaceColor, in: Capsule())
                                .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
                                .contentShape(Capsule())
                        }.buttonStyle(.plain)
                        .accessibilityLabel("Browse \(name) in Library")
                    }
                }
            }
        }
    }
    @ViewBuilder private var libraryShelf: some View {
        let clips = Array(appState.libraryStore.clips.prefix(8))
        if !clips.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack { Text("Your Library").font(.system(size: 24, design: .serif))
                    .foregroundStyle(Theme.textPrimary); Spacer()
                    Button("See all ›") { appState.selectedTab = .library }
                        .font(.subheadline).foregroundStyle(Theme.accentText)
                        .frame(minHeight: Theme.minTouchTarget) }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(clips) { clip in
                            Button { openShelfClip(clip) } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(clip.displayTitle.uppercased())
                                            .font(.system(size: 11, weight: .semibold, design: .serif))
                                            .foregroundStyle(Theme.onCover).lineLimit(4)
                                        Spacer()
                                        Image(systemName: "book.fill")
                                            .foregroundStyle(Theme.onCover.opacity(0.8))
                                    }.padding(10).frame(width: 104, height: 150, alignment: .topLeading)
                                    .background(Theme.coverGradient(seed: clip.displayTitle),
                                                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    Text(clip.displayTitle).font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Theme.textPrimary).lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                    Text(clip.voiceName).font(.caption)
                                        .foregroundStyle(Theme.textSecondary).lineLimit(1)
                                }.frame(width: 104, alignment: .leading)
                            }.buttonStyle(.plain)
                            .accessibilityLabel("\(clip.displayTitle), \(clip.voiceName)\(clip.isDownloaded ? "" : ", not downloaded")")
                            .accessibilityHint(clip.isDownloaded ? "Opens the full player" : "Opens Library to regenerate this clip")
                        }
                    }
                }
            }
        }
    }

    private func openShelfClip(_ clip: LibraryClip) {
        guard clip.isDownloaded else {
            appState.selectedTab = .library
            return
        }
        if appState.player.playingKey != clip.id.uuidString {
            appState.player.play(
                url: appState.libraryStore.url(for: clip), key: clip.id.uuidString,
                title: clip.displayTitle, subtitle: clip.voiceName,
                startAt: clip.lastPosition, text: clip.text,
                preferredRate: clip.preferredRate, paragraphTimings: clip.paragraphTimings)
        }
        appState.presentPlayer = true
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
            hasExtractedSource: extractedSource != nil,
            isExtracting: isExtracting,
            isImportingDocument: isImportingDocument,
            isResultMatchingText: isResultMatchingCurrentInputs,
            maxCharacters: maxCharacters,
            starterPrompts: starterPrompts,
            onPaste: { pasteFromClipboard() },
            onOpenFileImporter: {
                subtitleImportOnly = false
                isImportingText = true
            },
            onOpenFeedImport: {
                activeSheet = .feedImport(initialURL: nil)
            },
            onOpenSubtitleImporter: {
                subtitleImportOnly = true
                isImportingText = true
            },
            onOpenScanner: { activeSheet = .documentScan },
            onShowURLField: { withAnimation { showURLField = true } },
            onToggleURLField: { withAnimation { showURLField.toggle() } },
            onClear: { clearDraftWithUndo() },
            onApplyStarter: { applyStarterPrompt($0) }
        )
    }

    @ViewBuilder
    private var shareAutoListenSection: some View {
        if shareAutoListen {
            shareAutoListenBar
                .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }

    @ViewBuilder
    private var undoSection: some View {
        if undoDraft != nil && !shareAutoListen {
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
    private var urlSection: some View {
        if showURLField {
            SpeakURLCard(
                urlText: $urlText,
                focusedField: $focusedField,
                isExtracting: isExtracting,
                onClose: { withAnimation { showURLField = false } },
                onExtract: { startExtraction(from: urlText) }
            )
            .transition(.opacity.combined(with: .move(edge: .top)))
        } else if ArticleExtractor.looksLikeSingleURL(text) && extractedSource == nil {
            SpeakExtractSuggestion(isExtracting: isExtracting) {
                urlText = trimmedText
                showURLField = true
                startExtraction(from: trimmedText)
            }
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
                    appState.presentPlayer = true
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
            .navigationTitle("Home")
            .navigationBarTitleDisplayMode(.large)
            .toolbar(.hidden, for: .navigationBar)
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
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
            canGenerate: !trimmedText.isEmpty && text.count <= maxCharacters,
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
            // One fileImporter, two modes: a second fileImporter
            // modifier on the same view can shadow the first.
            .fileImporter(
                isPresented: $isImportingText,
                allowedContentTypes: importContentTypes,
                allowsMultipleSelection: false
            ) { result in
                handleTextImport(result)
            }
            .alert("YouTube link", isPresented: $showYouTubeHelp) {
                Button("Paste transcript") { pasteFromClipboard() }
                Button("Import .srt / .vtt file") {
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 150_000_000)
                        subtitleImportOnly = true
                        isImportingText = true
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("YouTube doesn't offer video transcripts to other apps, so PocketVoice "
                    + "can't fetch this one directly. Copy the transcript text (on YouTube: "
                    + "… → Open transcript) and paste it here, or import a subtitle "
                    + "(.srt/.vtt) file you already have.")
            }
    }

    @ViewBuilder
    private func sheetContent(for sheet: ActiveSheet) -> some View {
        switch sheet {
        case .controls:
            controlsSheet
        case .feedImport(let initialURL):
            feedImportSheet(initialURL: initialURL)
        case .documentScan:
            documentScanSheet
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

    private var importContentTypes: [UTType] {
        subtitleImportOnly
            ? [
                UTType(filenameExtension: "srt") ?? .plainText,
                UTType(filenameExtension: "vtt") ?? .plainText,
                .plainText,
            ]
            : [
                .plainText, .text, .pdf, .image,
                UTType(filenameExtension: "docx") ?? .data,
                UTType(filenameExtension: "srt") ?? .plainText,
                UTType(filenameExtension: "vtt") ?? .plainText,
            ] + DocumentImporter.epubContentTypes
    }

    private func feedImportSheet(initialURL: String?) -> some View {
        FeedImportSheet(initialURL: initialURL) { imported in
            applyImportedText(imported)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var documentScanSheet: some View {
        // The sheet stays open while OCR runs so
        // DocumentScanView can show page progress and a
        // cancel button; it is dismissed when OCR finishes.
        DocumentScanView(
            onScanStart: {
                isScanProcessing = true
                isImportingDocument = true
            },
            onImported: { imported in
                activeSheet = nil
                isScanProcessing = false
                isImportingDocument = false
                applyImportedText(imported)
            },
            onCancel: {
                activeSheet = nil
                isScanProcessing = false
                isImportingDocument = false
            },
            onError: { message in
                activeSheet = nil
                isScanProcessing = false
                isImportingDocument = false
                retryAction = nil
                errorMessage = message
            }
        )
        .interactiveDismissDisabled(isScanProcessing)
    }

    private func lifecycleModifiers<Content: View>(
        _ content: Content
    ) -> some View {
        content
            .onAppear { handleAppear() }
            .onDisappear { handleDisappear() }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active {
                    draftStore.flush(currentDraft)
                }
            }
            .onChange(of: appState.pendingExtractURL) { _, _ in
                consumePendingDeepLink()
            }
            .onChange(of: appState.pendingSpeakText) { _, _ in
                consumePendingDeepLink()
            }
            .onChange(of: appState.pendingAddAction) { _, _ in
                consumePendingAddAction()
            }
            .onChange(of: text) { _, newValue in
                handleTextChange(newValue)
            }
            .onChange(of: urlText) { _, _ in draftStore.scheduleSave(currentDraft) }
            .onChange(of: importedTitle) { _, _ in draftStore.scheduleSave(currentDraft) }
            .onChange(of: importedSourceURL) { _, _ in draftStore.scheduleSave(currentDraft) }
            .sensoryFeedback(.success, trigger: savedToLibrary) { _, newValue in newValue }
    }

    private func handleAppear() {
        // A share/deep-link payload wins over the saved draft.
        if !consumePendingDeepLink() {
            restoreDraftIfNeeded()
        }
        appState.onSaveActiveSpeak = {
            guard let url = generatedURL else { return nil }
            return await saveToLibraryAsync(url: url)
        }
        if UserDefaults.standard.bool(forKey: "hasSeenOnboarding"),
           appState.engine.modelState == .notPrepared {
            Task { await appState.engine.prepare() }
        }
        consumePendingAddAction()
    }

    private func handleDisappear() {
        undoClearTask?.cancel()
        draftStore.flush(currentDraft)
    }

    private func handleTextChange(_ newValue: String) {
        if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            extractedSource = nil
            importedTitle = nil
            importedSourceURL = nil
            shareAutoListen = false
        } else if let source = extractedSource, newValue != source.text {
            // Keep article metadata with the edited draft.
            importedTitle = source.title
            importedSourceURL = source.sourceURL.absoluteString
            extractedSource = nil
        }
        draftStore.scheduleSave(currentDraft)
    }


    // MARK: - Continue listening

    private var continueClip: LibraryClip? {
        let downloaded = appState.libraryStore.clips
            .filter(\.isDownloaded)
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
            // Smart resume: pick the book up exactly where it stopped.
            ResumeDocumentCard(
                title: last.title,
                sentence: last.sentence,
                voiceName: appState.selectedVoice.name,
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
        appState.player.play(
            url: appState.libraryStore.url(for: clip),
            key: clip.id.uuidString,
            title: clip.displayTitle,
            subtitle: clip.voiceName,
            startAt: clip.lastPosition,
            text: clip.text,
            preferredRate: clip.preferredRate,
            paragraphTimings: clip.paragraphTimings
        )
        if openPlayer { appState.presentPlayer = true }
    }

    // MARK: - Share import auto-listen

    private var shareAutoListenBar: some View {
        Card(style: .hero, padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "square.and.arrow.down")
                        .font(.title3)
                        .foregroundStyle(Theme.textSecondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(isExtracting ? "Extracting shared link…" : "Shared article ready")
                            .font(.headline).foregroundStyle(Theme.textPrimary)
                        Text(activeSourceTitle ?? "Listen now, or keep editing below.")
                            .font(.caption).foregroundStyle(Theme.textSecondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 0)
                    Button {
                        shareAutoListen = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.textSecondary)
                            .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss shared article bar")
                }
                HStack(spacing: 10) {
                    if undoDraft != nil {
                        Button("Undo") { restoreUndoDraft() }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .frame(minWidth: 44, minHeight: Theme.minTouchTarget)
                            .accessibilityLabel("Undo share import and restore previous draft")
                    }
                    Spacer(minLength: 0)
                    Button {
                        shareAutoListen = false
                        focusedField = nil
                        startGeneration()
                    } label: {
                        Label("Listen", systemImage: "play.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.onAccent)
                            .padding(.horizontal, 16)
                            .frame(minHeight: Theme.minTouchTarget)
                            .background(Theme.accentColor, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(PressableButtonStyle())
                    .disabled(isExtracting || trimmedText.isEmpty)
                    .opacity(isExtracting || trimmedText.isEmpty ? 0.5 : 1)
                    .accessibilityLabel("Listen to shared article now")
                }
            }
        }
    }

    private func restoreUndoDraft() {
        guard let undoDraft else { return }
        undoClearTask?.cancel()
        shareAutoListen = false
        withAnimation {
            text = undoDraft.text
            urlText = undoDraft.urlText
            extractedSource = undoDraft.extractedSource
            importedTitle = undoDraft.importedTitle
            importedSourceURL = undoDraft.importedSourceURL
            self.undoDraft = nil
        }
    }

    /// Snapshot the current draft before a share import replaces it, so
    /// the auto-listen bar can offer a one-tap Undo.
    private func snapshotDraftForShareUndo() -> SpeakDraftSnapshot? {
        guard !trimmedText.isEmpty else { return nil }
        return SpeakDraftSnapshot(
            text: text, urlText: urlText, extractedSource: extractedSource,
            importedTitle: importedTitle, importedSourceURL: importedSourceURL)
    }

    // MARK: - Add tab direct actions

    private func consumePendingAddAction() {
        guard let action = appState.pendingAddAction else { return }
        appState.pendingAddAction = nil
        switch action {
        case .paste:
            pasteFromClipboard()
            scrollToEditorRequest += 1
        case .url:
            withAnimation { showURLField = true }
            scrollToEditorRequest += 1
        case .link(let link):
            urlText = link
            withAnimation { showURLField = true }
            scrollToEditorRequest += 1
            startExtraction(from: link)
        case .file:
            subtitleImportOnly = false
            isImportingText = true
        case .scan: activeSheet = .documentScan
        case .feed:
            activeSheet = .feedImport(initialURL: nil)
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
            } label: {
                HStack(spacing: 8) {
                    VoiceAvatar(
                        name: appState.selectedVoice.name,
                        size: 30,
                        isCloned: appState.selectedVoice.isCloned
                    )
                    VStack(alignment: .leading, spacing: 0) {
                        Text(appState.selectedVoice.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.primary)
                            .lineLimit(1)
                        Text(appState.selectedVoice.isCloned ? "Cloned" : "Preset")
                            .font(.caption2)
                            .foregroundStyle(Theme.secondaryText(for: colorScheme))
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
        cancelExtraction()
        clearGeneratedResult()
        undoDraft = nil
        undoClearTask?.cancel()
        shareAutoListen = false
        withAnimation {
            text = prompt.text
            extractedSource = nil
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
            urlText: urlText,
            extractedSource: extractedSource,
            importedTitle: importedTitle,
            importedSourceURL: importedSourceURL
        )
        generationTask?.cancel()
        cancelExtraction()
        importTask?.cancel()
        importTask = nil
        activeImportID = nil
        isImportingDocument = false
        clearGeneratedResult()
        undoClearTask?.cancel()
        draftStore.clear()
        shareAutoListen = false
        withAnimation {
            text = ""
            urlText = ""
            extractedSource = nil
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

    private func pasteFromClipboard() {
        guard !isExtracting else { return }
        // Explicit user tap, so reading is expected; still avoid the
        // paste prompt entirely when there is no text to paste.
        guard UIPasteboard.general.hasStrings,
              let rawPasted = UIPasteboard.general.string else {
            retryAction = nil
            errorMessage = "Clipboard is empty — copy some text or a link first."
            return
        }
        // A manually pasted PocketVoice share payload imports as a
        // share (title/source kept, expiry enforced), not as raw text.
        switch ClipboardSharePayload.parse(rawPasted) {
        case .valid(let payload):
            shareAutoListen = false
            if payload.isURLBody {
                let url = payload.body.trimmingCharacters(in: .whitespacesAndNewlines)
                urlText = url
                showURLField = true
                startExtraction(from: url)
            } else {
                applyImportedText(ImportedText(
                    title: payload.title,
                    text: payload.body,
                    sourceURL: payload.sourceURL.flatMap { URL(string: $0) }
                ))
            }
            return
        case .expired:
            retryAction = nil
            errorMessage = "That shared text has expired — share it again from Safari, or paste the text directly."
            return
        case .empty, .notSharePayload:
            break
        }
        let pasted = rawPasted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pasted.isEmpty else {
            retryAction = nil
            errorMessage = "Clipboard is empty — copy some text or a link first."
            return
        }
        shareAutoListen = false
        errorMessage = nil
        retryAction = nil
        noticeMessage = nil
        undoDraft = nil
        undoClearTask?.cancel()
        if SubtitleParser.looksLikeSubtitles(pasted) {
            // Pasted SRT/VTT/timestamped transcript: strip cues,
            // timestamps and rolling duplicates instead of reading them.
            let parsed = SubtitleParser.parse(pasted)
            if parsed.text.isEmpty {
                retryAction = nil
                errorMessage = "No readable text was found in those subtitles."
            } else {
                applyImportedText(ImportedText(text: parsed.text, warnings: parsed.warnings))
            }
        } else if ArticleExtractor.looksLikeSingleURL(pasted) {
            urlText = pasted
            showURLField = true
            startExtraction(from: pasted)
        } else {
            cancelExtraction()
            clearGeneratedResult()
            let wasTruncated = pasted.count > maxCharacters
            let finalText = String(pasted.prefix(maxCharacters))
            let added = autoAddToLibrary(text: finalText, title: nil, sourceURL: nil)
            var notices: [String] = []
            if wasTruncated {
                notices.append("Pasted text was shortened to \(maxCharacters.formatted()) characters.")
            }
            if added?.isNew == true {
                notices.append("Added to Library.")
            }
            withAnimation {
                text = finalText
                extractedSource = nil
                importedTitle = nil
                importedSourceURL = nil
                noticeMessage = notices.isEmpty ? nil : notices.joined(separator: " ")
            }
        }
    }

    private func handleTextImport(_ result: Result<[URL], Error>) {
        errorMessage = nil
        retryAction = nil
        noticeMessage = nil
        switch result {
        case .success(let urls):
            guard let picked = urls.first else { return }
            cancelExtraction()
            let accessed = picked.startAccessingSecurityScopedResource()
            let ext = picked.pathExtension.lowercased()
            if ext == "docx" || ext == "pdf" || ext == "zip" || DocumentImporter.isDocument(picked) {
                importDocument(picked, accessed: accessed)
                return
            }
            defer { if accessed { picked.stopAccessingSecurityScopedResource() } }
            if let fileType = UTType(filenameExtension: ext),
               fileType.conforms(to: .image) || fileType.conforms(to: .audiovisualContent) || fileType.conforms(to: .archive) {
                errorMessage = "That file type isn't supported for text import."
                return
            }
            do {
                let maybeEPUBData: Result<String?, Error> = try DocumentImporter.withCoordinatedAccess(to: picked) { coordinatedURL in
                    if ext.isEmpty && DocumentImporter.looksLikeEPUBContainer(at: coordinatedURL) {
                        return .success(nil)
                    }
                    if let size = (try? coordinatedURL.resourceValues(forKeys: [.fileSizeKey]).fileSize),
                       size > Self.maxImportBytes {
                        throw NSError(domain: "PocketVoice", code: 10,
                                      userInfo: [NSLocalizedDescriptionKey: "That file is too large to import (maximum 2 MB)."])
                    }
                    let handle = try FileHandle(forReadingFrom: coordinatedURL)
                    defer { try? handle.close() }
                    let data = try handle.read(upToCount: Self.maxImportBytes + 1) ?? Data()
                    guard data.count <= Self.maxImportBytes else {
                        throw NSError(domain: "PocketVoice", code: 10,
                                      userInfo: [NSLocalizedDescriptionKey: "That file is too large to import (maximum 2 MB)."])
                    }
                    let decoded: String?
                    if data.count >= 2 && ((data[0] == 0xFF && data[1] == 0xFE) || (data[0] == 0xFE && data[1] == 0xFF)) {
                        decoded = String(data: data, encoding: .utf16)
                    } else if let utf8 = String(data: data, encoding: .utf8) {
                        decoded = utf8
                    } else if data.contains(0) {
                        decoded = nil
                    } else {
                        decoded = String(data: data, encoding: .isoLatin1)
                    }
                    guard let content = decoded else {
                        throw NSError(domain: "PocketVoice", code: 11,
                                      userInfo: [NSLocalizedDescriptionKey: "Couldn't decode that file as text."])
                    }
                    return .success(content)
                }
                if case .success(let maybeContent) = maybeEPUBData, maybeContent == nil {
                    let reAccessed = picked.startAccessingSecurityScopedResource()
                    importDocument(picked, accessed: reAccessed)
                    return
                }
                guard case .success(let content?) = maybeEPUBData else { return }
                let subtitleFormat: SubtitleFormat? = ext == "srt" ? .srt
                    : ext == "vtt" ? .vtt
                    : SubtitleParser.detectFormat(in: content)
                if let subtitleFormat {
                    let parsed = SubtitleParser.parse(content, format: subtitleFormat)
                    guard !parsed.text.isEmpty else {
                        errorMessage = "No readable text was found in that subtitle file."
                        return
                    }
                    applyImportedText(ImportedText(
                        title: ImportedText.title(fromFileURL: picked),
                        text: parsed.text,
                        warnings: parsed.warnings
                    ))
                    return
                }
                applyImportedText(ImportedText(
                    title: ImportedText.title(fromFileURL: picked),
                    text: content
                ))
            } catch {
                errorMessage = "Couldn't read that file as text: \(error.localizedDescription)"
            }
        case .failure(let error):
            if !(error is CancellationError) {
                errorMessage = "Import failed: \(error.localizedDescription)"
            }
        }
    }

    @discardableResult
    private func autoAddToLibrary(
        text: String,
        title: String?,
        sourceURL: String?
    ) -> (clip: LibraryClip, isNew: Bool)? {
        guard let result = appState.libraryStore.addOrFindText(
            text: text,
            voice: appState.selectedVoice,
            sourceURL: sourceURL,
            sourceTitle: title
        ) else {
            return nil
        }
        savedClipID = result.clip.id
        savedToLibrary = result.clip.isDownloaded
        return result
    }

    private func applyImportedText(_ imported: String) {
        applyImportedText(ImportedText(text: imported))
    }

    private func applyImportedText(_ imported: ImportedText) {
        cancelExtraction()
        clearGeneratedResult()
        undoDraft = nil
        undoClearTask?.cancel()
        shareAutoListen = false
        let capped = imported.capped(at: maxCharacters)
        let added = autoAddToLibrary(
            text: capped.text,
            title: capped.title,
            sourceURL: capped.sourceURL?.absoluteString
        )
        var notices = capped.warnings
        if added?.isNew == true {
            notices.append("Added to Library.")
        }
        withAnimation {
            text = capped.text
            extractedSource = nil
            importedTitle = capped.title
            importedSourceURL = capped.sourceURL?.absoluteString
            errorMessage = nil
            retryAction = nil
            noticeMessage = notices.isEmpty ? nil : notices.joined(separator: " ")
        }
    }

    private func importDocument(_ picked: URL, accessed: Bool) {
        importTask?.cancel()
        let importID = UUID()
        activeImportID = importID
        isImportingDocument = true
        importTask = Task { @MainActor in
            defer {
                if accessed { picked.stopAccessingSecurityScopedResource() }
                if activeImportID == importID {
                    isImportingDocument = false
                    importTask = nil
                    activeImportID = nil
                }
            }
            do {
                let ext = picked.pathExtension.lowercased()
                let imported: ImportedText
                if ext == "docx" || ext == "pdf" {
                    imported = try await AdvancedImporter.extractImportedText(from: picked)
                } else {
                    imported = try await DocumentImporter.extractImportedText(from: picked)
                }
                try Task.checkCancellation()
                guard activeImportID == importID else { return }
                applyImportedText(imported)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, activeImportID == importID else { return }
                retryAction = nil
                errorMessage = error.localizedDescription
            }
        }
    }

    private func cancelExtraction() {
        extractTask?.cancel()
        extractTask = nil
        activeExtractID = nil
        isExtracting = false
    }

    private func startExtraction(from raw: String) {
        // Route by link type first: feeds and Apple Podcasts go to the
        // episode picker; YouTube/Spotify get honest explanations
        // instead of a doomed article extraction.
        switch FeedImporter.classify(raw) {
        case .youtube:
            cancelExtraction()
            shareAutoListen = false
            errorMessage = nil
            retryAction = nil
            showYouTubeHelp = true
            return
        case .spotify:
            cancelExtraction()
            shareAutoListen = false
            retryAction = nil
            errorMessage = "Spotify doesn't publish podcast RSS feeds or transcripts for other apps, "
                + "so PocketVoice can't read that link. Paste the podcast's RSS feed URL or its "
                + "Apple Podcasts link (Import → Feed / Podcast), or paste the episode text."
            return
        case .feed, .applePodcasts:
            cancelExtraction()
            shareAutoListen = false
            errorMessage = nil
            retryAction = nil
            showURLField = false
            activeSheet = .feedImport(initialURL: raw.trimmingCharacters(in: .whitespacesAndNewlines))
            return
        case .article, .invalid:
            break
        }
        cancelExtraction()
        appState.liveStream.stop()
        errorMessage = nil
        retryAction = nil
        noticeMessage = nil
        let extractID = UUID()
        activeExtractID = extractID
        isExtracting = true
        extractTask = Task {
            defer {
                if activeExtractID == extractID {
                    isExtracting = false
                    extractTask = nil
                    activeExtractID = nil
                }
            }
            do {
                let article = try await ArticleExtractor.extract(from: raw)
                try Task.checkCancellation()
                guard activeExtractID == extractID else { return }
                clearGeneratedResult()
                let imported = article.importedText
                let added = autoAddToLibrary(
                    text: imported.text,
                    title: article.title,
                    sourceURL: article.sourceURL.absoluteString
                )
                var notices = imported.warnings
                if added?.isNew == true {
                    notices.append("Added to Library.")
                }
                withAnimation {
                    text = imported.text
                    extractedSource = article
                    importedTitle = nil
                    importedSourceURL = nil
                    showURLField = false
                    // Truncation / partial-paywall / low-content
                    // warnings surface in the notice banner, like
                    // document imports.
                    noticeMessage = notices.isEmpty ? nil : notices.joined(separator: " ")
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, activeExtractID == extractID else { return }
                shareAutoListen = false
                // Not HTML often means the link is really a feed whose
                // URL gave no hint (opaque podcast-host URLs). Try it as
                // a feed before reporting the extraction failure.
                if let extractionError = error as? ArticleExtractionError,
                   case .notHTML = extractionError,
                   let url = ArticleExtractor.validatedURL(from: raw),
                   let feed = try? await FeedImporter().loadFeed(from: url) {
                    guard !Task.isCancelled, activeExtractID == extractID else { return }
                    noticeMessage = "\(feed.title) is a podcast/RSS feed — pick an episode to import."
                    showURLField = false
                    activeSheet = .feedImport(initialURL: url.absoluteString)
                    return
                }
                if let extractionError = error as? ArticleExtractionError {
                    // Paywall/access errors already carry the Safari
                    // Share / paste remedy; retrying the same fetch
                    // would just hit the same wall, so offer no retry.
                    errorMessage = extractionError.errorDescription
                    retryAction = extractionError.isPaywallRelated
                        ? nil
                        : { startExtraction(from: raw) }
                    TTSEngine.logError(extractionError.errorDescription ?? "Extraction failed")
                } else {
                    let message = TTSEngine.friendlyMessage(for: error)
                    errorMessage = message
                    retryAction = { startExtraction(from: raw) }
                    TTSEngine.logError(message)
                }
            }
        }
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
        shareAutoListen = false
        // Live mode is the sentence-level reader player: tap-to-seek,
        // highlighting from played position, settings apply to unplayed
        // sentences. Non-live generation keeps the batch path (Save/Share).
        // Voice controls / dialogue / markup also take the batch path:
        // the reader strips emphasis markers and relocates inline
        // pauses, so it cannot honour them (matches generate()'s
        // wantsStream and the "Generate" button label).
        if streamWhileGenerating && !usesVoiceControls {
            focusedField = nil
            generationTask?.cancel()
            appState.liveStream.stop()
            errorMessage = nil
            retryAction = nil
            autoAddToLibrary(
                text: trimmedText,
                title: activeSourceTitle,
                sourceURL: activeSourceURLString
            )
            appState.openLiveReader(
                text: trimmedText,
                title: activeSourceTitle ?? "Generated speech",
                settings: LiveReaderSettings(
                    voice: appState.selectedVoice,
                    secondVoice: resolvedDialogueVoice,
                    controls: voiceControls,
                    expressiveness: appState.engine.expressiveness,
                    dialogue: dialogueMode
                ),
                onSave: { fileURL in handleLiveReaderSave(fileURL) }
            )
            return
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
            rawTitle = words.isEmpty ? "PocketVoice - \(voiceName)" : "\(words) - \(voiceName)"
        }
        let forbidden = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let cleaned = rawTitle
            .components(separatedBy: forbidden)
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = cleaned.isEmpty ? "PocketVoice" : String(cleaned.prefix(64))
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("share-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(baseName).wav")
    }

    private var currentDraft: SpeakDraft {
        SpeakDraft(
            text: text,
            urlText: urlText,
            importedTitle: activeSourceTitle,
            importedSourceURL: activeSourceURLString,
            updatedAt: Date()
        )
    }

    private func restoreDraftIfNeeded() {
        guard !didRestoreDraft else { return }
        didRestoreDraft = true
        guard text.isEmpty, let draft = draftStore.load() else { return }
        text = String(draft.text.prefix(maxCharacters))
        urlText = draft.urlText
        importedTitle = draft.importedTitle
        importedSourceURL = draft.importedSourceURL
        noticeMessage = "Restored your draft."
    }

    /// Returns true when a share/deep-link payload was consumed, in which
    /// case it wins over any saved draft.
    @discardableResult
    private func consumePendingDeepLink() -> Bool {
        if let pendingURL = appState.pendingExtractURL {
            let previousDraft = snapshotDraftForShareUndo()
            appState.pendingExtractURL = nil
            appState.pendingSpeakTitle = nil
            appState.pendingSpeakSourceURL = nil
            importedTitle = nil
            importedSourceURL = nil
            generationTask?.cancel()
            appState.liveStream.stop()
            urlText = pendingURL
            showURLField = true
            undoDraft = previousDraft
            shareAutoListen = true
            startExtraction(from: pendingURL)
            return true
        }
        if let pendingText = appState.pendingSpeakText {
            let previousDraft = snapshotDraftForShareUndo()
            let pendingTitle = appState.pendingSpeakTitle
            let pendingSourceURL = appState.pendingSpeakSourceURL
            appState.pendingSpeakText = nil
            appState.pendingSpeakTitle = nil
            appState.pendingSpeakSourceURL = nil
            generationTask?.cancel()
            cancelExtraction()
            importTask?.cancel()
            importTask = nil
            activeImportID = nil
            isImportingDocument = false
            errorMessage = nil
            retryAction = nil
            undoClearTask?.cancel()
            clearGeneratedResult()
            let wasTruncated = pendingText.count > maxCharacters
            let capped = wasTruncated
                ? String(pendingText.prefix(maxCharacters))
                : pendingText
            let added = autoAddToLibrary(
                text: capped,
                title: pendingTitle,
                sourceURL: pendingSourceURL
            )
            var notices: [String] = []
            if wasTruncated {
                notices.append("Shared text was shortened to \(maxCharacters.formatted()) characters.")
            }
            if added?.isNew == true {
                notices.append("Added to Library.")
            }
            withAnimation {
                text = capped
                extractedSource = nil
                importedTitle = pendingTitle
                importedSourceURL = pendingSourceURL
                noticeMessage = notices.isEmpty ? nil : notices.joined(separator: " ")
            }
            undoDraft = previousDraft
            shareAutoListen = true
            return true
        }
        return false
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
                        appState.player.stop()
                        didStartStream = appState.liveStream.start(
                            title: streamTitle,
                            subtitle: voice.name,
                            estimatedDuration: initialEstimate
                        )
                        return didStartStream
                    } : nil,
                    onFrame: wantsStream ? { samples in
                        guard activeGenerationID == runID, didStartStream else { return }
                        appState.liveStream.enqueue(samples: samples)
                    } : nil,
                    onParagraphTimings: { timings in
                        measuredParagraphTimings = timings
                    }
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
                    if isCloned,
                       let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize),
                       size <= 25_000_000,
                       let raw = try? Data(contentsOf: url) {
                        let disclosed = CloneSafety.addingDisclosure(to: raw, voiceName: voiceName)
                        if disclosed != raw {
                            try disclosed.write(to: url, options: .atomic)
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
           existing.isDownloaded,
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
                paragraphTimings: timingsSnapshot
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
            if LibraryAudioFormat.preferred == .m4a && appState.player.playingKey != clip.id.uuidString {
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
