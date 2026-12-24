import SwiftUI

struct ContentView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("hasSeenOnboarding") private var hasSeenOnboarding = false
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        tabContainer
            .tint(accent)
            .sheet(isPresented: Binding(
                get: { appState.presentPlayer },
                set: { appState.presentPlayer = $0 }
            )) {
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
                .nowPlayingBarInset()
            }
        } else {
            phoneTabs
        }
    }

    private var hasActiveAudio: Bool {
        appState.player.playingKey != nil || appState.liveStream.isActive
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
            .tabViewBottomAccessory(isEnabled: hasActiveAudio) {
                CompactAccessoryBar(onOpen: openNowPlaying)
            }
        } else {
            TabView(selection: selection) {
                SpeakView()
                    .nowPlayingBarInset()
                    .tabItem { Label("Speak", systemImage: "text.bubble.fill") }
                    .tag(AppTab.speak)

                CloneView()
                    .nowPlayingBarInset()
                    .tabItem { Label("Clone", systemImage: "person.wave.2.fill") }
                    .tag(AppTab.clone)

                VoicesView()
                    .nowPlayingBarInset()
                    .tabItem { Label("Voices", systemImage: "person.2.wave.2.fill") }
                    .tag(AppTab.voices)

                LibraryView()
                    .nowPlayingBarInset()
                    .tabItem { Label("Library", systemImage: "folder.fill") }
                    .tag(AppTab.library)

                AboutView()
                    .nowPlayingBarInset()
                    .tabItem { Label("Settings", systemImage: "gearshape.fill") }
                    .tag(AppTab.about)
            }
        }
    }

    private func openNowPlaying() {
        if appState.player.playingKey != nil {
            appState.presentPlayer = true
        } else if appState.liveStream.isActive {
            appState.selectedTab = .speak
        }
    }
}

@available(iOS 26.1, *)
private struct CompactAccessoryBar: View {
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    var onOpen: () -> Void

    var body: some View {
        NowPlayingBar(
            useGlassChrome: true,
            isInlinePlacement: placement == .inline,
            onOpen: onOpen
        )
    }
}

private struct NowPlayingBarInset: ViewModifier {
    @Environment(AppState.self) private var appState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var hasActiveAudio: Bool {
        appState.player.playingKey != nil || appState.liveStream.isActive
    }

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom) {
                if hasActiveAudio {
                    NowPlayingBar(onOpen: {
                        if appState.player.playingKey != nil {
                            appState.presentPlayer = true
                        } else if appState.liveStream.isActive {
                            appState.selectedTab = .speak
                        }
                    })
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.85), value: hasActiveAudio)
    }
}

private extension View {
    func nowPlayingBarInset() -> some View {
        modifier(NowPlayingBarInset())
    }
}

