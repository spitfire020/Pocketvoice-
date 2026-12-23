import SwiftUI
import UniformTypeIdentifiers

struct CloneView: View {
    @Environment(AppState.self) private var appState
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
    @State private var successMessage: String?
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

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        header
                        ModelStatusView()
                        recordCard
                        importCard
                        if sampleURL != nil {
                            detailsCard
                        }
                        if let successMessage {
                            Label(successMessage, systemImage: "checkmark.circle.fill")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.green)
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.green.opacity(0.10), in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                        }
                        if let errorMessage {
                            ErrorBanner(message: errorMessage)
                        }
                        if let recorderError = recorder.errorMessage {
                            ErrorBanner(message: recorderError)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
                    .padding(.bottom, 24)
                    .animation(.spring(response: 0.35, dampingFraction: 0.85), value: sampleURL)
                }
            }
            .navigationTitle("Clone").scrollDismissesKeyboard(.interactively).toolbar { ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done") { isKeyboardFocused = false } } }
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

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Clone a voice")
                .font(.system(.title2, design: .rounded).weight(.bold))
            Text("Record or import 5–10 seconds of clean speech (longer clips use the first 10 s). Cloning happens on this phone — the sample never leaves it.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private var recordCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 14) {
                SectionTitle(
                    title: "Record a sample",
                    subtitle: "Quiet room, phone 20–30 cm away, natural pace."
                )

                Text("“\(suggestedScript)”")
                    .font(.subheadline)
                    .italic()
                    .foregroundStyle(.secondary)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))

                WaveformView(isActive: recorder.isRecording, color: .red, level: recorder.level)
                    .frame(maxWidth: .infinity)

                let displayedTime = recorder.isRecording ? recorder.elapsed : min(sampleDuration ?? 0, AudioRecorder.maxDuration)
                HStack {
                    Text(timeString(displayedTime))
                        .font(.title3.monospacedDigit().weight(.semibold))
                    Text("/ 0:10")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if recorder.isRecording {
                        Text(recorder.elapsed < 5 ? "Keep going…" : "Good length")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(recorder.elapsed < 5 ? .orange : .green)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Recording time \(timeString(displayedTime)) of 10 seconds")

                Button {
                    Task { await toggleRecording() }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: recorder.isRecording ? "stop.fill" : "mic.fill")
                        Text(recorder.isRecording ? "Stop recording" : "Start recording")
                            .font(.headline)
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(
                        isCloning
                            ? AnyShapeStyle(Color(.tertiarySystemFill))
                            : (recorder.isRecording
                                ? AnyShapeStyle(Color.red.gradient)
                                : AnyShapeStyle(Theme.gradient)),
                        in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
                    )
                }
                .buttonStyle(PressableButtonStyle())
                .disabled(isCloning)
                .sensoryFeedback(.impact(weight: .medium), trigger: recorder.isRecording)
                .accessibilityLabel(recorder.isRecording ? "Stop recording" : "Start recording")
            }
        }
    }

    private var importCard: some View {
        Card {
            HStack(spacing: 12) {
                Image(systemName: "square.and.arrow.down.fill")
                    .font(.title3)
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(Theme.gradient, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Import audio")
                        .font(.system(.headline, design: .rounded))
                    Text("WAV, MP3, M4A and other formats (first 10 s used).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Choose file") {
                    isImporting = true
                }
                .buttonStyle(.bordered)
                .tint(Theme.accent)
                .disabled(recorder.isRecording || isCloning)
            }
        }
    }

    private var detailsCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 14) {
                SectionTitle(title: "Your cloned voice")

                HStack(spacing: 12) {
                    VoiceAvatar(name: voiceName.isEmpty ? "My Voice" : voiceName, isCloned: true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(sampleName.isEmpty ? "Reference sample" : sampleName)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        if let sampleDuration {
                            Text(durationDescription(for: sampleDuration))
                                .font(.caption)
                                .foregroundStyle(sampleDuration >= 5 && sampleDuration <= 10.5 ? Color.secondary : Color.orange)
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
                                .foregroundStyle(Theme.accent)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .disabled(recorder.isRecording || isCloning)
                        .accessibilityLabel("Preview reference sample")
                    }
                }

                TextField("Name this voice (e.g. My Voice)", text: $voiceName).focused($isKeyboardFocused)
                    .padding(12)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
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
                        .font(.caption).foregroundStyle(quality.isUsable ? .green : .orange)
                } else if sampleURL != nil {
                    Label("This sample couldn't be analysed. Try recording again or choosing another WAV, MP3, or M4A file.", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange)
                }
                Text("Please read aloud / confirm: \u{201C}\(CloneSafety.consentPhrase)\u{201D}")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle(isOn: $hasConsent) {
                    Text("I confirm the consent statement above")
                        .font(.subheadline)
                }
                .tint(Theme.accent)
                .disabled(isCloning)
                .accessibilityLabel("Consent: this is my voice or I have permission to clone it")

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
                    Text("First clone downloads the voice encoder on-device — this can take a few minutes. Keep PocketVoice open.")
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
            return "\(timeString(duration)) · too short (need at least 3 s)"
        }
        if duration < 5 {
            return "\(timeString(duration)) · short — aim for 5–10 s"
        }
        if duration > 10.5 {
            return "\(timeString(duration)) · first 10 s will be used"
        }
        return "\(timeString(duration)) · good length"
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
        // Require explicit consent for each new voice sample.
        hasConsent = false
        quality = nil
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
        if voiceName.isEmpty { voiceName = "My Voice" }
        if isImported && duration == nil {
            errorMessage = "That file's duration couldn't be read. Try a WAV, MP3, or M4A file."
        }
    }

    private func toggleRecording() async {
        errorMessage = nil
        successMessage = nil
        if recorder.isRecording {
            if let result = recorder.stopRecording() {
                replaceSample(url: result.url, duration: result.duration, name: "Recorded sample", isImported: false)
            }
        } else {
            if appState.player.playingKey == "clone-preview" {
                appState.player.stop()
            } else if appState.player.isPlaying {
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
        successMessage = nil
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
        successMessage = nil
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
            // First clone also downloads the Mimi encoder model.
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
            successMessage = "“\(voice.name)” is ready — it's selected in Speak. The first clone may have downloaded the voice encoder; everything now works offline."
            // Reset for the next clone only if the user hasn't started a new sample.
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

    private func timeString(_ seconds: TimeInterval) -> String {
        let safe = seconds.isFinite ? max(0, seconds) : 0
        let total = Int(safe.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
