import SwiftUI

struct AboutView: View {
    @EnvironmentObject private var appState: AppState
    @State private var cacheCleared = false
    @State private var refreshToken = UUID()

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        appCard
                        ModelStatusView()
                        storageCard
                        privacyCard
                        attributionCard
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
                    .padding(.bottom, 96)
                }
            }
            .navigationTitle("About")
        }
    }

    private var appCard: some View {
        Card {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Theme.gradient)
                        .frame(width: 60, height: 60)
                    Image(systemName: "waveform")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.white)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text("PocketVoice")
                        .font(.system(.title3, design: .rounded).weight(.bold))
                    Text("English text-to-speech and voice cloning, fully on-device with Pocket TTS.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
        }
    }

    private var storageCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                SectionTitle(
                    title: "Storage & offline",
                    subtitle: "Once the model is downloaded, the whole app works offline."
                )
                storageRow(
                    icon: "cpu.fill",
                    title: "Pocket TTS model",
                    detail: modelDetail
                )
                storageRow(
                    icon: "arrow.down.circle.fill",
                    title: "Offline library",
                    detail: "\(appState.libraryStore.clips.filter(\.isDownloaded).count) clips · \(formattedBytes(appState.libraryStore.downloadedBytes))"
                )
                storageRow(
                    icon: "person.wave.2.fill",
                    title: "Cloned voices",
                    detail: "\(appState.voiceStore.clonedVoices.count) voices · \(formattedBytes(directoryBytes(AppDirectories.voices)))"
                )
                storageRow(
                    icon: "tray.fill",
                    title: "Temporary files",
                    detail: formattedBytes(directoryBytes(FileManager.default.temporaryDirectory))
                )
                Button {
                    clearTemporaryFiles()
                } label: {
                    Label(cacheCleared ? "Temporary files cleared" : "Clear temporary files",
                          systemImage: cacheCleared ? "checkmark" : "trash")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.bordered)
                .tint(Theme.accent)
                .disabled(cacheCleared)
                Text("Clearing temporary files never deletes your library, cloned voices, or the downloaded model.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .id(refreshToken)
        }
    }

    private var modelDetail: String {
        switch appState.engine.modelState {
        case .ready:
            return "Downloaded · several hundred MB, managed by FluidAudio"
        case .preparing, .notPrepared:
            return "Downloading on first launch · several hundred MB"
        case .failed:
            return "Download failed — retry from the Speak tab"
        }
    }

    private func storageRow(icon: String, title: String, detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(Theme.accent)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .accessibilityElement(children: .combine)
    }

    private var privacyCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                SectionTitle(title: "Privacy")
                Text("No account, no backend, no analytics, no API keys. Text, voice samples, cloned voices, and generated audio stay on this phone. The only network use is the one-time model download and pages you explicitly extract text from.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text("Only clone voices you own or have permission to use, and don't present generated audio as a genuine recording of a real person.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var attributionCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                SectionTitle(title: "Attribution & licences")
                attributionRow(
                    title: "Pocket TTS by Kyutai",
                    detail: "Model weights licensed CC BY 4.0. PocketVoice is built on Kyutai's Pocket TTS (kyutai.org). Preset voices are CC BY 4.0 or CC0 recordings; the non-commercial upstream voices are not included."
                )
                attributionRow(
                    title: "FluidAudio",
                    detail: "On-device CoreML runtime by Fluid Inference, Apache License 2.0 (github.com/FluidInference/FluidAudio)."
                )
                attributionRow(
                    title: "Your audio",
                    detail: "Speech you generate with your own cloned voice is yours to use, subject to the licences above."
                )
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func attributionRow(title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.subheadline.weight(.semibold))
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func directoryBytes(_ url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
               values.isRegularFile == true {
                total += Int64(values.fileSize ?? 0)
            }
        }
        return total
    }

    private func clearTemporaryFiles() {
        let temp = FileManager.default.temporaryDirectory
        if let contents = try? FileManager.default.contentsOfDirectory(at: temp, includingPropertiesForKeys: nil) {
            for url in contents {
                try? FileManager.default.removeItem(at: url)
            }
        }
        cacheCleared = true
        refreshToken = UUID()
    }

    private func formattedBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
