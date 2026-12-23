import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct SpeakView: View {
    @Environment(AppState.self) private var appState

    @State private var text = ""
    @State private var urlText = ""
    @State private var showURLField = false
    @State private var isExtracting = false
    @State private var extractTask: Task<Void, Never>?
    @State private var extractedSource: ExtractedArticle?
    @State private var isGenerating = false
    @State private var generationTask: Task<Void, Never>?
    @State private var activeGenerationID: UUID?
    @State private var chunkProgress: (done: Int, total: Int)?
    @State private var generatedURL: URL?
    @State private var generatedText = ""
    @State private var generatedVoiceName = ""
    @State private var generatedVoiceID: UUID?
    @State private var generatedVoicePresetID: String?
    @State private var generatedVoiceIsCloned = false
    @State private var generatedSourceURL: String?
    @State private var generatedSourceTitle: String?
    @State private var generatedSourceDomain: String?
    @State private var savedToLibrary = false
    @State private var errorMessage: String?
    @State private var isImportingText = false
    @State private var isImportingDocument = false
        @FocusState private var isKeyboardFocused: Bool
    @AppStorage("streamWhileGenerating") private var streamWhileGenerating = true
    @AppStorage("voiceSpeed") private var voiceSpeed = 1.0
    @AppStorage("voicePitch") private var voicePitch = 0.0
    @AppStorage("dialogueMode") private var dialogueMode = false
    @State private var dialogueVoice: VoiceProfile?
    @State private var isScanningDocument = false

    private let maxCharacters = ArticleExtractor.maxCharacters
    private static let maxImportBytes = 2_000_000

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        header
                        ModelStatusView()
                        voiceCard
                        urlSection
                        editorCard
                        voiceControlsCard

                        if ArticleExtractor.looksLikeSingleURL(text) && extractedSource == nil {
                            extractSuggestion
                        }

                        Toggle(isOn: $streamWhileGenerating) {
                            Label("Play audio live while generating", systemImage: "dot.radiowaves.left.and.right")
                                .font(.subheadline)
                        }
                        .tint(Theme.accent)
                        .accessibilityLabel("Play audio live while generating")

                        if isGenerating {
                            VStack(alignment: .leading, spacing: 8) {
                                if let chunkProgress, chunkProgress.total > 1 {
                                    ProgressView(
                                        value: Double(chunkProgress.done),
                                        total: Double(chunkProgress.total)
                                    )
                                    .tint(Theme.accent)
                                    Text("Generating part \(min(chunkProgress.done + 1, chunkProgress.total)) of \(chunkProgress.total)…")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                } else if appState.liveStream.isActive {
                                    Text("Streaming audio live…")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Button("Cancel generation", role: .destructive) {
                                    appState.liveStream.stop()
                                    generationTask?.cancel()
                                }
                                .font(.caption.weight(.semibold))
                            }
                            .transition(.opacity)
                        } else if appState.liveStream.isActive {
                            Card {
                                HStack(spacing: 12) {
                                    WaveformView(isActive: true, barCount: 12)
                                        .frame(width: 48)
                                    Text("Finishing live playback…")
                                        .font(.subheadline.weight(.medium))
                                    Spacer()
                                    Button("Stop") {
                                        appState.liveStream.stop()
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(Theme.accent)
                                }
                            }
                            .transition(.opacity)
                        }

                        if let generatedURL {
                            resultCard(url: generatedURL)
                                .id("generatedResult")
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }

                        if let errorMessage {
                            ErrorBanner(
                                message: errorMessage,
                                actionTitle: trimmedText.isEmpty ? nil : "Try again",
                                action: trimmedText.isEmpty ? nil : { startGeneration() }
                            )
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
                    .padding(.bottom, 24)
                    .animation(.spring(response: 0.35, dampingFraction: 0.85), value: generatedURL)
                    .animation(.easeInOut(duration: 0.25), value: isGenerating)
                }
                .onChange(of: generatedURL) { _, newValue in
                    if newValue != nil {
                        withAnimation { proxy.scrollTo("generatedResult", anchor: .bottom) }
                    }
                }
                }
            }
            .safeAreaInset(edge: .bottom) { stickyGenerateBar }
            .navigationTitle("Speak").scrollDismissesKeyboard(.interactively).toolbar { ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done") { isKeyboardFocused = false } } }
            .navigationBarTitleDisplayMode(.large)
            .fileImporter(
                isPresented: $isImportingText,
                allowedContentTypes: [.plainText, .text, .pdf, .image, DocumentImporter.epubType, UTType(filenameExtension: "docx") ?? .data],
                allowsMultipleSelection: false
            ) { result in
                handleTextImport(result)
            }
            .sheet(isPresented: $isScanningDocument) {
                DocumentScanView(
                    onText: { scanned in
                        isScanningDocument = false
                        applyImportedText(scanned)
                    },
                    onCancel: { isScanningDocument = false },
                    onError: { message in
                        isScanningDocument = false
                        errorMessage = message
                    }
                )
                .ignoresSafeArea()
            }
            .onAppear {
                consumePendingDeepLink()
                // Deferred model load: after first frame, only when Speak is shown.
                Task { await appState.engine.prepare() }
            }
            .onChange(of: appState.pendingExtractURL) { _, _ in
                consumePendingDeepLink()
            }
            .onChange(of: appState.pendingSpeakText) { _, _ in
                consumePendingDeepLink()
            }
        }
    }

    @ViewBuilder
    private var stickyGenerateBar: some View {
        if !trimmedText.isEmpty || isGenerating {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(appState.selectedVoice.name)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(wordCountSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if isGenerating {
                    Button("Cancel", role: .destructive) {
                        appState.liveStream.stop()
                        generationTask?.cancel()
                    }
                    .buttonStyle(.bordered)
                }
                PrimaryButton(
                    title: generateButtonTitle,
                    systemImage: streamWhileGenerating ? "play.fill" : "waveform",
                    isLoading: isGenerating,
                    isEnabled: !trimmedText.isEmpty && text.count <= maxCharacters && !isGenerating
                ) {
                    isKeyboardFocused = false
                    startGeneration()
                }
                .frame(maxWidth: 220)
                .accessibilityLabel(isGenerating ? "Generating speech" : "Generate speech")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.regularMaterial)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func pasteFromClipboard() {
        guard let pasted = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !pasted.isEmpty else {
            errorMessage = "Clipboard is empty — copy some text or a link first."
            return
        }
        errorMessage = nil
        if ArticleExtractor.looksLikeSingleURL(pasted) {
            urlText = pasted
            showURLField = true
            Task { await extract(from: pasted) }
        } else {
            clearGeneratedResult()
            withAnimation {
                text = String(pasted.prefix(maxCharacters))
                extractedSource = nil
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("What should I say?")
                .font(.system(.title2, design: .rounded).weight(.bold))
            Text("Type, paste, or pull text from a web page — generated on-device in English.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private var wordCountSummary: String {
        let words = trimmedText.split(whereSeparator: { $0.isWhitespace }).count
        guard words > 0 else {
            return "Shorter sentences sound best. Long articles are generated in parts."
        }
        // Pocket TTS reads at roughly 150 words per minute.
        let minutes = Double(words) / 150.0
        let estimate = minutes < 1
            ? "under a minute"
            : "about \(Int(minutes.rounded())) min"
        return "\(words.formatted()) words · \(estimate) of listening"
    }

    private func handleTextImport(_ result: Result<[URL], Error>) {
        errorMessage = nil
        switch result {
        case .success(let urls):
            guard let picked = urls.first else { return }
            let ext = picked.pathExtension.lowercased()
            if ext == "docx" || ext == "pdf" || DocumentImporter.isDocument(picked) {
                importDocument(picked)
                return
            }
            let accessed = picked.startAccessingSecurityScopedResource()
            defer { if accessed { picked.stopAccessingSecurityScopedResource() } }
            do {
                if let size = (try? picked.resourceValues(forKeys: [.fileSizeKey]).fileSize),
                   size > Self.maxImportBytes {
                    errorMessage = "That file is too large to import (maximum 2 MB)."
                    return
                }
                let data = try Data(contentsOf: picked)
                guard data.count <= Self.maxImportBytes else {
                    errorMessage = "That file is too large to import (maximum 2 MB)."
                    return
                }
                guard var content = String(data: data, encoding: .utf8)
                    ?? String(data: data, encoding: .utf16)
                    ?? String(data: data, encoding: .isoLatin1) else {
                    errorMessage = "Couldn't decode that file as text."
                    return
                }
                if content.count > maxCharacters {
                    content = String(content.prefix(maxCharacters))
                }
                clearGeneratedResult()
                withAnimation {
                    text = content
                    extractedSource = nil
                }
            } catch {
                errorMessage = "Couldn't read that file as text: \(error.localizedDescription)"
            }
        case .failure(let error):
            errorMessage = "Import failed: \(error.localizedDescription)"
        }
    }

    private func applyImportedText(_ imported: String) {
        clearGeneratedResult()
        withAnimation {
            text = String(imported.prefix(maxCharacters))
            extractedSource = nil
            errorMessage = nil
        }
    }

    private func importDocument(_ picked: URL) {
        isImportingDocument = true
        Task { @MainActor in
            defer { isImportingDocument = false }
            let accessed = picked.startAccessingSecurityScopedResource()
            defer { if accessed { picked.stopAccessingSecurityScopedResource() } }
            do {
                let ext = picked.pathExtension.lowercased()
                let imported: String
                if ext == "docx" || ext == "pdf" {
                    imported = try await AdvancedImporter.extractText(from: picked)
                } else {
                    imported = try await DocumentImporter.extractText(from: picked)
                }
                applyImportedText(imported)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private var voiceControls: VoiceControls {
        VoiceControls(speed: voiceSpeed, pitchSemitones: voicePitch)
    }

    private var usesVoiceControls: Bool {
        !voiceControls.isDefault || dialogueMode || SpeechMarkup.containsMarkup(trimmedText)
    }

    private var voiceControlsCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                SectionTitle(title: "Voice controls")
                HStack {
                    Text("Speed").font(.subheadline)
                    Slider(value: $voiceSpeed, in: 0.5...2, step: 0.05)
                        .tint(Theme.accent)
                        .accessibilityLabel("Generation speed")
                    Text(String(format: "%.2f×", voiceSpeed))
                        .font(.caption.monospacedDigit())
                        .frame(width: 52, alignment: .trailing)
                }
                HStack {
                    Text("Pitch").font(.subheadline)
                    Slider(value: $voicePitch, in: -6...6, step: 1)
                        .tint(Theme.accent)
                        .accessibilityLabel("Generation pitch in semitones")
                    Text(voicePitch == 0 ? "Normal" : String(format: "%+.0f st", voicePitch))
                        .font(.caption.monospacedDigit())
                        .frame(width: 52, alignment: .trailing)
                }
                Toggle(isOn: $dialogueMode) {
                    Label("Dialogue mode (two voices)", systemImage: "person.2.wave.2")
                        .font(.subheadline)
                }
                .tint(Theme.accent)
                if dialogueMode {
                    Menu {
                        ForEach(PresetVoices.all) { voice in
                            Button(voice.name) { dialogueVoice = voice }
                        }
                        if !appState.voiceStore.clonedVoices.isEmpty {
                            Section("My cloned voices") {
                                ForEach(appState.voiceStore.clonedVoices) { voice in
                                    Button(voice.name) { dialogueVoice = voice }
                                }
                            }
                        }
                    } label: {
                        HStack {
                            Text("Second voice: \((dialogueVoice ?? PresetVoices.all[1]).name)")
                                .font(.subheadline)
                            Spacer()
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityLabel("Second dialogue voice")
                    Text("Label lines like “A: …” and “B: …”, or paragraphs alternate automatically.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text("Markup: [pause 1s] for silence, **words** for emphasis.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if usesVoiceControls {
                    Text("Live playback is off while voice controls, markup or dialogue are used.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var generateButtonTitle: String {
        if isGenerating { return "Generating…" }
        return trimmedText.count > TextChunker.maxChunkCharacters ? "Generate long-form speech" : "Generate speech"
    }

    // MARK: - Voice

    private var voiceCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                SectionTitle(title: "Voice")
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
                    HStack(spacing: 12) {
                        VoiceAvatar(
                            name: appState.selectedVoice.name,
                            isCloned: appState.selectedVoice.isCloned
                        )
                        VStack(alignment: .leading, spacing: 2) {
                            Text(appState.selectedVoice.name)
                                .font(.system(.headline, design: .rounded))
                                .foregroundStyle(.primary)
                            Text(appState.selectedVoice.isCloned ? "Cloned voice · on-device" : "Preset voice · English")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityLabel("Voice: \(appState.selectedVoice.name). Tap to change.")
            }
        }
    }

    // MARK: - URL extraction

    private var urlSection: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                        showURLField.toggle()
                    }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "link")
                            .foregroundStyle(Theme.accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Extract text from a URL")
                                .font(.system(.headline, design: .rounded))
                                .foregroundStyle(.primary)
                            Text("Read an article aloud — fetched on-device, no reader service.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: showURLField ? "chevron.up" : "chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityLabel(showURLField ? "Hide URL extraction" : "Extract text from a URL")

                if showURLField {
                    HStack(spacing: 10) {
                        TextField("https://example.com/article", text: $urlText).focused($isKeyboardFocused)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .padding(12)
                            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                            .accessibilityLabel("Article URL")
                        Button {
                            Task { await extract(from: urlText) }
                        } label: {
                            if isExtracting {
                                ProgressView()
                                    .tint(.white)
                                    .frame(width: 64, height: 44)
                            } else {
                                Text("Extract")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(width: 64, height: 44)
                            }
                        }
                        .foregroundStyle(.white)
                        .background(Theme.gradient, in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                        .buttonStyle(PressableButtonStyle())
                        .disabled(isExtracting || urlText.trimmingCharacters(in: .whitespaces).isEmpty)
                        .accessibilityLabel("Extract article text")
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))

                    if let extractedSource {
                        Label(
                            "\(extractedSource.title ?? "Article") · \(extractedSource.domain)",
                            systemImage: "doc.text.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    }
                }
            }
        }
    }

    private var extractSuggestion: some View {
        HStack(spacing: 10) {
            Image(systemName: "wand.and.stars")
                .foregroundStyle(Theme.accent)
            Text("That looks like a link. Extract the article text?")
                .font(.subheadline)
            Spacer()
            Button("Extract") {
                urlText = trimmedText
                showURLField = true
                Task { await extract(from: trimmedText) }
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.accent)
            .disabled(isExtracting)
        }
        .padding(12)
        .background(Theme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
        .transition(.opacity)
    }

    private func extract(from raw: String) async {
        errorMessage = nil
        isExtracting = true
        defer { if !Task.isCancelled { isExtracting = false } }
        do {
            let article = try await ArticleExtractor.extract(from: raw)
            try Task.checkCancellation()
            clearGeneratedResult()
            withAnimation {
                text = article.text
                extractedSource = article
            }
        } catch is CancellationError {
            return
        } catch {
            if Task.isCancelled { return }
            errorMessage = TTSEngine.friendlyMessage(for: error)
            TTSEngine.logError(errorMessage ?? error.localizedDescription)
        }
    }

    // MARK: - Editor

    private var editorCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    SectionTitle(title: "Text")
                    Spacer()
                    Menu {
                        Button {
                            pasteFromClipboard()
                        } label: {
                            Label("Paste from clipboard", systemImage: "doc.on.clipboard")
                        }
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
                        Label(isImportingDocument ? "Importing…" : "Import", systemImage: "doc.badge.plus")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(Theme.accent)
                    .disabled(isImportingDocument)
                    .accessibilityLabel("Import text from clipboard, file, scan, or URL")
                    if !text.isEmpty {
                        Button("Clear") {
                            generationTask?.cancel()
                            clearGeneratedResult()
                            withAnimation {
                                text = ""
                                urlText = ""
                                extractedSource = nil
                                errorMessage = nil
                            }
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                    }
                }
                ZStack(alignment: .topLeading) {
                    if text.isEmpty {
                        Text("Type or paste English text here…")
                            .foregroundStyle(.tertiary)
                            .padding(.top, 8)
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    TextEditor(text: $text).focused($isKeyboardFocused)
                        .frame(minHeight: 150)
                        .scrollContentBackground(.hidden)
                        .accessibilityLabel("Text to speak")
                }
                HStack {
                    Text(wordCountSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(text.count.formatted()) / \(maxCharacters.formatted())")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(text.count > maxCharacters ? .red : .secondary)
                        .accessibilityLabel("\(text.count) of \(maxCharacters) characters")
                }
            }
        }
    }

    /// Playback progress (0...1) of the generated clip, for sentence highlighting.
    private var sentenceProgress: Double? {
        guard appState.player.playingKey == "speak-preview",
              appState.player.duration > 0 else { return nil }
        return min(1, max(0, appState.player.currentTime / appState.player.duration))
    }

    /// Starts (or seeks) generated-clip playback at a sentence's position.
    /// Sentence timing is estimated by character proportion of the text.
    private func playGenerated(url: URL, fromFraction fraction: Double) {
        let title = generatedSourceTitle ?? "Generated speech · \(generatedVoiceName)"
        if appState.player.playingKey == "speak-preview",
           appState.player.currentURL == url,
           appState.player.duration > 0 {
            appState.player.seek(to: fraction * appState.player.duration)
            if !appState.player.isPlaying {
                appState.player.resume()
            }
        } else {
            // Duration unknown until loaded; estimate from text length
            // (~14 chars/sec) — AudioPlayer clamps startAt to the real duration.
            let estimatedDuration = max(1, Double(generatedText.count) / 14.0)
            appState.player.play(
                url: url,
                key: "speak-preview",
                title: title,
                startAt: fraction * estimatedDuration
            )
        }
    }

    // MARK: - Result

    private func resultCard(url: URL) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    VoiceAvatar(name: generatedVoiceName, size: 40, isCloned: generatedVoiceIsCloned)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Generated with \(generatedVoiceName)")
                            .font(.system(.headline, design: .rounded))
                        if let generatedSourceDomain {
                            Text(generatedSourceDomain)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    WaveformView(
                        isActive: appState.player.isPlaying && appState.player.playingKey == "speak-preview",
                        barCount: 14
                    )
                    .frame(width: 64)
                }
                SentenceHighlightView(
                    text: generatedText,
                    progress: sentenceProgress,
                    onTapSentence: { fraction in
                        playGenerated(url: url, fromFraction: fraction)
                    }
                )

                HStack(spacing: 10) {
                    Button {
                        appState.player.toggle(
                            url: url,
                            key: "speak-preview",
                            title: generatedSourceTitle ?? "Generated speech · \(generatedVoiceName)"
                        )
                    } label: {
                        Label(
                            appState.player.isPlaying && appState.player.playingKey == "speak-preview"
                                ? "Pause" : "Play",
                            systemImage: appState.player.isPlaying && appState.player.playingKey == "speak-preview"
                                ? "pause.fill" : "play.fill"
                        )
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)

                    Button {
                        saveToLibrary(url: url)
                    } label: {
                        Label(savedToLibrary ? "Saved offline" : "Save offline", systemImage: savedToLibrary ? "checkmark.circle.fill" : "arrow.down.circle.fill")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.bordered)
                    .tint(Theme.accent)
                    .disabled(savedToLibrary)

                    ShareLink(item: url) {
                        Label("Share", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.bordered)
                    .tint(Theme.accent)
                    .accessibilityLabel("Share generated WAV file")
                }
            }
        }
    }

    // MARK: - Actions

    private func startGeneration() {
        generationTask?.cancel()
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
        if appState.player.playingKey == "speak-preview" {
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
        savedToLibrary = false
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
            generationTask?.cancel()
            extractTask?.cancel()
            urlText = pendingURL
            showURLField = true
            extractTask = Task { await extract(from: pendingURL) }
            return
        }
        if let pendingText = appState.pendingSpeakText {
            appState.pendingSpeakText = nil
            generationTask?.cancel()
            extractTask?.cancel()
            isExtracting = false
            clearGeneratedResult()
            let capped = pendingText.count > maxCharacters
                ? String(pendingText.prefix(maxCharacters))
                : pendingText
            withAnimation {
                text = capped
                extractedSource = nil
            }
        }
    }

    private func generate(runID: UUID) async {
        errorMessage = nil
        savedToLibrary = false
        isGenerating = true
        BackgroundGeneration.shared.begin(title: extractedSource?.title ?? "Generated speech")
        chunkProgress = nil
        defer {
            if activeGenerationID == runID {
                isGenerating = false
                chunkProgress = nil
                generationTask = nil
                activeGenerationID = nil
            }
        }

        let inputText = trimmedText
        let voice = appState.selectedVoice
        let sourceSnapshot = extractedSource
        let streamTitle = sourceSnapshot?.title ?? "Generated speech · \(voice.name)"
        let wantsStream = streamWhileGenerating && !usesVoiceControls

        var didStartStream = false
        do {
            let synthesis: (url: URL, fromCache: Bool)
            if usesVoiceControls {
                synthesis = try await appState.engine.synthesizeControlled(
                    text: inputText,
                    voices: [voice, dialogueVoice ?? PresetVoices.all[1]],
                    controls: voiceControls,
                    dialogue: dialogueMode,
                    progress: { done, total in
                        guard activeGenerationID == runID else { return }
                        chunkProgress = (done, total)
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
                    onStreamStart: wantsStream ? {
                        guard activeGenerationID == runID else { return false }
                        appState.player.stop()
                        didStartStream = appState.liveStream.start(title: streamTitle, subtitle: voice.name)
                        return didStartStream
                    } : nil,
                    onFrame: wantsStream ? { samples in
                        guard activeGenerationID == runID, didStartStream else { return }
                        appState.liveStream.enqueue(samples: samples)
                    } : nil
                )
            }
            guard !Task.isCancelled, activeGenerationID == runID else {
                if !synthesis.fromCache {
                    try? FileManager.default.removeItem(at: synthesis.url)
                }
                throw CancellationError()
            }
            let url = try makeShareableTempURL(
                title: sourceSnapshot?.title,
                text: inputText,
                voiceName: voice.name
            )
            // File copy/move only — never load the WAV into RAM.
            try? FileManager.default.removeItem(at: url)
            if synthesis.fromCache {
                try FileManager.default.copyItem(at: synthesis.url, to: url)
            } else {
                try FileManager.default.moveItem(at: synthesis.url, to: url)
            }
            if didStartStream {
                appState.liveStream.finishScheduling()
            }
            // Clear only the old file/state; don't interrupt the live tail playback.
            clearGeneratedResult(stopLiveStream: false)
            generatedURL = url
            BackgroundGeneration.shared.finish(success: true)
            appState.activeSpeakURL = url
            generatedText = inputText
            generatedVoiceName = voice.name
            generatedVoiceID = voice.isCloned ? voice.id : nil
            generatedVoicePresetID = voice.presetID
            generatedVoiceIsCloned = voice.isCloned
            generatedSourceURL = sourceSnapshot?.sourceURL.absoluteString
            generatedSourceTitle = sourceSnapshot?.title
            generatedSourceDomain = sourceSnapshot?.domain
        } catch is CancellationError {
            if activeGenerationID == runID {
                if didStartStream {
                    appState.liveStream.stop()
                }
                BackgroundGeneration.shared.finish(success: false)
            }
            return
        } catch {
            if activeGenerationID == runID {
                if didStartStream {
                    appState.liveStream.stop()
                }
                BackgroundGeneration.shared.finish(success: false)
                errorMessage = TTSEngine.friendlyMessage(for: error)
                TTSEngine.logError(errorMessage ?? error.localizedDescription)
            }
        }
    }

    private func saveToLibrary(url: URL) {
        do {
            let clip = try appState.libraryStore.add(
                wavFileURL: url,
                text: generatedText,
                voiceName: generatedVoiceName,
                voiceID: generatedVoiceID,
                voicePresetID: generatedVoicePresetID,
                sourceURL: generatedSourceURL,
                sourceTitle: generatedSourceTitle,
                preferredRate: appState.player.playbackRate
            )
            savedToLibrary = true
            if LibraryAudioFormat.preferred == .m4a {
                Task {
                    try? await appState.convertClipToM4A(clip)
                }
            }
        } catch {
            errorMessage = "Could not save to library: \(error.localizedDescription)"
        }
    }
}

/// Generated text split into sentences. The sentence currently being spoken
/// (estimated by character proportion of playback progress) is highlighted;
/// tapping any sentence starts playback from that sentence.
private struct SentenceHighlightView: View {
    let text: String
    /// Playback progress 0...1, nil when the clip is not loaded/playing.
    let progress: Double?
    /// Called with the tapped sentence's start position as a 0...1 fraction.
    let onTapSentence: (Double) -> Void

    private struct Sentence: Identifiable {
        let id: Int
        let text: String
        /// Start/end as fractions of the whole text (by character count).
        let start: Double
        let end: Double
    }

    private var sentences: [Sentence] {
        let total = max(1, text.count)
        var result: [Sentence] = []
        var current = ""
        var startOffset = 0
        var offset = 0
        let terminators: Set<Character> = [".", "!", "?", "\n"]
        for character in text {
            current.append(character)
            offset += 1
            if terminators.contains(character) {
                let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    result.append(Sentence(
                        id: result.count,
                        text: trimmed,
                        start: Double(startOffset) / Double(total),
                        end: Double(offset) / Double(total)
                    ))
                }
                current = ""
                startOffset = offset
            }
        }
        let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            result.append(Sentence(
                id: result.count,
                text: trimmed,
                start: Double(startOffset) / Double(total),
                end: 1
            ))
        }
        return result.isEmpty
            ? [Sentence(id: 0, text: text, start: 0, end: 1)]
            : result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(sentences) { sentence in
                let isCurrent = progress.map {
                    $0 >= sentence.start && $0 < sentence.end
                } ?? false
                Button {
                    onTapSentence(sentence.start)
                } label: {
                    Text(sentence.text)
                        .font(.subheadline)
                        .foregroundStyle(isCurrent ? Theme.accent : Color.secondary)
                        .fontWeight(isCurrent ? .semibold : .regular)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            isCurrent ? Theme.accent.opacity(0.12) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Play from: \(sentence.text)")
                .accessibilityAddTraits(isCurrent ? [.isSelected] : [])
            }
            Text("Tap a sentence to play from there.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .animation(.easeInOut(duration: 0.2), value: progress)
    }
}