/// Floating studio mini-player with top-edge progress line, live streaming controls, and glass rim.
struct NowPlayingBar: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    var useGlassChrome = false
    var isInlinePlacement = false
    var onOpen: () -> Void

    private var isLive: Bool {
        appState.player.playingKey == nil && appState.liveStream.isActive
    }

    private var activeIsPlaying: Bool {
        isLive ? !appState.liveStream.isPaused : appState.player.isPlaying
    }

    private var activeTitle: String {
        if isLive {
            return appState.liveStream.nowPlayingTitle ?? "Streaming live…"
        }
        return appState.player.nowPlayingTitle ?? "Playing"
    }

    private var safeDuration: Double {
        let d = isLive ? appState.liveStream.estimatedDuration : appState.player.duration
        return (d.isFinite && d > 0) ? d : 0
    }

    private var safeTime: Double {
        let t = isLive ? appState.liveStream.elapsedSeconds : appState.player.currentTime
        guard t.isFinite, t > 0 else { return 0 }
        return safeDuration > 0 ? min(t, safeDuration) : t
    }

    private var progressFraction: Double {
        safeDuration > 0 ? min(max(safeTime / safeDuration, 0), 1) : 0
    }

    var body: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        VStack(spacing: 0) {
            if !isInlinePlacement && !useGlassChrome {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.secondary.opacity(0.16))
                        Capsule()
                            .fill(Theme.gradient(for: colorScheme))
                            .frame(width: max(0, geo.size.width * progressFraction))
                    }
                }
                .frame(height: 2.5)
                .padding(.horizontal, 14)
                .padding(.top, 2)
                .accessibilityLabel("Playback progress")
                .accessibilityValue("\(Int(safeTime)) of \(Int(safeDuration)) seconds")
            }

            HStack(spacing: isInlinePlacement ? 6 : (useGlassChrome ? 10 : 8)) {
                Button(action: onOpen) {
                    HStack(spacing: useGlassChrome ? 9 : 10) {
                        if !isInlinePlacement {
                            WaveformView(
                                isActive: activeIsPlaying,
                                barCount: useGlassChrome ? 5 : 9,
                                maxHeight: useGlassChrome ? 22 : 28
                            )
                            .frame(width: useGlassChrome ? 27 : 51, height: useGlassChrome ? 22 : 28)
                            .clipped()
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(activeTitle)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if !isInlinePlacement {
                                Text(subtitleText)
                                    .font(.caption2.weight(.medium).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Now playing: \(activeTitle)")
                .accessibilityHint(isLive ? "Shows live speech generation" : "Opens full player")

                if !isLive && !isInlinePlacement && !useGlassChrome {
                    Button {
                        appState.player.skip(by: -15)
                    } label: {
                        Image(systemName: "gobackward.15")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .frame(minWidth: 34, minHeight: 38)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Skip back 15 seconds")
                }

                Button {
                    if isLive {
                        if appState.liveStream.isPaused {
                            appState.liveStream.resume()
                        } else {
                            appState.liveStream.pause()
                        }
                    } else if appState.player.isPlaying {
                        appState.player.pause()
                    } else {
                        appState.player.resume()
                    }
                } label: {
                    Image(systemName: activeIsPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.title2)
                        .foregroundStyle(accent)
                        .frame(minWidth: 36, minHeight: 36)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(activeIsPlaying ? "Pause playback" : "Resume playback")

                if !isLive && !isInlinePlacement && !useGlassChrome {
                    Button {
                        appState.player.skip(by: 15)
                    } label: {
                        Image(systemName: "goforward.15")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .frame(minWidth: 34, minHeight: 38)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Skip forward 15 seconds")
                }

                Button {
                    if isLive {
                        appState.liveStream.stop()
                    } else {
                        appState.player.stop()
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 34, minHeight: 36)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(isLive ? "Stop live playback" : "Close player")
            }
            .padding(.horizontal, isInlinePlacement ? 10 : (useGlassChrome ? 14 : 12))
            .padding(.vertical, useGlassChrome ? 4 : 7)
        }
        .modifier(NowPlayingBackground(useGlassChrome: useGlassChrome))
    }

    private var subtitleText: String {
        if isLive {
            return appState.liveStream.isPaused ? "Live · Paused" : "Live stream"
        }
        var parts: [String] = []
        if let voice = appState.player.nowPlayingSubtitle, !voice.isEmpty {
            parts.append(voice)
        }
        if safeDuration > 0 {
            parts.append("\(PocketFormatters.time(safeTime)) / \(PocketFormatters.time(safeDuration))")
        }
        if abs(appState.player.playbackRate - 1) > 0.01 {
            parts.append(PocketFormatters.speed(appState.player.playbackRate))
        }
        return parts.isEmpty ? "Tap for player" : parts.joined(separator: " · ")
    }
}

private struct NowPlayingBackground: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    var useGlassChrome: Bool

    func body(content: Content) -> some View {
        if useGlassChrome {
            content
        } else {
            let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
            content
                .background(.ultraThinMaterial, in: shape)
                .background(Theme.palette.surface(for: .hero, scheme: colorScheme), in: shape)
                .overlay(shape.strokeBorder(Theme.hairlineBorder(for: .hero, scheme: colorScheme), lineWidth: 0.85))
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.36 : 0.12), radius: 14, x: 0, y: 6)
        }
    }
}

/// First-launch onboarding tuned for crisp above-the-fold clarity on all iPhones.
struct OnboardingView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    var onFinish: () -> Void
    @State private var downloadStartedAt: Date?
    @State private var downloadStartProgress: Double = 0

    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
                VStack(spacing: 18) {
                    Spacer(minLength: 16)

                    ZStack {
                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                            .fill(Theme.gradient(for: colorScheme))
                            .frame(width: 84, height: 84)
                            .overlay(
                                RoundedRectangle(cornerRadius: 24, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.3), lineWidth: 1)
                            )
                            .shadow(color: Theme.adaptiveAccent(for: colorScheme).opacity(0.4), radius: 22, x: 0, y: 10)
                        Image(systemName: "waveform")
                            .font(.system(size: 38, weight: .bold))
                            .foregroundStyle(Theme.palette.primaryButtonForeground(for: colorScheme))
                    }
                    .accessibilityHidden(true)

                    VStack(spacing: 6) {
                        Text("PocketVoice")
                            .font(.system(.largeTitle, design: .rounded).weight(.bold))
                        Text("Private on-device speech and voice cloning.")
                            .font(.subheadline)
                            .foregroundStyle(colorScheme == .dark ? Color.secondary : Color.primary.opacity(0.68))
                            .multilineTextAlignment(.center)
                    }

                    Card(style: .standard, padding: 14) {
                        VStack(spacing: 14) {
                            featureRow(
                                icon: "text.bubble.fill",
                                title: "Speak anything",
                                message: "Type, scan, or share Safari articles for lifelike English speech."
                            )
                            Divider().opacity(0.4)
                            featureRow(
                                icon: "person.wave.2.fill",
                                title: "Clone your voice",
                                message: "Record 5–10 seconds and speak in your voice offline."
                            )
                            Divider().opacity(0.4)
                            featureRow(
                                icon: "lock.shield.fill",
                                title: "Private by design",
                                message: "No account, no cloud, no API keys — everything stays on-device."
                            )
                        }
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

                    Spacer(minLength: 16)
                }
                .padding(.horizontal, 22)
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
                    text += " · " + PocketFormatters.eta(remaining)
                }
            }
        }
        return text
    }

    private func featureRow(icon: String, title: String, message: String) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: icon)
                .font(.body.weight(.semibold))
                .foregroundStyle(Theme.palette.primaryButtonForeground(for: colorScheme))
                .frame(width: 38, height: 38)
                .background(Theme.gradient(for: colorScheme), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(.subheadline, design: .rounded).weight(.bold))
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .accessibilityElement(children: .combine)
    }

    private var modelCard: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        return Card(style: .hero) {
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
                    Text("Compact (int8) is recommended — smaller download, less RAM.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                switch appState.engine.modelState {
                case .ready:
                    Label("On-device model ready", systemImage: "checkmark.circle.fill")
                        .font(.headline)
                        .foregroundStyle(Theme.success(for: colorScheme))
                    Text("Everything works offline now.")
                        .font(.subheadline)
                        .foregroundStyle(Theme.secondaryText(for: colorScheme))
                case .notPrepared:
                    Label("One-time model download", systemImage: "arrow.down.circle")
                        .font(.headline)
                        .foregroundStyle(accent)
                    Text("Downloads once · \(appState.engine.precision.shortTitle) · over Wi-Fi, then runs completely offline.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button("Download now") {
                        Task { await appState.engine.prepare() }
                    }
                    .buttonStyle(.bordered)
                    .tint(accent)
                case .preparing:
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            if appState.engine.downloadProgress == nil {
                                ProgressView()
                            }
                            Text(appState.engine.downloadPhaseText.isEmpty ? "Downloading English model…" : appState.engine.downloadPhaseText)
                                .font(.headline)
                            Spacer()
                            if let progress = appState.engine.downloadProgress {
                                Text("\(Int((progress * 100).rounded()))%")
                                    .font(.subheadline.weight(.bold).monospacedDigit())
                                    .foregroundStyle(accent)
                            }
                        }
                        if let progress = appState.engine.downloadProgress {
                            ProgressView(value: progress)
                                .tint(accent)
                            Text(downloadSizeText(progress: progress))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    Button("Cancel download", role: .destructive) {
                        appState.engine.cancelPrepare()
                    }
                    .font(.caption.weight(.semibold))
                case .loading:
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Loading on-device model…")
                            .font(.headline)
                        Spacer()
                        Button("Cancel", role: .destructive) {
                            appState.engine.cancelPrepare()
                        }
                        .font(.caption.weight(.semibold))
                    }
                    Text("Compiling CoreML models can take up to a minute on first launch.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                case .failed(let message):
                    Label("Download failed", systemImage: "exclamationmark.triangle.fill")
                        .font(.headline)
                        .foregroundStyle(.orange)
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        Button {
                            Task { await appState.engine.prepare() }
                        } label: {
                            Text("Try again")
                                .foregroundStyle(Theme.palette.primaryButtonForeground(for: colorScheme))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(accent)
                        if appState.engine.precision == .full {
                            Button("Switch to Compact") {
                                Task { await appState.engine.setPrecision(.compact) }
                            }
                            .buttonStyle(.bordered)
                            .tint(accent)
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
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        switch appState.engine.modelState {
        case .ready:
            EmptyView()
        case .notPrepared:
            Card(style: .standard, padding: 12) {
                HStack(spacing: 12) {
                    Image(systemName: appState.engine.isCachedOnDisk ? "internaldrive.fill" : "arrow.down.circle")
                        .foregroundStyle(accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(appState.engine.isCachedOnDisk ? "Model ready to wake" : "Model not loaded")
                            .font(.subheadline.weight(.semibold))
                        Text(appState.engine.isCachedOnDisk
                             ? "Cached on-device · loads automatically when needed."
                             : "Downloads automatically when you generate · \(appState.engine.precision.shortTitle).")
                            .font(.caption)
                            .foregroundStyle(Theme.secondaryText(for: colorScheme))
                    }
                    Spacer()
                    Button("Load") {
                        Task { await appState.engine.prepare() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(accent)
                }
            }
        case .preparing:
            Card(style: .hero, padding: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        if appState.engine.downloadProgress == nil {
                            ProgressView()
                        }
                        Text(appState.engine.downloadPhaseText.isEmpty ? "Preparing model…" : appState.engine.downloadPhaseText)
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        if let progress = appState.engine.downloadProgress {
                            Text("\(Int((progress * 100).rounded()))%")
                                .font(.caption.weight(.bold).monospacedDigit())
                                .foregroundStyle(accent)
                        }
                        Button("Cancel", role: .destructive) {
                            appState.engine.cancelPrepare()
                        }
                        .font(.caption.weight(.semibold))
                    }
                    if let progress = appState.engine.downloadProgress {
                        ProgressView(value: progress)
                            .tint(accent)
                        Text("\(Int((progress * Double(appState.engine.precision.approximateMB)).rounded())) of ~\(appState.engine.precision.approximateMB) MB")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .accessibilityElement(children: .combine)
        case .loading:
            Card(style: .hero, padding: 14) {
                HStack(spacing: 12) {
                    ProgressView()
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Loading on-device model…")
                            .font(.subheadline.weight(.semibold))
                        Text("Warming up CoreML — up to a minute on first launch.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Cancel", role: .destructive) {
                        appState.engine.cancelPrepare()
                    }
                    .font(.caption.weight(.semibold))
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Loading on-device model.")
        case .failed(let message):
            Card(style: .standard, padding: 14) {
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
                        .controlSize(.small)
                        .tint(accent)
                        if appState.engine.precision == .full {
                            Button("Compact") {
                                Task { await appState.engine.setPrecision(.compact) }
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(accent)
                        }
                    }
                }
            }
        }
    }
}
