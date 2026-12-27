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
    @FocusState private var isKeyboardFocused: Bool

    private static let maxImportBytes = 500_000_000
    private static let previewKey = "clone-preview"
    private static let testPreviewKey = "clone-ready-test"

    private let suggestedScript = """
    The morning light came through the window as I made a cup of tea. \
    Outside, the street was quiet, and somewhere in the distance a train \
    was passing.
    """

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
        if sampleURL != nil {
            if !voiceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasConsent || isCloning {
                return 2
            }
            return 1
        }
        return 0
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
                        sourceChoiceRow

                        if isExtractingImport {
                            extractingCard
                        } else if sampleURL == nil || recorder.isRecording {
                            recordCard
                        }

                        if sampleURL != nil && !recorder.isRecording {
                            trimCard
                            detailsCard
                        } else if !isExtractingImport {
                            modelPrivacyHint
                            checklistCard
                        }
                    }
                    .padding(.horizontal, Theme.screenMargin)
                    .padding(.top, replacingVoice != nil ? 16 : 8)
                    .padding(.bottom, 32)
                    .animation(.spring(response: 0.35, dampingFraction: 0.85), value: sampleURL)
                    .animation(.easeInOut(duration: 0.2), value: currentStep)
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
        VStack(alignment: .leading, spacing: 10) {
            HStack {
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
                            .foregroundStyle(Theme.accentText)
                            .frame(minHeight: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Cancel voice cloning")
                }
                Spacer()
                Text("STEP \(currentStep + 1) OF 3")
                    .font(.caption2.weight(.bold)).tracking(1.1)
                    .foregroundStyle(Theme.accentText)
                Spacer()
                if replacingVoice != nil || horizontalSizeClass != .regular {
                    Text("Cancel")
                        .font(.subheadline.weight(.semibold))
                        .hidden()
                        .accessibilityHidden(true)
                }
            }

            StepIndicator(steps: ["Sample", "Trim", "Consent"], currentIndex: currentStep)

            VStack(alignment: .leading, spacing: 4) {
                Text(replacingVoice != nil ? "Replace sample" : "Clone a voice")
                    .font(.system(size: 30, weight: .semibold, design: .serif))
                    .foregroundStyle(Theme.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Text(replacingVoice != nil
                     ? "Swap in a clearer recording or upload without losing your voice name."
                     : "Record 10 seconds or upload WAV, M4A, MP3, or MOV/MP4.")
                    .font(.subheadline)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
    }

    private var sourceChoiceRow: some View {
        PaperSegmentedPicker(
            options: [
                (value: SourceMode.record, title: "Record now", systemImage: String?.some("mic.fill")),
                (value: SourceMode.upload, title: "Upload file", systemImage: String?.some("arrow.up.doc.fill")),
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
                        isImporting = true
                    } else {
                        sourceMode = .record
                    }
                }
            )
        )
        .disabled(isCloning || isExtractingImport)
        .accessibilityLabel("Voice sample source")
    }

    private var modelPrivacyHint: some View {
        let needsModel = !appState.engine.isCachedOnDisk && appState.engine.modelState == .notPrepared
        return HStack(spacing: 6) {
            Image(systemName: "lock.shield")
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
        return VStack(spacing: 18) {
            Card(style: .standard, padding: 16) {
                VStack(alignment: .leading, spacing: 14) {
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
                        Spacer()
                        Text("\(PocketFormatters.time(displayedTime)) / \(PocketFormatters.time(AudioRecorder.maxDuration))")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                    }
                    liveRecordWaveform
                    Divider().overlay(Theme.hairline)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(recorder.isRecording
                             ? (recorder.elapsed < 5 ? "Keep reading clearly…" : "Great length — tap stop when ready.")
                             : "Read this aloud in a quiet room:")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(recorder.isRecording && recorder.elapsed >= 5 ? Theme.accentText : Theme.textSecondary)
                        Text("“\(suggestedScript)”")
                            .font(.system(.body, design: .serif).italic())
                            .foregroundStyle(Theme.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            // Tactile Voice-Memos-style shutter trigger (never clipped without tab bar)
            VStack(spacing: 8) {
                Button {
                    Task { await toggleRecording() }
                } label: {
                    ZStack {
                        Circle()
                            .strokeBorder(Theme.recordColor, lineWidth: 3)
                            .frame(width: 74, height: 74)
                        Circle()
                            .fill(Theme.recordColor)
                            .frame(width: 58, height: 58)
                        if recorder.isRecording {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(Theme.onCover)
                                .frame(width: 20, height: 20)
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

                Text(recorder.isRecording ? "Tap to stop" : "Start recording")
                    .font(.caption.weight(.semibold))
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
            ForEach(Array(bars.enumerated()), id: \.offset) { index, height in
                let offset = count - recordedLevels.count
                let isLive = recorder.isRecording && index >= offset
                Capsule()
                    .fill(isLive ? Theme.accentColor : Theme.textSecondary.opacity(0.32))
                    .frame(width: 3.5, height: height)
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

        return Card(style: .standard, padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(isImportedSample ? "TRIM UPLOADED SAMPLE" : "RECORDED SAMPLE")
                            .font(.caption2.weight(.bold)).tracking(1.1)
                            .foregroundStyle(Theme.accentText)
                        Text(sampleName.isEmpty ? "Reference sample" : sampleName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Text("\(PocketFormatters.time(trimStart))–\(PocketFormatters.time(end))")
                        .font(.caption.monospacedDigit().weight(.bold))
                        .foregroundStyle(Theme.textPrimary)
                }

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

                if isAnalysing || isFindingCleanest {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(isFindingCleanest ? "Finding the clearest stretch…" : "Checking selected window…")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                    }
                } else if let quality {
                    Label(quality.summary,
                          systemImage: quality.isUsable ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(quality.isUsable ? success : Theme.danger)
                }

                if showRecovery, let bestCandidate {
                    recoveryBanner(candidate: bestCandidate)
                }

                HStack(spacing: 10) {
                    Button {
                        Task { await toggleWindowPreview() }
                    } label: {
                        Label(isPreviewPlaying ? "Stop preview" : "Preview window",
                              systemImage: isPreviewPlaying ? "stop.fill" : "play.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .padding(.horizontal, 14)
                            .frame(minHeight: Theme.minTouchTarget)
                            .background(Theme.elevatedColor, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(PressableButtonStyle())
                    .disabled(isCloning || isExtractingImport)

                    Spacer()

                    Button {
                        showRedoConfirm = true
                    } label: {
                        Label("Replace", systemImage: "arrow.counterclockwise")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.accentText)
                            .frame(minHeight: Theme.minTouchTarget)
                    }
                    .buttonStyle(.plain)
                    .disabled(isCloning)
                }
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
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(isSelected ? Theme.onAccent : Theme.textPrimary)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 36)
                            .background(isSelected ? accent : Theme.elevatedColor, in: Capsule())
                            .opacity(isEnabled ? 1 : 0.4)
                    }
                    .buttonStyle(.plain)
                    .disabled(!isEnabled || isCloning)
                }

                if total > effectiveWindowDuration + 0.3 {
                    Button {
                        Task { await pickClearestWindow() }
                    } label: {
                        Label("Pick clearest \(Int(effectiveWindowDuration.rounded())) s", systemImage: "sparkles")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.accentText)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 36)
                            .background(Theme.elevatedColor, in: Capsule())
                            .overlay(Capsule().strokeBorder(accent.opacity(0.45), lineWidth: 0.8))
                    }
                    .buttonStyle(PressableButtonStyle())
                    .disabled(isFindingCleanest || isCloning)
                }
            }
        }
    }

    private func recoveryBanner(candidate: CloneSafety.TrimCandidate) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
        let start = PocketFormatters.time(candidate.startSeconds)
        let end = PocketFormatters.time(candidate.startSeconds + candidate.durationSeconds)
        return VStack(alignment: .leading, spacing: 8) {
            Text("We found a cleaner stretch in this file.")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.textPrimary)
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    trimStart = min(candidate.startSeconds, maxTrimStart)
                    quality = candidate.report
                }
            } label: {
                Label("Jump to clearest stretch (\(start)–\(end))", systemImage: "sparkles")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Theme.onAccent)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 38)
                    .background(Theme.accentColor, in: Capsule())
            }
            .buttonStyle(PressableButtonStyle())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Theme.elevatedColor, in: shape)
        .overlay(shape.strokeBorder(Theme.accentColor.opacity(0.35), lineWidth: 0.8))
    }

    // MARK: - Details, Consent & Voice Ready (Step 3)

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
                    TextField("Name this voice (e.g. Alex)", text: $voiceName)
                        .focused($isKeyboardFocused)
                        .submitLabel(.done)
                        .onSubmit { isKeyboardFocused = false }
                        .paperField()
                        .accessibilityLabel("Voice name")
                }

                Toggle(isOn: $makeDefaultVoice) {
                    Text("Use as default narrator")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Theme.textPrimary)
                }
                .tint(accent)
                .disabled(isCloning)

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
                    title: isCloning
                        ? (replacingVoice != nil ? "Updating voice…" : "Cloning on-device…")
                        : (replacingVoice != nil ? "Update voice sample" : "Create voice"),
                    systemImage: "person.wave.2.fill",
                    isLoading: isCloning,
                    isEnabled: canSave
                ) {
                    Task { await saveClone() }
                }

                if isCloning {
                    Text("First clone downloads the voice encoder on-device — keep Pocket Reader open.")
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
                    Text("Stored privately on this device.")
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
        .padding(14)
        .background(success.opacity(colorScheme == .dark ? 0.14 : 0.09), in: shape)
        .overlay(shape.strokeBorder(success.opacity(0.28), lineWidth: 0.8))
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
        if isPreviewPlaying {
            appState.player.stop()
            return
        }
        guard let sampleURL else { return }
        let total = sampleDuration ?? 0
        let length = effectiveWindowDuration
        if total <= length + 0.25 && trimStart <= 0.1 {
            appState.player.toggle(url: sampleURL, key: Self.previewKey, title: "Selected sample")
            return
        }
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("clone-preview-\(UUID().uuidString).wav")
        if let old = previewTempURL {
            try? FileManager.default.removeItem(at: old)
        }
        let start = trimStart
        do {
            _ = try await Task.detached(priority: .userInitiated) {
                try CloneSafety.sliceWAV(
                    sourceURL: sampleURL,
                    destinationURL: tempURL,
                    startSeconds: start,
                    durationSeconds: length
                )
            }.value
            previewTempURL = tempURL
            appState.player.play(url: tempURL, key: Self.previewKey, title: "Selected window")
        } catch {
            errorMessage = "Could not preview window: \(TTSEngine.friendlyMessage(for: error))"
        }
    }

    private func previewCreatedVoice(_ voice: VoiceProfile) async {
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
            if let size = (try? picked.resourceValues(forKeys: [.fileSizeKey]).fileSize),
               size > Self.maxImportBytes {
                errorMessage = "That file is too large (maximum 500 MB). Choose a shorter audio or video clip."
                return
            }
            try FileManager.default.copyItem(at: picked, to: copiedSource)
            if let size = (try? copiedSource.resourceValues(forKeys: [.fileSizeKey]).fileSize),
               size > Self.maxImportBytes {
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
                try CloneSafety.sliceWAV(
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
