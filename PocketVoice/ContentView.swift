import SwiftUI
import UIKit

/// App shell: Paper Reader system everywhere. Phone gets content
/// above a floating mini-player + tab bar; iPad gets a split view.
/// The live reader is presented from here (hoisted in AppState) so
/// minimising it keeps playback alive in the mini-player.
struct ContentView: View {
    @Environment(AppState.self) private var appState
    @AppStorage("hasSeenOnboarding") private var hasSeenOnboarding = false
    @AppStorage(AppearanceMode.storageKey) private var appearanceModeRaw = AppearanceMode.system.rawValue
    private var appearanceMode: AppearanceMode {
        AppearanceMode(rawValue: appearanceModeRaw) ?? .system
    }
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotionPhone
    @State private var isKeyboardVisible = false
    @State private var lastNonSettingsTab: AppTab = .home
    @Namespace private var playbackZoom

    var body: some View {
        tabContainer
            .modifier(ImportHostModifier())
            .tint(Theme.accentColor)
            .preferredColorScheme(appearanceMode.colorScheme)
            .background(Theme.backgroundColor)
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { notification in
                if let frame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect {
                    isKeyboardVisible = frame.height > 80
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                isKeyboardVisible = false
            }
            .onChange(of: appState.selectedTab) { _, tab in
                if tab == .about && horizontalSizeClass != .regular {
                    appState.selectedTab = lastNonSettingsTab
                    appState.presentSettings = true
                } else if tab != .about {
                    lastNonSettingsTab = tab
                }
            }
            .sheet(isPresented: settingsPresentationBinding) { settingsSheetContent }
            // One cover only: two fullScreenCover modifiers on the same
            // view conflict in SwiftUI presentation. Onboarding and the
            // reader are mutually exclusive, so they share one cover.
            .fullScreenCover(isPresented: coverPresentationBinding) { coverContent }
            .task {
                if appState.selectedTab == .about && horizontalSizeClass != .regular {
                    appState.selectedTab = lastNonSettingsTab
                    appState.presentSettings = true
                }
                // Book-first: reopen the last document, paused in place.
                if hasSeenOnboarding {
                    appState.resumeLastDocumentIfNeeded()
                }
            }
            .alert(
                "Something went wrong",
                isPresented: serviceErrorPresentationBinding
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(appState.activeServiceError ?? "")
            }
    }

    // MARK: - Presentation bindings & cover content
    // Hoisted out of `body` so each binding and each cover's content
    // type-checks as its own expression instead of one long modifier
    // chain (the inline `Binding(get:set:)` closures plus cover content
    // in a single chain are a classic type-checker timeout / exit 65).

    private var settingsPresentationBinding: Binding<Bool> {
        Binding(
            get: { appState.presentSettings },
            set: { appState.presentSettings = $0 }
        )
    }

    private var coverPresentationBinding: Binding<Bool> {
        Binding(
            get: { !hasSeenOnboarding || appState.presentLiveReader },
            set: { presented in
                if !presented {
                    if !hasSeenOnboarding { hasSeenOnboarding = true }
                    appState.presentLiveReader = false
                }
            }
        )
    }

    @ViewBuilder
    private var coverContent: some View {
        if !hasSeenOnboarding {
            onboardingCoverContent
        } else {
            liveReaderCoverContent
        }
    }

    private var serviceErrorPresentationBinding: Binding<Bool> {
        Binding(
            get: { appState.activeServiceError != nil },
            set: { if !$0 { appState.dismissActiveServiceError() } }
        )
    }

    private var sidebarSelectionBinding: Binding<AppTab?> {
        Binding<AppTab?>(
            get: { appState.selectedTab },
            set: { if let tab = $0 { appState.selectedTab = tab } }
        )
    }

    private var settingsSheetContent: some View {
        AboutView(isSheet: true)
            .environment(appState)
            .presentationDragIndicator(.visible)
            .presentationBackground(Theme.backgroundColor)
    }

    @ViewBuilder
    private var liveReaderCoverContent: some View {
        if let settings = appState.liveReaderSettings {
            LiveReaderView(
                text: appState.liveReaderText,
                title: appState.liveReaderTitle,
                initialSettings: settings,
                bookClipID: appState.liveReaderClipID,
                initialChapterIndex: appState.liveReaderChapterIndex,
                onSave: { url in
                    if let onSave = appState.onSaveLiveReader {
                        onSave(url)
                    } else {
                        appState.saveResumedReaderFile(url)
                    }
                }
            )
            .environment(appState)
            .id(appState.liveReaderClipID?.uuidString ?? appState.liveReaderTitle)
            .navigationTransition(.zoom(sourceID: "playback", in: playbackZoom))
        }
    }

    private var onboardingCoverContent: some View {
        OnboardingView {
            hasSeenOnboarding = true
            appState.importCoordinator.flushPendingAfterOnboarding()
            if !appState.presentLiveReader,
               appState.importCoordinator.activeSheet == nil,
               !appState.importCoordinator.isWorking {
                appState.openOnboardingSample()
            }
        }
        .environment(appState)
    }

    private var tabPages: some View {
        ZStack {
            HomeView().tabPage(appState.selectedTab == .home)
            LibraryView().tabPage(appState.selectedTab == .library)
            VoicesView().tabPage(appState.selectedTab == .voices)
            CloneView().tabPage(appState.selectedTab == .clone)
            StatsView().tabPage(appState.selectedTab == .stats)
            AboutView().tabPage(appState.selectedTab == .about)
        }
    }

    @ViewBuilder
    private var tabContainer: some View {
        if horizontalSizeClass == .regular {
            NavigationSplitView {
                List(selection: sidebarSelectionBinding) {
                    Section {
                        Label("Home", systemImage: "house.fill").tag(AppTab.home)
                        Label("Library", systemImage: "books.vertical.fill").tag(AppTab.library)
                        Label("Voices", systemImage: "waveform").tag(AppTab.voices)
                    }
                    Section("More") {
                        Label("Clone a Voice", systemImage: "person.wave.2.fill").tag(AppTab.clone)
                        Label("Listening Stats", systemImage: "chart.bar.fill").tag(AppTab.stats)
                        Label("Settings", systemImage: "gearshape.fill").tag(AppTab.about)
                    }
                }
                .scrollContentBackground(.hidden)
                .background(Theme.backgroundColor)
                .navigationTitle("Pocket Reader")
            } detail: {
                ZStack {
                    AppBackground()
                    tabPages
                        .frame(maxWidth: 860)
                        .frame(maxWidth: .infinity)
                }
                .nowPlayingBarInset(isKeyboardVisible: isKeyboardVisible, playbackZoom: playbackZoom)
            }
        } else {
            phoneTabs
        }
    }

    private var hasActiveAudio: Bool {
        appState.hasLiveReaderSession
            || appState.player.playingKey != nil
            || appState.liveStream.isActive
    }

    private var showsBottomChrome: Bool {
        !isKeyboardVisible
    }

    private var phoneTabs: some View {
        VStack(spacing: 0) {
            ZStack {
                AppBackground()
                tabPages
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if showsBottomChrome {
                VStack(spacing: 10) {
                    if hasActiveAudio && !appState.presentLiveReader {
                        NowPlayingBar(onOpen: openNowPlaying)
                            .matchedTransitionSource(id: "playback", in: playbackZoom)
                            .transition(reduceMotionPhone ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                    }
                    FloatingTabBar()
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 6)
                .background(Theme.backgroundColor)
                .animation(reduceMotionPhone ? nil : .spring(response: 0.35, dampingFraction: 0.85), value: hasActiveAudio)
            }
        }
        .background(Theme.backgroundColor)
    }

    private func openNowPlaying() {
        appState.openNowPlayingInReader()
    }
}

private struct NowPlayingBarInset: ViewModifier {
    @Environment(AppState.self) private var appState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var isKeyboardVisible: Bool
    var playbackZoom: Namespace.ID

    private var hasActiveAudio: Bool {
        appState.hasLiveReaderSession
            || appState.player.playingKey != nil
            || appState.liveStream.isActive
    }

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom) {
                if hasActiveAudio && !appState.presentLiveReader && !isKeyboardVisible {
                    NowPlayingBar(onOpen: {
                        appState.openNowPlayingInReader()
                    })
                    .matchedTransitionSource(id: "playback", in: playbackZoom)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.85),
                       value: hasActiveAudio)
    }
}

private extension View {
    func nowPlayingBarInset(isKeyboardVisible: Bool, playbackZoom: Namespace.ID) -> some View {
        modifier(NowPlayingBarInset(isKeyboardVisible: isKeyboardVisible, playbackZoom: playbackZoom))
    }
    func tabPage(_ isActive: Bool) -> some View {
        opacity(isActive ? 1 : 0)
            .allowsHitTesting(isActive)
            .accessibilityHidden(!isActive)
    }
}

/// Mini-player: reader session first (minimise ≠ stop), then clip, then
/// live stream. Amber is the playing/interactive signal; progress is a
/// amber hairline along the bottom edge.
struct NowPlayingBar: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    var onOpen: () -> Void

