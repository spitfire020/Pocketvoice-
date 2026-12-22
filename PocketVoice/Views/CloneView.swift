import SwiftUI
import UniformTypeIdentifiers

struct CloneView: View {
    @EnvironmentObject private var appState: AppState
    @StateObject private var recorder = AudioRecorder()

    @State private var sampleURL: URL?
    @State private var sampleDuration: TimeInterval?
    @State private var sampleName = ""
    @State private var voiceName = ""
    @State private var hasConsent = false
    @State private var isImporting = false
    @State private var isCloning = false
    @State private var errorMessage: String?
    @State private var successMessage: String?

    private let suggestedScript = """
    The morning light came through the window as I made a cup of tea. \
    Outside, the street was quiet, and somewhere in the distance a train \
    was passing. I have always liked this hour of the day, when everything \
    feels calm and there is time to think before the world gets busy.
    """

    private var durationIsUsable: Bool {
        guard let sampleDuration else { return false }
        return sampleDuration >= 3 && sampleDuration <= 35
    }

    private var canSave: Bool {
        sampleURL != nil
            && durationIsUsable
            && !voiceName.trimmingCharacters(in: .whitespaces).isEmpty
            && hasConsent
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
                    .padding(.bottom, 96)
                    .animation(.spring(response: 0.35, dampingFraction: 0.85), value: sampleURL)
                }
            }
            .navigationTitle("Clone")
            .fileImporter(
                isPresented: $isImporting,
                allowedContentTypes: [.audio],
                allowsMultipleSelection: false
            ) { result in
                Task { await handleImport(result) }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Clone a voice")
                .font(.system(.title2, design: .rounded).weight(.bold))
            Text("Record or import 5–30 seconds of clean speech. Cloning happens on this phone — the sample never leaves it.")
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

                WaveformView(isActive: recorder.isRecording, color: .red)
                    .frame(maxWidth: .infinity)

                HStack {
                    Text(timeString(recorder.isRecording ? recorder.elapsed : (sampleDuration ?? 0)))
                        .font(.title3.monospacedDigit().weight(.semibold))
                    Text("/ 0:30")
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
                .accessibilityLabel("Recording time \(timeString(recorder.elapsed)) of 30 seconds")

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
                        recorder.isRecording
                            ? AnyShapeStyle(Color.red.gradient)
                            : AnyShapeStyle(Theme.gradient),
                        in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
                    )
                }
                .buttonStyle(PressableButtonStyle())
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
                    Text("WAV, MP3, M4A and other formats, 5–30 seconds.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Choose file") {
                    isImporting = true
                }
                .buttonStyle(.bordered)
                .tint(Theme.accent)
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
                            Text("\(timeString(sampleDuration)) · \(durationIsUsable ? "good length" : "aim for 5–30 seconds")")
                                .font(.caption)
                                .foregroundStyle(durationIsUsable ? Color.secondary : Color.orange)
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
                        }
                        .accessibilityLabel("Preview reference sample")
                    }
                }

                TextField("Name this voice (e.g. My Voice)", text: $voiceName)
                    .padding(12)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                    .accessibilityLabel("Voice name")

                Toggle(isOn: $hasConsent) {
                    Text("This is my voice or I have permission to clone it")
                        .font(.subheadline)
                }
                .tint(Theme.accent)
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

                if !hasConsent {
                    Text("Consent is required before a voice can be cloned.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Actions

    private func toggleRecording() async {
        errorMessage = nil
        successMessage = nil
        if recorder.isRecording {
            if let result = recorder.stopRecording() {
                sampleURL = result.url
                sampleDuration = result.duration
                sampleName = "Recorded sample"
                if voiceName.isEmpty { voiceName = "My Voice" }
            }
        } else {
            await recorder.startRecording()
        }
    }

    private func handleImport(_ result: Result<[URL], Error>) async {
        errorMessage = nil
        successMessage = nil
        switch result {
        case .success(let urls):
            guard let picked = urls.first else { return }
            let accessed = picked.startAccessingSecurityScopedResource()
            defer { if accessed { picked.stopAccessingSecurityScopedResource() } }
            do {
                // Copy into our sandbox so the file stays available.
                let copy = FileManager.default.temporaryDirectory
                    .appendingPathComponent("import-\(UUID().uuidString).\(picked.pathExtension.isEmpty ? "audio" : picked.pathExtension)")
                try FileManager.default.copyItem(at: picked, to: copy)
                sampleURL = copy
                sampleName = picked.lastPathComponent
                sampleDuration = await audioDuration(of: copy)
                if voiceName.isEmpty { voiceName = "My Voice" }
                if sampleDuration == nil {
                    errorMessage = "That file's duration couldn't be read. Try a WAV, MP3, or M4A file."
                }
            } catch {
                errorMessage = "Import failed: \(error.localizedDescription)"
            }
        case .failure(let error):
            errorMessage = "Import failed: \(error.localizedDescription)"
        }
    }

    private func saveClone() async {
        guard let sampleURL else { return }
        errorMessage = nil
        successMessage = nil
        isCloning = true
        defer { isCloning = false }

        let id = UUID()
        let referenceFilename = "\(id.uuidString)-reference.\(sampleURL.pathExtension.isEmpty ? "wav" : sampleURL.pathExtension)"
        let voiceDataFilename = "\(id.uuidString)-voice.bin"
        let referenceDestination = AppDirectories.voices.appendingPathComponent(referenceFilename)
        let voiceDataDestination = AppDirectories.voices.appendingPathComponent(voiceDataFilename)

        do {
            AppDirectories.ensureCreated()
            try FileManager.default.copyItem(at: sampleURL, to: referenceDestination)
            // First clone also downloads the Mimi encoder model.
            try await appState.engine.cloneVoice(
                referenceURL: referenceDestination,
                savingTo: voiceDataDestination
            )
            let voice = VoiceProfile(
                id: id,
                name: voiceName.trimmingCharacters(in: .whitespacesAndNewlines),
                kind: .cloned,
                presetID: nil,
                referenceFilename: referenceFilename,
                voiceDataFilename: voiceDataFilename,
                createdAt: Date()
            )
            appState.voiceStore.add(voice)
            appState.select(voice)
            successMessage = "“\(voice.name)” is ready — it's selected in Speak. The first clone may have downloaded the voice encoder; everything now works offline."
            // Reset for the next clone.
            self.sampleURL = nil
            sampleDuration = nil
            sampleName = ""
            voiceName = ""
            hasConsent = false
            recorder.reset()
        } catch {
            try? FileManager.default.removeItem(at: referenceDestination)
            try? FileManager.default.removeItem(at: voiceDataDestination)
            errorMessage = "Cloning failed: \(error.localizedDescription)"
        }
    }

    private func timeString(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
