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
            .preferredColorScheme(.dark)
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
                    Label("Home", systemImage: "house.fill").tag(AppTab.speak)
                    Label("Clone", systemImage: "person.wave.2.fill").tag(AppTab.clone)
                    Label("Voices", systemImage: "person.2.wave.2.fill").tag(AppTab.voices)
                    Label("Library", systemImage: "books.vertical.fill").tag(AppTab.library)
                    Label("Add", systemImage: "plus").tag(AppTab.add)
                    Label("Stats", systemImage: "chart.bar.fill").tag(AppTab.stats)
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
                    AddHubView()
                        .opacity(appState.selectedTab == .add ? 1 : 0)
                        .allowsHitTesting(appState.selectedTab == .add)
                        .accessibilityHidden(appState.selectedTab != .add)
                    StatsView()
                        .opacity(appState.selectedTab == .stats ? 1 : 0)
                        .allowsHitTesting(appState.selectedTab == .stats)
                        .accessibilityHidden(appState.selectedTab != .stats)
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

    /// Phone layout: content above a floating dark mini-player card and a
    /// floating rounded tab bar (Home / Library / Add / Stats / Settings),
    /// matching the reference bottom bar. Clone and Voices remain reachable
    /// from the Add hub; the reader's own dock is untouched.
    private var phoneTabs: some View {
        VStack(spacing: 0) {
            ZStack {
                SpeakView().tabPage(appState.selectedTab == .speak)
                CloneView().tabPage(appState.selectedTab == .clone)
                VoicesView().tabPage(appState.selectedTab == .voices)
                LibraryView().tabPage(appState.selectedTab == .library)
                AddHubView().tabPage(appState.selectedTab == .add)
                StatsView().tabPage(appState.selectedTab == .stats)
                AboutView().tabPage(appState.selectedTab == .about)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            VStack(spacing: 10) {
                if hasActiveAudio {
                    NowPlayingBar(onOpen: openNowPlaying)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                FloatingTabBar()
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 6)
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: hasActiveAudio)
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


/// Floating dark mini-player card above the tab bar: thumbnail, title,
/// time-remaining subtitle, and a large circular play/pause button.
struct NowPlayingBar: View {
    @Environment(AppState.self) private var appState
    var onOpen: () -> Void

    private var isLive: Bool {
        appState.player.playingKey == nil && appState.liveStream.isActive
    }
    private var activeIsPlaying: Bool {
        isLive ? !appState.liveStream.isPaused : appState.player.isPlaying
    }
    private var activeTitle: String {
        if isLive { return appState.liveStream.nowPlayingTitle ?? "Streaming live…" }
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
    private var remainingText: String {
        if isLive { return appState.liveStream.isPaused ? "Live · Paused" : "Live stream" }
        guard safeDuration > 0 else { return appState.player.nowPlayingSubtitle ?? "Tap for player" }
        let remaining = max(0, safeDuration - safeTime)
        if remaining < 60 { return "Less than a minute remaining" }
        let minutes = Int((remaining / 60).rounded())
        return minutes == 1 ? "1 minute remaining" : "\(minutes) minutes remaining"
    }

    var body: some View {
        HStack(spacing: 14) {
            Button(action: onOpen) {
                HStack(spacing: 14) {
                    // Thumbnail: light rounded tile with title snippet, like a book cover.
                    VStack(alignment: .leading, spacing: 3) {
                        Text(activeTitle)
                            .font(.system(size: 9, weight: .semibold, design: .serif))
                            .foregroundStyle(.black)
                            .lineLimit(2)
                        Divider().background(Color.black.opacity(0.25))
                        Text(appState.player.nowPlayingSubtitle ?? "PocketVoice")
                            .font(.system(size: 8))
                            .foregroundStyle(.black.opacity(0.6))
                            .lineLimit(2)
                        Spacer(minLength: 0)
                    }
                    .padding(7)
                    .frame(width: 62, height: 62, alignment: .topLeading)
                    .background(Color(white: 0.93), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(activeTitle)
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(remainingText)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.55))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Now playing: \(activeTitle), \(remainingText)")
            .accessibilityHint(isLive ? "Shows live speech generation" : "Opens full player")

            Button {
                if isLive {
                    if appState.liveStream.isPaused { appState.liveStream.resume() } else { appState.liveStream.pause() }
                } else if appState.player.isPlaying {
                    appState.player.pause()
                } else {
                    appState.player.resume()
                }
            } label: {
                Image(systemName: activeIsPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.black)
                    .frame(width: 58, height: 58)
                    .background(Color(white: 0.94), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(activeIsPlaying ? "Pause playback" : "Resume playback")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Color(white: 0.13), in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.35), radius: 16, x: 0, y: 8)
        .contextMenu {
            if !isLive {
                Button { appState.player.skip(by: -15) } label: { Label("Back 15 seconds", systemImage: "gobackward.15") }
                Button { appState.player.skip(by: 15) } label: { Label("Forward 15 seconds", systemImage: "goforward.15") }
            }
            Button(role: .destructive) {
                if isLive { appState.liveStream.stop() } else { appState.player.stop() }
            } label: { Label(isLive ? "Stop live playback" : "Close player", systemImage: "xmark.circle") }
        }
    }
}

/// Floating rounded dark tab bar: Home, Library, Add, Stats, Settings.
/// Clone/Voices highlight Add, since they are reached from the Add hub.
struct FloatingTabBar: View {
    @Environment(AppState.self) private var appState

    private struct Item: Identifiable {
        let tab: AppTab
        let title: String
        let icon: String
        var id: AppTab { tab }
    }
    private let items: [Item] = [
        Item(tab: .speak, title: "Home", icon: "house.fill"),
        Item(tab: .library, title: "Library", icon: "books.vertical.fill"),
        Item(tab: .add, title: "Add", icon: "plus"),
        Item(tab: .stats, title: "Stats", icon: "chart.bar.fill"),
        Item(tab: .about, title: "Settings", icon: "gearshape.fill"),
    ]

    private func isSelected(_ tab: AppTab) -> Bool {
        if appState.selectedTab == tab { return true }
        return tab == .add && (appState.selectedTab == .clone || appState.selectedTab == .voices)
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items) { item in
                Button {
                    appState.selectedTab = item.tab
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: item.icon)
                            .font(.system(size: 21, weight: .semibold))
                        Text(item.title)
                            .font(.caption2.weight(.medium))
                    }
                    .foregroundStyle(.white.opacity(isSelected(item.tab) ? 1 : 0.75))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(
                        isSelected(item.tab) ? Color.black.opacity(0.55) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 24, style: .continuous)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.title)
                .accessibilityAddTraits(isSelected(item.tab) ? [.isSelected] : [])
            }
        }
        .padding(6)
        .background(Color(white: 0.13), in: RoundedRectangle(cornerRadius: 32, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 32, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.35), radius: 16, x: 0, y: 8)
    }
}

private extension View {
    func tabPage(_ isActive: Bool) -> some View {
        opacity(isActive ? 1 : 0)
            .allowsHitTesting(isActive)
            .accessibilityHidden(!isActive)
    }
}

/// Add hub: create speech, clone a voice, or browse voices.
struct AddHubView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    hubCard(icon: "text.bubble.fill", title: "New speech",
                            subtitle: "Type, paste, scan, or import text and listen") {
                        appState.selectedTab = .speak
                    }
                    hubCard(icon: "person.wave.2.fill", title: "Clone a voice",
                            subtitle: "Record a few seconds to speak in your voice") {
                        appState.selectedTab = .clone
                    }
                    hubCard(icon: "person.2.wave.2.fill", title: "Voices",
                            subtitle: "Preview preset and cloned voices, phrase board") {
                        appState.selectedTab = .voices
                    }
                    hubCard(icon: "books.vertical.fill", title: "Library",
                            subtitle: "Saved clips for offline listening") {
                        appState.selectedTab = .library
                    }
                }
                .padding(18)
            }
            .navigationTitle("Add")
        }
    }

    private func hubCard(icon: String, title: String, subtitle: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .font(.title3.weight(.semibold))
                    .frame(width: 48, height: 48)
                    .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline).foregroundStyle(.primary)
                    Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            }
            .padding(16)
            .background(Color(white: 0.11), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(Color.white.opacity(0.07), lineWidth: 0.75))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Simple listening/library stats computed from saved clips and voices.