    private enum Source { case reader, clip, live }
    private var source: Source {
        if appState.hasLiveReaderSession { return .reader }
        if appState.player.playingKey != nil { return .clip }
        return .live
    }
    private var isPlaying: Bool {
        switch source {
        case .reader: return appState.liveReader.isPlaying
        case .clip: return appState.player.isPlaying
        case .live: return !appState.liveStream.isPaused
        }
    }
    private var title: String {
        switch source {
        case .reader: return appState.liveReaderTitle.isEmpty ? "Reading" : appState.liveReaderTitle
        case .clip: return appState.player.nowPlayingTitle ?? "Playing"
        case .live: return appState.liveStream.nowPlayingTitle ?? "Streaming live…"
        }
    }
    private var subtitle: String {
        switch source {
        case .reader:
            let reader = appState.liveReader
            let state = reader.isBuffering ? "Generating" : (reader.isPlaying ? "Reading" : "Paused")
            return "\(state) · Sentence \(reader.currentIndex + 1) of \(reader.sentences.count)"
        case .clip:
            let duration = appState.player.duration
            let time = appState.player.currentTime
            if duration.isFinite, duration > 0 {
                let remaining = max(0, duration - time)
                if remaining < 60 { return "Less than a minute remaining" }
                let minutes = Int((remaining / 60).rounded())
                return minutes == 1 ? "1 minute remaining" : "\(minutes) minutes remaining"
            }
            return appState.player.nowPlayingSubtitle ?? "Tap for player"
        case .live:
            return appState.liveStream.isPaused ? "Live · Paused" : "Live stream"
        }
    }
    private var progress: Double? {
        switch source {
        case .reader: return appState.liveReader.playedFraction
        case .clip:
            let d = appState.player.duration
            guard d.isFinite, d > 0 else { return nil }
            return min(1, max(0, appState.player.currentTime / d))
        case .live: return nil
        }
    }
    private var nowPlayingCover: UIImage? {
        if let clipID = appState.liveReaderClipID,
           let clip = appState.libraryStore.clip(withID: clipID) {
            return CoverArt.image(for: clip)
        }
        if let key = appState.player.playingKey, let uuid = UUID(uuidString: key),
           let clip = appState.libraryStore.clip(withID: uuid) {
            return CoverArt.image(for: clip)
        }
        return nil
    }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onOpen) {
                HStack(spacing: 10) {
                    BookCoverArtwork(
                        title: title,
                        width: 38,
                        height: 38,
                        cornerRadius: 9,
                        image: nowPlayingCover
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if isPlaying {
                        Image(systemName: "waveform")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Theme.accentColor)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Now playing: \(title), \(subtitle)")
            .accessibilityHint(source == .reader ? "Reopens the reader" : "Opens full player")

            Button { toggle() } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Theme.backgroundColor)
                    .offset(x: isPlaying ? 0 : 1)
                    .frame(width: 34, height: 34)
                    .background(Theme.textPrimary, in: Circle())
                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                    .contentShape(Circle())
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel(isPlaying ? "Pause playback" : "Resume playback")
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .frame(minHeight: 56)
        .background(Theme.surfaceColor,
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(alignment: .bottom) {
            if let progress {
                PaperProgressBar(fraction: progress, height: 2.5)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 1)
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(Theme.hairline, lineWidth: 0.75))
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.25 : 0.08), radius: 10, x: 0, y: 4)
        .gesture(
            DragGesture(minimumDistance: 16)
                .onEnded { value in
                    if value.translation.height < -36 { onOpen() }
                }
        )
        .accessibilityHint("Opens the reader. Drag up to expand.")
        .contextMenu {
            if source == .clip {
                Button { appState.player.skip(by: -15) } label: {
                    Label("Back 15 seconds", systemImage: "gobackward.15")
                }
                Button { appState.player.skip(by: 15) } label: {
                    Label("Forward 15 seconds", systemImage: "goforward.15")
                }
            }
            Button(role: .destructive) { stop() } label: {
                Label("Stop and close", systemImage: "xmark.circle")
            }
        }
    }

    private func toggle() {
        switch source {
        case .reader: appState.liveReader.togglePlayPause()
        case .clip:
            if appState.player.isPlaying { appState.player.pause() } else { appState.player.resume() }
        case .live:
            if appState.liveStream.isPaused { appState.liveStream.resume() } else { appState.liveStream.pause() }
        }
    }

    private func stop() {
        switch source {
        case .reader: appState.liveReader.stop()
        case .clip: appState.player.stop()
        case .live: appState.liveStream.stop()
        }
    }
}

/// Floating tab bar on surface; selected tab is amber, others warm grey.
struct FloatingTabBar: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme

    private struct Item: Identifiable {
        let tab: AppTab
        let title: String
        let icon: String
        var id: AppTab { tab }
    }
    private let items: [Item] = [
        Item(tab: .home, title: "Home", icon: "house"),
        Item(tab: .library, title: "Library", icon: "books.vertical"),
        Item(tab: .voices, title: "Voices", icon: "waveform"),
    ]

    private func tabIcon(_ icon: String, selected: Bool) -> String {
        guard selected else { return icon }
        switch icon {
        case "house": return "house.fill"
        case "books.vertical": return "books.vertical.fill"
        default: return icon
        }
    }

    private func isSelected(_ tab: AppTab) -> Bool {
        switch appState.selectedTab {
        case .stats, .about: return tab == .home
        case .clone: return tab == .voices
        default: return appState.selectedTab == tab
        }
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items) { item in
                let selected = isSelected(item.tab)
                Button {
                    appState.selectedTab = item.tab
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tabIcon(item.icon, selected: selected))
                            .font(.title3.weight(selected ? .semibold : .regular))
                        Text(item.title)
                            .font(.caption2.weight(selected ? .semibold : .regular))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Capsule().fill(selected ? Theme.accentColor : Color.clear)
                            .frame(width: 18, height: 2.5)
                    }
                    .foregroundStyle(selected ? Theme.textPrimary : Theme.textSecondary)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 56)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.title)
                .accessibilityAddTraits(selected ? [.isSelected] : [])
            }
        }
        .padding(6)
        .frame(minHeight: 68)
        .background(Theme.surfaceColor,
                    in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
            .strokeBorder(Theme.hairline, lineWidth: 0.75))
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.12), radius: 16, x: 0, y: 8)
    }
}

/// Listening-first Home: greeting, Continue Listening / first-run welcome,
/// visible Up Next queue, Quick Add link + chips, Recent shelf, and Streak summary.
struct HomeView: View {
    @Environment(AppState.self) private var appState
    @AppStorage("dailyListeningGoalMinutes") private var dailyGoalMinutes = 30
    @AppStorage("homeSafariTipDismissed") private var safariTipDismissed = false
    @State private var quickLinkText = ""
    @FocusState private var quickLinkFocused: Bool

