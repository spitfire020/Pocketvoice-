import SwiftUI

struct SpeakGenerationCard: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme

    var isGenerating: Bool
    var chunkProgress: (done: Int, total: Int)?
    var generationProgress: TTSEngine.GenerationProgress?
    var activeGenerationText: String
    var liveSentenceProgress: Double?
    var onCancelGeneration: () -> Void

    var body: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        if isGenerating {
            Card(style: .hero) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        if let p = generationProgress, p.chunkTotal > 1 {
                            Text("Part \(min(p.chunkDone + 1, p.chunkTotal)) of \(p.chunkTotal)")
                                .font(.subheadline.weight(.semibold))
                        } else if let chunkProgress, chunkProgress.total > 1 {
                            Text("Part \(min(chunkProgress.done + 1, chunkProgress.total)) of \(chunkProgress.total)")
                                .font(.subheadline.weight(.semibold))
                        } else if appState.liveStream.isActive {
                            Text(appState.liveStream.isPaused ? "Live playback paused" : "Streaming live")
                                .font(.subheadline.weight(.semibold))
                        } else {
                            Text("Generating speech…")
                                .font(.subheadline.weight(.semibold))
                        }
                        if appState.liveStream.isActive && !appState.liveStream.isPaused {
                            StatusPill(title: "Live", systemImage: "dot.radiowaves.left.and.right", tint: accent)
                        }
                        Spacer()
                        if let generationProgress {
                            Text("\(Int((generationProgress.fraction * 100).rounded()))%")
                                .font(.subheadline.weight(.bold).monospacedDigit())
                                .foregroundStyle(Theme.accentText)
                        }
                    }

                    ProgressView(value: min(1, max(0, generationProgress?.fraction ?? 0)), total: 1)
                        .tint(accent)

                    HStack {
                        if let p = generationProgress {
                            if p.fraction >= 0.96 {
                                Text("Finishing up…")
                            } else if let eta = p.etaSeconds {
                                Text(PocketFormatters.eta(eta))
                            } else {
                                Text("Estimating time…")
                            }
                            Spacer()
                            let speedSuffix = p.speedRTFx.map { " · \(String(format: "%.1f×", $0))" } ?? ""
                            Text("\(PocketFormatters.elapsed(p.elapsedSeconds)) elapsed\(speedSuffix)")
                                .monospacedDigit()
                        } else {
                            Text("Estimating time…")
                            Spacer()
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryText(for: colorScheme))

                    HStack(spacing: 10) {
                        if appState.liveStream.isActive {
                            liveSpeedMenu(accent: accent)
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
                                .foregroundStyle(Theme.palette.primaryButtonForeground(for: colorScheme))
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(Theme.accentColor)
                            .frame(minHeight: Theme.minTouchTarget)
                        }
                        Button(role: .destructive) {
                            appState.liveStream.stop()
                            onCancelGeneration()
                        } label: {
                            Label(appState.liveStream.isActive ? "Stop" : "Cancel generation", systemImage: "stop.fill")
                                .frame(maxWidth: appState.liveStream.isActive ? .infinity : nil)
                        }
                        .buttonStyle(.bordered)
                        .tint(Theme.accentText)
                        .frame(minHeight: Theme.minTouchTarget)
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
        } else if appState.liveStream.isActive {
            Card(style: .hero) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        WaveformView(isActive: !appState.liveStream.isPaused, barCount: 8, maxHeight: 24)
                            .frame(width: 45, height: 24)
                            .clipped()
                        Text(appState.liveStream.isPaused ? "Live playback paused" : "Finishing live playback…")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Spacer()
                        liveSpeedMenu(accent: accent)
                        Button {
                            if appState.liveStream.isPaused {
                                appState.liveStream.resume()
                            } else {
                                appState.liveStream.pause()
                            }
                        } label: {
                            Image(systemName: appState.liveStream.isPaused ? "play.fill" : "pause.fill")
                                .foregroundStyle(Theme.palette.primaryButtonForeground(for: colorScheme))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.accentColor)
                        .frame(minWidth: Theme.minTouchTarget, minHeight: Theme.minTouchTarget)
                        .accessibilityLabel(appState.liveStream.isPaused ? "Resume live playback" : "Pause live playback")
                        Button("Stop") {
                            appState.liveStream.stop()
                        }
                        .buttonStyle(.bordered)
                        .tint(Theme.accentText)
                        .frame(minHeight: Theme.minTouchTarget)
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
        }
    }

    private func liveSpeedMenu(accent: Color) -> some View {
        let rates: [Float] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0]
        return Menu {
            ForEach(rates, id: \.self) { rate in
                Button {
                    appState.liveStream.playbackRate = rate
                } label: {
                    if abs(appState.liveStream.playbackRate - rate) < 0.01 {
                        Label(PocketFormatters.speed(rate), systemImage: "checkmark")
                    } else {
                        Text(PocketFormatters.speed(rate))
                    }
                }
            }
        } label: {
            Text(PocketFormatters.speed(appState.liveStream.playbackRate))
                .font(.caption.weight(.bold).monospacedDigit())
                .foregroundStyle(Theme.accentText)
                .padding(.horizontal, 10)
                .frame(minHeight: Theme.minTouchTarget)
                .background(accent.opacity(colorScheme == .dark ? 0.16 : 0.10), in: Capsule())
        }
        .accessibilityLabel("Live playback speed \(PocketFormatters.speed(appState.liveStream.playbackRate))")
    }
}

