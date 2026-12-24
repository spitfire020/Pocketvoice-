import SwiftUI

struct ContentView: View {
    @Environment(AppState.self) private var appState
    @AppStorage("hasSeenOnboarding") private var hasSeenOnboarding = false
    @State private var showPlayer = false
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        tabContainer
            .tint(Theme.accent)
            .sheet(isPresented: $showPlayer) {
                PlayerView()
                    .environment(appState)
            }
            .fullScreenCover(
                isPresented: Binding(
                    get: { !hasSeenOnboarding },
                    set: { if !$0 { hasSeenOnboarding = true } }
                )
            ) {
                OnboardingView {
                    hasSeenOnboarding = true
                }
                .environment(appState)
            }
            .alert(
                "Something went wrong",
                isPresented: Binding(
                    get: { appState.activeServiceError != nil },
                    set: { if !$0 { appState.dismissActiveServiceError() } }
                )
            ) {
                Button("OK", role: .cancel) {
                    appState.dismissActiveServiceError()
                }
            } message: {
                Text(appState.activeServiceError ?? "")
            }
    }

    @ViewBuilder
    private var tabContainer: some View {
        if horizontalSizeClass == .regular {
            // iPad: sidebar + detail; keep tabs mounted so switching tabs
            // preserves drafts, in-flight tasks, and active recordings.
            NavigationSplitView {
                List(selection: Binding(
                    get: { appState.selectedTab },
                    set: { if let tab = $0 { appState.selectedTab = tab } }
                )) {
                    Label("Speak", systemImage: "text.bubble.fill").tag(AppTab.speak)
                    Label("Clone", systemImage: "person.wave.2.fill").tag(AppTab.clone)
                    Label("Voices", systemImage: "person.2.wave.2.fill").tag(AppTab.voices)
                    Label("Library", systemImage: "folder.fill").tag(AppTab.library)
                    Label("Settings", systemImage: "gearshape.fill").tag(AppTab.about)
                }
                .navigationTitle("PocketVoice")
            } detail: {
                ZStack {
                    SpeakView()
                        .opacity(appState.selectedTab == .speak ? 1 : 0)
                        .allowsHitTesting(appState.selectedTab == .speak)
                        .accessibilityHidden(appState.selectedTab != .speak)
                    CloneView()
                        .opacity(appState.selectedTab == .clone ? 1 : 0)
                        .allowsHitTesting(appState.selectedTab == .clone)
                        .accessibilityHidden(appState.selectedTab != .clone)
                    VoicesView()
                        .opacity(appState.selectedTab == .voices ? 1 : 0)
                        .allowsHitTesting(appState.selectedTab == .voices)
                        .accessibilityHidden(appState.selectedTab != .voices)
                    LibraryView()
                        .opacity(appState.selectedTab == .library ? 1 : 0)
                        .allowsHitTesting(appState.selectedTab == .library)
                        .accessibilityHidden(appState.selectedTab != .library)
                    AboutView()
                        .opacity(appState.selectedTab == .about ? 1 : 0)
                        .allowsHitTesting(appState.selectedTab == .about)
                        .accessibilityHidden(appState.selectedTab != .about)
                }
                .frame(maxWidth: 860)
                .frame(maxWidth: .infinity)
                .nowPlayingBarInset(showPlayer: $showPlayer)
            }
        } else {
            phoneTabs
        }
    }

    @ViewBuilder
    private var phoneTabs: some View {
        let selection = Binding(
            get: { appState.selectedTab },
            set: { appState.selectedTab = $0 }
        )
        if #available(iOS 26.1, *) {
            TabView(selection: selection) {
                SpeakView()
                    .tabItem { Label("Speak", systemImage: "text.bubble.fill") }
                    .tag(AppTab.speak)

                CloneView()
                    .tabItem { Label("Clone", systemImage: "person.wave.2.fill") }
                    .tag(AppTab.clone)

                VoicesView()
                    .tabItem { Label("Voices", systemImage: "person.2.wave.2.fill") }
                    .tag(AppTab.voices)

                LibraryView()
                    .tabItem { Label("Library", systemImage: "folder.fill") }
                    .tag(AppTab.library)

                AboutView()
                    .tabItem { Label("Settings", systemImage: "gearshape.fill") }
                    .tag(AppTab.about)
            }
            .tabViewBottomAccessory(isEnabled: appState.player.playingKey != nil) {
                NowPlayingBar(useGlassChrome: true, onOpen: { showPlayer = true })
            }
        } else {
            TabView(selection: selection) {
                SpeakView()
                    .nowPlayingBarInset(showPlayer: $showPlayer)
                    .tabItem { Label("Speak", systemImage: "text.bubble.fill") }
                    .tag(AppTab.speak)

                CloneView()
                    .nowPlayingBarInset(showPlayer: $showPlayer)
                    .tabItem { Label("Clone", systemImage: "person.wave.2.fill") }
                    .tag(AppTab.clone)

                VoicesView()
                    .nowPlayingBarInset(showPlayer: $showPlayer)
                    .tabItem { Label("Voices", systemImage: "person.2.wave.2.fill") }
                    .tag(AppTab.voices)

                LibraryView()
                    .nowPlayingBarInset(showPlayer: $showPlayer)
                    .tabItem { Label("Library", systemImage: "folder.fill") }
                    .tag(AppTab.library)

                AboutView()
                    .nowPlayingBarInset(showPlayer: $showPlayer)
                    .tabItem { Label("Settings", systemImage: "gearshape.fill") }
                    .tag(AppTab.about)
            }
        }
    }
}

