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
    @State private var savedToLibrary = false
    @State private var errorMessage: String?
    @State private var retryAction: (() -> Void)?
    @State private var noticeMessage: String?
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

    private var activeSourceTitle: String? {
        extractedSource?.title ?? importedTitle
    }

    private var activeSourceURLString: String? {
        extractedSource?.sourceURL.absoluteString ?? importedSourceURL
    }

    private var activeSourceDomain: String? {
        if let domain = extractedSource?.domain {
            return domain
        }
        guard let importedSourceURL,
              let host = URL(string: importedSourceURL)?.host else {
            return nil
        }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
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
                            Card {
                                VStack(alignment: .leading, spacing: 10) {
                                    HStack(spacing: 8) {
                                        if let p = generationProgress, p.chunkTotal > 1 {
                                            Text("Generating part \(min(p.chunkDone + 1, p.chunkTotal)) of \(p.chunkTotal)…")
                                                .font(.subheadline.weight(.semibold))
                                        } else if let chunkProgress, chunkProgress.total > 1 {
                                            Text("Generating part \(min(chunkProgress.done + 1, chunkProgress.total)) of \(chunkProgress.total)…")
                                                .font(.subheadline.weight(.semibold))
                                        } else if appState.liveStream.isActive {
                                            Text(appState.liveStream.isPaused ? "Live playback paused" : "Streaming audio live…")
                                                .font(.subheadline.weight(.semibold))
                                        } else {
                                            Text("Generating speech…")
                                                .font(.subheadline.weight(.semibold))
                                        }
                                        Spacer()
                                        Text("\(Int(((generationProgress?.fraction ?? 0) * 100).rounded()))%")
                                            .font(.caption.weight(.semibold).monospacedDigit())
                                            .foregroundStyle(Theme.accent)
                                    }

                                    ProgressView(value: min(1, max(0, generationProgress?.fraction ?? 0)), total: 1)
                                        .tint(Theme.accent)

                                    HStack {
                                        if let p = generationProgress {
                                            if p.fraction >= 0.96 {
                                                Text("Finishing up…")
                                            } else if let eta = p.etaSeconds {
                                                Text(formatETA(eta))
                                            } else {
                                                Text("Estimating time…")
                                            }
                                            Spacer()
                                            let speedSuffix = p.speedRTFx.map { " · \(String(format: "%.1f×", $0)) speed" } ?? ""
                                            Text("\(formatElapsed(p.elapsedSeconds)) elapsed\(speedSuffix)")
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
                                                .frame(maxWidth: .infinity)
                                            }
                                            .buttonStyle(.borderedProminent)
                                            .tint(Theme.accent)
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
                            .transition(.opacity)
                        } else if appState.liveStream.isActive {
                            Card {
                                VStack(alignment: .leading, spacing: 10) {
                                    HStack(spacing: 12) {
                                        WaveformView(isActive: !appState.liveStream.isPaused, barCount: 12)
                                            .frame(width: 48)
                                        Text(appState.liveStream.isPaused ? "Live playback paused" : "Finishing live playback…")
                                            .font(.subheadline.weight(.medium))
                                        Spacer()
                                        Button {
                                            if appState.liveStream.isPaused {
                                                appState.liveStream.resume()
                                            } else {
                                                appState.liveStream.pause()
                                            }
                                        } label: {
                                            Image(systemName: appState.liveStream.isPaused ? "play.fill" : "pause.fill")
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .tint(Theme.accent)
                                        .accessibilityLabel(appState.liveStream.isPaused ? "Resume live playback" : "Pause live playback")
                                        Button("Stop") {
                                            appState.liveStream.stop()
                                        }
                                        .buttonStyle(.bordered)
                                        .tint(Theme.accent)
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
                            .transition(.opacity)
                        }

                        if let generatedURL {
                            resultCard(url: generatedURL)
                                .id("generatedResult")
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }

                        if let noticeMessage {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: "info.circle.fill")
                                    .foregroundStyle(Theme.accent)
                                Text(noticeMessage)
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
                            .background(Theme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                        }

                        if let errorMessage {
                            ErrorBanner(
                                message: errorMessage,
                                actionTitle: retryAction == nil ? nil : "Try again",
                                action: retryAction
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
                // Deferred model load: after first frame, only when Speak is shown.
                if appState.engine.modelState == .notPrepared {
                    Task { await appState.engine.prepare() }
                }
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
                .accessibilityHint(trimmedText.count > TextChunker.maxChunkCharacters ? "Generates long text in parts" : "")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.regularMaterial)
            .transition(.move(edge: .bottom).combined(with: .opacity))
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
                    .accessibilityLabel("Voice expressiveness")
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Voice polish (on save)")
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
                    .accessibilityLabel("Studio voice polish preset")
                }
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
                    let secondVoice = resolvedDialogueVoice
                    Menu {
                        ForEach(PresetVoices.all) { voice in
                            Button {
                                dialogueVoiceKey = voiceKey(for: voice)
                            } label: {
                                if voiceKey(for: voice) == voiceKey(for: secondVoice) {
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
                                        dialogueVoiceKey = voiceKey(for: voice)
                                    } label: {
                                        if voiceKey(for: voice) == voiceKey(for: secondVoice) {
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
                            Text("Second voice: \(secondVoice.name)")
                                .font(.subheadline)
                            Spacer()
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityLabel("Second dialogue voice: \(secondVoice.name)")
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
        return "Generate speech"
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
                            startExtraction(from: urlText)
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
                startExtraction(from: trimmedText)
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.accent)
            .disabled(isExtracting)
        }
        .padding(12)
        .background(Theme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
        .transition(.opacity)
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
                        Label(isImportingDocument ? "Importing…" : "Import", systemImage: "doc.badge.plus")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(Theme.accent)
                    .disabled(isImportingDocument)
                    .accessibilityLabel("Import text from clipboard, file, scan, or URL")
                    if !text.isEmpty {
                        Button("Clear") {
                            generationTask?.cancel()
                            cancelExtraction()
                            importTask?.cancel()
                            importTask = nil
                            activeImportID = nil
                            isImportingDocument = false
                            clearGeneratedResult()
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
                            }
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                    }
                }
                if extractedSource == nil, (importedTitle != nil || activeSourceDomain != nil) {
                    Label(
                        [importedTitle ?? "Shared page", activeSourceDomain].compactMap { $0 }.joined(separator: " · "),
                        systemImage: "safari"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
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
    private var isSpeakPreviewLoaded: Bool {
        appState.player.playingKey == "speak-preview" && appState.player.currentURL == generatedURL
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

    private let previewSpeeds: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0, 3.5, 4.0]

    private func formatTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite && seconds > 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func formatETA(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "Estimating time…" }
        if seconds < 1 { return "Almost done" }
        let rounded = Int(seconds.rounded())
        if rounded < 60 { return "About \(rounded)s left" }
        let mins = rounded / 60
        let secs = rounded % 60
        return secs == 0 ? "About \(mins)m left" : "About \(mins)m \(secs)s left"
    }

    private func formatElapsed(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0s" }
        let rounded = Int(seconds.rounded(.down))
        if rounded < 60 { return "\(rounded)s" }
        return "\(rounded / 60)m \(String(format: "%02d", rounded % 60))s"
    }

    private func rateLabel(_ rate: Float) -> String {
        rate.truncatingRemainder(dividingBy: 1) == 0
            ? String(format: "%.0f×", rate)
            : String(format: "%.2g×", rate)
    }

    /// Starts (or seeks) generated-clip playback at a sentence's position.
    /// Sentence timing is weighted by character count, punctuation, and pauses.
    private func playGenerated(url: URL, fromFraction fraction: Double) {
        let title = generatedSourceTitle ?? "Generated speech · \(generatedVoiceName)"
        if isSpeakPreviewLoaded,
           appState.player.duration > 0 {
            appState.player.seek(to: fraction * appState.player.duration)
            if !appState.player.isPlaying {
                appState.player.resume()
            }
        } else {
            // Duration unknown until loaded; estimate from text length
            // (~14 chars/sec) — AudioPlayer clamps startAt to the real duration.
            let effectiveSpeed = usesVoiceControls ? max(0.5, voiceSpeed) : 1.0
            let estimatedDuration = max(1, Double(generatedText.count) / (14.0 * effectiveSpeed))
            appState.player.play(
                url: url,
                key: "speak-preview",
                title: title,
                startAt: fraction * estimatedDuration,
                text: generatedText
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
                        Text(generatedSourceTitle ?? "Generated with \(generatedVoiceName)")
                            .font(.system(.headline, design: .rounded))
                            .lineLimit(1)
                        Text([generatedVoiceName, generatedSourceDomain].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    WaveformView(
                        isActive: isSpeakPreviewPlaying,
                        barCount: 14
                    )
                    .frame(width: 64)
                }

                TranscriptHighlightView(
                    text: generatedText,
                    progress: sentenceProgress,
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
                        .tint(Theme.accent)
                        .accessibilityLabel("Playback position")
                        HStack {
                            Text(formatTime(resultScrubPosition ?? appState.player.currentTime))
                            Spacer()
                            Text("-" + formatTime(max(0, appState.player.duration - (resultScrubPosition ?? appState.player.currentTime))))
                        }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 8) {
                    Button {
                        appState.player.skip(by: -15)
                    } label: {
                        Image(systemName: "gobackward.15")
                            .font(.title3)
                            .frame(width: 40, height: 40)
                    }
                    .buttonStyle(.bordered)
                    .tint(Theme.accent)
                    .disabled(!isSpeakPreviewLoaded)
                    .accessibilityLabel("Skip back 15 seconds")

                    Button {
                        appState.player.toggle(
                            url: url,
                            key: "speak-preview",
                            title: generatedSourceTitle ?? "Generated speech · \(generatedVoiceName)",
                            subtitle: generatedVoiceName,
                            text: generatedText
                        )
                    } label: {
                        Label(
                            isSpeakPreviewPlaying ? "Pause" : "Play",
                            systemImage: isSpeakPreviewPlaying ? "pause.fill" : "play.fill"
                        )
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)

                    Button {
                        appState.player.skip(by: 15)
                    } label: {
                        Image(systemName: "goforward.15")
                            .font(.title3)
                            .frame(width: 40, height: 40)
                    }
                    .buttonStyle(.bordered)
                    .tint(Theme.accent)
                    .disabled(!isSpeakPreviewLoaded)
                    .accessibilityLabel("Skip forward 15 seconds")

                    Menu {
                        ForEach(previewSpeeds, id: \.self) { speed in
                            Button {
                                appState.player.playbackRate = speed
                            } label: {
                                if abs(appState.player.playbackRate - speed) < 0.01 {
                                    Label(rateLabel(speed), systemImage: "checkmark")
                                } else {
                                    Text(rateLabel(speed))
                                }
                            }
                        }
                    } label: {
                        Text(rateLabel(appState.player.playbackRate))
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .frame(width: 44, height: 40)
                    }
                    .buttonStyle(.bordered)
                    .tint(Theme.accent)
                    .accessibilityLabel("Playback speed \(rateLabel(appState.player.playbackRate))")

                    Button {
                        if !isSpeakPreviewLoaded {
                            appState.player.play(
                                url: url,
                                key: "speak-preview",
                                title: generatedSourceTitle ?? "Generated speech · \(generatedVoiceName)",
                                subtitle: generatedVoiceName,
                                text: generatedText
                            )
                        }
                        appState.presentPlayer = true
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 40, height: 40)
                    }
                    .buttonStyle(.bordered)
                    .tint(Theme.accent)
                    .accessibilityLabel("Open full player")
                }

                HStack(spacing: 10) {
                    Button {
                        saveToLibrary(url: url)
                    } label: {
                        if isSavingToLibrary {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Saving…")
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                        } else {
                            Label(savedToLibrary ? "Saved offline" : "Save offline", systemImage: savedToLibrary ? "checkmark.circle.fill" : "arrow.down.circle.fill")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                        }
                    }
                    .buttonStyle(.bordered)
                    .tint(Theme.accent)
                    .disabled(savedToLibrary || isSavingToLibrary)

                    ShareLink(item: url) {
                        Label("Share", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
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
                    } : nil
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
            // File copy/move and optional disclosure watermarking run off the main actor.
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
            // Clear only the old file/state; don't interrupt live tail playback from this run.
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
        guard !savedToLibrary && !isSavingToLibrary else { return }
        isSavingToLibrary = true
        let textSnapshot = generatedText
        let voiceNameSnapshot = generatedVoiceName
        let voiceIDSnapshot = generatedVoiceID
        let voicePresetIDSnapshot = generatedVoicePresetID
        let sourceURLSnapshot = generatedSourceURL
        let sourceTitleSnapshot = generatedSourceTitle
        Task { @MainActor in
            defer { isSavingToLibrary = false }
            do {
                let clip = try await appState.libraryStore.addAsync(
                    wavFileURL: url,
                    text: textSnapshot,
                    voiceName: voiceNameSnapshot,
                    voiceID: voiceIDSnapshot,
                    voicePresetID: voicePresetIDSnapshot,
                    sourceURL: sourceURLSnapshot,
                    sourceTitle: sourceTitleSnapshot,
                    preferredRate: nil
                )
                savedToLibrary = true
                if LibraryAudioFormat.preferred == .m4a {
                    do {
                        try await appState.convertClipToM4A(clip)
                    } catch {
                        let message = "Saved as WAV, but M4A conversion failed: \(error.localizedDescription)"
                        retryAction = nil
                        errorMessage = message
                        TTSEngine.logError(message)
                    }
                }
            } catch {
                retryAction = nil
                errorMessage = "Could not save to library: \(error.localizedDescription)"
            }
        }
    }
}