    private var greeting: String {
        let hour = Calendar.current.component(.hour, from: Date())
        if hour < 12 { return "Good morning" }
        if hour < 18 { return "Good afternoon" }
        return "Good evening"
    }

    private var recentClips: [LibraryClip] {
        Array(appState.libraryStore.clips.prefix(8))
    }

    private var continueClip: LibraryClip? {
        CoverArt.homeContinueClip(from: appState.libraryStore.clips)
    }

    private var continueShelfClips: [LibraryClip] {
        CoverArt.continueClips(from: appState.libraryStore.clips)
    }

    private var continueHeroCover: UIImage? {
        if let clipID = appState.liveReaderClipID,
           let clip = appState.libraryStore.clip(withID: clipID) {
            return CoverArt.image(for: clip)
        }
        if let clip = continueClip {
            return CoverArt.image(for: clip)
        }
        return nil
    }

    private var streakDays: Int {
        let days = appState.listeningDays
        var count = 0
        var date = Date()
        if !days.contains(AppState.dayKey(for: date)) {
            date = Calendar.current.date(byAdding: .day, value: -1, to: date) ?? date
        }
        while days.contains(AppState.dayKey(for: date)) {
            count += 1
            guard let prev = Calendar.current.date(byAdding: .day, value: -1, to: date) else { break }
            date = prev
        }
        return count
    }

    private var todayMinutes: Double {
        appState.listeningMinutes(onDayKey: AppState.dayKey())
    }

    private var goalFraction: Double {
        guard dailyGoalMinutes > 0 else { return 0 }
        return min(1, todayMinutes / Double(dailyGoalMinutes))
    }

