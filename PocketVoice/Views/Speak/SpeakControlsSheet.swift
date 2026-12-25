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
                    VStack(alignment: .leading, spacing: 14) {
                        Card {
                            VStack(alignment: .leading, spacing: 12) {
                                SectionTitle(title: "Listening mode",
                                             subtitle: "Retunes the reader: chrome, highlight, pace and sleep.")
                                Picker("Listening mode", selection: $listeningModeRaw) {
                                    ForEach(ListeningMode.allCases) { mode in
                                        Label(mode.title, systemImage: mode.systemImage)
                                            .tag(mode.rawValue)
                                    }
                                }
                                .pickerStyle(.segmented)
                                Text((ListeningMode(rawValue: listeningModeRaw) ?? .focus).detail)
                                    .font(.caption)
                                    .foregroundStyle(Theme.textSecondary)
                            }
                        }
                        Card {
                            VStack(alignment: .leading, spacing: 12) {
                                SectionTitle(title: "Delivery", subtitle: "Controls inflection and broadcast warmth.")
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("Expressiveness")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Theme.secondaryText(for: colorScheme))
                                    Picker(
                                        "Expressiveness",
                                        selection: Binding(
                                            get: { appState.engine.expressiveness },
                                            set: { appState.engine.expressiveness = $0 }
                                        )
                                    ) {
                                        ForEach(TTSEngine.Expressiveness.allCases) { option in
                                            Text(option.title).tag(option)
                                        }
                                    }
                                    .pickerStyle(.segmented)
                                }
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("Studio voice polish (on save)")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Theme.secondaryText(for: colorScheme))
                                    Picker(
                                        "Voice polish",
                                        selection: Binding(
                                            get: { VoicePolishPreset(rawValue: voicePolishRaw) ?? .natural },
                                            set: { voicePolishRaw = $0.rawValue }
                                        )
                                    ) {
                                        ForEach(VoicePolishPreset.allCases) { option in
                                            Text(option.title).tag(option)
                                        }
                                    }
                                    .pickerStyle(.segmented)
                                }
                                Toggle(isOn: $streamWhileGenerating) {
                                    Label("Stream live while generating", systemImage: "dot.radiowaves.left.and.right")
                                        .font(.subheadline)
                                }
                                .tint(accent)
                            }
                        }

                        Card {
                            VStack(alignment: .leading, spacing: 12) {
                                HStack {
                                    SectionTitle(title: "Speed & pitch")
                                    Spacer()
                                    if voiceSpeed != 1.0 || voicePitch != 0.0 {
                                        Button("Reset") {
                                            voiceSpeed = 1.0
                                            voicePitch = 0.0
                                        }
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(accent)
                                    }
                                }
                                HStack {
                                    Text("Speed").font(.subheadline)
                                    Slider(value: $voiceSpeed, in: 0.5...2, step: 0.05)
                                        .tint(accent)
                                    Text(PocketFormatters.speed(Float(voiceSpeed)))
                                        .font(.caption.monospacedDigit().weight(.semibold))
                                        .frame(width: 52, alignment: .trailing)
                                }
                                HStack {
                                    Text("Pitch").font(.subheadline)
                                    Slider(value: $voicePitch, in: -6...6, step: 1)
                                        .tint(accent)
                                    Text(voicePitch == 0 ? "Normal" : String(format: "%+.0f st", voicePitch))
                                        .font(.caption.monospacedDigit().weight(.semibold))
                                        .frame(width: 52, alignment: .trailing)
                                }
                            }
                        }

                        Card {
                            VStack(alignment: .leading, spacing: 12) {
                                Toggle(isOn: $dialogueMode) {
                                    Label("Dialogue mode (two voices)", systemImage: "person.2.wave.2")
                                        .font(.subheadline.weight(.medium))
                                }
                                .tint(accent)
                                if dialogueMode {
                                    Menu {
                                        ForEach(PresetVoices.all) { voice in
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
                                                ForEach(appState.voiceStore.clonedVoices) { voice in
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
                                            Text("Second voice")
                                                .font(.subheadline)
                                                .foregroundStyle(Theme.secondaryText(for: colorScheme))
                                            Spacer()
                                            Text(resolvedDialogueVoice.name)
                                                .font(.subheadline.weight(.semibold))
                                            Image(systemName: "chevron.up.chevron.down")
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(Theme.secondaryText(for: colorScheme))
                                        }
                                    }
                                    Text("Label lines “A: …” and “B: …”, or paragraphs alternate automatically.")
                                        .font(.caption)
                                        .foregroundStyle(Theme.secondaryText(for: colorScheme))
                                }
                            }
                        }

                        Card(style: .subtle) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Insert speech markup")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Theme.secondaryText(for: colorScheme))
                                HStack(spacing: 8) {
                                    QuickActionChip(title: "Pause 1s", systemImage: "pause.circle") {
                                        onInsertMarkup("[pause 1s]")
                                        dismiss()
                                    }
                                    QuickActionChip(title: "Emphasis", systemImage: "bold") {
                                        onInsertMarkup("**emphasis**")
                                        dismiss()
                                    }
                                }
                                if usesVoiceControls {
                                    Text("Live playback pauses automatically while speed/pitch, markup, or dialogue mode are active.")
                                        .font(.caption)
                                        .foregroundStyle(Theme.secondaryText(for: colorScheme))
                                }
                            }
                        }
                    }
                    .padding(18)
                }
            }
            .navigationTitle("Voice & Audio")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
    }
}
