import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct SpeakView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme

    private struct DraftSnapshot {
        var text: String
        var urlText: String
        var extractedSource: ExtractedArticle?
        var importedTitle: String?
        var importedSourceURL: String?
    }

    private struct StarterPrompt: Identifiable {
        let id: String
        let label: String
        let icon: String
        let text: String
        var enableDialogue: Bool = false
    }

    private let starterPrompts: [StarterPrompt] = [
        StarterPrompt(
            id: "briefing",
            label: "Morning briefing",
            icon: "sun.horizon.fill",
            text: "Good morning! Here is your quick focus note for today. Start with the single task that matters most, silence distractions for forty-five minutes, and take a real break before lunch."
        ),
        StarterPrompt(
            id: "story",
            label: "Expressive story",
            icon: "sparkles",
            text: "The harbor was quiet before sunrise, save for the soft creak of wooden masts and the distant hum of a ferry returning home. [pause 0.8s] Then, all at once, the first warm band of light spilled across the water."
        ),
        StarterPrompt(
            id: "dialogue",
            label: "Two-voice dialogue",
            icon: "person.2.wave.2.fill",
            text: "A: Did you hear that the whole voice runs completely offline on the phone?\nB: Yeah! No cloud, no waiting on a server, and you can even follow every sentence live.",
            enableDialogue: true
        ),
    ]

    @State private var text = ""
    @State private var urlText = ""
    @State private var showURLField = false
    @State private var showControlsSheet = false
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
    @State private var undoDraft: DraftSnapshot?
    @State private var undoClearTask: Task<Void, Never>?
    @State private var isImportingText = false
    @State private var isImportingDocument = false
    @State private var importTask: Task<Void, Never>?
    @State private var activeImportID: UUID?
    @FocusState private var isKeyboardFocused: Bool
    @AppStorage("streamWhileGenerating") private var streamWhileGenerating = true
    @AppStorage("voiceSpeed") private var voiceSpeed = 1.0
    @AppStorage("voicePitch") private var voicePitch = 0.0
    @AppStorage("dialogueMode") private var dialogueMode = false
    @AppStorage("dialogueVoiceKey") private var dialogueVoiceKey = ""
    @AppStorage("voicePolishPreset") private var voicePolishRaw = VoicePolishPreset.natural.rawValue
    @State private var isScanningDocument = false

    private let maxCharacters = ArticleExtractor.maxCharacters
    private static let maxImportBytes = 2_000_000
    private let previewSpeeds: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0, 3.5, 4.0]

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

    private var shouldShowStickyGenerateBar: Bool {
        if isGenerating { return true }
        guard !trimmedText.isEmpty else { return false }
        // Step out of the way when the generated clip matches the editor so NowPlayingBar doesn't stack.
        if generatedURL != nil && trimmedText == generatedText {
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

    var body: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            ModelStatusView()
                            topVoiceAndControlsRow
                            editorCard
                            controlsChipStrip

                            if showURLField {
                                urlCard
                                    .transition(.opacity.combined(with: .move(edge: .top)))
                            } else if ArticleExtractor.looksLikeSingleURL(text) && extractedSource == nil {
                                extractSuggestion
                            }

                            if let undoDraft {
                                undoClearBanner(undoDraft)
                                    .transition(.opacity.combined(with: .move(edge: .top)))
                            }

                            if isGenerating || appState.liveStream.isActive {
                                generationStatusCard
                                    .transition(.opacity)
                            }

                            if let generatedURL {
                                resultCard(url: generatedURL)
                                    .id("generatedResult")
                                    .transition(.move(edge: .bottom).combined(with: .opacity))
                            }

                            if let noticeMessage {
                                noticeBanner(noticeMessage, accent: accent)
                            }

                            if let errorMessage {
                                ErrorBanner(
                                    message: errorMessage,
                                    actionTitle: retryAction == nil ? nil : "Try again",
                                    action: retryAction
                                )
                            }
                        }
                        .padding(.horizontal, 18)
                        .padding(.top, 8)
                        .padding(.bottom, (appState.player.playingKey != nil || appState.liveStream.isActive) ? 88 : 28)
                        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: generatedURL)
                        .animation(.easeInOut(duration: 0.22), value: isGenerating)
                        .animation(.easeInOut(duration: 0.22), value: showURLField)
                        .animation(.easeInOut(duration: 0.2), value: undoDraft != nil)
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
            .safeAreaInset(edge: .bottom) { stickyGenerateBar }
            .navigationTitle("Speak")
            .navigationBarTitleDisplayMode(.large)
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { isKeyboardFocused = false }
                }
            }
            .sheet(isPresented: $showControlsSheet) {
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
                    onInsertMarkup: { snippet in
                        appendSnippet(snippet)
                    }
                )
                .environment(appState)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
            .fileImporter(
                isPresented: $isImportingText,
                allowedContentTypes: [.plainText, .text, .pdf, .image, DocumentImporter.epubType, UTType(filenameExtension: "docx") ?? .data],
                allowsMultipleSelection: false
            ) { result in
                handleTextImport(result)
            }
            .sheet(isPresented: $isScanningDocument) {
                DocumentScanView(
                    onScanStart: {
                        isScanningDocument = false
                        isImportingDocument = true
                    },
                    onText: { scanned in
                        isScanningDocument = false
                        isImportingDocument = false
                        applyImportedText(scanned)
                    },
                    onCancel: {
                        isScanningDocument = false
                        isImportingDocument = false
                    },
                    onError: { message in
                        isScanningDocument = false
                        isImportingDocument = false
                        retryAction = nil
                        errorMessage = message
                    }
                )
                .ignoresSafeArea()
            }
            .onAppear {
                consumePendingDeepLink()
                appState.onSaveActiveSpeak = {
                    guard let url = generatedURL else { return nil }
                    return await saveToLibraryAsync(url: url)
                }
                if appState.engine.modelState == .notPrepared {
                    Task { await appState.engine.prepare() }
                }
            }
            .onDisappear {
                undoClearTask?.cancel()
            }
            .onChange(of: appState.pendingExtractURL) { _, _ in
                consumePendingDeepLink()
            }
            .onChange(of: appState.pendingSpeakText) { _, _ in
                consumePendingDeepLink()
            }
            .onChange(of: text) { _, newValue in
                if let source = extractedSource, newValue != source.text {
                    extractedSource = nil
                }
            }
            .sensoryFeedback(.success, trigger: savedToLibrary) { _, newValue in newValue }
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
                            .foregroundStyle(Color.secondary)
                    }
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.secondary)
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
                showControlsSheet = true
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

    // MARK: - Hero Editor

    private var editorCard: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        return Card(style: .hero, padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 4) {
                    Text(wordCountSummary)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Menu {
                        Button {
                            pasteFromClipboard()
                        } label: {
                            Label("Paste from clipboard", systemImage: "doc.on.clipboard")
                        }
                        .disabled(isExtracting)
                        Button {
                            isImportingText = true
                        } label: {
                            Label("File (.txt, .md, .pdf, .docx, .epub, image)", systemImage: "doc.badge.plus")
                        }
                        if DocumentScanView.isAvailable {
                            Button {
                                isScanningDocument = true
                            } label: {
                                Label("Scan pages with camera", systemImage: "doc.viewfinder")
                            }
                        }
                        Button {
                            withAnimation { showURLField = true }
                        } label: {
                            Label("Extract from URL", systemImage: "link")
                        }
                    } label: {
                        Label(isImportingDocument ? "Importing…" : "Import", systemImage: "plus.circle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(accent)
                            .padding(.vertical, 8)
                            .padding(.horizontal, 6)
                            .contentShape(Rectangle())
                    }
                    .disabled(isImportingDocument)
                    .accessibilityLabel("Import text from clipboard, file, scan, or URL")

                    if !text.isEmpty {
                        Button {
                            clearDraftWithUndo()
                        } label: {
                            Text("Clear")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 8)
                                .padding(.horizontal, 6)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }

                if activeSourceTitle != nil || activeSourceDomain != nil {
                    StatusPill(
                        title: [activeSourceTitle ?? "Shared page", activeSourceDomain].compactMap { $0 }.joined(separator: " · "),
                        systemImage: extractedSource != nil ? "doc.text.fill" : "safari"
                    )
                }

                ZStack(alignment: .topLeading) {
                    if text.isEmpty {
                        Text("Type, paste, or share an article to hear it read aloud in English…")
                            .font(.body)
                            .foregroundStyle(.tertiary)
                            .padding(.top, 8)
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    TextEditor(text: $text)
                        .focused($isKeyboardFocused)
                        .font(.body)
                        .frame(minHeight: text.isEmpty ? 132 : 168)
                        .scrollContentBackground(.hidden)
                        .accessibilityLabel("Text to speak")
                }

                if text.isEmpty {
                    Divider()
                        .opacity(0.45)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            QuickActionChip(title: "Paste", systemImage: "doc.on.clipboard") {
                                pasteFromClipboard()
                            }
                            QuickActionChip(title: "URL", systemImage: "link") {
                                withAnimation { showURLField.toggle() }
                            }
                            QuickActionChip(title: "File", systemImage: "doc.text") {
                                isImportingText = true
                            }
                            if DocumentScanView.isAvailable {
                                QuickActionChip(title: "Scan", systemImage: "doc.viewfinder") {
                                    isScanningDocument = true
                                }
                            }
                        }
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(starterPrompts) { prompt in
                                Button {
                                    applyStarterPrompt(prompt)
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: prompt.icon)
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(accent)
                                        Text(prompt.label)
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(Theme.palette.surface(for: .subtle, scheme: colorScheme), in: Capsule())
                                }
                                .buttonStyle(PressableButtonStyle())
                            }
                        }
                    }
                } else {
                    HStack {
                        if let generatedURL, trimmedText == generatedText {
                            Label("Ready to play below", systemImage: "checkmark.circle.fill")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(Theme.success(for: colorScheme))
                        }
                        Spacer()
                        Text("\(text.count.formatted()) / \(maxCharacters.formatted())")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(text.count > maxCharacters ? .red : .secondary)
                            .accessibilityLabel("\(text.count) of \(maxCharacters) characters")
                    }
                }
            }
        }
    }

    // MARK: - Active Controls Chip Strip

    private var controlsChipStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                QuickActionChip(
                    title: appState.engine.expressiveness.title,
                    systemImage: "waveform.path.ecg",
                    isActive: appState.engine.expressiveness != .natural
                ) {
                    showControlsSheet = true
                }
                QuickActionChip(
                    title: "Polish: \(selectedPolish.title)",
                    systemImage: "wand.and.stars",
                    isActive: selectedPolish != .off
                ) {
                    showControlsSheet = true
                }
                QuickActionChip(
                    title: (!voiceControls.isDefault)
                        ? "\(PocketFormatters.speed(Float(voiceSpeed))) · \(voicePitch == 0 ? "0 st" : String(format: "%+.0f st", voicePitch))"
                        : "Speed & pitch",
                    systemImage: "gauge.with.dots.needle.50percent",
                    isActive: !voiceControls.isDefault
                ) {
                    showControlsSheet = true
                }
                if dialogueMode {
                    QuickActionChip(
                        title: "Dialogue: \(resolvedDialogueVoice.name)",
                        systemImage: "person.2.wave.2.fill",
                        isActive: true
                    ) {
                        showControlsSheet = true
                    }
                }
                QuickActionChip(
                    title: streamWhileGenerating && !usesVoiceControls ? "Live on" : "Live off",
                    systemImage: streamWhileGenerating && !usesVoiceControls ? "dot.radiowaves.left.and.right" : "wave.3.left",
                    isActive: streamWhileGenerating && !usesVoiceControls
                ) {
                    if usesVoiceControls {
                        showControlsSheet = true
                    } else {
                        streamWhileGenerating.toggle()
                    }
                }
                .sensoryFeedback(.selection, trigger: streamWhileGenerating)
            }
        }
    }

    // MARK: - URL Extraction Card

    private var urlCard: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
        return Card(style: .standard, padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Extract from URL", systemImage: "link")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Button {
                        withAnimation { showURLField = false }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Hide URL extractor")
                }
                HStack(spacing: 10) {
                    TextField("https://example.com/article", text: $urlText)
                        .focused($isKeyboardFocused)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.go)
                        .onSubmit {
                            if !isExtracting && !urlText.trimmingCharacters(in: .whitespaces).isEmpty {
                                isKeyboardFocused = false
                                startExtraction(from: urlText)
                            }
                        }
                        .padding(11)
                        .background(Theme.palette.surface(for: .subtle, scheme: colorScheme), in: shape)
                        .accessibilityLabel("Article URL")
                    Button {
                        startExtraction(from: urlText)
                    } label: {
                        if isExtracting {
                            ProgressView()
                                .tint(Theme.palette.primaryButtonForeground(for: colorScheme))
                                .frame(width: 72, height: 42)
                        } else {
                            Text("Extract")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Theme.palette.primaryButtonForeground(for: colorScheme))
                                .frame(width: 72, height: 42)
                        }
                    }
                    .background(Theme.gradient(for: colorScheme), in: shape)
                    .buttonStyle(PressableButtonStyle())
                    .disabled(isExtracting || urlText.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityLabel("Extract article text")
                }
            }
        }
    }

    private var extractSuggestion: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        let shape = RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
        return HStack(spacing: 10) {
            Image(systemName: "wand.and.stars")
                .foregroundStyle(accent)
            Text("That looks like a link. Pull the article text?")
                .font(.subheadline)
            Spacer()
            Button {
                urlText = trimmedText
                showURLField = true
                startExtraction(from: trimmedText)
            } label: {
                Text("Extract")
                    .foregroundStyle(Theme.palette.primaryButtonForeground(for: colorScheme))
            }
            .buttonStyle(.borderedProminent)
            .tint(accent)
            .disabled(isExtracting)
        }
        .padding(12)
        .background(accent.opacity(colorScheme == .dark ? 0.16 : 0.09), in: shape)
        .overlay(shape.strokeBorder(accent.opacity(0.22), lineWidth: 0.7))
        .transition(.opacity)
    }

    // MARK: - Generation & Live Stream Status Card

    @ViewBuilder
    private var generationStatusCard: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        if isGenerating {
            Card(style: .hero) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        if let p = generationProgress, p.chunkTotal > 1 {
                            Text("Part \(min(p.chunkDone + 1, p.chunkTotal)) of \(p.chunkTotal)")
                                .font(.subheadline.weight(.semibold))
                        } else if let chunkProgress, chunkProgress.total > 1 {
                            Text("Part \(min(chunkProgress.done + 1, chunkProgress.total)) of \(chunkProgress.total)")
                                .font(.subheadline.weight(.semibold))
                        } else if appState.liveStream.isActive {
                            Text(appState.liveStream.isPaused ? "Live playback paused" : "Streaming live")
                                .font(.subheadline.weight(.semibold))
                        } else {
                            Text("Generating speech…")
                                .font(.subheadline.weight(.semibold))
                        }
                        if appState.liveStream.isActive && !appState.liveStream.isPaused {
                            StatusPill(title: "Live", systemImage: "dot.radiowaves.left.and.right", tint: accent)
                        }
                        Spacer()
                        Text("\(Int(((generationProgress?.fraction ?? 0) * 100).rounded()))%")
                            .font(.subheadline.weight(.bold).monospacedDigit())
                            .foregroundStyle(accent)
                    }

                    ProgressView(value: min(1, max(0, generationProgress?.fraction ?? 0)), total: 1)
                        .tint(accent)

                    HStack {
                        if let p = generationProgress {
                            if p.fraction >= 0.96 {
                                Text("Finishing up…")
                            } else if let eta = p.etaSeconds {
                                Text(PocketFormatters.eta(eta))
                            } else {
                                Text("Estimating time…")
                            }
                            Spacer()
                            let speedSuffix = p.speedRTFx.map { " · \(String(format: "%.1f×", $0))" } ?? ""
                            Text("\(PocketFormatters.elapsed(p.elapsedSeconds)) elapsed\(speedSuffix)")
                                .monospacedDigit()
                        } else {
                            Text("Estimating time…")
                            Spacer()
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    HStack(spacing: 10) {
                        if appState.liveStream.isActive {
                            Button {
                                if appState.liveStream.isPaused {
                                    appState.liveStream.resume()
                                } else {
                                    appState.liveStream.pause()
                                }
                            } label: {
                                Label(
                                    appState.liveStream.isPaused ? "Resume" : "Pause",
                                    systemImage: appState.liveStream.isPaused ? "play.fill" : "pause.fill"
                                )
                                .foregroundStyle(Theme.palette.primaryButtonForeground(for: colorScheme))
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(accent)
                        }
                        Button(role: .destructive) {
                            appState.liveStream.stop()
                            generationTask?.cancel()
                        } label: {
                            Label(appState.liveStream.isActive ? "Stop" : "Cancel generation", systemImage: "stop.fill")
                                .frame(maxWidth: appState.liveStream.isActive ? .infinity : nil)
                        }
                        .buttonStyle(.bordered)
                    }

                    if appState.liveStream.isActive && !activeGenerationText.isEmpty {
                        TranscriptHighlightView(
                            text: activeGenerationText,
                            progress: liveSentenceProgress,
                            compact: true,
                            hintText: "Live preview — full controls appear when complete."
                        )
                    }
                }
            }
        } else if appState.liveStream.isActive {
            Card(style: .hero) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        WaveformView(isActive: !appState.liveStream.isPaused, barCount: 8, maxHeight: 24)
                            .frame(width: 45, height: 24)
                            .clipped()
                        Text(appState.liveStream.isPaused ? "Live playback paused" : "Finishing live playback…")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Button {
                            if appState.liveStream.isPaused {
                                appState.liveStream.resume()
                            } else {
                                appState.liveStream.pause()
                            }
                        } label: {
                            Image(systemName: appState.liveStream.isPaused ? "play.fill" : "pause.fill")
                                .foregroundStyle(Theme.palette.primaryButtonForeground(for: colorScheme))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(accent)
                        .accessibilityLabel(appState.liveStream.isPaused ? "Resume live playback" : "Pause live playback")
                        Button("Stop") {
                            appState.liveStream.stop()
                        }
                        .buttonStyle(.bordered)
                        .tint(accent)
                    }
                    if !activeGenerationText.isEmpty {
                        TranscriptHighlightView(
                            text: activeGenerationText,
                            progress: liveSentenceProgress,
                            compact: true,
                            hintText: "Live preview — full controls appear when complete."
                        )
                    }
                }
            }
        }
    }

    // MARK: - Result Card (Clean 2-Row Transport, Zero Truncation)

    private func resultCard(url: URL) -> some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        let success = Theme.success(for: colorScheme)
        let tileShape = RoundedRectangle(cornerRadius: 14, style: .continuous)

        return Card(style: .hero) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    VoiceAvatar(name: generatedVoiceName, size: 40, isCloned: generatedVoiceIsCloned)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(generatedSourceTitle ?? "Generated with \(generatedVoiceName)")
                            .font(.system(.headline, design: .rounded).weight(.bold))
                            .lineLimit(1)
                        Text([generatedVoiceName, generatedSourceDomain].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(Theme.secondaryText(for: colorScheme))
                            .lineLimit(1)
                    }
                    Spacer()
                    WaveformView(isActive: isSpeakPreviewPlaying, barCount: 10, maxHeight: 28)
                        .frame(width: 57, height: 28)
                        .clipped()
                }

                TranscriptHighlightView(
                    text: generatedText,
                    progress: sentenceProgress,
                    paragraphTimings: generatedParagraphTimings,
                    compact: true,
                    onTapSentence: { fraction in
                        playGenerated(url: url, fromFraction: fraction)
                    }
                )

                if isSpeakPreviewLoaded && appState.player.duration > 0 {
                    VStack(spacing: 4) {
                        Slider(
                            value: Binding(
                                get: { resultScrubPosition ?? appState.player.currentTime },
                                set: { resultScrubPosition = $0 }
                            ),
                            in: 0...max(appState.player.duration, 1)
                        ) { editing in
                            if editing {
                                resultScrubActive = true
                            } else {
                                if resultScrubActive, let pos = resultScrubPosition, isSpeakPreviewLoaded {
                                    appState.player.seek(to: pos)
                                }
                                resultScrubActive = false
                                resultScrubPosition = nil
                            }
                        }
                        .tint(accent)
                        .accessibilityLabel("Playback position")
                        HStack {
                            Text(PocketFormatters.time(resultScrubPosition ?? appState.player.currentTime))
                            Spacer()
                            Text("-" + PocketFormatters.time(max(0, appState.player.duration - (resultScrubPosition ?? appState.player.currentTime))))
                        }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(Theme.secondaryText(for: colorScheme))
                    }
                }

                // Row 1: Primary transport — true circles flanking Play/Pause.
                HStack(spacing: 12) {
                    Button {
                        appState.player.skip(by: -15)
                    } label: {
                        Image(systemName: "gobackward.15")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(isSpeakPreviewLoaded ? accent : .secondary)
                            .frame(width: 48, height: 48)
                            .background(
                                isSpeakPreviewLoaded
                                    ? accent.opacity(colorScheme == .dark ? 0.18 : 0.11)
                                    : Color(.tertiarySystemFill),
                                in: Circle()
                            )
                            .overlay(
                                Circle().strokeBorder(
                                    isSpeakPreviewLoaded ? accent.opacity(0.26) : Color.clear,
                                    lineWidth: 0.7
                                )
                            )
                    }
                    .buttonStyle(PressableButtonStyle())
                    .disabled(!isSpeakPreviewLoaded)
                    .accessibilityLabel("Skip back 15 seconds")

                    PrimaryButton(
                        title: isSpeakPreviewPlaying ? "Pause" : "Play",
                        systemImage: isSpeakPreviewPlaying ? "pause.fill" : "play.fill"
                    ) {
                        appState.player.toggle(
                            url: savedClipID.flatMap { id in appState.libraryStore.clips.first(where: { $0.id == id }).map(appState.libraryStore.url(for:)) } ?? url,
                            key: activeSpeakPlayerKey,
                            title: generatedSourceTitle ?? "Generated speech · \(generatedVoiceName)",
                            subtitle: generatedVoiceName,
                            text: generatedText,
                            paragraphTimings: generatedParagraphTimings
                        )
                    }

                    Button {
                        appState.player.skip(by: 15)
                    } label: {
                        Image(systemName: "goforward.15")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(isSpeakPreviewLoaded ? accent : .secondary)
                            .frame(width: 48, height: 48)
                            .background(
                                isSpeakPreviewLoaded
                                    ? accent.opacity(colorScheme == .dark ? 0.18 : 0.11)
                                    : Color(.tertiarySystemFill),
                                in: Circle()
                            )
                            .overlay(
                                Circle().strokeBorder(
                                    isSpeakPreviewLoaded ? accent.opacity(0.26) : Color.clear,
                                    lineWidth: 0.7
                                )
                            )
                    }
                    .buttonStyle(PressableButtonStyle())
                    .disabled(!isSpeakPreviewLoaded)
                    .accessibilityLabel("Skip forward 15 seconds")
                }

                // Row 2: Secondary utility tiles — icon above label so words never break mid-line.
                HStack(spacing: 8) {
                    Menu {
                        ForEach(previewSpeeds, id: \.self) { speed in
                            Button {
                                appState.player.playbackRate = speed
                            } label: {
                                if abs(appState.player.playbackRate - speed) < 0.01 {
                                    Label(PocketFormatters.speed(speed), systemImage: "checkmark")
                                } else {
                                    Text(PocketFormatters.speed(speed))
                                }
                            }
                        }
                    } label: {
                        resultTileLabel(
                            title: PocketFormatters.speed(appState.player.playbackRate),
                            systemImage: "gauge.with.dots.needle.50percent",
                            tint: accent,
                            shape: tileShape
                        )
                    }
                    .accessibilityLabel("Playback speed \(PocketFormatters.speed(appState.player.playbackRate))")

                    Button {
                        if !isSpeakPreviewLoaded {
                            appState.player.play(
                                url: savedClipID.flatMap { id in appState.libraryStore.clips.first(where: { $0.id == id }).map(appState.libraryStore.url(for:)) } ?? url,
                                key: activeSpeakPlayerKey,
                                title: generatedSourceTitle ?? "Generated speech · \(generatedVoiceName)",
                                subtitle: generatedVoiceName,
                                text: generatedText,
                                paragraphTimings: generatedParagraphTimings
                            )
                        }
                        appState.presentPlayer = true
                    } label: {
                        resultTileLabel(
                            title: "Player",
                            systemImage: "arrow.up.left.and.arrow.down.right",
                            tint: accent,
                            shape: tileShape
                        )
                    }
                    .buttonStyle(PressableButtonStyle())
                    .accessibilityLabel("Open full player")

                    Button {
                        saveToLibrary(url: url)
                    } label: {
                        if isSavingToLibrary {
                            VStack(spacing: 4) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Saving")
                                    .font(.caption2.weight(.semibold))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(accent)
                            .frame(maxWidth: .infinity, minHeight: 50)
                            .background(accent.opacity(colorScheme == .dark ? 0.16 : 0.10), in: tileShape)
                            .overlay(tileShape.strokeBorder(accent.opacity(0.22), lineWidth: 0.7))
                        } else {
                            resultTileLabel(
                                title: savedToLibrary ? "Saved" : "Save",
                                systemImage: savedToLibrary ? "checkmark.circle.fill" : "arrow.down.circle",
                                tint: savedToLibrary ? success : accent,
                                shape: tileShape
                            )
                        }
                    }
                    .buttonStyle(PressableButtonStyle())
                    .disabled(savedToLibrary || isSavingToLibrary)

                    ShareLink(item: url) {
                        resultTileLabel(
                            title: "Share",
                            systemImage: "square.and.arrow.up",
                            tint: accent,
                            shape: tileShape
                        )
                    }
                    .buttonStyle(PressableButtonStyle())
                    .accessibilityLabel("Share generated WAV file")
                }
            }
        }
    }

    private func resultTileLabel(
        title: String,
        systemImage: String,
        tint: Color,
        shape: RoundedRectangle
    ) -> some View {
        VStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.subheadline.weight(.semibold))
            Text(title)
                .font(.caption2.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.82)
        }
        .foregroundStyle(tint)
        .frame(maxWidth: .infinity, minHeight: 50)
        .background(tint.opacity(colorScheme == .dark ? 0.16 : 0.10), in: shape)
        .overlay(shape.strokeBorder(tint.opacity(0.22), lineWidth: 0.7))
    }

    // MARK: - Sticky Generate Bar

    @ViewBuilder
    private var stickyGenerateBar: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        if shouldShowStickyGenerateBar {
            VStack(spacing: 0) {
                Divider().opacity(0.4)
                HStack(spacing: 12) {
                    VoiceAvatar(name: appState.selectedVoice.name, size: 32, isCloned: appState.selectedVoice.isCloned)
                    VStack(alignment: .leading, spacing: 1) {
                        if isGenerating, let p = generationProgress {
                            Text("\(Int((p.fraction * 100).rounded()))% complete")
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                .foregroundStyle(accent)
                            Text(p.etaSeconds.map { PocketFormatters.eta($0) } ?? "Estimating time…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else {
                            Text(appState.selectedVoice.name)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Text(streamWhileGenerating && !usesVoiceControls ? "Live · \(compactEstimate)" : shortEstimate)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer()
                    if isGenerating {
                        Button("Cancel", role: .destructive) {
                            appState.liveStream.stop()
                            generationTask?.cancel()
                        }
                        .buttonStyle(.bordered)
                    } else {
                        PrimaryButton(
                            title: "Generate",
                            systemImage: streamWhileGenerating && !usesVoiceControls ? "play.fill" : "waveform",
                            isLoading: isGenerating,
                            isEnabled: !trimmedText.isEmpty && text.count <= maxCharacters
                        ) {
                            isKeyboardFocused = false
                            startGeneration()
                        }
                        .frame(maxWidth: 168)
                        .accessibilityLabel("Generate speech")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            .background(.ultraThinMaterial)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    // MARK: - Banners

    private func undoClearBanner(_ snapshot: DraftSnapshot) -> some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        let shape = RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
        return HStack(spacing: 10) {
            Image(systemName: "arrow.uturn.backward.circle.fill")
                .foregroundStyle(accent)
            Text("Draft cleared")
                .font(.subheadline.weight(.medium))
            Spacer()
            Button("Undo") {
                undoClearTask?.cancel()
                withAnimation {
                    text = snapshot.text
                    urlText = snapshot.urlText
                    extractedSource = snapshot.extractedSource
                    importedTitle = snapshot.importedTitle
                    importedSourceURL = snapshot.importedSourceURL
                    undoDraft = nil
                }
            }
            .font(.subheadline.weight(.bold))
            .foregroundStyle(accent)
            Button {
                undoClearTask?.cancel()
                withAnimation { undoDraft = nil }
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss undo notice")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Theme.palette.surface(for: .standard, scheme: colorScheme), in: shape)
        .overlay(shape.strokeBorder(Theme.hairlineBorder(for: .standard, scheme: colorScheme), lineWidth: 0.75))
    }

    private func noticeBanner(_ message: String, accent: Color) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(accent)
            Text(message)
                .font(.subheadline)
            Spacer()
            Button {
                self.noticeMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss notice")
        }
        .padding(12)
        .background(accent.opacity(colorScheme == .dark ? 0.14 : 0.09), in: shape)
        .overlay(shape.strokeBorder(accent.opacity(0.20), lineWidth: 0.6))
    }

    // MARK: - Helpers & Actions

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

    private func applyStarterPrompt(_ prompt: StarterPrompt) {
        cancelExtraction()
        clearGeneratedResult()
        undoDraft = nil
        undoClearTask?.cancel()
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
        let snapshot = DraftSnapshot(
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
        guard let pasted = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !pasted.isEmpty else {
            retryAction = nil
            errorMessage = "Clipboard is empty — copy some text or a link first."
            return
        }
        errorMessage = nil
        retryAction = nil
        noticeMessage = nil
        undoDraft = nil
        undoClearTask?.cancel()
        if ArticleExtractor.looksLikeSingleURL(pasted) {
            urlText = pasted
            showURLField = true
            startExtraction(from: pasted)
        } else {
            cancelExtraction()
            clearGeneratedResult()
            let wasTruncated = pasted.count > maxCharacters
            withAnimation {
                text = String(pasted.prefix(maxCharacters))
                extractedSource = nil
                importedTitle = nil
                importedSourceURL = nil
                noticeMessage = wasTruncated ? "Pasted text was shortened to \(maxCharacters.formatted()) characters." : nil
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
            if ext == "docx" || ext == "pdf" || DocumentImporter.isDocument(picked) {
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
                if let size = (try? picked.resourceValues(forKeys: [.fileSizeKey]).fileSize),
                   size > Self.maxImportBytes {
                    errorMessage = "That file is too large to import (maximum 2 MB)."
                    return
                }
                let handle = try FileHandle(forReadingFrom: picked)
                defer { try? handle.close() }
                let data = try handle.read(upToCount: Self.maxImportBytes + 1) ?? Data()
                guard data.count <= Self.maxImportBytes else {
                    errorMessage = "That file is too large to import (maximum 2 MB)."
                    return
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
                    errorMessage = "Couldn't decode that file as text."
                    return
                }
                applyImportedText(content)
            } catch {
                errorMessage = "Couldn't read that file as text: \(error.localizedDescription)"
            }
        case .failure(let error):
            if !(error is CancellationError) {
                errorMessage = "Import failed: \(error.localizedDescription)"
            }
        }
    }

    private func applyImportedText(_ imported: String) {
        cancelExtraction()
        clearGeneratedResult()
        undoDraft = nil
        undoClearTask?.cancel()
        let wasTruncated = imported.count > maxCharacters
        withAnimation {
            text = String(imported.prefix(maxCharacters))
            extractedSource = nil
            importedTitle = nil
            importedSourceURL = nil
            errorMessage = nil
            retryAction = nil
            noticeMessage = wasTruncated ? "Imported text was shortened to \(maxCharacters.formatted()) characters." : nil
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
                let imported: String
                if ext == "docx" || ext == "pdf" {
                    imported = try await AdvancedImporter.extractText(from: picked)
                } else {
                    imported = try await DocumentImporter.extractText(from: picked)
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
                withAnimation {
                    text = article.text
                    extractedSource = article
                    importedTitle = nil
                    importedSourceURL = nil
                    showURLField = false
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, activeExtractID == extractID else { return }
                let message = TTSEngine.friendlyMessage(for: error)
                errorMessage = message
                retryAction = { startExtraction(from: raw) }
                TTSEngine.logError(message)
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
            let resolvedURL = savedClipID.flatMap { id in
                appState.libraryStore.clips.first(where: { $0.id == id }).map(appState.libraryStore.url(for:))
            } ?? url
            let effectiveSpeed = usesVoiceControls ? max(0.5, voiceSpeed) : 1.0
            let estimatedDuration = max(1, Double(generatedText.count) / (14.0 * effectiveSpeed))
            appState.player.play(
                url: resolvedURL,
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

    private func consumePendingDeepLink() {
        if let pendingURL = appState.pendingExtractURL {
            appState.pendingExtractURL = nil
            appState.pendingSpeakTitle = nil
            appState.pendingSpeakSourceURL = nil
            importedTitle = nil
            importedSourceURL = nil
            generationTask?.cancel()
            appState.liveStream.stop()
            urlText = pendingURL
            showURLField = true
            startExtraction(from: pendingURL)
            return
        }
        if let pendingText = appState.pendingSpeakText {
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
            undoDraft = nil
            undoClearTask?.cancel()
            clearGeneratedResult()
            let wasTruncated = pendingText.count > maxCharacters
            let capped = wasTruncated
                ? String(pendingText.prefix(maxCharacters))
                : pendingText
            withAnimation {
                text = capped
                extractedSource = nil
                importedTitle = pendingTitle
                importedSourceURL = pendingSourceURL
                noticeMessage = wasTruncated ? "Shared text was shortened to \(maxCharacters.formatted()) characters." : nil
            }
        }
    }

    private func generate(runID: UUID) async {
        errorMessage = nil
        retryAction = nil
        savedToLibrary = false
        isGenerating = true
        generationProgress = nil
        chunkProgress = nil
        let inputText = trimmedText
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
            clearGeneratedResult(stopLiveStream: !didStartStream)
            generatedURL = url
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

    private func saveToLibrary(url: URL) {
        Task { @MainActor in
            _ = await saveToLibraryAsync(url: url)
        }
    }

    private func saveToLibraryAsync(url: URL) async -> LibraryClip? {
        if let savedClipID,
           let existing = appState.libraryStore.clips.first(where: { $0.id == savedClipID }) {
            return existing
        }
        guard !savedToLibrary && !isSavingToLibrary else { return nil }
        isSavingToLibrary = true
        defer { isSavingToLibrary = false }
        let textSnapshot = generatedText
        let voiceNameSnapshot = generatedVoiceName
        let voiceIDSnapshot = generatedVoiceID
        let voicePresetIDSnapshot = generatedVoicePresetID
        let sourceURLSnapshot = generatedSourceURL
        let sourceTitleSnapshot = generatedSourceTitle
        let timingsSnapshot = generatedParagraphTimings
        do {
            let clip = try await appState.libraryStore.addAsync(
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

// MARK: - Voice & Audio Controls Sheet

private struct SpeakControlsSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @Binding var voiceSpeed: Double
    @Binding var voicePitch: Double
    @Binding var dialogueMode: Bool
    @Binding var dialogueVoiceKey: String
    @Binding var voicePolishRaw: String
    @Binding var streamWhileGenerating: Bool
    var usesVoiceControls: Bool
    var resolvedDialogueVoice: VoiceProfile
    var voiceKeyProvider: (VoiceProfile) -> String
    var onInsertMarkup: (String) -> Void

    var body: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        Card {
                            VStack(alignment: .leading, spacing: 12) {
                                SectionTitle(title: "Delivery", subtitle: "Controls inflection and broadcast warmth.")
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("Expressiveness")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    Picker(
                                        "Expressiveness",
                                        selection: Binding(
                                            get: { appState.engine.expressiveness },
                                            set: { appState.engine.expressiveness = $0 }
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
                                        "Voice polish",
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
                                Toggle(isOn: $streamWhileGenerating) {
                                    Label("Stream live while generating", systemImage: "dot.radiowaves.left.and.right")
                                        .font(.subheadline)
                                }
                                .tint(accent)
                            }
                        }

                        Card {
                            VStack(alignment: .leading, spacing: 12) {
                                HStack {
                                    SectionTitle(title: "Speed & pitch")
                                    Spacer()
                                    if voiceSpeed != 1.0 || voicePitch != 0.0 {
                                        Button("Reset") {
                                            voiceSpeed = 1.0
                                            voicePitch = 0.0
                                        }
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(accent)
                                    }
                                }
                                HStack {
                                    Text("Speed").font(.subheadline)
                                    Slider(value: $voiceSpeed, in: 0.5...2, step: 0.05)
                                        .tint(accent)
                                    Text(PocketFormatters.speed(Float(voiceSpeed)))
                                        .font(.caption.monospacedDigit().weight(.semibold))
                                        .frame(width: 52, alignment: .trailing)
                                }
                                HStack {
                                    Text("Pitch").font(.subheadline)
                                    Slider(value: $voicePitch, in: -6...6, step: 1)
                                        .tint(accent)
                                    Text(voicePitch == 0 ? "Normal" : String(format: "%+.0f st", voicePitch))
                                        .font(.caption.monospacedDigit().weight(.semibold))
                                        .frame(width: 52, alignment: .trailing)
                                }
                            }
                        }

                        Card {
                            VStack(alignment: .leading, spacing: 12) {
                                Toggle(isOn: $dialogueMode) {
                                    Label("Dialogue mode (two voices)", systemImage: "person.2.wave.2")
                                        .font(.subheadline.weight(.medium))
                                }
                                .tint(accent)
                                if dialogueMode {
                                    Menu {
                                        ForEach(PresetVoices.all) { voice in
                                            Button {
                                                dialogueVoiceKey = voiceKeyProvider(voice)
                                            } label: {
                                                if voiceKeyProvider(voice) == voiceKeyProvider(resolvedDialogueVoice) {
                                                    Label(voice.name, systemImage: "checkmark")
                                                } else {
                                                    Text(voice.name)
                                                }
                                            }
                                        }
                                        if !appState.voiceStore.clonedVoices.isEmpty {
                                            Section("My cloned voices") {
                                                ForEach(appState.voiceStore.clonedVoices) { voice in
                                                    Button {
                                                        dialogueVoiceKey = voiceKeyProvider(voice)
                                                    } label: {
                                                        if voiceKeyProvider(voice) == voiceKeyProvider(resolvedDialogueVoice) {
                                                            Label(voice.name, systemImage: "checkmark")
                                                        } else {
                                                            Text(voice.name)
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    } label: {
                                        HStack {
                                            Text("Second voice")
                                                .font(.subheadline)
                                                .foregroundStyle(.secondary)
                                            Spacer()
                                            Text(resolvedDialogueVoice.name)
                                                .font(.subheadline.weight(.semibold))
                                            Image(systemName: "chevron.up.chevron.down")
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Text("Label lines “A: …” and “B: …”, or paragraphs alternate automatically.")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }

                        Card(style: .subtle) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Insert speech markup")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                HStack(spacing: 8) {
                                    QuickActionChip(title: "Pause 1s", systemImage: "pause.circle") {
                                        onInsertMarkup("[pause 1s]")
                                        dismiss()
                                    }
                                    QuickActionChip(title: "Emphasis", systemImage: "bold") {
                                        onInsertMarkup("**emphasis**")
                                        dismiss()
                                    }
                                }
                                if usesVoiceControls {
                                    Text("Live playback pauses automatically while speed/pitch, markup, or dialogue mode are active.")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .padding(18)
                }
            }
            .navigationTitle("Voice & Audio")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
    }
}