    private var hasContinueSource: Bool {
        appState.hasLiveReaderSession
            || appState.lastDocumentSummary != nil
            || continueClip != nil
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        homeHeader
                        ModelStatusView()
                        if hasContinueSource {
                            continueListeningHero
                            if continueShelfClips.count > 1 {
                                ContinueCoverShelf(
                                    clips: continueShelfClips,
                                    downloadClipID: appState.libraryStore.downloadProgress?.clipID,
                                    downloadPercent: appState.libraryStore.downloadProgress?.percent
                                ) { clip in
                                    openClip(clip)
                                }
                            }
                            quickAddCard(isHero: false)
                        } else {
                            quickAddCard(isHero: true)
                            if !safariTipDismissed {
                                safariTipBanner
                            }
                        }
                        if !appState.readerQueue.isEmpty || !appState.player.queue.isEmpty {
                            upNextCard
                        }
                        if !recentClips.isEmpty {
                            recentShelf
                        }
                        streakSummaryCard
                    }
                    .padding(.horizontal, Theme.screenMargin)
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .navigationTitle("Pocket Reader")
            .toolbar(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { quickLinkFocused = false }
                }
            }
            .onChange(of: appState.selectedTab) { _, tab in
                if tab != .home { quickLinkFocused = false }
            }
        }
    }

    private static let eyebrowDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "EEEE, d MMMM"
        return df
    }()

    // MARK: - Header

    private var homeHeader: some View {
        HStack(alignment: .bottom, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(hasContinueSource
                     ? Self.eyebrowDateFormatter.string(from: Date()).uppercased()
                     : "POCKET READER")
                    .font(.caption2.weight(.bold)).tracking(1.3)
                    .foregroundStyle(Theme.accentText)
                Text(greeting)
                    .font(.system(.largeTitle, design: .serif).weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            Spacer(minLength: 4)
            if hasContinueSource {
                narratorPill
            }
            SettingsGearButton { appState.presentSettings = true }
        }
    }

    private var narratorPill: some View {
        Button { appState.selectedTab = .voices } label: {
            HStack(spacing: 5) {
                VoiceAvatar(name: appState.selectedVoice.name, size: 22,
                            isCloned: appState.selectedVoice.isCloned)
                Text(appState.selectedVoice.name)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
            }
            .padding(.leading, 4)
            .padding(.trailing, 9)
            .frame(minHeight: 34)
            .background(Theme.elevatedColor, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Voices, current narrator \(appState.selectedVoice.name)")
    }

    // MARK: - Continue Listening Hero

    @ViewBuilder
    private var continueListeningHero: some View {
        if appState.hasLiveReaderSession {
            let reader = appState.liveReader
            let title = appState.liveReaderTitle.isEmpty ? "Current Reading" : appState.liveReaderTitle
            let subtitle = "Sentence \(reader.currentIndex + 1) of \(max(1, reader.sentences.count)) · \(appState.selectedVoice.name)"
            heroCard(
                eyebrow: reader.isPlaying ? "NOW READING" : "CONTINUE READING",
                badge: "READ",
                title: title,
                subtitle: subtitle,
                progress: reader.playedFraction,
                isPlaying: reader.isPlaying
            ) {
                appState.presentLiveReader = true
            }
        } else if let last = appState.lastDocumentSummary {
            heroCard(
                eyebrow: "CONTINUE READING",
                badge: "BOOK",
                title: last.title,
                subtitle: "Sentence \(last.sentence + 1) · \(appState.selectedVoice.name)",
                progress: nil,
                isPlaying: false
            ) {
                _ = appState.resumeLastDocumentIfNeeded(autoplay: true)
            }
        } else if let clip = continueClip {
            let progress: Double? = clip.durationSeconds.flatMap { d in
                d > 0 ? min(1, max(0, clip.lastPosition / d)) : nil
            }
            heroCard(
                eyebrow: (clip.isBook ? clip.isBookInProgress : clip.isClipInProgress) ? "CONTINUE READING" : "READY TO LISTEN",
                badge: BookCoverArtwork.sourceBadge(sourceURL: clip.sourceURL, isDownloaded: clip.isDownloaded),
                title: clip.displayTitle,
                subtitle: continueClipSubtitle(clip),
                progress: progress,
                isPlaying: appState.player.playingKey == clip.id.uuidString && appState.player.isPlaying
            ) {
                openClip(clip)
            }
        }
    }

    private func heroCard(
        eyebrow: String,
        badge: String,
        title: String,
        subtitle: String,
        progress: Double?,
        isPlaying: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Card(style: .hero, padding: 14) {
                HStack(alignment: .center, spacing: 12) {
                    BookCoverArtwork(
                        title: title,
                        badge: badge,
                        width: 64,
                        height: 86,
                        cornerRadius: 10,
                        progress: progress,
                        image: continueHeroCover
                    )

                    VStack(alignment: .leading, spacing: 4) {
                        Text(eyebrow)
                            .font(.caption2.weight(.bold)).tracking(1.1)
                            .foregroundStyle(Theme.accentText)
                        Text(title)
                            .font(.system(.headline, design: .serif).weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                        if let progress, progress > 0.01 {
                            PaperProgressBar(fraction: progress, height: 3)
                                .padding(.top, 4)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(Theme.onAccent)
                        .offset(x: isPlaying ? 0 : 1)
                        .frame(width: 44, height: 44)
                        .background(Theme.accentColor, in: Circle())
                        .accessibilityHidden(true)
                }
            }
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel("\(eyebrow.capitalized): \(title), \(subtitle)")
    }

    // MARK: - Dismissible Safari Share Tip

    private var safariTipBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "safari")
                .font(.subheadline)
                .foregroundStyle(Theme.accentText)
                .accessibilityHidden(true)
            Text("In Safari, tap Share → Pocket Reader to capture articles offline.")
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    safariTipDismissed = true
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 30, height: 30)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss Safari tip")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Theme.elevatedColor, in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
            .strokeBorder(Theme.hairline, lineWidth: 0.75))
    }

    // MARK: - Up Next Queue

    private var upNextCard: some View {
        let readerItems = appState.readerQueue.compactMap { appState.libraryStore.clip(withID: $0) }
        let total = readerItems.count + appState.player.queue.count
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("UP NEXT · \(total)")
                    .font(.caption2.weight(.bold)).tracking(1.1)
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
                Button("Clear") {
                    appState.readerQueue = []
                    appState.player.clearQueue()
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.accentText)
            }
            .padding(.horizontal, 2)
            ForEach(readerItems.prefix(3)) { clip in
                HStack(spacing: 10) {
                    Button {
                        appState.readerQueue.removeAll { $0 == clip.id }
                        appState.openLibraryClip(clip)
                    } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(clip.displayTitle)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Theme.textPrimary)
                                .lineLimit(1)
                            Text(clip.voiceName)
                                .font(.caption2)
                                .foregroundStyle(Theme.textSecondary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        appState.readerQueue.removeAll { $0 == clip.id }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.textSecondary)
                            .frame(width: 30, height: 30)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove \(clip.displayTitle) from Up Next")
                }
                .padding(.vertical, 6)
                .overlay(alignment: .bottom) {
                    Divider().overlay(Theme.hairline)
                }
            }
            ForEach(appState.player.queue.prefix(3)) { item in
                HStack(spacing: 10) {
                    Button {
                        appState.player.jumpToQueueItem(item)
                        appState.openNowPlayingInReader()
                    } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Theme.textPrimary)
                                .lineLimit(1)
                            if let sub = item.subtitle {
                                Text(sub)
                                    .font(.caption2)
                                    .foregroundStyle(Theme.textSecondary)
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        appState.player.removeFromQueue(item)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.textSecondary)
                            .frame(width: 30, height: 30)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove \(item.title) from Up Next")
                }
                .padding(.vertical, 6)
                .overlay(alignment: .bottom) {
                    Divider().overlay(Theme.hairline)
                }
            }
        }
    }

    // MARK: - Quick Add

    private func quickAddCard(isHero: Bool) -> some View {
        let isEmpty = quickLinkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return Group {
            if isHero {
                Card(style: .hero, padding: 16) {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(alignment: .top, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Listen to anything")
                                    .font(.system(.title3, design: .serif).weight(.semibold))
                                    .foregroundStyle(Theme.textPrimary)
                                Text("Private on-device · no account")
                                    .font(.caption)
                                    .foregroundStyle(Theme.textSecondary)
                            }
                            Spacer(minLength: 4)
                            narratorPill
                        }
                        quickLinkFieldRow(isEmpty: isEmpty, heroStyle: true)
                        quickActionsRow(verticalTiles: true)
                    }
                }
            } else {
                VStack(spacing: 10) {
                    quickLinkFieldRow(isEmpty: isEmpty, heroStyle: false)
                    quickActionsRow(verticalTiles: false)
                }
            }
        }
    }

    private func quickLinkFieldRow(isEmpty: Bool, heroStyle: Bool) -> some View {
        HStack(spacing: 8) {
            TextField("Paste article or feed link…", text: $quickLinkText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .submitLabel(.go)
                .focused($quickLinkFocused)
                .onSubmit { submitQuickLink() }
                .paperField()
            Button("Read") { submitQuickLink() }
                .font(.subheadline.weight(.bold))
                .foregroundStyle(
                    isEmpty
                        ? (heroStyle ? Theme.textSecondary : Theme.backgroundColor)
                        : (heroStyle ? Theme.onAccent : Theme.backgroundColor)
                )
                .padding(.horizontal, 16)
                .frame(minHeight: Theme.minTouchTarget)
                .background(
                    isEmpty
                        ? (heroStyle ? Theme.elevatedColor : Theme.textPrimary.opacity(0.28))
                        : (heroStyle ? Theme.accentColor : Theme.textPrimary),
                    in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
                )
                .disabled(isEmpty)
        }
    }

    private func quickActionsRow(verticalTiles: Bool) -> some View {
        HStack(spacing: 6) {
            quickActionButton("Paste", icon: "doc.on.clipboard", vertical: verticalTiles) {
                appState.importCoordinator.request(.paste)
            }
            quickActionButton("Book", icon: "book.closed", vertical: verticalTiles) {
                appState.importCoordinator.request(.file(subtitlesOnly: false))
            }
            if DocumentScanView.isAvailable {
                quickActionButton("Scan", icon: "camera.viewfinder", vertical: verticalTiles) {
                    appState.importCoordinator.request(.scan)
                }
            }
            quickActionButton("Feed", icon: "dot.radiowaves.up.forward", vertical: verticalTiles) {
                appState.importCoordinator.request(.feed(initialURL: nil))
            }
            quickActionButton("Clone", icon: "waveform.badge.plus", vertical: verticalTiles) {
                appState.pendingCloneUpload = true
                appState.selectedTab = .clone
            }
        }
    }

    private func quickActionButton(_ title: String, icon: String, vertical: Bool, action: @escaping () -> Void) -> some View {
        let shape = RoundedRectangle(cornerRadius: vertical ? 12 : 999, style: .continuous)
        return Button(action: action) {
            Group {
                if vertical {
                    VStack(spacing: 5) {
                        Image(systemName: icon)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.accentText)
                        Text(title)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(Theme.elevatedColor, in: shape)
                } else {
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                        .frame(maxWidth: .infinity, minHeight: 34)
                        .background(Theme.surfaceColor, in: shape)
                }
            }
            .overlay(shape.strokeBorder(Theme.hairline, lineWidth: 0.75))
            .contentShape(shape)
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel(title)
    }

    // MARK: - Recent Shelf

    private var recentShelf: some View {
        let columns = [
            GridItem(.flexible(), spacing: 10),
            GridItem(.flexible(), spacing: 10),
            GridItem(.flexible(), spacing: 10),
        ]
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("RECENT")
                    .font(.caption2.weight(.bold)).tracking(1.1)
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
                Button("Library ›") {
                    appState.selectedTab = .library
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.accentText)
            }
            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(recentClips.prefix(3)) { clip in
                    let dur: String? = clip.durationSeconds.flatMap { d in
                        d >= 60 ? "\(Int((d / 60).rounded()))m" : (d > 0 ? "\(Int(d.rounded()))s" : nil)
                    }
                    let frac: Double? = clip.durationSeconds.flatMap { d in
                        d > 0 ? min(1, max(0, clip.lastPosition / d)) : nil
                    }
                    Button { openClip(clip) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            GeometryReader { geo in
                                BookCoverArtwork(
                                    title: clip.displayTitle,
                                    badge: BookCoverArtwork.sourceBadge(sourceURL: clip.sourceURL, isDownloaded: clip.isDownloaded),
                                    durationLabel: dur,
                                    width: geo.size.width,
                                    height: 132,
                                    cornerRadius: 12,
                                    progress: frac,
                                    image: CoverArt.image(for: clip)
                                )
                            }
                            .frame(height: 132)
                            Text(clip.displayTitle)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Theme.textPrimary)
                                .lineLimit(2)
                            if let author = clip.author, !author.isEmpty {
                                Text(author)
                                    .font(.caption2)
                                    .foregroundStyle(Theme.textSecondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .buttonStyle(PressableButtonStyle())
                    .accessibilityLabel("\(clip.displayTitle), \(clip.voiceName)")
                }
            }
        }
    }

    // MARK: - Listening Streak Footer

    private var streakSummaryCard: some View {
        Button {
            appState.selectedTab = .stats
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "flame.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.accentText)
                    .accessibilityHidden(true)
                if streakDays > 0 || todayMinutes >= 1 {
                    Text("\(streakDays)-day streak · \(Int(todayMinutes.rounded())) / \(dailyGoalMinutes) min")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                } else {
                    Text("Start your \(dailyGoalMinutes) min daily goal")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text("Stats ›")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.accentText)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 8)
            .frame(minHeight: Theme.minTouchTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Listening stats: \(streakDays) day streak, \(Int(todayMinutes.rounded())) of \(dailyGoalMinutes) minutes today")
    }

    // MARK: - Helpers

    private func submitQuickLink() {
        let trimmed = quickLinkText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        quickLinkFocused = false
        quickLinkText = ""
        appState.importCoordinator.extractURL(trimmed, shared: false)
    }

    private func continueClipSubtitle(_ clip: LibraryClip) -> String {
        var parts = [clip.voiceName]
        if let duration = clip.durationSeconds, duration > 0 {
            let remaining = max(0, duration - clip.lastPosition)
            parts.append((clip.isBook ? clip.isBookInProgress : clip.isClipInProgress)
                ? "\(PocketFormatters.time(remaining)) left"
                : PocketFormatters.time(duration))
        } else if !clip.isDownloaded {
            parts.append("Live page reader")
        }
        return parts.joined(separator: " · ")
    }

    private func openClip(_ clip: LibraryClip) {
        appState.openLibraryClip(clip)
    }
}

/// Stats, corrected mockup: streak ring, minutes/words, daily goal,
/// this-week bars — all from real listening data.
struct StatsView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @AppStorage("dailyListeningGoalMinutes") private var dailyGoalMinutes = 30

    private var streak: Int {
        let days = appState.listeningDays
        var count = 0
        var date = Date()
        if !days.contains(AppState.dayKey(for: date)) {
            date = Calendar.current.date(byAdding: .day, value: -1, to: date) ?? date
        }
        while days.contains(AppState.dayKey(for: date)) {
            count += 1
            guard let previous = Calendar.current.date(byAdding: .day, value: -1, to: date)
            else { break }
            date = previous
        }
        return count
    }

    private struct WeekDay: Identifiable {
        let id: Int
        let label: String
        let fullLabel: String
        let listened: Bool
        let isToday: Bool
        let minutes: Double
    }

    private var weekDays: [WeekDay] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let weekday = calendar.component(.weekday, from: today)
        let mondayOffset = (weekday + 5) % 7
        let monday = calendar.date(byAdding: .day, value: -mondayOffset, to: today) ?? today
        let labels = ["M", "T", "W", "T", "F", "S", "S"]
        let fullLabels = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]
        return (0..<7).map { offset in
            let date = calendar.date(byAdding: .day, value: offset, to: monday) ?? monday
            let key = AppState.dayKey(for: date)
            return WeekDay(
                id: offset,
                label: labels[offset],
                fullLabel: fullLabels[offset],
                listened: appState.listeningDays.contains(key),
                isToday: calendar.isDate(date, inSameDayAs: today),
                minutes: appState.listeningMinutes(onDayKey: key))
        }
    }

    private var clips: [LibraryClip] { appState.libraryStore.clips }
    private var totalWords: Int {
        clips.reduce(0) { $0 + $1.text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count }
    }
    private var listenedMinutes: Double { appState.totalListeningMinutes }
    private var todayMinutes: Double {
        appState.listeningMinutes(onDayKey: AppState.dayKey())
    }
    private var listenedToday: Bool {
        appState.listeningDays.contains(AppState.dayKey())
    }
    private var weekMinutes: Double { weekDays.reduce(0) { $0 + $1.minutes } }
    private var goalFraction: Double {
        guard dailyGoalMinutes > 0 else { return 0 }
        return min(1, todayMinutes / Double(dailyGoalMinutes))
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        HStack(alignment: .center) {
                            if horizontalSizeClass != .regular {
                                Button {
                                    appState.selectedTab = .home
                                } label: {
                                    Label("Home", systemImage: "chevron.left")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Theme.accentText)
                                        .frame(minHeight: Theme.minTouchTarget)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Back to Home")
                            }
                            Spacer()
                            Text("This week")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Theme.textSecondary)
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            Text("YOUR RHYTHM")
                                .font(.caption2.weight(.bold)).tracking(1.3)
                                .foregroundStyle(Theme.accentText)
                            Text("Stats")
                                .font(.system(.largeTitle, design: .serif).weight(.semibold))
                                .foregroundStyle(Theme.textPrimary)
                        }

                        streakCard

                        HStack(alignment: .top, spacing: 20) {
                            metricColumn(
                                label: "TOTAL TIME",
                                value: "\(Int(listenedMinutes.rounded()))",
                                unit: "min",
                                detail: "listened offline"
                            )
                            metricColumn(
                                label: "LIBRARY",
                                value: totalWords >= 1000
                                    ? String(format: "%.1fk", Double(totalWords) / 1000.0)
                                    : "\(totalWords)",
                                unit: nil,
                                detail: "words · \(clips.count) \(clips.count == 1 ? "clip" : "clips")"
                            )
                        }
                        .padding(.vertical, 4)

                        Divider().overlay(Theme.hairline)

                        dailyGoalCard

                        Divider().overlay(Theme.hairline)

                        weekCard

                        if clips.isEmpty && listenedMinutes < 0.5 && appState.listeningDays.isEmpty {
                            EmptyStateView(
                                systemImage: "waveform",
                                title: "Nothing to count yet",
                                message: "Listen to your first article and your stats will appear here.",
                                actionTitle: "Add something to listen to"
                            ) {
                                appState.selectedTab = .library
                                appState.importCoordinator.request(.addPicker)
                            }
                            .padding(.top, 8)
                        }
                    }
                    .padding(.horizontal, Theme.screenMargin)
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                }
            }
            .navigationTitle("Stats")
            .toolbar(.hidden, for: .navigationBar)
        }
    }

    private var streakCard: some View {
        Card(style: .hero, padding: 16) {
            HStack(spacing: 16) {
                ZStack {
                    Circle()
                        .stroke(Theme.elevatedColor, lineWidth: 6.5)
                    Circle()
                        .trim(from: 0, to: streak == 0 ? 0 : min(1, Double(streak) / 14))
                        .stroke(Theme.accentColor, style: StrokeStyle(lineWidth: 6.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    VStack(spacing: 0) {
                        Text("\(streak)")
                            .font(.system(.title2, design: .serif).weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                        Text(streak == 1 ? "day" : "days")
                            .font(.caption2)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                .frame(width: 78, height: 78)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(streak) day streak")

                VStack(alignment: .leading, spacing: 8) {
                    Text(streak >= 3 ? "Quiet consistency" : streak > 0 ? "Keep it going" : "Start today")
                        .font(.system(.title3, design: .serif).weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    HStack(spacing: 6) {
                        ForEach(weekDays) { day in
                            Text(day.label)
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(day.listened ? Theme.onAccent : (day.isToday ? Theme.textPrimary : Theme.textSecondary))
                                .frame(width: 24, height: 24)
                                .background(day.listened ? Theme.accentColor : Theme.elevatedColor, in: Circle())
                                .overlay(
                                    Circle().strokeBorder(
                                        day.isToday ? (day.listened ? Theme.textPrimary : Theme.accentColor) : Color.clear,
                                        lineWidth: 1.5
                                    )
                                )
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel("\(day.fullLabel)\(day.isToday ? ", today" : "")\(day.listened ? ", listened" : "")")
                        }
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func metricColumn(label: String, value: String, unit: String?, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption2.weight(.bold)).tracking(1.1)
                .foregroundStyle(Theme.accentText)
            HStack(alignment: .lastTextBaseline, spacing: 3) {
                Text(value)
                    .font(.system(.title, design: .serif).weight(.semibold).monospacedDigit())
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if let unit {
                    Text(unit)
                        .font(.subheadline)
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            Text(detail)
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label.capitalized): \(value)\(unit.map { " \($0)" } ?? ""), \(detail)")
    }

    private var dailyGoalCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Daily listening goal")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                    Text(goalText)
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                }
                Spacer(minLength: 4)
                HStack(spacing: 8) {
                    Button {
                        dailyGoalMinutes = max(5, dailyGoalMinutes - 5)
                    } label: {
                        Image(systemName: "minus")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Theme.textPrimary)
                            .frame(width: 28, height: 28)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(dailyGoalMinutes <= 5)
                    .accessibilityLabel("Decrease daily goal by 5 minutes")

                    Text("\(dailyGoalMinutes)m")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(Theme.textPrimary)
                        .frame(minWidth: 34)

                    Button {
                        dailyGoalMinutes = min(120, dailyGoalMinutes + 5)
                    } label: {
                        Image(systemName: "plus")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Theme.textPrimary)
                            .frame(width: 28, height: 28)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(dailyGoalMinutes >= 120)
                    .accessibilityLabel("Increase daily goal by 5 minutes")
                }
                .padding(.horizontal, 6)
                .frame(minHeight: 36)
                .background(Theme.surfaceColor, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
            }
            PaperProgressBar(fraction: goalFraction, height: 4)
        }
    }

    private var goalText: String {
        let done = Int(todayMinutes.rounded())
        let remaining = max(0, dailyGoalMinutes - done)
        if remaining == 0 { return "\(done) of \(dailyGoalMinutes) min today · goal reached" }
        return "\(done) of \(dailyGoalMinutes) min today · \(remaining) min left"
    }

    private var weekCard: some View {
        let maxMinutes = max(weekDays.map(\.minutes).max() ?? 0, 1)
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("THIS WEEK")
                    .font(.caption2.weight(.bold)).tracking(1.1)
                    .foregroundStyle(Theme.accentText)
                Spacer()
                Text("\(durationText(weekMinutes * 60)) total")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Theme.textSecondary)
            }
            HStack(alignment: .bottom, spacing: 10) {
                ForEach(weekDays) { day in
                    VStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(day.isToday ? Theme.accentColor : (day.minutes > 0 ? Theme.textSecondary.opacity(0.35) : Theme.elevatedColor))
                            .frame(height: day.minutes > 0
                                   ? max(12, 74 * CGFloat(day.minutes / maxMinutes)) : (day.isToday ? 14 : 6))
                        Text(day.label)
                            .font(.caption2.weight(day.isToday ? .bold : .semibold))
                            .foregroundStyle(day.isToday ? Theme.textPrimary : Theme.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(day.fullLabel)\(day.isToday ? ", today" : ""): \(Int(day.minutes.rounded())) minutes")
                }
            }
            .frame(height: 100, alignment: .bottom)
        }
    }

    private func durationText(_ seconds: Double) -> String {
        if seconds < 60 { return "\(Int(seconds.rounded()))s" }
        let minutes = Int((seconds / 60).rounded())
        if minutes < 60 { return "\(minutes)m" }
        return "\(minutes / 60)h \(minutes % 60)m"
    }
}

/// First launch (3 pages): Welcome & sample, Add from anywhere & notifications,
/// Pick your narrator & offline model download.
struct OnboardingView: View {
    @Environment(AppState.self) private var appState
    var onFinish: () -> Void
    @State private var page = 0
    @State private var downloadStartedAt: Date?
    @State private var downloadStartProgress: Double = 0
    @State private var sampleState: SampleState = .idle
    @State private var sampleTask: Task<Void, Never>?
    @State private var showSampleDownloadConfirm = false
    @State private var notificationsAsked = false

    private enum SampleState { case idle, preparing, failed }

    private var sampleIsPlaying: Bool {
        appState.player.playingKey == "onboarding-sample" && appState.player.isPlaying
    }

    var body: some View {
        ZStack {
            AppBackground()
            VStack(spacing: 0) {
                topBar
                TabView(selection: $page) {
                    welcomePage.tag(0)
                    addFromAnywherePage.tag(1)
                    narratorAndModelPage.tag(2)
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .animation(.easeInOut(duration: 0.25), value: page)
                bottomControls
            }
        }
        .onChange(of: appState.engine.downloadProgress) { _, newValue in
            if let newValue, downloadStartedAt == nil {
                downloadStartedAt = Date()
                downloadStartProgress = newValue
            }
            if newValue == nil { downloadStartedAt = nil }
        }
        .onDisappear {
            stopOnboardingSample()
        }
        .confirmationDialog(
            "Download voice model?",
            isPresented: $showSampleDownloadConfirm,
            titleVisibility: .visible
        ) {
            Button("Download \(appState.engine.precision.shortTitle) & play sample") {
                startSampleSynthesis()
            }
            Button("Choose model on step 3") {
                withAnimation { page = 2 }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Hearing a sample requires the one-time \(appState.engine.precision.shortTitle) on-device voice model. Wi-Fi is recommended.")
        }
    }

    private var topBar: some View {
        HStack {
            if page == 2 {
                Button {
                    withAnimation { page = 1 }
                } label: {
                    Label("Back", systemImage: "chevron.left")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.accentText)
                        .frame(minHeight: 34)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Previous onboarding page")
            } else {
                Text("POCKET READER")
                    .font(.caption2.weight(.bold)).tracking(1.4)
                    .foregroundStyle(Theme.accentText)
            }
            Spacer()
            if page == 2 {
                Text("STEP 3 OF 3")
                    .font(.caption2.weight(.bold)).tracking(1.1)
                    .foregroundStyle(Theme.textSecondary)
            } else {
                AppearanceToggleButton()
                Button("Skip") {
                    stopOnboardingSample()
                    onFinish()
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.textSecondary)
                .padding(.horizontal, 12)
                .frame(minHeight: 34)
                .background(Theme.elevatedColor, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
                .accessibilityLabel("Skip onboarding")
            }
        }
        .padding(.horizontal, Theme.screenMargin)
        .padding(.top, 8)
    }

    private var welcomePage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Turn anything into calm, natural audio")
                        .font(.system(.largeTitle, design: .serif).weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineSpacing(1)
                    Text("Articles, books, scanned pages, and podcasts — read aloud on-device on warm book paper.")
                        .font(.subheadline)
                        .foregroundStyle(Theme.textSecondary)
                }
                .padding(.top, 12)

                sampleCard

                VStack(alignment: .leading, spacing: 14) {
                    promiseRow(icon: "lock.shield.fill",
                               title: "100% on-device & private",
                               detail: "No account, no cloud uploads, works completely offline.")
                    promiseRow(icon: "book.pages.fill",
                               title: "Karaoke book-page reader",
                               detail: "Follow every sentence on warm paper or listen eyes-free.")
                    promiseRow(icon: "waveform.badge.plus",
                               title: "Clone any voice in 10 seconds",
                               detail: "Record aloud or upload any audio or video clip.")
                }
                .padding(.horizontal, 2)
                Spacer(minLength: 8)
            }
            .padding(.horizontal, Theme.screenMargin)
        }
    }

    private var addFromAnywherePage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Spacer(minLength: 10)
                VStack(alignment: .leading, spacing: 8) {
                    Text("Add reading from anywhere")
                        .font(.system(.largeTitle, design: .serif).weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                    Text("Bring long articles and books straight to your shelf in one tap.")
                        .font(.subheadline)
                        .foregroundStyle(Theme.textSecondary)
                }

                Card(style: .standard, padding: 16) {
                    VStack(alignment: .leading, spacing: 12) {
                        promiseRow(icon: "safari",
                                   title: "Share from Safari",
                                   detail: "Tap Share → Read with Pocket Reader on any web article.")
                        promiseRow(icon: "books.vertical.fill",
                                   title: "Import EPUB, PDF & Docs",
                                   detail: "Read entire chapters with bookmarks and progress saved.")
                        promiseRow(icon: "camera.viewfinder",
                                   title: "Scan printed pages",
                                   detail: "Use your camera for instant offline OCR into speech.")
                        promiseRow(icon: "dot.radiowaves.up.forward",
                                   title: "Podcasts & RSS feeds",
                                   detail: "Import podcast episodes, transcripts, or RSS show notes.")
                    }
                }

                notificationCard
                Spacer(minLength: 12)
            }
            .padding(.horizontal, Theme.screenMargin)
        }
    }

    private var narratorAndModelPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Pick your narrator")
                        .font(.system(.largeTitle, design: .serif).weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                    Text("You can switch voices or clone your own anytime.")
                        .font(.subheadline)
                        .foregroundStyle(Theme.textSecondary)
                }
                .padding(.top, 8)

                narratorGrid
                modelCard
                Spacer(minLength: 12)
            }
            .padding(.horizontal, Theme.screenMargin)
        }
    }

    private var narratorGrid: some View {
        let columns = [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]
        return LazyVGrid(columns: columns, spacing: 10) {
            ForEach(PresetVoices.all) { voice in
                let selected = appState.isSelected(voice)
                let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
                Button {
                    appState.select(voice)
                    previewOnboardingVoice(voice)
                } label: {
                    HStack(spacing: 10) {
                        VoiceAvatar(name: voice.name, size: 34, isCloned: false)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(voice.name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Theme.textPrimary)
                                .lineLimit(1)
                            Text(selected ? "Selected · tap to hear" : "Tap to preview")
                                .font(.caption2)
                                .foregroundStyle(selected ? Theme.accentText : Theme.textSecondary)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "play.circle")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(Theme.accentText)
                            .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 9)
                    .background(selected ? Theme.accentColor.opacity(0.08) : Theme.surfaceColor, in: shape)
                    .overlay(
                        shape.strokeBorder(
                            selected ? Theme.accentColor : Theme.hairline,
                            lineWidth: selected ? 1.5 : 0.75
                        )
                    )
                    .contentShape(shape)
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel("\(voice.name)\(selected ? ", selected" : "")")
            }
        }
    }

    private func promiseRow(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.accentText)
                .frame(width: 30, height: 30)
                .background(Theme.elevatedColor, in: Circle())
                .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 0.75))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 0)
        }
    }

    private var bottomControls: some View {
        VStack(spacing: 14) {
            HStack(spacing: 8) {
                ForEach(0..<3, id: \.self) { index in
                    Capsule()
                        .fill(index == page ? Theme.accentColor : Theme.hairline)
                        .frame(width: index == page ? 24 : 8, height: 6)
                        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: page)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Page \(page + 1) of 3")

            Button {
                if page < 2 {
                    withAnimation { page += 1 }
                } else {
                    stopOnboardingSample()
                    onFinish()
                }
            } label: {
                HStack(spacing: 8) {
                    Text(page < 2
                         ? "Continue"
                         : (appState.engine.isReady ? "Start listening" : "Enter Pocket Reader"))
                        .font(.headline.weight(.semibold))
                    if page < 2 {
                        Image(systemName: "arrow.right")
                            .font(.subheadline.weight(.bold))
                    }
                }
                .foregroundStyle(page == 2 ? Theme.onAccent : Theme.backgroundColor)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 52)
                .background(
                    page == 2 ? Theme.accentColor : Theme.textPrimary,
                    in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
                )
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel(page < 2 ? "Next onboarding page" : "Continue to Pocket Reader")
        }
        .padding(.horizontal, Theme.screenMargin)
        .padding(.top, 10)
        .padding(.bottom, 16)
    }

    private func stopOnboardingSample() {
        sampleTask?.cancel()
        sampleTask = nil
        sampleState = .idle
        if appState.player.playingKey == "onboarding-sample"
            || appState.player.playingKey?.hasPrefix("onboarding-voice-") == true {
            appState.player.stop(persistPosition: false)
        }
    }

    private func previewOnboardingVoice(_ voice: VoiceProfile) {
        let key = "onboarding-voice-\(voice.presetID ?? voice.id.uuidString)"
        if appState.player.playingKey == key, appState.player.isPlaying {
            appState.player.pause()
            return
        }
        guard appState.engine.isReady else { return }
        sampleTask?.cancel()
        sampleTask = Task { @MainActor in
            defer { sampleTask = nil }
            do {
                let data = try await appState.engine.synthesize(
                    text: "Hello. This is \(voice.name), reading with Pocket Reader.",
                    voice: voice
                )
                try Task.checkCancellation()
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("\(key).wav")
                try data.write(to: url, options: .atomic)
                appState.player.play(url: url, key: key, title: "\(voice.name) preview", subtitle: voice.name)
            } catch {
                return
            }
        }
    }

    private var sampleCard: some View {
        let quoteHeights: [CGFloat] = [8, 16, 22, 12, 26, 18, 10, 22, 28, 16, 10, 20, 14, 8, 16, 12, 6, 10]
        return Card(style: .hero, padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Text("SAMPLE · \(appState.selectedVoice.name.uppercased())")
                        .font(.caption2.weight(.bold)).tracking(1.1)
                        .foregroundStyle(Theme.accentText)
                    Spacer(minLength: 4)
                    Text(appState.engine.isReady ? "Ready · Instant" : "Needs \(appState.engine.precision.shortTitle)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(appState.engine.isReady ? Theme.successColor : Theme.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            (appState.engine.isReady ? Theme.successColor : Theme.textSecondary).opacity(0.14),
                            in: Capsule()
                        )
                }

                Text("“Follow every sentence on warm paper, or close your eyes and listen.”")
                    .font(.system(.callout, design: .serif).italic())
                    .foregroundStyle(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 12) {
                    Button { playSample() } label: {
                        ZStack {
                            Circle().fill(Theme.accentColor).frame(width: 44, height: 44)
                            if sampleState == .preparing {
                                ProgressView().controlSize(.small).tint(Theme.onAccent)
                            } else {
                                Image(systemName: sampleIsPlaying ? "pause.fill" : "play.fill")
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(Theme.onAccent)
                                    .offset(x: sampleIsPlaying ? 0 : 1)
                            }
                        }
                        .contentShape(Circle())
                    }
                    .buttonStyle(PressableButtonStyle())
                    .disabled(sampleState == .preparing)
                    .accessibilityLabel(sampleIsPlaying ? "Pause sample" : "Listen to a sample")

                    HStack(spacing: 3) {
                        ForEach(quoteHeights.indices, id: \.self) { idx in
                            Capsule()
                                .fill(idx < (sampleIsPlaying ? 10 : 5) ? Theme.accentColor : Theme.textSecondary.opacity(0.28))
                                .frame(width: 3, height: quoteHeights[idx])
                        }
                    }
                    .accessibilityHidden(true)

                    Spacer(minLength: 0)

                    Text(sampleState == .failed ? "Step 3" : (appState.engine.isReady ? "0:04" : "Wi-Fi"))
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(sampleState == .failed ? Theme.danger : Theme.textSecondary)
                }
            }
        }
    }

    private var notificationCard: some View {
        Card(style: .standard, padding: 16) {
            HStack(spacing: 14) {
                Image(systemName: "bell.badge")
                    .font(.title3)
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 44, height: 44)
                    .background(Theme.elevatedColor, in: Circle())
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Know when it's ready")
                        .font(.headline).foregroundStyle(Theme.textPrimary)
                    Text("Long articles generate in the background. "
                         + "We'll nudge you when one finishes.")
                        .font(.subheadline).foregroundStyle(Theme.textSecondary)
                }
                Spacer(minLength: 0)
                Button(notificationsAsked ? "Done" : "Notify me") {
                    BackgroundGeneration.shared.requestNotificationPermission()
                    notificationsAsked = true
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(notificationsAsked ? Theme.textSecondary : Theme.accentText)
                .frame(minWidth: 64, minHeight: Theme.minTouchTarget)
                .disabled(notificationsAsked)
                .accessibilityLabel(notificationsAsked ? "Notifications choice saved" : "Allow notifications when speech is ready")
            }
        }
    }

    private func playSample() {
        if sampleIsPlaying {
            appState.player.pause()
            return
        }
        if appState.player.playingKey == "onboarding-sample" {
            appState.player.resume()
            return
        }
        if !appState.engine.isReady {
            showSampleDownloadConfirm = true
            return
        }
        startSampleSynthesis()
    }

    private func startSampleSynthesis() {
        sampleTask?.cancel()
        sampleState = .preparing
        sampleTask = Task { @MainActor in
            defer { sampleTask = nil }
            await appState.engine.prepare()
            guard !Task.isCancelled else {
                sampleState = .idle
                return
            }
            do {
                let voice = appState.selectedVoice
                let data = try await appState.engine.synthesize(
                    text: "Welcome to Pocket Reader. Share any article or book, and I'll read it aloud — "
                        + "privately on this phone.",
                    voice: voice)
                try Task.checkCancellation()
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("onboarding-sample.wav")
                try data.write(to: url, options: .atomic)
                guard !Task.isCancelled else {
                    sampleState = .idle
                    return
                }
                sampleState = .idle
                appState.player.play(url: url, key: "onboarding-sample",
                                     title: "Pocket Reader sample", subtitle: voice.name)
            } catch is CancellationError {
                sampleState = .idle
            } catch {
                sampleState = .failed
            }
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

    private var modelCard: some View {
        Card(style: .standard, padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text("On-device English model")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(Theme.textPrimary)
                    Spacer()
                    Text("Wi-Fi advised")
                        .font(.caption2)
                        .foregroundStyle(Theme.textSecondary)
                }
                if !appState.engine.isReady {
                    PaperSegmentedPicker(
                        options: [(value: TTSEngine.ModelPrecision.compact, title: "Compact · ~550 MB", systemImage: String?.none),
                                  (value: TTSEngine.ModelPrecision.full, title: "Full · ~767 MB", systemImage: String?.none)],
                        selection: Binding(
                            get: { appState.engine.precision },
                            set: { newValue in
                                guard newValue != appState.engine.precision else { return }
                                stopOnboardingSample()
                                downloadStartedAt = nil
                                Task { await appState.engine.setPrecision(newValue) }
                            }))
                    .disabled(appState.engine.modelState == .loading || appState.engine.modelState == .preparing)
                }
                switch appState.engine.modelState {
                case .ready:
                    Label("On-device model ready · works offline", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.semibold)).foregroundStyle(Theme.successColor)
                case .notPrepared:
                    HStack {
                        Text("\(appState.engine.precision.shortTitle) one-time download")
                            .font(.caption).foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Button("Download now") { Task { await appState.engine.prepare() } }
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Theme.accentText)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 34)
                            .background(Theme.accentColor.opacity(0.14), in: Capsule())
                    }
                case .preparing:
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            if appState.engine.downloadProgress == nil { ProgressView().controlSize(.small) }
                            if let progress = appState.engine.downloadProgress {
                                Text("Downloading · \(Int((progress * 100).rounded()))%")
                                    .font(.caption.weight(.bold).monospacedDigit())
                                    .foregroundStyle(Theme.accentText)
                                Spacer()
                                Text(downloadSizeText(progress: progress))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(Theme.textSecondary)
                            } else {
                                Text(appState.engine.downloadPhaseText.isEmpty
                                     ? "Downloading English model…" : appState.engine.downloadPhaseText)
                                    .font(.caption.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                            }
                        }
                        if let progress = appState.engine.downloadProgress {
                            ProgressView(value: progress).tint(Theme.accentColor)
                        }
                    }
                    HStack {
                        Button {
                            BackgroundGeneration.shared.requestNotificationPermission()
                            notificationsAsked = true
                        } label: {
                            Label(notificationsAsked ? "Will notify" : "Notify when complete",
                                  systemImage: notificationsAsked ? "checkmark" : "bell")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(notificationsAsked ? Theme.textSecondary : Theme.textPrimary)
                        }
                        .buttonStyle(.plain)
                        .disabled(notificationsAsked)
                        Spacer()
                        Button("Cancel", role: .destructive) {
                            appState.engine.cancelPrepare()
                        }
                        .font(.caption.weight(.semibold))
                    }
                case .loading:
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Loading on-device model…")
                            .font(.headline).foregroundStyle(Theme.textPrimary)
                        Spacer()
                        Button("Cancel", role: .destructive) { appState.engine.cancelPrepare() }
                            .font(.caption.weight(.semibold))
                            .frame(minHeight: Theme.minTouchTarget)
                    }
                    Text("Compiling CoreML models can take up to a minute on first launch.")
                        .font(.caption).foregroundStyle(Theme.textSecondary)
                case .failed(let message):
                    Label("Download failed", systemImage: "exclamationmark.triangle.fill")
                        .font(.headline).foregroundStyle(Theme.danger)
                    Text(message).font(.subheadline).foregroundStyle(Theme.textSecondary)
                    HStack(spacing: 10) {
                        Button("Try again") { Task { await appState.engine.prepare() } }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.accentText)
                            .frame(minHeight: Theme.minTouchTarget)
                        if appState.engine.precision == .full {
                            Button("Switch to Compact") {
                                Task { await appState.engine.setPrecision(.compact) }
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .frame(minHeight: Theme.minTouchTarget)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Compact pill showing model preparation state inside the app.
struct ModelStatusView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        switch appState.engine.modelState {
        case .ready:
            EmptyView()
        case .notPrepared:
            HStack(spacing: 10) {
                Image(systemName: appState.engine.isCachedOnDisk
                      ? "internaldrive.fill" : "arrow.down.circle")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.accentText)
                Text(appState.engine.isCachedOnDisk
                     ? "Voice model cached · ready to wake"
                     : "Voice model · ~\(appState.engine.precision.approximateMB) MB")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button(appState.engine.isCachedOnDisk ? "Load" : "Download") {
                    Task { await appState.engine.prepare() }
                }
                .font(.caption.weight(.bold))
                .foregroundStyle(Theme.accentText)
                .padding(.horizontal, 12)
                .frame(minHeight: 30)
                .background(Theme.accentColor.opacity(0.14), in: Capsule())
                .buttonStyle(PressableButtonStyle())
            }
            .padding(.leading, 12)
            .padding(.trailing, 6)
            .padding(.vertical, 5)
            .background(Theme.surfaceColor, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
            .accessibilityElement(children: .contain)
        case .preparing:
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    if appState.engine.downloadProgress == nil { ProgressView().controlSize(.small) }
                    Text(appState.engine.downloadPhaseText.isEmpty
                         ? "Preparing model…" : appState.engine.downloadPhaseText)
                        .font(.caption.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let progress = appState.engine.downloadProgress {
                        Text("\(Int((progress * 100).rounded()))%")
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(Theme.accentText)
                    }
                    Button("Cancel", role: .destructive) { appState.engine.cancelPrepare() }
                        .font(.caption.weight(.semibold))
                }
                if let progress = appState.engine.downloadProgress {
                    ProgressView(value: progress).tint(Theme.accentColor)
                    Text("\(Int((progress * Double(appState.engine.precision.approximateMB)).rounded())) of ~\(appState.engine.precision.approximateMB) MB")
                        .font(.caption2.monospacedDigit()).foregroundStyle(Theme.textSecondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Theme.surfaceColor, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.75))
            .accessibilityElement(children: .contain)
        case .loading:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Loading on-device model…")
                    .font(.caption.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("Cancel", role: .destructive) { appState.engine.cancelPrepare() }
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .frame(minHeight: 30)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Theme.surfaceColor, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
            .accessibilityElement(children: .contain)
        case .failed(let message):
            Card(style: .standard, padding: 12) {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Theme.danger)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Model download failed")
                            .font(.caption.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                        Text(message).font(.caption2).foregroundStyle(Theme.textSecondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 4)
                    HStack(spacing: 6) {
                        if appState.engine.precision == .full {
                            Button("Compact") {
                                Task { await appState.engine.setPrecision(.compact) }
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .frame(minHeight: 34)
                        }
                        Button("Retry") { Task { await appState.engine.prepare() } }
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Theme.accentText)
                            .padding(.horizontal, 10)
                            .frame(minHeight: 30)
                            .background(Theme.accentColor.opacity(0.14), in: Capsule())
                    }
                }
            }
        }
    }
}
