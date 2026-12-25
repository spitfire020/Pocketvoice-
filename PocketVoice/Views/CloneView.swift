import SwiftUI
import UniformTypeIdentifiers

struct CloneView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @State private var recorder = AudioRecorder()

    @State private var sampleURL: URL?
    @State private var sampleDuration: TimeInterval?
    @State private var sampleName = ""
    @State private var voiceName = ""
    @State private var hasConsent = false
    @State private var quality: CloneSafety.QualityReport?
    @State private var isImporting = false
    @State private var isCloning = false
    @State private var isAnalysing = false
    @State private var errorMessage: String?
    @State private var lastCreatedVoiceName: String?
    @FocusState private var isKeyboardFocused: Bool

    private let suggestedScript = """
    The morning light came through the window as I made a cup of tea. \
    Outside, the street was quiet, and somewhere in the distance a train \
    was passing.
    """

    private var durationIsUsable: Bool {
        guard let sampleDuration else { return false }
        return sampleDuration >= 3
    }

    private var canSave: Bool {
        sampleURL != nil
            && durationIsUsable
            && !voiceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && hasConsent
            && (quality?.isUsable ?? false)
            && !isAnalysing
            && !isCloning
            && !recorder.isRecording
    }

    private var currentStep: Int {
        if canSave || isCloning { return 2 }
        if sampleURL != nil { return 1 }
        return 0
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        PageHeader(eyebrow: "PocketVoice", title: "Clone")
                        Text("Record or import 5–10 seconds of clear speech. Your sample never leaves this phone.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)

                        StepIndicator(steps: ["Capture", "Check", "Save"], currentIndex: currentStep)
                            .padding(.vertical, 4)

                        ModelStatusView()
                        captureCard

                        if sampleURL != nil {
                            detailsCard
                        }

                        if let lastCreatedVoiceName {
                            successCard(voiceName: lastCreatedVoiceName)
                        }
                        if let errorMessage {
                            ErrorBanner(message: errorMessage)
                        }
                        if let recorderError = recorder.errorMessage {
                            ErrorBanner(message: recorderError)
                        }
                    }
                    .padding(.horizontal, Theme.screenMargin)
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                    .animation(.spring(response: 0.35, dampingFraction: 0.85), value: sampleURL)
                    .animation(.easeInOut(duration: 0.2), value: currentStep)
                }
            }
            .navigationTitle("Clone")
            .toolbar(.hidden, for: .navigationBar)
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { isKeyboardFocused = false }
                }
            }
            .onAppear {
                recorder.onActiveURLChange = { url in
                    appState.activeRecordingURL = url
                }
                recorder.onAutoStop = { url, duration in
                    replaceSample(url: url, duration: duration, name: "Recorded sample", isImported: false)
                }
            }
            .fileImporter(
                isPresented: $isImporting,
                allowedContentTypes: [.audio],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let picked = urls.first else { return }
                    let accessed = picked.startAccessingSecurityScopedResource()
                    Task { await handlePickedImport(picked, accessed: accessed) }
                case .failure(let error):
                    errorMessage = "Import failed: \(TTSEngine.friendlyMessage(for: error))"
                    TTSEngine.logError(errorMessage ?? error.localizedDescription)
                }
            }
        }
    }

    private func successCard(voiceName: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
        let success = Theme.success(for: colorScheme)
        return HStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
                .font(.title2)
                .foregroundStyle(success)
            VStack(alignment: .leading, spacing: 2) {
                Text("“\(voiceName)” is ready")
                    .font(.subheadline.weight(.bold))
                Text("Selected privately on-device in Speak.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                appState.selectedTab = .speak
            } label: {
                Text("Speak")
                    .foregroundStyle(Theme.palette.primaryButtonForeground(for: colorScheme))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .tint(Theme.adaptiveAccent(for: colorScheme))
        }
        .padding(14)
        .background(success.opacity(colorScheme == .dark ? 0.14 : 0.09), in: shape)
        .overlay(shape.strokeBorder(success.opacity(0.26), lineWidth: 0.8))
    }

    private var captureCard: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        let shape = RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
        return Card(style: .hero) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    SectionTitle(
                        title: sampleURL == nil ? "Capture a voice sample" : "Re-record or replace",
                        subtitle: "Quiet room · phone 20–30 cm away · natural pace."
                    )
                    Spacer()
                    if recorder.isRecording {
                        StatusPill(title: "REC", systemImage: "record.circle", tint: Theme.danger)
                    }
                }

                Text("“\(suggestedScript)”")
                    .font(.system(.subheadline, design: .serif))
                    .italic()
                    .foregroundStyle(.secondary)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.palette.surface(for: .subtle, scheme: colorScheme), in: shape)
                    .overlay(shape.strokeBorder(Theme.hairlineBorder(for: .subtle, scheme: colorScheme), lineWidth: 0.6))

                WaveformView(isActive: recorder.isRecording, color: recorder.isRecording ? Theme.danger : nil, level: recorder.level)
                    .frame(maxWidth: .infinity)

                let displayedTime = recorder.isRecording ? recorder.elapsed : min(sampleDuration ?? 0, AudioRecorder.maxDuration)
                HStack {
                    Text(PocketFormatters.time(displayedTime))
                        .font(.title3.monospacedDigit().weight(.bold))
                    Text("/ 0:10")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if recorder.isRecording {
                        StatusPill(
                            title: recorder.elapsed < 5 ? "Keep going…" : "Great length",
                            systemImage: recorder.elapsed < 5 ? "hourglass" : "checkmark",
                            tint: recorder.elapsed < 5 ? Theme.textSecondary : Theme.accentColor
                        )
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Recording time \(PocketFormatters.time(displayedTime)) of 10 seconds")

                Button {
                    Task { await toggleRecording() }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: recorder.isRecording ? "stop.fill" : "mic.fill")
                            .font(.subheadline.weight(.semibold))
                        Text(recorder.isRecording ? "Stop recording" : "Start recording")
                            .font(.headline.weight(.semibold))
                    }
                    .foregroundStyle(isCloning ? Color.secondary : (recorder.isRecording ? Color.white : Theme.palette.primaryButtonForeground(for: colorScheme)))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(
                        isCloning
                            ? AnyShapeStyle(Theme.elevatedColor)
                            : (recorder.isRecording
                                ? AnyShapeStyle(Theme.danger)
                                : AnyShapeStyle(Theme.accentColor)),
                        in: shape
                    )

                }
                .buttonStyle(PressableButtonStyle())
                .disabled(isCloning)
                .sensoryFeedback(.impact(weight: .medium), trigger: recorder.isRecording)
                .accessibilityLabel(recorder.isRecording ? "Stop recording" : "Start recording")

                HStack {
                    Spacer()
                    Button {
                        isImporting = true
                    } label: {
                        Label("Import audio file (WAV, MP3, M4A)", systemImage: "square.and.arrow.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(accent)
                            .padding(.vertical, 4)
                    }
                    .disabled(recorder.isRecording || isCloning)
                    Spacer()
                }
            }
        }
    }

    private var detailsCard: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        let success = Theme.success(for: colorScheme)
        let trimmedName = voiceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let shape = RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)

        return Card(style: .hero) {
            VStack(alignment: .leading, spacing: 14) {
                SectionTitle(title: "Review & save")

                HStack(spacing: 12) {
                    VoiceAvatar(
                        name: trimmedName,
                        size: 46,
                        isCloned: true,
                        isPlaceholder: trimmedName.isEmpty
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(sampleName.isEmpty ? "Reference sample" : sampleName)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        if let sampleDuration {
                            Text(durationDescription(for: sampleDuration))
                                .font(.caption)
                                .foregroundStyle(sampleDuration >= 5 && sampleDuration <= 10.5 ? Color.secondary : Theme.textSecondary)
                        }
                    }
                    Spacer()
                    if let sampleURL {
                        Button {
                            appState.player.toggle(url: sampleURL, key: "clone-preview", title: "Reference sample")
                        } label: {
                            Image(systemName: appState.player.isPlaying && appState.player.playingKey == "clone-preview"
                                  ? "stop.circle.fill" : "play.circle.fill")
                                .font(.title)
                                .foregroundStyle(accent)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .disabled(recorder.isRecording || isCloning)
                        .accessibilityLabel("Preview reference sample")
                    }
                }

                TextField("Name this voice (e.g. Alex)", text: $voiceName)
                    .focused($isKeyboardFocused)
                    .submitLabel(.done)
                    .onSubmit { isKeyboardFocused = false }
                    .padding(12)
                    .background(Theme.palette.surface(for: .subtle, scheme: colorScheme), in: shape)
                    .overlay(shape.strokeBorder(Theme.hairlineBorder(for: .subtle, scheme: colorScheme), lineWidth: 0.6))
                    .accessibilityLabel("Voice name")

                if isAnalysing {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Checking sample quality…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if let quality {
                    Label(quality.summary, systemImage: quality.isUsable ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(quality.isUsable ? success : Theme.danger)
                } else if sampleURL != nil {
                    Label("This sample couldn't be analysed. Try recording again or choosing another WAV, MP3, or M4A file.", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Please confirm: “\(CloneSafety.consentPhrase)”")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Toggle(isOn: $hasConsent) {
                        Text("I confirm the consent statement above")
                            .font(.subheadline.weight(.medium))
                    }
                    .tint(accent)
                    .disabled(isCloning)
                    .accessibilityLabel("Consent: this is my voice or I have permission to clone it")
                }
                .padding(12)
                .background(Theme.palette.surface(for: .subtle, scheme: colorScheme), in: shape)
                .overlay(
                    shape.strokeBorder(
                        hasConsent
                            ? AnyShapeStyle(success.opacity(0.32))
                            : AnyShapeStyle(Theme.hairlineBorder(for: .subtle, scheme: colorScheme)),
                        lineWidth: 0.7
                    )
                )

                PrimaryButton(
                    title: isCloning ? "Cloning on-device…" : "Create cloned voice",
                    systemImage: "person.wave.2.fill",
                    isLoading: isCloning,
                    isEnabled: canSave
                ) {
                    Task { await saveClone() }
                }
                .accessibilityLabel("Create cloned voice")

                if isCloning {
                    Text("First clone downloads the voice encoder on-device — keep PocketVoice open.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let reason = disabledReason {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var disabledReason: String? {
        if recorder.isRecording { return "Stop recording before creating the cloned voice." }
        if isAnalysing { return "Waiting for sample quality check…" }
        if !durationIsUsable { return "Record or import at least 3 seconds of clear speech." }
        if quality == nil || quality?.isUsable == false { return "Fix the sample quality issue above before cloning." }
        if voiceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Enter a name for this voice." }
        if !hasConsent { return "Consent is required before a voice can be cloned." }
        return nil
    }

    // MARK: - Actions

    private static let maxImportBytes = 50_000_000

    private func durationDescription(for duration: TimeInterval) -> String {
        if duration < 3 {
            return "\(PocketFormatters.time(duration)) · too short (need at least 3 s)"
        }
        if duration < 5 {
            return "\(PocketFormatters.time(duration)) · short — aim for 5–10 s"
        }
        if duration > 10.5 {
            return "\(PocketFormatters.time(duration)) · first 10 s will be used"
        }
        return "\(PocketFormatters.time(duration)) · great length"
    }

    private func replaceSample(url: URL, duration: TimeInterval?, name: String, isImported: Bool) {
        if appState.player.playingKey == "clone-preview" {
            appState.player.stop()
        }
        if let previous = sampleURL, previous != url {
            try? FileManager.default.removeItem(at: previous)
        }
        sampleURL = url
        appState.activeCloneURL = url
        sampleDuration = duration
        sampleName = name
        hasConsent = false
        quality = nil
        lastCreatedVoiceName = nil
        isAnalysing = true
        let targetURL = url
        Task {
            let report = await Task.detached(priority: .userInitiated) {
                CloneSafety.analyse(url: targetURL)
            }.value
            guard sampleURL == targetURL else { return }
            quality = report
            isAnalysing = false
        }
        if isImported && duration == nil {
            errorMessage = "That file's duration couldn't be read. Try a WAV, MP3, or M4A file."
        }
    }

    private func toggleRecording() async {
        errorMessage = nil
        lastCreatedVoiceName = nil
        if recorder.isRecording {
            if let result = recorder.stopRecording() {
                replaceSample(url: result.url, duration: result.duration, name: "Recorded sample", isImported: false)
            }
        } else {
            if appState.player.playingKey == "clone-preview" || appState.player.isPlaying {
                appState.player.stop()
            }
            if appState.liveStream.isActive {
                appState.liveStream.stop()
            }
            hasConsent = false
            quality = nil
            await recorder.startRecording()
        }
    }

    private func handlePickedImport(_ picked: URL, accessed: Bool) async {
        errorMessage = nil
        lastCreatedVoiceName = nil
        defer { if accessed { picked.stopAccessingSecurityScopedResource() } }
        let copy = FileManager.default.temporaryDirectory
            .appendingPathComponent("import-\(UUID().uuidString).\(picked.pathExtension.isEmpty ? "wav" : picked.pathExtension)")
        do {
            if let size = (try? picked.resourceValues(forKeys: [.fileSizeKey]).fileSize),
               size > Self.maxImportBytes {
                errorMessage = "That audio file is too large (maximum 50 MB). Trim it to ~10 seconds first."
                return
            }
            try FileManager.default.copyItem(at: picked, to: copy)
            if let size = (try? copy.resourceValues(forKeys: [.fileSizeKey]).fileSize),
               size > Self.maxImportBytes {
                try? FileManager.default.removeItem(at: copy)
                errorMessage = "That audio file is too large (maximum 50 MB). Trim it to ~10 seconds first."
                return
            }
            let duration = await audioDuration(of: copy)
            guard let duration else {
                try? FileManager.default.removeItem(at: copy)
                errorMessage = "That file's duration couldn't be read. Try a WAV, MP3, or M4A file."
                return
            }
            replaceSample(url: copy, duration: duration, name: picked.lastPathComponent, isImported: true)
        } catch {
            try? FileManager.default.removeItem(at: copy)
            errorMessage = "Import failed: \(TTSEngine.friendlyMessage(for: error))"
            TTSEngine.logError(errorMessage ?? error.localizedDescription)
        }
    }

    private func saveClone() async {
        guard let clonedSampleURL = sampleURL else { return }
        let trimmedName = voiceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }
        errorMessage = nil
        lastCreatedVoiceName = nil
        isCloning = true
        defer { isCloning = false }

        let id = UUID()
        let referenceFilename = "\(id.uuidString)-reference.\(clonedSampleURL.pathExtension.isEmpty ? "wav" : clonedSampleURL.pathExtension)"
        let voiceDataFilename = "\(id.uuidString)-voice.bin"
        let referenceDestination = AppDirectories.voices.appendingPathComponent(referenceFilename)
        let voiceDataDestination = AppDirectories.voices.appendingPathComponent(voiceDataFilename)

        do {
            AppDirectories.ensureCreated()
            try FileManager.default.copyItem(at: clonedSampleURL, to: referenceDestination)
            try await appState.engine.cloneVoice(
                referenceURL: referenceDestination,
                savingTo: voiceDataDestination
            )
            let voice = VoiceProfile(
                id: id,
                name: trimmedName,
                kind: .cloned,
                presetID: nil,
                referenceFilename: referenceFilename,
                voiceDataFilename: voiceDataFilename,
                createdAt: Date()
            )
            appState.voiceStore.add(voice)
            appState.select(voice)
            lastCreatedVoiceName = voice.name
            if self.sampleURL == clonedSampleURL {
                if appState.player.playingKey == "clone-preview" {
                    appState.player.stop()
                }
                if clonedSampleURL != recorder.recordedURL {
                    try? FileManager.default.removeItem(at: clonedSampleURL)
                }
                self.sampleURL = nil
                appState.activeCloneURL = nil
                sampleDuration = nil
                sampleName = ""
                voiceName = ""
                hasConsent = false
                quality = nil
                if !recorder.isRecording {
                    recorder.reset()
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: referenceDestination)
            try? FileManager.default.removeItem(at: voiceDataDestination)
            errorMessage = "Cloning failed: \(TTSEngine.friendlyMessage(for: error))"
            TTSEngine.logError(errorMessage ?? error.localizedDescription)
        }
    }
}
