import AVFoundation
import AVKit
import SwiftUI

/// Expanded player: scrubber, 15-second skips, speed, sleep timer,
/// AirPlay routing, and the play-next queue. Presented from the mini
/// now-playing bar.
struct PlayerView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var scrubPosition: Double?
    @State private var sleepMinutes: Int?

    private let speeds: [Float] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(spacing: 22) {
                        artwork
                        titles
                        scrubber
                        transportControls
                        optionsRow
                        if !appState.player.queue.isEmpty {
                            queueSection
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 20)
                }
            }
            .navigationTitle("Now Playing")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var artwork: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(Theme.gradient)
                .frame(width: 190, height: 190)
                .shadow(color: Theme.accent.opacity(0.4), radius: 24, x: 0, y: 12)
            WaveformView(isActive: appState.player.isPlaying, color: .white, barCount: 22)
                .frame(width: 140)
        }
        .accessibilityHidden(true)
    }

    private var titles: some View {
        VStack(spacing: 4) {
            Text(appState.player.nowPlayingTitle ?? "Nothing playing")
                .font(.system(.title3, design: .rounded).weight(.bold))
                .multilineTextAlignment(.center)
                .lineLimit(3)
            if let subtitle = appState.player.nowPlayingSubtitle {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var scrubber: some View {
        VStack(spacing: 6) {
            Slider(
                value: Binding(
                    get: { scrubPosition ?? appState.player.currentTime },
                    set: { scrubPosition = $0 }
                ),
                in: 0...max(appState.player.duration, 1)
            ) { editing in
                if !editing, let scrubPosition {
                    appState.player.seek(to: scrubPosition)
                    self.scrubPosition = nil
                }
            }
            .tint(Theme.accent)
            .accessibilityLabel("Playback position")
            HStack {
                Text(timeString(scrubPosition ?? appState.player.currentTime))
                Spacer()
                Text("-" + timeString(max(0, appState.player.duration - (scrubPosition ?? appState.player.currentTime))))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    private var transportControls: some View {
        HStack(spacing: 34) {
            Button {
                appState.player.skip(by: -15)
            } label: {
                Image(systemName: "gobackward.15")
                    .font(.title)
            }
            .accessibilityLabel("Skip back 15 seconds")

            Button {
                if appState.player.isPlaying {
                    appState.player.pause()
                } else {
                    appState.player.resume()
                }
            } label: {
                Image(systemName: appState.player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 68))
                    .foregroundStyle(Theme.gradient)
            }
            .buttonStyle(PressableButtonStyle())
            .sensoryFeedback(.impact(weight: .medium), trigger: appState.player.isPlaying)
            .accessibilityLabel(appState.player.isPlaying ? "Pause" : "Play")

            Button {
                appState.player.skip(by: 15)
            } label: {
                Image(systemName: "goforward.15")
                    .font(.title)
            }
            .accessibilityLabel("Skip forward 15 seconds")

            if !appState.player.queue.isEmpty {
                Button {
                    appState.player.playNextInQueue()
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.title3)
                }
                .accessibilityLabel("Next in queue")
            }
        }
        .foregroundStyle(.primary)
    }

    private var optionsRow: some View {
        HStack(spacing: 14) {
            Menu {
                Picker("Playback speed", selection: Binding(get: { appState.player.playbackRate }, set: { appState.player.playbackRate = $0 })) {
                    ForEach(speeds, id: \.self) { speed in
                        Text(speedLabel(speed)).tag(speed)
                    }
                }
            } label: {
                Label(speedLabel(appState.player.playbackRate), systemImage: "gauge.with.dots.needle.50percent")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
            }
            .accessibilityLabel("Playback speed \(speedLabel(appState.player.playbackRate))")

            Menu {
                Button("Off") { setSleep(nil) }
                ForEach([5, 10, 15, 30, 45, 60], id: \.self) { minutes in
                    Button("\(minutes) minutes") { setSleep(minutes) }
                }
            } label: {
                Label(sleepLabel, systemImage: "moon.zzz.fill")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
            }
            .accessibilityLabel("Sleep timer \(sleepLabel)")

            AirPlayButton()
                .frame(width: 44, height: 36)
                .background(.regularMaterial, in: Capsule())
                .accessibilityLabel("AirPlay audio output")
        }
    }

    private var queueSection: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                SectionTitle(title: "Up next")
                ForEach(appState.player.queue) { item in
                    HStack(spacing: 10) {
                        Image(systemName: "line.3.horizontal")
                            .foregroundStyle(.secondary)
                        Text(item.title)
                            .font(.subheadline)
                            .lineLimit(1)
                        Spacer()
                        Button {
                            appState.player.removeFromQueue(item)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityLabel("Remove \(item.title) from queue")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var sleepLabel: String {
        if let ends = appState.player.sleepTimerEndsAt {
            let remaining = max(0, Int(ends.timeIntervalSinceNow / 60) + 1)
            return "\(remaining)m"
        }
        return "Sleep"
    }

    private func setSleep(_ minutes: Int?) {
        sleepMinutes = minutes
        appState.player.setSleepTimer(minutes: minutes)
    }

    private func speedLabel(_ speed: Float) -> String {
        speed == 1.0 ? "1×" : String(format: "%.2g×", speed)
    }

    private func timeString(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// System AirPlay route picker.
struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = UIColor(Theme.accent)
        view.activeTintColor = UIColor(Theme.accent)
        view.prioritizesVideoDevices = false
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
