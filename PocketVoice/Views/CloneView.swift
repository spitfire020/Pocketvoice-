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
    @State private var showRedoConfirm = false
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
                        PageHeader(eyebrow: "PocketVoice · Step \(currentStep + 1) of 3",
                                   title: "Clone voice", showAppearanceToggle: true)
                        Text("Read once. Listen anywhere.")
                            .font(.system(.title3, design: .serif))
                            .foregroundStyle(Theme.textSecondary)

                        if let lastCreatedVoiceName {
                            successCard(voiceName: lastCreatedVoiceName)
                        }
                        if let errorMessage {
                            ErrorBanner(message: errorMessage)
                        }
                        if let recorderError = recorder.errorMessage {
                            ErrorBanner(message: recorderError)
                        }
                        ModelStatusView()
                        captureCard
                        transportRow
                        checklistCard

                        if sampleURL != nil {
                            detailsCard
                        } else {
                            continueButton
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
            .onChange(of: appState.selectedTab) { _, tab in
                if tab != .clone && recorder.isRecording {
                    _ = recorder.stopRecording()
                }
            }
            .onDisappear {
                if recorder.isRecording {
                    _ = recorder.stopRecording()
                }
            }
            .confirmationDialog(
                "Discard this take?",
                isPresented: $showRedoConfirm,
                titleVisibility: .visible
            ) {
                Button("Discard and record again", role: .destructive) {
                    Task { await redo() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Your current sample recording will be deleted.")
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
                    .foregroundStyle(Theme.textPrimary)
                Text("Selected privately on-device, ready on Home.")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            Button {
                appState.selectedTab = .speak
            } label: {
                Text("Go to Home")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.backgroundColor)
                    .padding(.horizontal, 14)
                    .frame(minHeight: Theme.minTouchTarget)
                    .background(Theme.textPrimary, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .background(success.opacity(colorScheme == .dark ? 0.14 : 0.09), in: shape)
        .overlay(shape.strokeBorder(success.opacity(0.26), lineWidth: 0.8))
    }

    /// Recording card from the corrected mockup: status + timer,
    /// amber/grey waveform, script line.
    private var captureCard: some View {
        let displayedTime = recorder.isRecording
            ? recorder.elapsed
            : min(sampleDuration ?? 0, AudioRecorder.maxDuration)
        let fraction = min(max(displayedTime / AudioRecorder.maxDuration, 0), 1)
        return Card(style: .standard, padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(recorder.isRecording ? "RECORDING" : sampleURL != nil ? "SAMPLE READY" : "READY")
                        .font(.caption2.weight(.bold)).tracking(1.1)
                        .foregroundStyle(Theme.accentText)
                    Spacer()
                    Text("\(PocketFormatters.time(displayedTime)) / \(PocketFormatters.time(AudioRecorder.maxDuration))")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                }
                cloneWaveform(fraction: fraction)
                Text("Read this aloud:")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textSecondary)
                Text("“\(suggestedScript)”")
                    .font(.system(.body, design: .serif).italic())
                    .foregroundStyle(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                if recorder.isRecording {
                    Text(recorder.elapsed < 5 ? "Keep going…" : "Great length — tap stop when ready.")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(recorder.elapsed < 5 ? Theme.textSecondary : Theme.accentText)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(recorder.isRecording
            ? "Recording, \(PocketFormatters.time(displayedTime)) of \(PocketFormatters.time(AudioRecorder.maxDuration))"
            : "Voice sample capture")
    }

    private func cloneWaveform(fraction: Double) -> some View {
        let heights: [CGFloat] = [18, 34, 52, 28, 64, 44, 72, 38, 58, 26, 66, 48,
                                  30, 70, 42, 56, 24, 62, 36, 68, 46, 32, 60, 40,
                                  54, 28, 64, 44, 34, 58, 26, 50]
        return HStack(alignment: .center, spacing: 3) {
            ForEach(Array(heights.enumerated()), id: \.offset) { index, height in
                Capsule()
                    .fill(fraction > 0 && Double(index) / Double(heights.count) < fraction
                          ? Theme.accentColor : Theme.textSecondary.opacity(0.35))
                    .frame(width: 3.5, height: height)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 76)
        .accessibilityHidden(true)
    }

    /// Redo · big rust stop/record · Preview, as in the mockup.
    private var transportRow: some View {
        HStack(alignment: .center) {
            Button {
                if !recorder.isRecording && sampleURL != nil {
                    showRedoConfirm = true
                } else {
                    Task { await redo() }
                }
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.body.weight(.semibold))
                    Text("Redo").font(.caption2)
                }
                .foregroundStyle(Theme.textPrimary)
                .frame(width: 64, height: 56)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(isCloning || (sampleURL == nil && !recorder.isRecording))
            .opacity(sampleURL == nil && !recorder.isRecording ? 0.4 : 1)
            .accessibilityLabel("Redo recording")
            .accessibilityHint("Discards the current take and starts recording again")

            Spacer()

            Button {
                Task { await toggleRecording() }
            } label: {
                ZStack {
                    Circle()
                        .fill(Theme.recordColor)
                        .frame(width: 72, height: 72)
                    if recorder.isRecording {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Theme.onCover)
                            .frame(width: 24, height: 24)
                    } else {
                        Image(systemName: "mic.fill")
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(Theme.onCover)
                    }
                }
                .contentShape(Circle())
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(isCloning)
            .sensoryFeedback(.impact(weight: .medium), trigger: recorder.isRecording)
            .accessibilityLabel(recorder.isRecording ? "Stop recording" : "Start recording")

            Spacer()

            Button {
                if let sampleURL {
                    appState.player.toggle(url: sampleURL, key: "clone-preview", title: "Reference sample")
                }
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: appState.player.isPlaying && appState.player.playingKey == "clone-preview"
                          ? "stop.fill" : "play.fill")
                        .font(.body.weight(.semibold))
                    Text("Preview").font(.caption2)
                }
                .foregroundStyle(sampleURL == nil ? Theme.textSecondary : Theme.textPrimary)
                .frame(width: 64, height: 56)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(sampleURL == nil || recorder.isRecording || isCloning)
            .accessibilityLabel("Preview reference sample")
        }
        .padding(.horizontal, 8)
    }

    private func redo() async {
        if recorder.isRecording {
            _ = recorder.stopRecording()
        }
        if appState.player.playingKey == "clone-preview" {
            appState.player.stop()
        }
        if let sampleURL {
            try? FileManager.default.removeItem(at: sampleURL)
        }
        sampleURL = nil
        appState.activeCloneURL = nil
        sampleDuration = nil
        sampleName = ""
        hasConsent = false
        quality = nil
        isAnalysing = false
        lastCreatedVoiceName = nil
        recorder.reset()
        await toggleRecording()
    }

    private var checklistCard: some View {
        Card(style: .standard, padding: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Before you clone")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(Theme.textPrimary)
                checklistRow("Your voice, your consent")
                checklistRow("On-device · delete anytime")
                checklistRow("Quality check before saving")
                Button {
                    isImporting = true
                } label: {
                    Label("Import audio file (WAV, MP3, M4A)", systemImage: "square.and.arrow.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.accentText)
                        .frame(minHeight: Theme.minTouchTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(recorder.isRecording || isCloning)
                .accessibilityLabel("Import audio file")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func checklistRow(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark")
                .font(.caption2.weight(.bold))
                .foregroundStyle(Theme.textSecondary)
                .accessibilityHidden(true)
            Text(text)
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private var continueButton: some View {
        Button {
            Task { await toggleRecording() }
        } label: {
            Text(recorder.isRecording ? "Stop  →" : "Continue  →")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.backgroundColor)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 52)
                .background(Theme.textPrimary, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(isCloning)
        .accessibilityLabel(recorder.isRecording ? "Stop recording" : "Start recording to continue")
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
                                .foregroundStyle(sampleDuration >= 5 && sampleDuration <= 10.5 ? Theme.accentText : Theme.textSecondary)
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
                    .paperField()
                    .accessibilityLabel("Voice name")

                if isAnalysing {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Checking sample quality…")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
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
                        .foregroundStyle(Theme.textSecondary)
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
                    title: isCloning ? "Cloning on-device…" : "Create voice",
                    systemImage: "person.wave.2.fill",
                    isLoading: isCloning,
                    isEnabled: canSave
                ) {
                    Task { await saveClone() }
                }
                .accessibilityLabel("Create cloned voice and continue")

                if isCloning {
                    Text("First clone downloads the voice encoder on-device — keep PocketVoice open.")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                } else if let reason = disabledReason {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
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
            await recorder.startRecording()
            if recorder.isRecording {
                hasConsent = false
                quality = nil
            }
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
        guard !isCloning else { return }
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
