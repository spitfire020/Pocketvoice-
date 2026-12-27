import SwiftUI

struct SpeakControlsSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @Binding var voiceSpeed: Double
    @Binding var voicePitch: Double
    @Binding var dialogueMode: Bool
    @Binding var dialogueVoiceKey: String
    @Binding var voicePolishRaw: String
    @Binding var streamWhileGenerating: Bool
    var usesVoiceControls: Bool
    var resolvedDialogueVoice: VoiceProfile
    var voiceKeyProvider: (VoiceProfile) -> String
    var onInsertMarkup: (String) -> Void
    @AppStorage("listeningMode") private var listeningModeRaw = ListeningMode.focus.rawValue

    var body: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        VStack(alignment: .leading, spacing: 8) {
                            eyebrowLabel("LISTENING MODE")
                            PaperSegmentedPicker(
                                options: ListeningMode.allCases.map {
                                    (value: $0.rawValue, title: $0.title, systemImage: String?.none)
                                },
                                selection: $listeningModeRaw)
                            .onChange(of: listeningModeRaw) { _, _ in
                                UserDefaults.standard.set(true, forKey: "listeningModePendingApply")
                            }
                            Text((ListeningMode(rawValue: listeningModeRaw) ?? .focus).detail)
                                .font(.caption)
                                .foregroundStyle(Theme.textSecondary)
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            eyebrowLabel("EXPRESSIVENESS")
                            PaperSegmentedPicker(
                                options: TTSEngine.Expressiveness.allCases.map {
                                    (value: $0, title: $0.title, systemImage: String?.none)
                                },
                                selection: Binding(
                                    get: { appState.engine.expressiveness },
                                    set: { appState.engine.expressiveness = $0 }))
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            eyebrowLabel("STUDIO POLISH (ON SAVE)")
                            PaperSegmentedPicker(
                                options: VoicePolishPreset.allCases.map {
                                    (value: $0, title: $0.title, systemImage: String?.none)
                                },
                                selection: Binding(
                                    get: { VoicePolishPreset(rawValue: voicePolishRaw) ?? .natural },
                                    set: { voicePolishRaw = $0.rawValue }))
                        }

                        Divider().overlay(Theme.hairline)

                        VStack(alignment: .leading, spacing: 14) {
                            Toggle(isOn: $streamWhileGenerating) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Stream live while generating")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Theme.textPrimary)
                                    Text("Bypassed when speed, pitch, or dialogue active.")
                                        .font(.caption)
                                        .foregroundStyle(Theme.textSecondary)
                                }
                            }
                            .tint(accent)

                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text("Generation speed")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(Theme.textPrimary)
                                    Spacer()
                                    Text(PocketFormatters.speed(Float(voiceSpeed)))
                                        .font(.caption.monospacedDigit().weight(.bold))
                                        .foregroundStyle(Theme.accentText)
                                }
                                Slider(value: $voiceSpeed, in: 0.5...2, step: 0.05)
                                    .tint(accent)
                                    .accessibilityLabel("Generation speed")
                                    .accessibilityValue(PocketFormatters.speed(Float(voiceSpeed)))
                            }

                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text("Pitch shift")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(Theme.textPrimary)
                                    Spacer()
                                    Text(voicePitch == 0 ? "0 st" : String(format: "%+.0f st", voicePitch))
                                        .font(.caption.monospacedDigit().weight(.bold))
                                        .foregroundStyle(Theme.accentText)
                                }
                                Slider(value: $voicePitch, in: -6...6, step: 1)
                                    .tint(accent)
                                    .accessibilityLabel("Pitch")
                                    .accessibilityValue(voicePitch == 0 ? "Normal" : String(format: "%+.0f semitones", voicePitch))
                            }
                        }

                        Divider().overlay(Theme.hairline)

                        VStack(alignment: .leading, spacing: 10) {
                            Toggle(isOn: $dialogueMode) {
                                Text("Dialogue mode (two voices)")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Theme.textPrimary)
                            }
                            .tint(accent)
                            if dialogueMode {
                                Menu {
                                    ForEach(PresetVoices.all.filter { voiceKeyProvider($0) != voiceKeyProvider(appState.selectedVoice) }) { voice in
                                        Button {
                                            dialogueVoiceKey = voiceKeyProvider(voice)
                                        } label: {
                                            if voiceKeyProvider(voice) == voiceKeyProvider(resolvedDialogueVoice) {
                                                Label(voice.name, systemImage: "checkmark")
                                            } else {
                                                Text(voice.name)
                                            }
                                        }
                                    }
                                    if !appState.voiceStore.clonedVoices.isEmpty {
                                        Section("My cloned voices") {
                                            ForEach(appState.voiceStore.clonedVoices.filter { voiceKeyProvider($0) != voiceKeyProvider(appState.selectedVoice) }) { voice in
                                                Button {
                                                    dialogueVoiceKey = voiceKeyProvider(voice)
                                                } label: {
                                                    if voiceKeyProvider(voice) == voiceKeyProvider(resolvedDialogueVoice) {
                                                        Label(voice.name, systemImage: "checkmark")
                                                    } else {
                                                        Text(voice.name)
                                                    }
                                                }
                                            }
                                        }
                                    }
                                } label: {
                                    HStack {
                                        Text("Second voice (B:)")
                                            .font(.subheadline)
                                            .foregroundStyle(Theme.textSecondary)
                                        Spacer()
                                        Text(resolvedDialogueVoice.name)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(Theme.textPrimary)
                                        Image(systemName: "chevron.down")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(Theme.textSecondary)
                                    }
                                    .padding(.horizontal, 14)
                                    .frame(minHeight: 44)
                                    .background(Theme.elevatedColor, in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.75))
                                }
                                if voiceKeyProvider(resolvedDialogueVoice) == voiceKeyProvider(appState.selectedVoice) {
                                    Text("Choose a different second voice — dialogue needs two distinct voices.")
                                        .font(.caption)
                                        .foregroundStyle(Theme.danger)
                                }
                                Text("Label lines “A: …” and “B: …”, or paragraphs alternate automatically.")
                                    .font(.caption)
                                    .foregroundStyle(Theme.textSecondary)
                            }
                        }

                        Divider().overlay(Theme.hairline)

                        VStack(alignment: .leading, spacing: 10) {
                            eyebrowLabel("INSERT SPEECH MARKUP")
                            HStack(spacing: 8) {
                                Button {
                                    onInsertMarkup("[pause 1s]")
                                    dismiss()
                                } label: {
                                    Text("+ [pause 1s]")
                                        .font(.caption.weight(.semibold).monospaced())
                                        .foregroundStyle(Theme.textPrimary)
                                        .padding(.horizontal, 14)
                                        .frame(minHeight: 38)
                                        .background(Theme.surfaceColor, in: Capsule())
                                        .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
                                }
                                .buttonStyle(PressableButtonStyle())

                                Button {
                                    onInsertMarkup("**emphasis**")
                                    dismiss()
                                } label: {
                                    Text("+ **emphasis**")
                                        .font(.caption.weight(.semibold).monospaced())
                                        .foregroundStyle(Theme.textPrimary)
                                        .padding(.horizontal, 14)
                                        .frame(minHeight: 38)
                                        .background(Theme.surfaceColor, in: Capsule())
                                        .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
                                }
                                .buttonStyle(PressableButtonStyle())
                            }
                            if usesVoiceControls {
                                Text("Live playback pauses automatically while speed/pitch, markup, or dialogue mode are active.")
                                    .font(.caption)
                                    .foregroundStyle(Theme.textSecondary)
                            }
                        }
                    }
                    .padding(.horizontal, Theme.screenMargin)
                    .padding(.vertical, 18)
                }
            }
            .navigationTitle("Voice & controls")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Reset") {
                        voiceSpeed = 1.0
                        voicePitch = 0.0
                        dialogueMode = false
                        voicePolishRaw = VoicePolishPreset.natural.rawValue
                        appState.engine.expressiveness = .natural
                        streamWhileGenerating = true
                    }
                    .foregroundStyle(Theme.accentText)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                        .foregroundStyle(Theme.accentText)
                }
            }
        }
        .paperSheet()
    }

    private func eyebrowLabel(_ title: String) -> some View {
        Text(title)
            .font(.caption2.weight(.bold))
            .tracking(1.1)
            .foregroundStyle(Theme.accentText)
    }
}