struct SpeakStickyGenerateBar: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme

    var isVisible: Bool
    var isGenerating: Bool
    var generationProgress: TTSEngine.GenerationProgress?
    var streamWhileGenerating: Bool
    var usesVoiceControls: Bool
    var compactEstimate: String
    var shortEstimate: String
    var canGenerate: Bool
    var onCancel: () -> Void
    var onGenerate: () -> Void

    var body: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        if isVisible {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    AcousticVoiceOrb(name: appState.selectedVoice.name, size: 32, isCloned: appState.selectedVoice.isCloned, isActive: isGenerating)
                    VStack(alignment: .leading, spacing: 1) {
                        if isGenerating, let p = generationProgress {
                            Text("\(Int((p.fraction * 100).rounded()))% complete")
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                .foregroundStyle(Theme.accentText)
                            Text(p.etaSeconds.map { PocketFormatters.eta($0) } ?? "Estimating time…")
                                .font(.caption)
                                .foregroundStyle(Theme.secondaryText(for: colorScheme))
                                .lineLimit(1)
                        } else {
                            Text(appState.selectedVoice.name)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Text(streamWhileGenerating && !usesVoiceControls ? "Live · \(compactEstimate)" : shortEstimate)
                                .font(.caption)
                                .foregroundStyle(Theme.secondaryText(for: colorScheme))
                                .lineLimit(1)
                        }
                    }
                    Spacer()
                    if isGenerating {
                        Button("Cancel", role: .destructive) {
                            appState.liveStream.stop()
                            onCancel()
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.danger)
                        .frame(minHeight: Theme.minTouchTarget)
                    } else {
                        Button(action: onGenerate) {
                            HStack(spacing: 6) {
                                Image(systemName: streamWhileGenerating && !usesVoiceControls ? "waveform" : "play.fill")
                                    .font(.caption.weight(.bold))
                                Text(streamWhileGenerating && !usesVoiceControls ? "Listen live" : "Generate")
                                    .font(.subheadline.weight(.bold))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(canGenerate ? Theme.backgroundColor : Theme.textSecondary)
                            .padding(.horizontal, 18)
                            .frame(minHeight: 44)
                            .background(canGenerate ? Theme.textPrimary : Theme.elevatedColor,
                                        in: Capsule())
                        }
                        .buttonStyle(PressableButtonStyle())
                        .disabled(!canGenerate)
                        .accessibilityLabel(streamWhileGenerating && !usesVoiceControls ? "Listen now" : "Generate speech")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            .background(Theme.palette.surface(for: .standard, scheme: colorScheme),
                        in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .strokeBorder(Theme.hairlineBorder(for: .standard, scheme: colorScheme), lineWidth: 0.75))
            .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}
