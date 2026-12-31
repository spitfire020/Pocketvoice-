import SwiftUI
import UniformTypeIdentifiers

struct CloneView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var recorder = AudioRecorder()

    /// Optional voice being updated from Voice Studio ("Replace sample").
    var replacingVoice: VoiceProfile? = nil
    /// Optional callback invoked after creating or replacing a voice.
    var onCompleted: ((VoiceProfile) -> Void)? = nil

    private enum SourceMode: Hashable {
        case record
        case upload
    }

    @State private var sourceMode: SourceMode = .record
    @State private var sampleURL: URL?
    @State private var sampleDuration: TimeInterval?
    @State private var sampleName = ""
    @State private var isImportedSample = false
    @State private var waveformBins: [Float] = []
    @State private var recordedLevels: [Float] = []

    // Trim picker state (Option 1)
    @State private var trimStart: TimeInterval = 0
    @State private var targetWindowDuration: TimeInterval = 10
    @State private var bestCandidate: CloneSafety.TrimCandidate?
    @State private var isFindingCleanest = false
    @State private var analysisTask: Task<Void, Never>?
    @State private var previewTempURL: URL?

    // Voice creation state
    @State private var voiceName = ""
    @State private var makeDefaultVoice = true
    @State private var hasConsent = false
    @State private var quality: CloneSafety.QualityReport?
    @State private var isImporting = false
    @State private var isExtractingImport = false
    @State private var isCloning = false
    @State private var isAnalysing = false
    @State private var errorMessage: String?
    @State private var lastCreatedVoice: VoiceProfile?
    @State private var isPreviewingCreatedVoice = false
    @State private var showRedoConfirm = false
    @State private var wizardStep = 0
    @FocusState private var isKeyboardFocused: Bool

    private static let maxImportBytes = 500_000_000
    private static let previewKey = "clone-preview"
    private static let testPreviewKey = "clone-ready-test"

    private var suggestedScript: String {
        switch appState.engine.language {
        case .english:
            return "The morning light came through the window as I made a cup of tea, and the street outside was quiet."
        case .french:
            return "La lumière du matin entrait par la fenêtre pendant que je préparais une tasse de thé."
        case .german:
            return "Das Morgenlicht fiel durch das Fenster, während ich mir eine Tasse Tee zubereitete."
        case .italian:
            return "La luce del mattino entrava dalla finestra mentre preparavo una tazza di tè."
        case .portuguese:
            return "A luz da manhã entrava pela janela enquanto eu preparava uma xícara de chá."
        case .spanish:
            return "La luz de la mañana entraba por la ventana mientras preparaba una taza de té."
        }
    }

    private var effectiveWindowDuration: TimeInterval {
        guard let total = sampleDuration, total > 0 else { return targetWindowDuration }
        return min(targetWindowDuration, total)
    }

    private var maxTrimStart: TimeInterval {
        guard let total = sampleDuration else { return 0 }
        return max(0, total - effectiveWindowDuration)
    }

    private var durationIsUsable: Bool {
        effectiveWindowDuration >= 3 && (sampleDuration ?? 0) >= 3
    }

    private var canSave: Bool {
        sampleURL != nil
            && durationIsUsable
            && !voiceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && hasConsent
            && (quality?.isUsable ?? false)
            && !isAnalysing
            && !isExtractingImport
            && !isCloning
            && !recorder.isRecording
    }

    private var currentStep: Int {
        if lastCreatedVoice != nil { return 2 }
        if sampleURL == nil || recorder.isRecording { return 0 }
        return max(1, min(2, wizardStep))
    }

    private var isPreviewPlaying: Bool {
        appState.player.isPlaying && appState.player.playingKey == Self.previewKey
    }

    private var showsActiveModelBanner: Bool {
        switch appState.engine.modelState {
        case .preparing, .loading, .failed: return true
        case .ready, .notPrepared: return false
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        headerSection
                        if let lastCreatedVoice {
                            successCard(voice: lastCreatedVoice)
                        }
                        if let errorMessage {
                            ErrorBanner(message: errorMessage)
                        }
                        if let recorderError = recorder.errorMessage {
                            ErrorBanner(message: recorderError)
                        }
                        if showsActiveModelBanner {
                            ModelStatusView()
                        }

                        if isExtractingImport {
                            extractingCard
                        } else if currentStep == 0 {
                            sourceChoiceRow
                            if sourceMode == .upload {
                                uploadCard
                            } else {
                                recordCard
                            }
                            modelPrivacyHint
                        } else if currentStep == 1 {
                            trimCard
                        } else if sampleURL != nil {
                            detailsCard
                        }
                    }
                    .padding(.horizontal, Theme.screenMargin)
                    .padding(.top, replacingVoice != nil ? 16 : 8)
                    .padding(.bottom, replacingVoice != nil ? 32 : 140)
                    .animation(.spring(response: 0.32, dampingFraction: 0.86), value: currentStep)
                    .animation(.easeInOut(duration: 0.2), value: isExtractingImport)
                }
            }
            .navigationTitle(replacingVoice != nil ? "Replace sample" : "Clone")
            .toolbar(.hidden, for: .navigationBar)
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { isKeyboardFocused = false }
                }
            }
            .onAppear {
                if let replacingVoice, voiceName.isEmpty {
                    voiceName = replacingVoice.name
                }
                recorder.onActiveURLChange = { url in
                    appState.activeRecordingURL = url
                }
                recorder.onAutoStop = { url, duration in
                    replaceSample(url: url, duration: duration, name: "Recorded sample", isImported: false)
                }
                consumePendingUploadIfNeeded()
            }
            .onChange(of: appState.pendingCloneUpload) { _, _ in
                consumePendingUploadIfNeeded()
            }
            .onChange(of: appState.selectedTab) { _, tab in
                if tab != .clone && recorder.isRecording {
                    _ = recorder.stopRecording()
                }
            }
            .onChange(of: recorder.elapsed) { _, _ in
                guard recorder.isRecording else { return }
                recordedLevels.append(recorder.level)
                if recordedLevels.count > 28 {
                    recordedLevels.removeFirst(recordedLevels.count - 28)
                }
            }
            .onChange(of: recorder.isRecording) { _, recording in
                if recording {
                    recordedLevels = []
                }
            }
            .onDisappear {
                analysisTask?.cancel()
                if recorder.isRecording {
                    _ = recorder.stopRecording()
                }
                if let previewTempURL {
                    try? FileManager.default.removeItem(at: previewTempURL)
                }
            }
            .confirmationDialog(
                "Discard this sample?",
                isPresented: $showRedoConfirm,
                titleVisibility: .visible
            ) {
                Button("Discard and record again", role: .destructive) {
                    Task { await resetSample(startRecording: true) }
                }
                Button("Discard and upload file", role: .destructive) {
                    Task {
                        await resetSample(startRecording: false)
                        sourceMode = .upload
                        isImporting = true
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Your current sample will be removed.")
            }
            .fileImporter(
                isPresented: $isImporting,
                allowedContentTypes: [.audio, .movie, .mpeg4Movie, .quickTimeMovie],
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

    // MARK: - Header & Source Choice (Step 1)

    private var headerSection: some View {
        let trimmedEnd = min(sampleDuration ?? 0, trimStart + effectiveWindowDuration)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                if currentStep == 0 {
                    if replacingVoice != nil || horizontalSizeClass != .regular {
                        Button {
                            if recorder.isRecording {
                                _ = recorder.stopRecording()
                            }
                            if replacingVoice != nil {
                                dismiss()
                            } else {
                                appState.selectedTab = .voices
                            }
                        } label: {
                            Text("Cancel")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Theme.textPrimary)
                                .frame(minHeight: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Cancel voice cloning")
                    }
                } else {
                    Button {
                        if currentStep == 2 && lastCreatedVoice == nil {
                            wizardStep = 1
                        } else if lastCreatedVoice != nil {
                            if let onCompleted, let lastCreatedVoice {
                                onCompleted(lastCreatedVoice)
                            } else if replacingVoice != nil {
                                dismiss()
                            } else {
                                appState.selectedTab = .voices
                            }
                        } else {
                            showRedoConfirm = true
                        }
                    } label: {
                        Text(lastCreatedVoice != nil ? "Done" : "Back")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.accentText)
                            .frame(minHeight: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(currentStep == 2 ? "Back to trim sample" : "Back to record or upload")
                }

                Spacer()
                Text("STEP \(currentStep + 1) OF 3")
                    .font(.caption2.weight(.bold)).tracking(1.2)
                    .foregroundStyle(Theme.textSecondary)
                Spacer()

                if currentStep == 1 {
                    Button {
                        showRedoConfirm = true
                    } label: {
                        Text("Replace")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .frame(minHeight: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isCloning)
                    .accessibilityLabel("Replace sample")
                } else {
                    Text("Cancel")
                        .font(.subheadline.weight(.semibold))
                        .hidden()
                        .accessibilityHidden(true)
                }
            }

            StepIndicator(steps: ["Sample", "Trim", "Consent"], currentIndex: currentStep)

            VStack(alignment: .leading, spacing: 4) {
                switch currentStep {
                case 1:
                    Text("Check & trim sample")
                        .font(.system(.largeTitle, design: .serif).weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .accessibilityAddTraits(.isHeader)
                    Text("\(sampleName.isEmpty ? "Reference sample" : sampleName) · \(PocketFormatters.time(trimStart))–\(PocketFormatters.time(trimmedEnd)) selected")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                case 2:
                    Text(lastCreatedVoice != nil ? "Voice ready" : "Name & confirm")
                        .font(.system(.largeTitle, design: .serif).weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .accessibilityAddTraits(.isHeader)
                default:
                    Text(replacingVoice != nil ? "Replace sample" : "Clone a voice")
                        .font(.system(size: 34, weight: .semibold, design: .serif))
                        .foregroundStyle(Theme.textPrimary)
                        .accessibilityAddTraits(.isHeader)
                }
            }
        }
    }

    private var sourceChoiceRow: some View {
        PaperSegmentedPicker(
            options: [
                (value: SourceMode.record, title: "Record now", systemImage: String?.some("waveform")),
                (value: SourceMode.upload, title: "Upload file", systemImage: String?.none),
            ],
            selection: Binding(
                get: { sourceMode },
                set: { newMode in
                    guard newMode != sourceMode || (newMode == .upload && sampleURL == nil) else { return }
                    if isCloning || isExtractingImport { return }
                    if sampleURL != nil {
                        showRedoConfirm = true
                        return
                    }
                    if newMode == .upload {
                        if recorder.isRecording {
                            _ = recorder.stopRecording()
                        }
                        sourceMode = .upload
                    } else {
                        sourceMode = .record
                    }
                }
            )
        )
        .disabled(isCloning || isExtractingImport)
        .accessibilityLabel("Voice sample source")
    }

    private var uploadCard: some View {
        Card(style: .standard, padding: 20) {
            VStack(spacing: 16) {
                Image(systemName: "waveform.badge.plus")
                    .font(.system(size: 30, weight: .medium))
                    .foregroundStyle(Theme.accentText)
                    .frame(width: 60, height: 60)
                    .background(Theme.accentColor.opacity(0.12), in: Circle())
                    .accessibilityHidden(true)
                VStack(spacing: 4) {
                    Text("Import audio or video")
                        .font(.system(.title3, design: .serif).weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                    Text("Pick a clear voice memo, podcast clip, or video. We'll extract the clearest 10 seconds on-device.")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .multilineTextAlignment(.center)
                }
                Text("WAV · MP3 · M4A · MP4 · MOV")
                    .font(.caption2.weight(.bold).monospaced())
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Theme.elevatedColor, in: Capsule())
                PrimaryButton(title: "Choose audio or video file…", systemImage: "folder.fill") {
                    isImporting = true
                }
                .disabled(isCloning || isExtractingImport)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
        }
        .overlay(
            RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [6, 5]))
                .foregroundStyle(Theme.hairline)
        )
    }

    private var modelPrivacyHint: some View {
        let needsModel = !appState.engine.isCachedOnDisk && appState.engine.modelState == .notPrepared
        return HStack(spacing: 6) {
            Image(systemName: "lock.fill")
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
                .accessibilityHidden(true)
            Text(needsModel
                 ? "On-device only · Model downloads after recording"
                 : "Stored privately on this iPhone")
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.vertical, 2)
    }

    private var extractingCard: some View {
        Card(style: .standard, padding: 18) {
            HStack(spacing: 14) {
                ProgressView()
                VStack(alignment: .leading, spacing: 3) {
                    Text("Extracting audio on-device…")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                    Text("Converting to 24 kHz mono WAV and scanning for the clearest stretch.")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                }
                Spacer(minLength: 0)
            }
        }
    }

    // MARK: - Record Card

    private var micStatusLabel: (text: String, color: Color) {
        if !recorder.isRecording {
            return ("MIC READY", Theme.success(for: colorScheme))
        }
        if recorder.level > 0.88 {
            return ("TOO LOUD", Theme.danger)
        }
        if recorder.level < 0.08 {
            return ("SPEAK UP", Theme.textSecondary)
        }
        return ("GOOD LEVEL", Theme.success(for: colorScheme))
    }

    private var recordCard: some View {
        let displayedTime = recorder.isRecording ? recorder.elapsed : 0
        let status = micStatusLabel
        return VStack(spacing: 22) {
            Card(style: .standard, padding: 18) {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(status.color)
                                .frame(width: 7, height: 7)
                                .accessibilityHidden(true)
                            Text(status.text)
                                .font(.caption2.weight(.bold)).tracking(1.0)
                                .foregroundStyle(status.color)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(status.color.opacity(0.12), in: Capsule())
                        Spacer()
                        Text("\(PocketFormatters.time(displayedTime)) / \(PocketFormatters.time(AudioRecorder.maxDuration))")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                    }
                    if let route = recorder.inputRouteName {
                        Text("Input: \(route) · keep level in the green, phone 20–30 cm away")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                    }
                    if let warning = recorder.routeWarning {
                        Text(warning)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.danger)
                    }
                    liveRecordWaveform
                    Text("“\(suggestedScript)”")
                        .font(.system(.title3, design: .serif).italic())
                        .foregroundStyle(Theme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // Tactile Voice-Memos-style shutter trigger (never clipped without tab bar)
            VStack(spacing: 8) {
                Button {
                    Task { await toggleRecording() }
                } label: {
                    ZStack {
                        Circle()
                            .fill(Theme.surfaceColor)
                            .frame(width: 86, height: 86)
                            .shadow(color: Color.black.opacity(0.08), radius: 10, x: 0, y: 4)
                        Circle()
                            .strokeBorder(Theme.surfaceColor, lineWidth: 5)
                            .frame(width: 78, height: 78)
                        if recorder.isRecording {
                            Circle()
                                .trim(from: 0, to: CGFloat(min(1, max(0, recorder.elapsed / AudioRecorder.maxDuration))))
                                .stroke(Theme.recordColor, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                                .frame(width: 86, height: 86)
                                .animation(.linear(duration: 0.1), value: recorder.elapsed)
                        }
                        Circle()
                            .fill(Theme.recordColor)
                            .frame(width: 68, height: 68)
                        if recorder.isRecording {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(Theme.onCover)
                                .frame(width: 22, height: 22)
                        } else {
                            Image(systemName: "mic.fill")
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(Theme.onCover)
                        }
                    }
                    .contentShape(Circle())
                }
                .buttonStyle(PressableButtonStyle())
                .disabled(isCloning || isExtractingImport)
                .sensoryFeedback(.impact(weight: .medium), trigger: recorder.isRecording)
                .accessibilityLabel(recorder.isRecording ? "Stop recording" : "Start recording")

                Text(recorder.isRecording ? "Tap to stop" : "Tap to record")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Theme.textSecondary)
            }
        }
    }

    private var liveRecordWaveform: some View {
        let count = 28
        let bars: [CGFloat] = (0..<count).map { index in
            if recorder.isRecording {
                let offset = count - recordedLevels.count
                if index >= offset {
                    let level = CGFloat(recordedLevels[index - offset])
                    return max(8, 8 + level * 56)
                }
                return 8
            } else {
                // Subtle symmetric resting contour while waiting for mic start.
                let dist = abs(Double(index) - Double(count - 1) / 2.0) / (Double(count) / 2.0)
                return CGFloat(max(8, (1.0 - dist * 0.72) * 20))
            }
        }
        return HStack(alignment: .center, spacing: 3.5) {
            ForEach(Array(bars.enumerated()), id: \.offset) { _, height in
                Capsule()
                    .fill(Theme.accentColor)
                    .frame(width: 4, height: height)
                    .animation(.linear(duration: 0.08), value: height)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 68)
        .accessibilityHidden(true)
    }

    // MARK: - 10 s Waveform Trim Picker (Step 2)

    private var trimCard: some View {
        let total = sampleDuration ?? 0
        let end = min(total, trimStart + effectiveWindowDuration)
        let isUsable = quality?.isUsable ?? true
        let accent = Theme.adaptiveAccent(for: colorScheme)
        let success = Theme.success(for: colorScheme)
        let showRecovery: Bool = {
            guard let quality, !quality.isUsable,
                  let bestCandidate, bestCandidate.report.isUsable else { return false }
            return abs(bestCandidate.startSeconds - trimStart) > 0.4
        }()
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)

        return VStack(alignment: .leading, spacing: 14) {
            Card(style: .standard, padding: 14) {
                VStack(alignment: .leading, spacing: 12) {
                    CloneTrimWaveformView(
                        bins: waveformBins,
                        totalDuration: max(total, 0.1),
                        windowStart: $trimStart,
                        windowDuration: effectiveWindowDuration,
                        highlightColor: isUsable ? Theme.accentColor : Theme.danger,
                        onScrubEnded: { scheduleWindowAnalysis() }
                    )

                    if maxTrimStart > 0.1 {
                        Slider(
                            value: $trimStart,
                            in: 0...maxTrimStart,
                            onEditingChanged: { editing in
                                if !editing { scheduleWindowAnalysis() }
                            }
                        )
                        .tint(isUsable ? accent : Theme.danger)
                        .accessibilityLabel("Sample start time")
                        .accessibilityValue("\(PocketFormatters.time(trimStart)) to \(PocketFormatters.time(end))")
                    }

                    trimControlsRow(total: total, accent: accent)

                    Button {
                        Task { await toggleWindowPreview() }
                    } label: {
                        Label(isPreviewPlaying ? "Stop preview" : "Preview window",
                              systemImage: isPreviewPlaying ? "stop.fill" : "play.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .frame(maxWidth: .infinity, minHeight: 42)
                            .background(Theme.elevatedColor, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.75))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PressableButtonStyle())
                    .disabled(isCloning || isExtractingImport)
                }
            }

            if isAnalysing || isFindingCleanest {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(isFindingCleanest ? "Finding the clearest stretch…" : "Checking selected window…")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.elevatedColor, in: shape)
                .overlay(shape.strokeBorder(Theme.hairline, lineWidth: 0.75))
            } else if let quality {
                let qaColor = quality.isUsable ? success : Theme.danger
                HStack(spacing: 10) {
                    Image(systemName: quality.isUsable ? "checkmark" : "exclamationmark.triangle.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(qaColor)
                    Text(quality.summary)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(qaColor)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(12)
                .background(qaColor.opacity(colorScheme == .dark ? 0.16 : 0.10), in: shape)
                .overlay(shape.strokeBorder(qaColor.opacity(0.38), lineWidth: 0.9))
            }

            if showRecovery, let bestCandidate {
                recoveryBanner(candidate: bestCandidate)
            } else if let bestCandidate, bestCandidate.report.isUsable, total > effectiveWindowDuration + 0.3, abs(bestCandidate.startSeconds - trimStart) > 0.4 {
                recoveryBanner(candidate: bestCandidate)
            }

            let canAdvanceFromTrim = durationIsUsable && (quality?.isUsable ?? false) && !isAnalysing && !isFindingCleanest && !isExtractingImport
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) {
                    wizardStep = 2
                }
            } label: {
                HStack(spacing: 6) {
                    Text("Continue to name & consent")
                        .font(.headline.weight(.semibold))
                    Image(systemName: "arrow.right")
                        .font(.subheadline.weight(.bold))
                }
                .foregroundStyle(canAdvanceFromTrim ? Theme.backgroundColor : Theme.textSecondary)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(canAdvanceFromTrim ? Theme.textPrimary : Theme.elevatedColor, in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(!canAdvanceFromTrim)
            .padding(.top, 8)

            if quality?.isUsable == false && !isAnalysing && !isFindingCleanest {
                Text("Adjust the window, tap Pick clearest, or Replace the sample before continuing.")
                    .font(.caption)
                    .foregroundStyle(Theme.danger)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
    }

    private func trimControlsRow(total: TimeInterval, accent: Color) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach([5.0, 8.0, 10.0], id: \.self) { length in
                    let isSelected = abs(targetWindowDuration - length) < 0.1
                    let isEnabled = total >= length - 0.1
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            targetWindowDuration = length
                            trimStart = min(trimStart, max(0, total - length))
                        }
                        scheduleWindowAnalysis()
                    } label: {
                        Text("\(Int(length)) s")
                            .font(.caption.weight(.bold).monospacedDigit())
                            .foregroundStyle(isSelected ? Theme.backgroundColor : Theme.textPrimary)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 34)
                            .background(isSelected ? Theme.textPrimary : Theme.elevatedColor, in: Capsule())
                            .overlay(Capsule().strokeBorder(isSelected ? Color.clear : Theme.hairline, lineWidth: 0.75))
                            .opacity(isEnabled ? 1 : 0.4)
                    }
                    .buttonStyle(.plain)
                    .disabled(!isEnabled || isCloning)
                }

                if total > effectiveWindowDuration + 0.3 {
                    Button {
                        Task { await pickClearestWindow() }
                    } label: {
                        Label("Pick clearest", systemImage: "sparkles")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Theme.accentText)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 34)
                            .background(Theme.accentColor.opacity(colorScheme == .dark ? 0.18 : 0.12), in: Capsule())
                            .overlay(Capsule().strokeBorder(Theme.accentColor.opacity(0.45), lineWidth: 0.75))
                    }
                    .buttonStyle(PressableButtonStyle())
                    .disabled(isFindingCleanest || isCloning)
                }
            }
        }
    }

    private func recoveryBanner(candidate: CloneSafety.TrimCandidate) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return HStack(spacing: 10) {
            Text("Found a cleaner stretch in longer files")
                .font(.caption.weight(.medium))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button("Jump") {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    trimStart = min(candidate.startSeconds, maxTrimStart)
                    quality = candidate.report
                }
            }
            .font(.caption.weight(.bold))
            .foregroundStyle(Theme.accentText)
            .padding(.horizontal, 12)
            .frame(minHeight: 32)
            .background(Theme.accentColor.opacity(colorScheme == .dark ? 0.16 : 0.12), in: Capsule())
            .buttonStyle(PressableButtonStyle())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Theme.elevatedColor, in: shape)
        .overlay(shape.strokeBorder(Theme.hairline, lineWidth: 0.75))
    }

    // MARK: - Details, Consent & Voice Ready (Step 3)

    private var detailsCard: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        let success = Theme.success(for: colorScheme)
        let trimmedName = voiceName.trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                AcousticVoiceOrb(
                    name: trimmedName.isEmpty ? "Voice" : trimmedName,
                    size: 50,
                    isCloned: true,
                    isActive: !trimmedName.isEmpty
                )
                VStack(alignment: .leading, spacing: 4) {
                    Text("Voice name")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.textSecondary)
                    TextField("Alex", text: $voiceName)
                        .focused($isKeyboardFocused)
                        .submitLabel(.done)
                        .onSubmit { isKeyboardFocused = false }
                        .paperField()
                        .accessibilityLabel("Voice name")
                }
            }

            Toggle(isOn: $makeDefaultVoice) {
                Text("Use as default narrator")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
            }
            .tint(accent)
            .disabled(isCloning)

            Card(style: .standard, padding: 14) {
                VStack(alignment: .leading, spacing: 12) {
                    Label("REQUIRED PERMISSION", systemImage: "shield")
                        .font(.caption2.weight(.bold)).tracking(1.1)
                        .foregroundStyle(Theme.accentText)
                    Text("“\(CloneSafety.consentPhrase)”")
                        .font(.system(.subheadline, design: .serif).italic())
                        .foregroundStyle(Theme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    Toggle(isOn: $hasConsent) {
                        Text("I confirm the statement above")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                    }
                    .tint(hasConsent ? success : accent)
                    .disabled(isCloning)
                    .accessibilityLabel("Consent: this is my voice or I have permission to clone it")
                }
            }

            Text("Saved M4A/AAC and exported WAV files include synthetic-voice metadata. Voice encoder downloads once on first clone.")
                .font(.caption2)
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)

            Button {
                Task { await saveClone() }
            } label: {
                HStack(spacing: 8) {
                    if isCloning { ProgressView().controlSize(.small).tint(Theme.onAccent) }
                    Text(isCloning
                         ? (replacingVoice != nil ? "Updating voice…" : "Cloning on-device…")
                         : (replacingVoice != nil ? "Update voice sample" : "Create voice"))
                        .font(.headline.weight(.bold))
                }
                .foregroundStyle(canSave ? Theme.backgroundColor : Theme.textSecondary)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(
                    canSave ? Theme.textPrimary : Theme.elevatedColor,
                    in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
                )
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(!canSave)
            .padding(.top, 8)

            if isCloning {
                Text("First clone downloads the voice encoder on-device — keep Pocket Reader open.")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            } else if let reason = disabledReason {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
    }

    private func successCard(voice: VoiceProfile) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
        let success = Theme.success(for: colorScheme)
        let playingTest = appState.player.isPlaying && appState.player.playingKey == Self.testPreviewKey
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title2)
                    .foregroundStyle(success)
                VStack(alignment: .leading, spacing: 2) {
                    Text("“\(voice.name)” is ready")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(Theme.textPrimary)
                    Text("Hear a test sentence, then open Voices to use this narrator.")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                }
                Spacer()
            }
            HStack(spacing: 10) {
                Button {
                    Task { await previewCreatedVoice(voice) }
                } label: {
                    HStack(spacing: 6) {
                        if isPreviewingCreatedVoice {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: playingTest ? "stop.fill" : "play.fill")
                        }
                        Text(playingTest ? "Stop" : "Hear a test sentence")
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .padding(.horizontal, 14)
                    .frame(minHeight: Theme.minTouchTarget)
                    .background(Theme.surfaceColor, in: Capsule())
                    .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
                }
                .buttonStyle(PressableButtonStyle())
                .disabled(isPreviewingCreatedVoice)

                Spacer()

                Button {
                    if let onCompleted {
                        onCompleted(voice)
                    } else {
                        appState.selectedTab = .voices
                    }
                } label: {
                    Text(onCompleted != nil ? "Done" : "Open Voices")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.backgroundColor)
                        .padding(.horizontal, 16)
                        .frame(minHeight: Theme.minTouchTarget)
                        .background(Theme.textPrimary, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .background(Theme.surfaceColor, in: shape)
        .overlay(shape.strokeBorder(Theme.hairline, lineWidth: 0.75))
    }

    private var checklistCard: some View {
        Card(style: .standard, padding: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Tips for a great clone")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(Theme.textPrimary)
                checklistRow("One clear speaker with minimal background noise")
                checklistRow("5–10 seconds works best — pick the clearest window")
                checklistRow("Video clips extract audio locally; nothing is uploaded")
                checklistRow("Quality check and consent required before saving")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func checklistRow(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark")
                .font(.caption2.weight(.bold))
                .foregroundStyle(Theme.accentText)
                .accessibilityHidden(true)
            Text(text)
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private var disabledReason: String? {
        if recorder.isRecording { return "Stop recording before saving." }
        if isAnalysing || isExtractingImport { return "Waiting for sample quality check…" }
        if !durationIsUsable { return "Record or import at least 3 seconds of clear speech." }
        if quality == nil || quality?.isUsable == false {
            return "Move the window to a cleaner stretch or record again."
        }
        if voiceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Enter a name for this voice."
        }
        if !hasConsent { return "Consent is required before a voice can be cloned." }
        return nil
    }

    // MARK: - Actions

    private func consumePendingUploadIfNeeded() {
        guard appState.pendingCloneUpload else { return }
        appState.pendingCloneUpload = false
        sourceMode = .upload
        isImporting = true
    }

    private func resetSample(startRecording: Bool) async {
        analysisTask?.cancel()
        if recorder.isRecording {
            _ = recorder.stopRecording()
        }
        if appState.player.playingKey == Self.previewKey {
            appState.player.stop()
        }
        if let sampleURL {
            try? FileManager.default.removeItem(at: sampleURL)
        }
        if let previewTempURL {
            try? FileManager.default.removeItem(at: previewTempURL)
            self.previewTempURL = nil
        }
        sampleURL = nil
        appState.activeCloneURL = nil
        sampleDuration = nil
        sampleName = ""
        isImportedSample = false
        waveformBins = []
        trimStart = 0
        bestCandidate = nil
        hasConsent = false
        quality = nil
        isAnalysing = false
        lastCreatedVoice = nil
        wizardStep = 0
        recorder.reset()
        if startRecording {
            sourceMode = .record
            await toggleRecording()
        }
    }

    private func replaceSample(url: URL, duration: TimeInterval?, name: String, isImported: Bool) {
        analysisTask?.cancel()
        if appState.player.playingKey == Self.previewKey {
            appState.player.stop()
        }
        if let previous = sampleURL, previous != url {
            try? FileManager.default.removeItem(at: previous)
        }
        sampleURL = url
        appState.activeCloneURL = url
        sampleDuration = duration
        sampleName = name
        isImportedSample = isImported
        sourceMode = isImported ? .upload : .record
        trimStart = 0
        if let duration, duration < 5 {
            targetWindowDuration = duration
        } else {
            targetWindowDuration = min(10, duration ?? 10)
        }
        bestCandidate = nil
        hasConsent = false
        quality = nil
        lastCreatedVoice = nil
        isAnalysing = true
        wizardStep = 1

        let targetURL = url
        let windowLen = effectiveWindowDuration
        let shouldAutoPick = isImported && (duration ?? 0) > 12
        analysisTask = Task {
            let (envelope, best, initialReport) = await Task.detached(priority: .userInitiated) { () -> ([Float], CloneSafety.TrimCandidate?, CloneSafety.QualityReport?) in
                let env = CloneSafety.waveformEnvelope(url: targetURL, bins: 64)
                let candidate = CloneSafety.bestCleanWindow(url: targetURL, windowSeconds: windowLen)
                let report = shouldAutoPick
                    ? (candidate?.report ?? CloneSafety.analyseWindow(url: targetURL, startSeconds: 0, durationSeconds: windowLen))
                    : CloneSafety.analyseWindow(url: targetURL, startSeconds: 0, durationSeconds: windowLen)
                return (env, candidate, report)
            }.value
            guard !Task.isCancelled, sampleURL == targetURL else { return }
            waveformBins = envelope
            bestCandidate = best
            if shouldAutoPick, let best {
                trimStart = min(best.startSeconds, maxTrimStart)
            }
            quality = initialReport
            isAnalysing = false
        }
        if isImported && duration == nil {
            errorMessage = "That file's duration couldn't be read. Try a WAV, MP3, M4A, or MP4 file."
        }
    }

    private func scheduleWindowAnalysis() {
        guard let targetURL = sampleURL else { return }
        let start = trimStart
        let length = effectiveWindowDuration
        analysisTask?.cancel()
        isAnalysing = true
        analysisTask = Task {
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let report = await Task.detached(priority: .userInitiated) {
                CloneSafety.analyseWindow(url: targetURL, startSeconds: start, durationSeconds: length)
            }.value
            guard !Task.isCancelled, sampleURL == targetURL else { return }
            quality = report
            isAnalysing = false
        }
    }

    private func pickClearestWindow() async {
        guard let targetURL = sampleURL else { return }
        let length = effectiveWindowDuration
        isFindingCleanest = true
        defer { isFindingCleanest = false }
        let candidate = await Task.detached(priority: .userInitiated) {
            CloneSafety.bestCleanWindow(url: targetURL, windowSeconds: length)
        }.value
        guard sampleURL == targetURL, let candidate else { return }
        bestCandidate = candidate
        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
            trimStart = min(candidate.startSeconds, maxTrimStart)
            quality = candidate.report
        }
    }

    private func toggleWindowPreview() async {
        guard !recorder.isRecording else { return }
        if isPreviewPlaying {
            appState.player.stop()
            return
        }
        guard let sampleURL else { return }
        let length = effectiveWindowDuration
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("clone-preview-\(UUID().uuidString).wav")
        if let old = previewTempURL {
            try? FileManager.default.removeItem(at: old)
        }
        let start = trimStart
        do {
            // Preview the exact conditioned file the encoder receives on save,
            // not the raw slice — conditioning damage must be audible first.
            _ = try await Task.detached(priority: .userInitiated) {
                try CloneSafety.prepareReferenceWAV(
                    sourceURL: sampleURL,
                    destinationURL: tempURL,
                    startSeconds: start,
                    durationSeconds: length
                )
            }.value
            previewTempURL = tempURL
            appState.player.play(url: tempURL, key: Self.previewKey, title: "Selected window", preferredRate: 1.0)
        } catch {
            errorMessage = "Could not preview window: \(TTSEngine.friendlyMessage(for: error))"
        }
    }

    private func previewCreatedVoice(_ voice: VoiceProfile) async {
        guard !recorder.isRecording else { return }
        if appState.player.isPlaying && appState.player.playingKey == Self.testPreviewKey {
            appState.player.stop()
            return
        }
        isPreviewingCreatedVoice = true
        defer { isPreviewingCreatedVoice = false }
        do {
            let wav = try await appState.engine.synthesize(
                text: "Hello from Pocket Reader. Your new voice is ready on this device.",
                voice: voice
            )
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("clone-ready-\(voice.id.uuidString).wav")
            try wav.write(to: url, options: .atomic)
            appState.player.play(url: url, key: Self.testPreviewKey, title: voice.name, subtitle: "Pocket Reader")
        } catch {
            errorMessage = "Preview failed: \(TTSEngine.friendlyMessage(for: error))"
        }
    }

    private func toggleRecording() async {
        errorMessage = nil
        lastCreatedVoice = nil
        if recorder.isRecording {
            if let result = recorder.stopRecording() {
                replaceSample(url: result.url, duration: result.duration, name: "Recorded sample", isImported: false)
            }
        } else {
            if appState.liveReader.isPlaying {
                appState.liveReader.pause()
            }
            if appState.player.playingKey == Self.previewKey || appState.player.isPlaying {
                appState.player.stop()
            }
            if appState.liveStream.isActive {
                appState.liveStream.stop()
            }
            await recorder.startRecording()
            if recorder.isRecording {
                sourceMode = .record
                hasConsent = false
                quality = nil
            }
        }
    }

    private func handlePickedImport(_ picked: URL, accessed: Bool) async {
        errorMessage = nil
        lastCreatedVoice = nil
        defer { if accessed { picked.stopAccessingSecurityScopedResource() } }

        let tempExt = picked.pathExtension.isEmpty ? "mov" : picked.pathExtension
        let copiedSource = FileManager.default.temporaryDirectory
            .appendingPathComponent("clone-src-\(UUID().uuidString).\(tempExt)")
        let extractedWAV = FileManager.default.temporaryDirectory
            .appendingPathComponent("clone-ext-\(UUID().uuidString).wav")

        isExtractingImport = true
        defer {
            isExtractingImport = false
            try? FileManager.default.removeItem(at: copiedSource)
        }

        do {
            let maxBytes = Self.maxImportBytes
            let sourceTooLarge: Bool = try await Task.detached(priority: .userInitiated) {
                if let size = (try? picked.resourceValues(forKeys: [.fileSizeKey]).fileSize),
                   size > maxBytes {
                    return true
                }
                try FileManager.default.copyItem(at: picked, to: copiedSource)
                if let size = (try? copiedSource.resourceValues(forKeys: [.fileSizeKey]).fileSize),
                   size > maxBytes {
                    return true
                }
                return false
            }.value
            if sourceTooLarge {
                errorMessage = "That file is too large (maximum 500 MB). Choose a shorter audio or video clip."
                return
            }
            let duration = try await CloneSafety.extractMono24kWAV(from: copiedSource, to: extractedWAV)
            replaceSample(url: extractedWAV, duration: duration, name: picked.lastPathComponent, isImported: true)
        } catch {
            try? FileManager.default.removeItem(at: extractedWAV)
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
        lastCreatedVoice = nil
        isCloning = true
        defer { isCloning = false }

        let targetID = replacingVoice?.id ?? UUID()
        let filePrefix = replacingVoice != nil
            ? "\(targetID.uuidString)-\(UUID().uuidString.prefix(8))"
            : targetID.uuidString
        let referenceFilename = "\(filePrefix)-reference.wav"
        let voiceDataFilename = "\(filePrefix)-voice.bin"
        let referenceDestination = AppDirectories.voices.appendingPathComponent(referenceFilename)
        let voiceDataDestination = AppDirectories.voices.appendingPathComponent(voiceDataFilename)

        let sliceStart = trimStart
        let sliceLength = effectiveWindowDuration

        do {
            AppDirectories.ensureCreated()
            _ = try await Task.detached(priority: .userInitiated) {
                try CloneSafety.prepareReferenceWAV(
                    sourceURL: clonedSampleURL,
                    destinationURL: referenceDestination,
                    startSeconds: sliceStart,
                    durationSeconds: sliceLength
                )
            }.value
            try await appState.engine.cloneVoice(
                referenceURL: referenceDestination,
                savingTo: voiceDataDestination
            )
            let savedVoice: VoiceProfile
            if let replacing = replacingVoice {
                appState.voiceStore.replaceSample(
                    for: replacing.id,
                    referenceFilename: referenceFilename,
                    voiceDataFilename: voiceDataFilename
                )
                appState.voiceStore.rename(replacing, to: trimmedName)
                savedVoice = appState.voiceStore.clonedVoices.first(where: { $0.id == replacing.id }) ?? replacing
            } else {
                let voice = VoiceProfile(
                    id: targetID,
                    name: trimmedName,
                    kind: .cloned,
                    presetID: nil,
                    referenceFilename: referenceFilename,
                    voiceDataFilename: voiceDataFilename,
                    createdAt: Date()
                )
                appState.voiceStore.add(voice)
                savedVoice = voice
            }

            let versionedDest = TTSEngine.cachedVoiceDataURL(for: targetID, language: appState.engine.language)
            if versionedDest.standardizedFileURL != voiceDataDestination.standardizedFileURL {
                try? FileManager.default.removeItem(at: versionedDest)
                try? FileManager.default.copyItem(at: voiceDataDestination, to: versionedDest)
            }

            if makeDefaultVoice {
                appState.select(savedVoice)
            }
            lastCreatedVoice = savedVoice

            if self.sampleURL == clonedSampleURL {
                if appState.player.playingKey == Self.previewKey {
                    appState.player.stop()
                }
                if clonedSampleURL != recorder.recordedURL {
                    try? FileManager.default.removeItem(at: clonedSampleURL)
                }
                self.sampleURL = nil
                appState.activeCloneURL = nil
                sampleDuration = nil
                sampleName = ""
                waveformBins = []
                trimStart = 0
                bestCandidate = nil
                if replacingVoice == nil {
                    voiceName = ""
                }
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

/// Interactive 64-bin waveform scrubber highlighting the chosen 5–10 s clone window.
private struct CloneTrimWaveformView: View {
    var bins: [Float]
    var totalDuration: TimeInterval
    @Binding var windowStart: TimeInterval
    var windowDuration: TimeInterval
    var highlightColor: Color
    var onScrubEnded: () -> Void

    @State private var dragBaseStart: TimeInterval?

    private var displayedBins: [Float] {
        bins.isEmpty ? [Float](repeating: 0.2, count: 64) : bins
    }

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let count = displayedBins.count
            let startFrac = max(0, min(1, windowStart / max(totalDuration, 0.01)))
            let endFrac = max(startFrac, min(1, (windowStart + windowDuration) / max(totalDuration, 0.01)))
            let windowX = startFrac * width
            let windowW = max(12, (endFrac - startFrac) * width)

            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(highlightColor.opacity(0.14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(highlightColor, lineWidth: 1.5)
                    )
                    .frame(width: windowW, height: geo.size.height)
                    .offset(x: windowX)

                HStack(alignment: .center, spacing: 2) {
                    ForEach(Array(displayedBins.enumerated()), id: \.offset) { idx, level in
                        let frac = (Double(idx) + 0.5) / Double(count)
                        let inside = frac >= startFrac && frac <= endFrac
                        Capsule()
                            .fill(inside ? highlightColor : Theme.textSecondary.opacity(0.32))
                            .frame(maxWidth: .infinity)
                            .frame(height: max(8, CGFloat(level) * (geo.size.height - 16)))
                    }
                }
                .padding(.horizontal, 4)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let maxStart = max(0, totalDuration - windowDuration)
                        guard maxStart > 0 else { return }
                        if dragBaseStart == nil { dragBaseStart = windowStart }
                        let deltaSeconds = (Double(value.translation.width) / Double(width)) * totalDuration
                        windowStart = max(0, min(maxStart, (dragBaseStart ?? windowStart) + deltaSeconds))
                    }
                    .onEnded { _ in
                        dragBaseStart = nil
                        onScrubEnded()
                    }
            )
        }
        .frame(height: 76)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Audio waveform trim selector")
        .accessibilityValue("Selected from \(PocketFormatters.time(windowStart)) to \(PocketFormatters.time(min(totalDuration, windowStart + windowDuration)))")
        .accessibilityAdjustableAction { direction in
            let maxStart = max(0, totalDuration - windowDuration)
            guard maxStart > 0 else { return }
            switch direction {
            case .increment:
                windowStart = min(maxStart, windowStart + 1)
                onScrubEnded()
            case .decrement:
                windowStart = max(0, windowStart - 1)
                onScrubEnded()
            @unknown default:
                break
            }
        }
    }
}
