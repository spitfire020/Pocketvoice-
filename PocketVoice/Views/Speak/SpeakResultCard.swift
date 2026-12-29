import SwiftUI

struct SpeakResultCard: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme

    var url: URL
    var generatedText: String
    var generatedVoiceName: String
    var generatedVoiceIsCloned: Bool
    var generatedSourceTitle: String?
    var generatedSourceDomain: String?
    var generatedParagraphTimings: [ParagraphTiming]?
    var isSpeakPreviewLoaded: Bool
    var isSpeakPreviewPlaying: Bool
    var sentenceProgress: Double?
    var savedToLibrary: Bool
    var isSavingToLibrary: Bool
    var previewSpeeds: [Float]
    @Binding var scrubPosition: Double?
    @Binding var scrubActive: Bool
    var onTapSentence: (Double) -> Void
    var onTogglePlay: () -> Void
    var onOpenPlayer: () -> Void
    var onSave: () -> Void

    var body: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        let success = Theme.success(for: colorScheme)
        let tileShape = RoundedRectangle(cornerRadius: 14, style: .continuous)

        Card(style: .hero) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    AcousticVoiceOrb(name: generatedVoiceName, size: 40, isCloned: generatedVoiceIsCloned, isActive: isSpeakPreviewPlaying)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(generatedSourceTitle ?? "Generated with \(generatedVoiceName)")
                            .font(.system(.headline, design: .serif).weight(.bold))
                            .lineLimit(1)
                        Text([generatedVoiceName, generatedSourceDomain].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(Theme.secondaryText(for: colorScheme))
                            .lineLimit(1)
                    }
                    Spacer()
                    WaveformView(isActive: isSpeakPreviewPlaying, barCount: 10, maxHeight: 28)
                        .frame(width: 57, height: 28)
                        .clipped()
                }

                TranscriptHighlightView(
                    text: generatedText,
                    progress: sentenceProgress,
                    paragraphTimings: generatedParagraphTimings,
                    compact: true,
                    onTapSentence: onTapSentence
                )

                if isSpeakPreviewLoaded && appState.player.duration > 0 {
                    VStack(spacing: 4) {
                        Slider(
                            value: Binding(
                                get: { scrubPosition ?? appState.player.currentTime },
                                set: { newValue in
                                    if scrubActive {
                                        scrubPosition = newValue
                                    } else if isSpeakPreviewLoaded {
                                        appState.player.seek(to: newValue)
                                        scrubPosition = nil
                                    }
                                }
                            ),
                            in: 0...max(appState.player.duration, 1)
                        ) { editing in
                            if editing {
                                scrubActive = true
                            } else {
                                if scrubActive, let pos = scrubPosition, isSpeakPreviewLoaded {
                                    appState.player.seek(to: pos)
                                }
                                scrubActive = false
                                scrubPosition = nil
                            }
                        }
                        .tint(accent)
                        .accessibilityLabel("Playback position")
                        .accessibilityValue("\(PocketFormatters.time(scrubPosition ?? appState.player.currentTime)) of \(PocketFormatters.time(appState.player.duration))")
                        HStack {
                            Text(PocketFormatters.time(scrubPosition ?? appState.player.currentTime))
                            Spacer()
                            Text("-" + PocketFormatters.time(max(0, appState.player.duration - (scrubPosition ?? appState.player.currentTime))))
                        }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(Theme.secondaryText(for: colorScheme))
                    }
                }

                // Row 1: Primary transport — true circles flanking Play/Pause.
                HStack(spacing: 12) {
                    Button {
                        appState.player.skip(by: -15)
                    } label: {
                        Image(systemName: "gobackward.15")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(isSpeakPreviewLoaded ? accent : .secondary)
                            .frame(width: 48, height: 48)
                            .background(
                                isSpeakPreviewLoaded
                                    ? accent.opacity(colorScheme == .dark ? 0.18 : 0.11)
                                    : Theme.elevatedColor,
                                in: Circle()
                            )
                            .overlay(
                                Circle().strokeBorder(
                                    isSpeakPreviewLoaded ? accent.opacity(0.26) : Color.clear,
                                    lineWidth: 0.7
                                )
                            )
                    }
                    .buttonStyle(PressableButtonStyle())
                    .disabled(!isSpeakPreviewLoaded)
                    .accessibilityLabel("Skip back 15 seconds")

                    PrimaryButton(
                        title: isSpeakPreviewPlaying ? "Pause" : "Play",
                        systemImage: isSpeakPreviewPlaying ? "pause.fill" : "play.fill",
                        action: onTogglePlay
                    )

                    Button {
                        appState.player.skip(by: 15)
                    } label: {
                        Image(systemName: "goforward.15")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(isSpeakPreviewLoaded ? accent : .secondary)
                            .frame(width: 48, height: 48)
                            .background(
                                isSpeakPreviewLoaded
                                    ? accent.opacity(colorScheme == .dark ? 0.18 : 0.11)
                                    : Theme.elevatedColor,
                                in: Circle()
                            )
                            .overlay(
                                Circle().strokeBorder(
                                    isSpeakPreviewLoaded ? accent.opacity(0.26) : Color.clear,
                                    lineWidth: 0.7
                                )
                            )
                    }
                    .buttonStyle(PressableButtonStyle())
                    .disabled(!isSpeakPreviewLoaded)
                    .accessibilityLabel("Skip forward 15 seconds")
                }

                // Row 2: Secondary utility tiles — icon above label so words never break mid-line.
                HStack(spacing: 8) {
                    Menu {
                        ForEach(previewSpeeds, id: \.self) { speed in
                            Button {
                                appState.player.playbackRate = speed
                            } label: {
                                if abs(appState.player.playbackRate - speed) < 0.01 {
                                    Label(PocketFormatters.speed(speed), systemImage: "checkmark")
                                } else {
                                    Text(PocketFormatters.speed(speed))
                                }
                            }
                        }
                    } label: {
                        resultTileLabel(
                            title: PocketFormatters.speed(appState.player.playbackRate),
                            systemImage: "gauge.with.dots.needle.50percent",
                            tint: accent,
                            shape: tileShape
                        )
                    }
                    .accessibilityLabel("Playback speed \(PocketFormatters.speed(appState.player.playbackRate))")

                    Button(action: onOpenPlayer) {
                        resultTileLabel(
                            title: "Reader",
                            systemImage: "arrow.up.left.and.arrow.down.right",
                            tint: accent,
                            shape: tileShape
                        )
                    }
                    .buttonStyle(PressableButtonStyle())
                    .accessibilityLabel("Open in the reader")

                    Button(action: onSave) {
                        if isSavingToLibrary {
                            VStack(spacing: 4) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Saving")
                                    .font(.caption2.weight(.semibold))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(accent)
                            .frame(maxWidth: .infinity, minHeight: 50)
                            .background(accent.opacity(colorScheme == .dark ? 0.16 : 0.10), in: tileShape)
                            .overlay(tileShape.strokeBorder(accent.opacity(0.22), lineWidth: 0.7))
                        } else {
                            resultTileLabel(
                                title: savedToLibrary ? "Saved" : "Save",
                                systemImage: savedToLibrary ? "checkmark.circle.fill" : "arrow.down.circle",
                                tint: savedToLibrary ? success : accent,
                                shape: tileShape
                            )
                        }
                    }
                    .buttonStyle(PressableButtonStyle())
                    .disabled(savedToLibrary || isSavingToLibrary)
                    .accessibilityLabel(savedToLibrary ? "Saved to library" : isSavingToLibrary ? "Saving to library" : "Save to library")

                    ShareLink(item: url) {
                        resultTileLabel(
                            title: "Share",
                            systemImage: "square.and.arrow.up",
                            tint: accent,
                            shape: tileShape
                        )
                    }
                    .buttonStyle(PressableButtonStyle())
                    .accessibilityLabel("Share generated WAV file")
                }
            }
        }
    }

    private func resultTileLabel(
        title: String,
        systemImage: String,
        tint: Color,
        shape: RoundedRectangle
    ) -> some View {
        VStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.subheadline.weight(.semibold))
            Text(title)
                .font(.caption2.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.82)
        }
        .foregroundStyle(tint)
        .frame(maxWidth: .infinity, minHeight: 50)
        .background(tint.opacity(colorScheme == .dark ? 0.16 : 0.10), in: shape)
        .overlay(shape.strokeBorder(tint.opacity(0.22), lineWidth: 0.7))
    }
}
