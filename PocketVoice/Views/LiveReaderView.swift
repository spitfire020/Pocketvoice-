import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Text-first live reader: ~86% of the screen is the text, controls float
/// in a bottom dock. Tap any sentence to play from there; the current
/// sentence (and word) highlight from the actual played position; the
/// scrubber shows played / generated / ungenerated zones and snaps to
/// sentences; voice & settings live in a half-sheet and apply from the
/// next unplayed sentence.
struct LiveReaderView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ScaledMetric(relativeTo: .body) private var bodySize: CGFloat = 20
    @AppStorage("readerHintSeen") private var hintSeen = false
    @State private var showHint = false

    let text: String
    let title: String
    let initialSettings: LiveReaderSettings
    /// Called with assembled WAV data when the user taps Save (all generated).
    var onSave: ((Data) -> Void)? = nil

    @State private var reader = LiveReaderPlayer()
    @State private var settings: LiveReaderSettings
    @State private var showSettings = false
    @State private var followPlayback = true
    @State private var scrubPreviewIndex: Int?
    @State private var saved = false

    init(text: String, title: String, initialSettings: LiveReaderSettings,
         onSave: ((Data) -> Void)? = nil) {
        self.text = text
        self.title = title
        self.initialSettings = initialSettings
        self.onSave = onSave
        _settings = State(initialValue: initialSettings)
    }

    private var accent: Color { Theme.adaptiveAccent(for: colorScheme) }
    private let rates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0, 4.0]

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottom) {
                AppBackground()
                VStack(spacing: 0) {
                    header
                    // Text gets 82-88% of the height; dock floats over the rest.
                    if reader.sentences.isEmpty { emptyState.frame(height: geo.size.height * 0.86) } else { sentenceList.frame(height: geo.size.height * 0.86) }
                    Spacer(minLength: 0)
                }
                VStack(spacing: 8) {
                    if showHint && !hintSeen { hintPill }
                    if !followPlayback { followPill }
                    dock
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
                .animation(reduceMotion ? nil : .spring(duration: 0.35), value: followPlayback)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: showHint)
            }
        }
        .onAppear {
            appState.player.stop()
            appState.liveStream.stop()
            reader.start(text: text, title: title, settings: settings, engine: appState.engine)
            if !hintSeen { showHint = true; DispatchQueue.main.asyncAfter(deadline: .now() + 4) { showHint = false; hintSeen = true } }
        }
        .onDisappear { reader.stop() }
        .sheet(isPresented: $showSettings) {
            settingsSheet
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                HStack(spacing: 5) { if reader.isBuffering { ProgressView().controlSize(.mini) }; Text(statusLine) }
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryText(for: colorScheme))
            }
            Spacer()
            Button {
                followPlayback.toggle()
            } label: {
                Image(systemName: followPlayback ? "text.line.first.and.arrowtriangle.forward" : "hand.tap")
            }
            .accessibilityLabel(followPlayback ? "Following playback" : "Free scroll")
            if reader.allGenerated, let onSave {
                Button(saved ? "Saved" : "Save") {
                    if let data = reader.assembledWAV() {
                        onSave(data)
                        saved = true
                    }
                }
                .disabled(saved)
                .font(.subheadline.weight(.semibold))
            }
            Button("Done") { dismiss() }
                .font(.subheadline.weight(.semibold))
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 6)
    }

    private var statusLine: String {
        if let error = reader.errorMessage { return error }
        if reader.isFinished { return "Finished · \(reader.sentences.count) sentences" }
        if reader.isBuffering {
            return "Generating sentence \(reader.currentIndex + 1) of \(reader.sentences.count)…"
        }
        return "Sentence \(reader.currentIndex + 1) of \(reader.sentences.count) · \(reader.generatedCount) generated"
    }

    private var sentenceList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(reader.sentences) { sentence in
                        sentenceRow(sentence)
                            .id(sentence.id)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                // Clearance so the last sentences scroll above the dock.
                .padding(.bottom, 120)
            }
            .onChange(of: reader.currentIndex) { _, index in
                guard followPlayback else { return }
                withAnimation(.easeInOut(duration: 0.35)) {
                    proxy.scrollTo(index, anchor: .center)
                }
            }
        }
    }

    private func sentenceRow(_ sentence: LiveReaderPlayer.Sentence) -> some View {
        let isCurrent = sentence.id == reader.currentIndex && !reader.isFinished
        let isPlayed = sentence.id < reader.currentIndex || reader.isFinished
        let state = reader.states[sentence.id]
        return Button {
            haptic(); hintSeen = true; showHint = false; reader.seek(toSentence: sentence.id)
        } label: {
            HStack(alignment: .top, spacing: 8) {
                if state == .generating {
                    ProgressView().controlSize(.small).padding(.top, 4)
                } else if case .failed = state {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(.orange).padding(.top, 3)
                }
                Text(attributed(sentence, isCurrent: isCurrent))
                    .font(.system(size: bodySize, design: .serif))
                    .lineSpacing(bodySize * 0.32)
                    .tracking(0.2)
                    .multilineTextAlignment(.leading)
                    .foregroundStyle(
                        isCurrent ? Color.primary
                            : isPlayed ? Theme.secondaryText(for: colorScheme)
                            : Color.primary.opacity(0.75)
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(isCurrent ? accent.opacity(0.15) : Color.clear)
                    )
                    .overlay(alignment: .leading) {
                        Capsule().fill(isCurrent ? accent : Color.clear)
                            .frame(width: 3).padding(.vertical, 6)
                    }
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: isCurrent)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Sentence \(sentence.id + 1). \(sentence.text)")
        .accessibilityHint("Double tap to play from here")
        .accessibilityValue(isCurrent ? "Now playing" : isPlayed ? "Played" : "Not played yet")
        .accessibilityAddTraits(isCurrent ? [.isButton, .isSelected] : .isButton)
    }

    /// Word-level karaoke inside the current sentence, driven by the
    /// sample-accurate played fraction of that sentence.
    private func attributed(_ sentence: LiveReaderPlayer.Sentence, isCurrent: Bool) -> AttributedString {
        var result = AttributedString(sentence.text)
        guard isCurrent else { return result }
        let words = sentence.text.split(separator: " ", omittingEmptySubsequences: false)
        guard !words.isEmpty else { return result }
        let totalChars = max(1, sentence.text.count)
        var cursor = 0
        for word in words {
            let start = cursor
            let end = cursor + word.count
            cursor = end + 1
            let wordStart = Double(start) / Double(totalChars)
            let wordEnd = Double(end) / Double(totalChars)
            let fraction = reader.currentSentenceFraction
            if fraction >= wordStart, fraction < wordEnd + 0.02 {
                if let range = result.range(of: String(word),
                                             options: [],
                                             locale: nil) {
                    // Highlight first matching occurrence at/after cursor is
                    // approximated by word search; sentence background carries
                    // the primary cue if a word repeats.
                    result[range].backgroundColor = accent.opacity(0.45)
                    result[range].font = .system(size: bodySize, design: .serif).weight(.semibold)
                    result[range].underlineStyle = .single
                }
                break
            }
        }
        return result
    }


    private var hintPill: some View {
        Label("Tap any sentence to play from there", systemImage: "hand.tap.fill")
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(.regularMaterial, in: Capsule())
            .shadow(radius: 8, y: 3)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .onTapGesture { hintSeen = true; showHint = false }
    }
    private var followPill: some View {
        Button { haptic(); followPlayback = true } label: {
            Label("Return to playing sentence", systemImage: "arrow.down.to.line")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(accent, in: Capsule()).foregroundStyle(.white)
                .shadow(radius: 8, y: 3)
        }
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
    private var emptyState: some View {
        ContentUnavailableView("Nothing to read", systemImage: "text.book.closed",
            description: Text(reader.isBuffering ? "Preparing your text…" : "Add some text and tap Generate."))
    }
    private func haptic() {
        #if canImport(UIKit)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }

    // MARK: - Floating dock

    private var dock: some View {
        VStack(spacing: 8) {
            scrubber
            HStack(spacing: 18) {
                Button { haptic(); reader.previous() } label: {
                    Image(systemName: "backward.end.fill").font(.title3)
                }
                .accessibilityLabel("Previous sentence")

                Button { haptic(); reader.togglePlayPause() } label: {
                    ZStack {
                        Circle().fill(Theme.gradient(for: colorScheme))
                            .frame(width: 58, height: 58)
                        if reader.isBuffering {
                            ProgressView().tint(.white)
                        } else {
                            Image(systemName: reader.isPlaying ? "pause.fill" : "play.fill")
                                .font(.title2)
                                .foregroundStyle(.white)
                        }
                    }
                }
                .accessibilityLabel(reader.isPlaying ? "Pause" : "Play")

                Button { haptic(); reader.next() } label: {
                    Image(systemName: "forward.end.fill").font(.title3)
                }
                .accessibilityLabel("Next sentence")

                Spacer()

                Menu {
                    ForEach(rates, id: \.self) { rate in
                        Button {
                            reader.playbackRate = rate
                        } label: {
                            if reader.playbackRate == rate {
                                Label(PocketFormatters.speed(rate), systemImage: "checkmark")
                            } else {
                                Text(PocketFormatters.speed(rate))
                            }
                        }
                    }
                } label: {
                    Text(PocketFormatters.speed(reader.playbackRate))
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                }
                .accessibilityLabel("Playback speed, applies immediately")

                Button { showSettings = true } label: {
                    VStack(spacing: 1) {
                        Image(systemName: "slider.horizontal.3")
                        Text(settings.voice.name)
                            .font(.caption2)
                            .lineLimit(1)
                    }
                }
                .accessibilityLabel("Voice and settings. Changes apply from sentence \(reader.appliesFromIndex + 1)")
            }
            .padding(.horizontal, 6)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(reduceTransparency ? AnyShapeStyle(Color(.systemBackground)) : AnyShapeStyle(.ultraThinMaterial), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
        .shadow(color: .black.opacity(0.16), radius: 20, y: 8)
    }

    /// Three zones: played (accent), generated-but-unplayed (accent 35%),
    /// ungenerated (grey). Dragging snaps to sentence boundaries; seeking
    /// beyond the frontier prioritises generation there.
    private var scrubber: some View {
        VStack(spacing: 4) {
            GeometryReader { geo in
                let width = geo.size.width
                let played = reader.playedFraction
                let generated = max(played, reader.generatedFraction)
                let previewFraction = scrubPreviewIndex.map { idx in
                    reader.totalDuration > 0
                        ? reader.sentences.indices.prefix(idx).reduce(0) { $0 + reader.duration(of: $1) } / reader.totalDuration
                        : 0
                }
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.25))
                    Capsule().fill(accent.opacity(0.35))
                        .frame(width: width * generated)
                    Capsule().fill(accent)
                        .frame(width: width * played)
                    Circle()
                        .fill(Color.white)
                        .shadow(radius: 2)
                        .frame(width: 16, height: 16)
                        .offset(x: max(0, min(width - 16, width * (previewFraction ?? played) - 8)))
                }
                .frame(height: scrubPreviewIndex == nil ? 6 : 10)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: scrubPreviewIndex == nil)
                .contentShape(Rectangle().inset(by: -12))
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let fraction = min(1, max(0, value.location.x / max(1, width)))
                            scrubPreviewIndex = reader.sentenceIndex(forFraction: fraction)
                        }
                        .onEnded { _ in
                            if let target = scrubPreviewIndex {
                                reader.seek(toSentence: target)
                            }
                            scrubPreviewIndex = nil
                        }
                )
            }
            .frame(height: 8)
            HStack {
                Text(PocketFormatters.time(reader.elapsedDuration))
                Spacer()
                if let preview = scrubPreviewIndex {
                    Text("Sentence \(preview + 1) · \(reader.sentences.indices.contains(preview) ? String(reader.sentences[preview].text.prefix(42)) : \"\")")
                        .lineLimit(1)
                        .foregroundStyle(accent)
                } else if !reader.allGenerated {
                    Text("\(reader.generatedCount)/\(reader.sentences.count) generated")
                }
                Spacer()
                Text("−\(PocketFormatters.time(max(0, reader.totalDuration - reader.elapsedDuration)))")
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(Theme.secondaryText(for: colorScheme))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Progress. Sentence \(reader.currentIndex + 1) of \(reader.sentences.count)")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: reader.next()
            case .decrement: reader.previous()
            @unknown default: break
            }
        }
    }

    // MARK: - Settings half-sheet

    private var settingsSheet: some View {
        NavigationStack {
            Form {
                Section {
                    Label(
                        "Applies from sentence \(min(reader.sentences.count, reader.appliesFromIndex + 1)) — the current sentence keeps playing uninterrupted.",
                        systemImage: "arrow.turn.down.right"
                    )
                    .font(.subheadline)
                    .foregroundStyle(accent)
                }
                Section("Voice") {
                    ForEach(PresetVoices.all) { voice in
                        voiceRow(voice)
                    }
                    ForEach(appState.voiceStore.clonedVoices) { voice in
                        voiceRow(voice)
                    }
                }
                Section("Delivery") {
                    Picker("Expressiveness", selection: Binding(
                        get: { settings.expressiveness },
                        set: { settings.expressiveness = $0; reader.applySettings(settings) }
                    )) {
                        ForEach(TTSEngine.Expressiveness.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    Toggle("Dialogue mode (two voices)", isOn: Binding(
                        get: { settings.dialogue },
                        set: { settings.dialogue = $0; reader.applySettings(settings) }
                    ))
                }
                Section("Generation speed & pitch") {
                    HStack {
                        Text("Speed")
                        Slider(value: Binding(
                            get: { settings.controls.speed },
                            set: { settings.controls.speed = $0 }
                        ), in: 0.5...2, step: 0.05) { editing in
                            if !editing { reader.applySettings(settings) }
                        }
                        Text(PocketFormatters.speed(Float(settings.controls.speed)))
                            .font(.caption.monospacedDigit())
                            .frame(width: 48, alignment: .trailing)
                    }
                    HStack {
                        Text("Pitch")
                        Slider(value: Binding(
                            get: { settings.controls.pitchSemitones },
                            set: { settings.controls.pitchSemitones = $0 }
                        ), in: -6...6, step: 1) { editing in
                            if !editing { reader.applySettings(settings) }
                        }
                        Text(settings.controls.pitchSemitones == 0
                             ? "Normal"
                             : String(format: "%+.0f st", settings.controls.pitchSemitones))
                            .font(.caption.monospacedDigit())
                            .frame(width: 48, alignment: .trailing)
                    }
                    Text("Generation speed/pitch reshape unplayed sentences. Dock playback speed is instant and separate.")
                        .font(.caption)
                        .foregroundStyle(Theme.secondaryText(for: colorScheme))
                }
            }
            .navigationTitle("Voice & settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showSettings = false }
                }
            }
        }
    }

    private func voiceRow(_ voice: VoiceProfile) -> some View {
        Button {
            settings.voice = voice
            appState.select(voice)
            reader.applySettings(settings)
        } label: {
            HStack {
                Text(voice.name)
                    .foregroundStyle(Color.primary)
                if voice.isCloned {
                    Text("Cloned").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if settings.voice.presetID == voice.presetID,
                   settings.voice.id == voice.id || (voice.presetID != nil && settings.voice.presetID == voice.presetID) {
                    Image(systemName: "checkmark").foregroundStyle(accent)
                }
            }
        }
    }
}