private struct NowPlayingBarInset: ViewModifier {
    @Environment(AppState.self) private var appState
    @Binding var showPlayer: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom) {
                if appState.player.playingKey != nil {
                    NowPlayingBar(onOpen: { showPlayer = true })
                        .padding(.horizontal, 12)
                        .padding(.bottom, 8)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.85), value: appState.player.playingKey != nil)
    }
}

private extension View {
    func nowPlayingBarInset(showPlayer: Binding<Bool>) -> some View {
        modifier(NowPlayingBarInset(showPlayer: showPlayer))
    }
}

/// Mini now-playing bar shown above the tab bar whenever a clip is loaded.
struct NowPlayingBar: View {
    @Environment(AppState.self) private var appState
    var useGlassChrome = false
    var onOpen: () -> Void

    private var safeDuration: Double {
        let d = appState.player.duration
        return (d.isFinite && d > 0) ? d : 0
    }

    private var safeTime: Double {
        let t = appState.player.currentTime
        guard t.isFinite, t > 0 else { return 0 }
        return safeDuration > 0 ? min(t, safeDuration) : t
    }

    var body: some View {
        VStack(spacing: useGlassChrome ? 3 : 6) {
        HStack(spacing: 10) {
            Button(action: onOpen) {
                HStack(spacing: 12) {
                    WaveformView(isActive: appState.player.isPlaying, barCount: 12)
                        .frame(width: 48)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(appState.player.nowPlayingTitle ?? "Playing")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if appState.player.playbackRate != 1 {
                            Text(String(format: "%.2g×", appState.player.playbackRate))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Now playing: \(appState.player.nowPlayingTitle ?? "Audio")")
            .accessibilityHint("Opens full player")

            Button {
                if appState.player.isPlaying {
                    appState.player.pause()
                } else {
                    appState.player.resume()
                }
            } label: {
                Image(systemName: appState.player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.title2)
                    .foregroundStyle(Theme.accent)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(appState.player.isPlaying ? "Pause playback" : "Resume playback")

            Button {
                appState.player.stop()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Close player")
        }
        ProgressView(value: safeDuration > 0 ? min(max(safeTime / safeDuration, 0), 1) : 0)
            .tint(Theme.accent)
            .accessibilityLabel("Playback progress")
            .accessibilityValue("\(Int(safeTime)) of \(Int(safeDuration)) seconds")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, useGlassChrome ? 2 : 8)
        .modifier(NowPlayingBackground(useGlassChrome: useGlassChrome))
    }
}

private struct NowPlayingBackground: ViewModifier {
    var useGlassChrome: Bool

    func body(content: Content) -> some View {
        if useGlassChrome {
            content
        } else {
            content
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .shadow(color: .black.opacity(0.12), radius: 12, x: 0, y: 4)
        }
    }
}

/// First-launch onboarding: explains the app and the one-time model download.
struct OnboardingView: View {
    @Environment(AppState.self) private var appState
    var onFinish: () -> Void
    @State private var downloadStartedAt: Date?
    @State private var downloadStartProgress: Double = 0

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
                            message: "Record 5–10 seconds and PocketVoice learns your voice on-device."
                        )
                        featureRow(
                            icon: "lock.shield.fill",
                            title: "Private by design",
                            message: "No account, no cloud, no API keys. Your voice samples never leave this phone."
                        )
                    }

                    modelCard
                        .onChange(of: appState.engine.downloadProgress) { _, newValue in
                            if let newValue, downloadStartedAt == nil {
                                downloadStartedAt = Date()
                                downloadStartProgress = newValue
                            }
                            if newValue == nil { downloadStartedAt = nil }
                        }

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
        .alert(
            "Something went wrong",
            isPresented: Binding(
                get: { appState.activeServiceError != nil },
                set: { if !$0 { appState.dismissActiveServiceError() } }
            )
        ) {
            Button("OK", role: .cancel) {
                appState.dismissActiveServiceError()
            }
        } message: {
            Text(appState.activeServiceError ?? "")
        }
    }

    private func downloadSizeText(progress: Double) -> String {
        let total = Double(appState.engine.precision.approximateMB)
        let done = Int((progress * total).rounded())
        var text = "\(done) of ~\(Int(total)) MB"
        if let downloadStartedAt {
            let elapsed = Date().timeIntervalSince(downloadStartedAt)
            let gained = progress - downloadStartProgress
            if elapsed > 3, gained > 0.01 {
                let remaining = elapsed / gained * (1 - progress)
                if remaining.isFinite && remaining > 5 {
                    text += remaining < 90 ? " · about \(Int(remaining.rounded()))s left" : " · about \(Int((remaining / 60).rounded())) min left"
                }
            }
        }
        return text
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
                if !appState.engine.isReady {
                    Picker("Model size", selection: Binding(
                        get: { appState.engine.precision },
                        set: { newValue in Task { await appState.engine.setPrecision(newValue) } }
                    )) {
                        Text("Compact ~550 MB").tag(TTSEngine.ModelPrecision.compact)
                        Text("Full ~767 MB").tag(TTSEngine.ModelPrecision.full)
                    }
                    .pickerStyle(.segmented)
                    .disabled(appState.engine.modelState == .loading)
                    .accessibilityLabel("Model size. Compact is recommended and uses less memory.")
                    Text("Compact (int8) is recommended — smaller download, less memory. Full (fp16) may sound slightly better. Keep the app open on Wi-Fi while downloading.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                switch appState.engine.modelState {
                case .ready:
                    Label("On-device model ready", systemImage: "checkmark.circle.fill")
                        .font(.headline)
                        .foregroundStyle(.green)
                    Text("Pocket TTS is downloaded and loaded. Everything works offline now.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                case .notPrepared:
                    Label("On-device model ready to download", systemImage: "arrow.down.circle")
                        .font(.headline)
                        .foregroundStyle(Theme.accent)
                    Text("Downloads once when you open Speak or tap Generate (\(appState.engine.precision.shortTitle)). After that, everything works offline.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button("Download now") {
                        Task { await appState.engine.prepare() }
                    }
                    .buttonStyle(.bordered)
                    .tint(Theme.accent)
                case .preparing:
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            if appState.engine.downloadProgress == nil {
                                ProgressView()
                            }
                            Text(appState.engine.downloadPhaseText.isEmpty ? "Downloading the English model…" : appState.engine.downloadPhaseText)
                                .font(.headline)
                            Spacer()
                            if let progress = appState.engine.downloadProgress {
                                Text("\(Int((progress * 100).rounded()))%")
                                    .font(.subheadline.weight(.semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(Theme.accent)
                            }
                        }
                        if let progress = appState.engine.downloadProgress {
                            ProgressView(value: progress)
                                .tint(Theme.accent)
                            Text(downloadSizeText(progress: progress))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text("One-time download over Wi-Fi is recommended (\(appState.engine.precision.shortTitle)). You can keep exploring while it finishes; generation unlocks when it's ready.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                case .loading:
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Loading on-device model…")
                            .font(.headline)
                    }
                    Text("Download complete. Compiling and loading CoreML models takes a few seconds on first launch.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                case .failed(let message):
                    Label("Download failed", systemImage: "exclamationmark.triangle.fill")
                        .font(.headline)
                        .foregroundStyle(.orange)
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        Button("Try again") {
                            Task { await appState.engine.prepare() }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.accent)
                        if appState.engine.precision == .full {
                            Button("Switch to Compact") {
                                Task { await appState.engine.setPrecision(.compact) }
                            }
                            .buttonStyle(.bordered)
                            .tint(Theme.accent)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Compact banner showing model preparation state inside the app.
struct ModelStatusView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        switch appState.engine.modelState {
        case .ready:
            EmptyView()
        case .notPrepared:
            Card {
                HStack(spacing: 12) {
                    Image(systemName: "arrow.down.circle")
                        .foregroundStyle(Theme.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("On-device model not loaded")
                            .font(.subheadline.weight(.semibold))
                        Text("Loads automatically when you generate speech (\(appState.engine.precision.shortTitle)).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Load") {
                        Task { await appState.engine.prepare() }
                    }
                    .buttonStyle(.bordered)
                    .tint(Theme.accent)
                }
            }
        case .preparing:
            Card {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        if appState.engine.downloadProgress == nil {
                            ProgressView()
                        }
                        Text(appState.engine.downloadPhaseText.isEmpty ? "Preparing on-device model" : appState.engine.downloadPhaseText)
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        if let progress = appState.engine.downloadProgress {
                            Text("\(Int((progress * 100).rounded()))%")
                                .font(.caption.weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(Theme.accent)
                        }
                    }
                    if let progress = appState.engine.downloadProgress {
                        ProgressView(value: progress)
                            .tint(Theme.accent)
                        Text("\(Int((progress * Double(appState.engine.precision.approximateMB)).rounded())) of ~\(appState.engine.precision.approximateMB) MB")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Text("First launch downloads the English Pocket TTS pack (\(appState.engine.precision.shortTitle)). After that, everything works offline.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
        case .loading:
            Card {
                HStack(spacing: 12) {
                    ProgressView()
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Loading on-device model…")
                            .font(.subheadline.weight(.semibold))
                        Text("Download finished — warming up CoreML models.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Loading on-device model.")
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
                    VStack(spacing: 6) {
                        Button("Retry") {
                            Task { await appState.engine.prepare() }
                        }
                        .buttonStyle(.bordered)
                        .tint(Theme.accent)
                        if appState.engine.precision == .full {
                            Button("Use Compact") {
                                Task { await appState.engine.setPrecision(.compact) }
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                        }
                    }
                }
            }
        }
    }
}
