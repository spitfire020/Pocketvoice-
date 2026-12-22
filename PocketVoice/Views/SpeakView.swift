import SwiftUI
import UniformTypeIdentifiers

struct SpeakView: View {
    @EnvironmentObject private var appState: AppState

    @State private var text = ""
    @State private var urlText = ""
    @State private var showURLField = false
    @State private var isExtracting = false
    @State private var extractedSource: ExtractedArticle?
    @State private var isGenerating = false
    @State private var chunkProgress: (done: Int, total: Int)?
    @State private var generatedURL: URL?
    @State private var generatedText = ""
    @State private var generatedVoiceName = ""
    @State private var savedToLibrary = false
    @State private var errorMessage: String?
    @State private var isImportingText = false

    private let maxCharacters = ArticleExtractor.maxCharacters

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        header
                        ModelStatusView()
                        voiceCard
                        urlSection
                        editorCard

                        if ArticleExtractor.looksLikeSingleURL(text) && extractedSource == nil {
                            extractSuggestion
                        }

                        PrimaryButton(
                            title: generateButtonTitle,
                            systemImage: "waveform",
                            isLoading: isGenerating,
                            isEnabled: !trimmedText.isEmpty && text.count <= maxCharacters
                        ) {
                            Task { await generate() }
                        }
                        .accessibilityLabel(isGenerating ? "Generating speech" : "Generate speech")

                        if let chunkProgress, chunkProgress.total > 1, isGenerating {
                            VStack(alignment: .leading, spacing: 6) {
                                ProgressView(
                                    value: Double(chunkProgress.done),
                                    total: Double(chunkProgress.total)
                                )
                                .tint(Theme.accent)
                                Text("Generating part \(min(chunkProgress.done + 1, chunkProgress.total)) of \(chunkProgress.total)…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .transition(.opacity)
                        }

                        if let generatedURL {
                            resultCard(url: generatedURL)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }

                        if let errorMessage {
                            ErrorBanner(message: errorMessage)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
                    .padding(.bottom, 96)
                    .animation(.spring(response: 0.35, dampingFraction: 0.85), value: generatedURL)
                    .animation(.easeInOut(duration: 0.25), value: isGenerating)
                }
            }
            .navigationTitle("Speak")
            .navigationBarTitleDisplayMode(.large)
            .fileImporter(
                isPresented: $isImportingText,
                allowedContentTypes: [.plainText, .text],
                allowsMultipleSelection: false
            ) { result in
                handleTextImport(result)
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
            let accessed = picked.startAccessingSecurityScopedResource()
            defer { if accessed { picked.stopAccessingSecurityScopedResource() } }
            do {
                var content = try String(contentsOf: picked, encoding: .utf8)
                if content.count > maxCharacters {
                    content = String(content.prefix(maxCharacters))
                }
                withAnimation {
                    text = content
                    extractedSource = nil
                    generatedURL = nil
                    savedToLibrary = false
                }
            } catch {
                errorMessage = "Couldn't read that file as text: \(error.localizedDescription)"
            }
        case .failure(let error):
            errorMessage = "Import failed: \(error.localizedDescription)"
        }
    }

    private var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var generateButtonTitle: String {
        if isGenerating { return "Generating…" }
        return text.count > TextChunker.maxChunkCharacters ? "Generate long-form speech" : "Generate speech"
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
                        TextField("https://example.com/article", text: $urlText)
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
        defer { isExtracting = false }
        do {
            let article = try await ArticleExtractor.extract(from: raw)
            withAnimation {
                text = article.text
                extractedSource = article
                generatedURL = nil
                savedToLibrary = false
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Editor

    private var editorCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    SectionTitle(title: "Text")
                    Spacer()
                    Button {
                        isImportingText = true
                    } label: {
                        Label("Import .txt / .md", systemImage: "doc.badge.plus")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(Theme.accent)
                    .accessibilityLabel("Import text from a file")
                    if !text.isEmpty {
                        Button("Clear") {
                            withAnimation {
                                text = ""
                                extractedSource = nil
                                generatedURL = nil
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
                    }
                    TextEditor(text: $text)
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

    // MARK: - Result

    private func resultCard(url: URL) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    VoiceAvatar(name: generatedVoiceName, size: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Generated with \(generatedVoiceName)")
                            .font(.system(.headline, design: .rounded))
                        if let extractedSource {
                            Text(extractedSource.domain)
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
                Text(generatedText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(4)

                HStack(spacing: 10) {
                    Button {
                        appState.player.toggle(
                            url: url,
                            key: "speak-preview",
                            title: extractedSource?.title ?? "Generated speech · \(generatedVoiceName)"
                        )
                    } label: {
                        Label(
                            appState.player.isPlaying && appState.player.playingKey == "speak-preview"
                                ? "Stop" : "Play",
                            systemImage: appState.player.isPlaying && appState.player.playingKey == "speak-preview"
                                ? "stop.fill" : "play.fill"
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

    private func generate() async {
        errorMessage = nil
        savedToLibrary = false
        isGenerating = true
        chunkProgress = nil
        defer {
            isGenerating = false
            chunkProgress = nil
        }

        let voice = appState.selectedVoice
        do {
            let wavData = try await appState.engine.synthesizeLong(text: trimmedText, voice: voice) { done, total in
                Task { @MainActor in
                    chunkProgress = (done, total)
                }
            }
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("pocketvoice-\(UUID().uuidString).wav")
            try wavData.write(to: url, options: .atomic)
            generatedURL = url
            generatedText = trimmedText
            generatedVoiceName = voice.name
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func saveToLibrary(url: URL) {
        do {
            let wavData = try Data(contentsOf: url)
            try appState.libraryStore.add(
                wavData: wavData,
                text: generatedText,
                voiceName: generatedVoiceName,
                sourceURL: extractedSource?.sourceURL.absoluteString,
                sourceTitle: extractedSource?.title
            )
            savedToLibrary = true
        } catch {
            errorMessage = "Could not save to library: \(error.localizedDescription)"
        }
    }
}
