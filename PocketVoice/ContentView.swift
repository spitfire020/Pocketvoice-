import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var appState: AppState
    @AppStorage("hasSeenOnboarding") private var hasSeenOnboarding = false
    @State private var showPlayer = false

    var body: some View {
        TabView {
            SpeakView()
                .tabItem { Label("Speak", systemImage: "text.bubble.fill") }

            CloneView()
                .tabItem { Label("Clone", systemImage: "person.wave.2.fill") }

            VoicesView()
                .tabItem { Label("Voices", systemImage: "person.2.wave.2.fill") }

            LibraryView()
                .tabItem { Label("Library", systemImage: "folder.fill") }

            AboutView()
                .tabItem { Label("About", systemImage: "info.circle.fill") }
        }
        .tint(Theme.accent)
        .safeAreaInset(edge: .bottom) {
            if appState.player.isPlaying {
                NowPlayingBar()
                    .onTapGesture { showPlayer = true }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 4)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: appState.player.isPlaying)
        .sheet(isPresented: $showPlayer) {
            PlayerView()
                .environmentObject(appState)
        }
        .fullScreenCover(isPresented: .constant(!hasSeenOnboarding)) {
            OnboardingView {
                hasSeenOnboarding = true
            }
            .environmentObject(appState)
        }
    }
}

/// Mini now-playing bar shown above the tab bar during playback.
struct NowPlayingBar: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        HStack(spacing: 12) {
            WaveformView(isActive: appState.player.isPlaying, barCount: 12)
                .frame(width: 54)
            Text(appState.player.nowPlayingTitle ?? "Playing")
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
            Spacer()
            Button {
                appState.player.stop()
            } label: {
                Image(systemName: "stop.circle.fill")
                    .font(.title2)
                    .foregroundStyle(Theme.accent)
            }
            .accessibilityLabel("Stop playback")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.12), radius: 12, x: 0, y: 4)
    }
}

/// First-launch onboarding: explains the app and the one-time model download.
struct OnboardingView: View {
    @EnvironmentObject private var appState: AppState
    var onFinish: () -> Void

    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
                VStack(spacing: 24) {
                    Spacer(minLength: 32)

                    ZStack {
                        Circle()
                            .fill(Theme.gradient)
                            .frame(width: 108, height: 108)
                            .shadow(color: Theme.accent.opacity(0.45), radius: 24, x: 0, y: 12)
                        Image(systemName: "waveform")
                            .font(.system(size: 46, weight: .bold))
                            .foregroundStyle(.white)
                    }
                    .accessibilityHidden(true)

                    VStack(spacing: 8) {
                        Text("PocketVoice")
                            .font(.system(.largeTitle, design: .rounded).weight(.bold))
                        Text("Text-to-speech and voice cloning,\nrunning entirely on your iPhone.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }

                    VStack(spacing: 14) {
                        featureRow(
                            icon: "text.bubble.fill",
                            title: "Speak anything",
                            message: "Type, paste, or extract text from a web page and hear it read aloud in English."
                        )
                        featureRow(
                            icon: "person.wave.2.fill",
                            title: "Clone your voice",
                            message: "Record 5–30 seconds and PocketVoice learns your voice on-device."
                        )
                        featureRow(
                            icon: "lock.shield.fill",
                            title: "Private by design",
                            message: "No account, no cloud, no API keys. Your voice samples never leave this phone."
                        )
                    }

                    modelCard

                    PrimaryButton(
                        title: appState.engine.isReady ? "Get started" : "Continue while it downloads",
                        systemImage: "arrow.right",
                        action: onFinish
                    )
                    .accessibilityLabel("Continue to PocketVoice")

                    Spacer(minLength: 24)
                }
                .padding(.horizontal, 24)
            }
        }
    }

    private func featureRow(icon: String, title: String, message: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(Theme.gradient, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(.headline, design: .rounded))
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .accessibilityElement(children: .combine)
    }

    private var modelCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                switch appState.engine.modelState {
                case .ready:
                    Label("On-device model ready", systemImage: "checkmark.circle.fill")
                        .font(.headline)
                        .foregroundStyle(.green)
                    Text("Pocket TTS is downloaded and loaded. Everything works offline now.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                case .notPrepared, .preparing:
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Downloading the English model…")
                            .font(.headline)
                    }
                    Text("One-time download of several hundred MB over Wi-Fi is recommended. You can keep exploring while it finishes; generation unlocks when it's ready.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                case .failed(let message):
                    Label("Download failed", systemImage: "exclamationmark.triangle.fill")
                        .font(.headline)
                        .foregroundStyle(.orange)
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button("Try again") {
                        Task { await appState.engine.prepare() }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Compact banner showing model preparation state inside the app.
struct ModelStatusView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        switch appState.engine.modelState {
        case .ready:
            EmptyView()
        case .notPrepared, .preparing:
            Card {
                HStack(spacing: 12) {
                    ProgressView()
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Preparing on-device model")
                            .font(.subheadline.weight(.semibold))
                        Text("First launch downloads the English Pocket TTS pack (several hundred MB). After that, everything works offline.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Preparing on-device model. First launch downloads the English Pocket TTS pack.")
        case .failed(let message):
            Card {
                HStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Model download failed")
                            .font(.subheadline.weight(.semibold))
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                    }
                    Spacer()
                    Button("Retry") {
                        Task { await appState.engine.prepare() }
                    }
                    .buttonStyle(.bordered)
                    .tint(Theme.accent)
                }
            }
        }
    }
}