struct StatsView: View {
    @Environment(AppState.self) private var appState

    private var clips: [LibraryClip] { appState.libraryStore.clips }
    private var totalSeconds: Double { clips.compactMap(\.durationSeconds).reduce(0, +) }
    private var totalWords: Int {
        clips.reduce(0) { $0 + $1.text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count }
    }
    private var listenedSeconds: Double { clips.reduce(0) { $0 + min($1.lastPosition, $1.durationSeconds ?? $1.lastPosition) } }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    HStack(spacing: 14) {
                        statCard(value: "\(clips.count)", label: clips.count == 1 ? "Saved clip" : "Saved clips", icon: "books.vertical.fill")
                        statCard(value: durationText(totalSeconds), label: "Total audio", icon: "clock.fill")
                    }
                    HStack(spacing: 14) {
                        statCard(value: "\(totalWords)", label: "Words saved", icon: "text.word.spacing")
                        statCard(value: durationText(listenedSeconds), label: "Listened", icon: "headphones")
                    }
                    HStack(spacing: 14) {
                        statCard(value: "\(clips.filter(\.isFavourite).count)", label: "Favourites", icon: "heart.fill")
                        statCard(value: "\(appState.voiceStore.clonedVoices.count)", label: "Cloned voices", icon: "person.wave.2.fill")
                    }
                    if clips.isEmpty {
                        Text("Generate and save speech from Home and your stats will appear here.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.top, 8)
                    }
                }
                .padding(18)
            }
            .navigationTitle("Stats")
        }
    }

    private func durationText(_ seconds: Double) -> String {
        if seconds < 60 { return "\(Int(seconds.rounded()))s" }
        let minutes = Int((seconds / 60).rounded())
        if minutes < 60 { return "\(minutes)m" }
        return "\(minutes / 60)h \(minutes % 60)m"
    }

    private func statCard(value: String, label: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: icon).font(.title3).foregroundStyle(.secondary)
            Text(value).font(.system(.title, design: .rounded).weight(.bold))
            Text(label).font(.subheadline).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(white: 0.11), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(Color.white.opacity(0.07), lineWidth: 0.75))
        .accessibilityElement(children: .combine)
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
