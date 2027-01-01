import SwiftUI
import UIKit
import UserNotifications

/// App shell: Paper Reader system everywhere. Phone gets content
/// above a floating mini-player + tab bar; iPad gets a split view.
/// The live reader is presented from here (hoisted in AppState) so
/// minimising it keeps playback alive in the mini-player.
/// Daily-goal bounds: stored value can be stale/corrupt (older build,
/// restored defaults), so every read clamps to the stepper's range.
enum DailyGoalLogic {
    static func clamped(_ minutes: Int) -> Int { min(120, max(5, minutes)) }
    static func stepped(_ minutes: Int, by delta: Int) -> Int {
        clamped(clamped(minutes) + delta)
    }
    static func fraction(todayMinutes: Double, goalMinutes: Int) -> Double {
        guard todayMinutes.isFinite, todayMinutes > 0 else { return 0 }
        return min(1, todayMinutes / Double(clamped(goalMinutes)))
    }
}

struct ContentView: View {
    @Environment(AppState.self) private var appState
    @AppStorage("hasSeenOnboarding") private var hasSeenOnboarding = false
    @AppStorage(AppearanceMode.storageKey) private var appearanceModeRaw = AppearanceMode.system.rawValue
    private var appearanceMode: AppearanceMode {
        AppearanceMode(rawValue: appearanceModeRaw) ?? .system
    }
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotionPhone
    @Environment(\.scenePhase) private var scenePhase
    @State private var isKeyboardVisible = false
    @State private var visitedTabs: Set<AppTab> = [.home]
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
            // Keyboard must never persist across navigation: switching
            // tab/reader or leaving the app resigns first responder,
            // and the visible flag resets even if the hide
            // notification is swallowed by a cover presentation.
            .onChange(of: appState.selectedTab) { _, tab in
                // Handler cost only; incoming-tab body build is
                // measured by Instruments signpost overlap.
                let perfToken = PerfSignpost.begin(.tabSwitch)
                visitedTabs.insert(tab)
                dismissKeyboard()
                PerfSignpost.end(perfToken)
            }
            .onChange(of: appState.presentLiveReader) { _, _ in
                dismissKeyboard()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active {
                    dismissKeyboard()
                    isKeyboardVisible = false
                }
            }
            // Every text field gets a Done key: bottom chrome hides
            // while the keyboard is up, so without this there was no
            // visible way to dismiss it (Limrun QA 2027-01-01).
            .keyboardDoneToolbar()
            .onChange(of: appState.pendingLibraryFilter) { _, filter in
                if filter != nil {
                    visitedTabs.insert(.library)
                }
            }
            // Settings is a tab only. Legacy routes (Create gear, deep
            // links) set `presentSettings`; convert that request into a
            // tab selection so there is never a second live Settings
            // instance racing the tab over iCloud/cache/preview state.
            .onChange(of: appState.presentSettings) { _, _ in
                consumePresentSettingsIfNeeded()
            }
            .onChange(of: hasSeenOnboarding) { _, seen in
                if seen { consumePresentSettingsIfNeeded() }
            }
            // One cover only: two fullScreenCover modifiers on the same
            // view conflict in SwiftUI presentation. Onboarding and the
            // reader are mutually exclusive, so they share one cover.
            .fullScreenCover(isPresented: coverPresentationBinding) { coverContent }
            .task {
                // A settings request set before this view appeared
                // never fires onChange; consume it here too.
                consumePresentSettingsIfNeeded()
                if appState.pendingLibraryFilter != nil {
                    visitedTabs.insert(.library)
                }
                visitedTabs.insert(appState.selectedTab)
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

    private func consumePresentSettingsIfNeeded() {
        // Defer while onboarding covers the shell: switching tabs
        // behind the cover would hijack the post-onboarding route.
        guard appState.presentSettings, hasSeenOnboarding else { return }
        appState.presentSettings = false
        visitedTabs.insert(.about)
        appState.selectedTab = .about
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
            // Gate under the fullScreenCover (V6): an alert attached
            // to the obscured shell is swallowed/delayed. The error
            // stays in AppState and presents when the cover closes.
            get: {
                appState.activeServiceError != nil
                    && hasSeenOnboarding
                    && !appState.presentLiveReader
            },
            set: { if !$0 { appState.dismissActiveServiceError() } }
        )
    }

    private var sidebarSelectionBinding: Binding<AppTab?> {
        Binding<AppTab?>(
            get: { appState.selectedTab },
            set: { if let tab = $0 { appState.selectedTab = tab } }
        )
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
        // Lazy tabs: a tab is first built only when selected. The four
        // main tabs then stay alive (scroll/search state survives) but
        // are equatable on `isActive`, so parent re-renders do not
        // re-evaluate inactive pages; each main tab cancels its own
        // previews/searches on `selectedTab` change instead of relying
        // on `onDisappear`, which keep-alive pages never receive.
        // Clone and Stats are active-only: leaving destroys them, so
        // recording/analysis cleanup and Stats caches cannot linger.
        ZStack {
            TabPage(isActive: appState.selectedTab == .home) { HomeView() }.equatable()
            if visitedTabs.contains(.library) || appState.selectedTab == .library {
                TabPage(isActive: appState.selectedTab == .library) { LibraryView() }.equatable()
            }
            if visitedTabs.contains(.voices) || appState.selectedTab == .voices {
                TabPage(isActive: appState.selectedTab == .voices) { VoicesView() }.equatable()
            }
            if appState.selectedTab == .clone {
                CloneView()
            }
            if appState.selectedTab == .stats {
                StatsView()
            }
            if visitedTabs.contains(.about) || appState.selectedTab == .about {
                TabPage(isActive: appState.selectedTab == .about) { AboutView() }.equatable()
            }
        }
    }

    @ViewBuilder
    private var tabContainer: some View {
        if horizontalSizeClass == .regular {
            NavigationSplitView {
                List(selection: sidebarSelectionBinding) {
                    Section {
                        Button {
                            appState.importCoordinator.request(.addPicker)
                        } label: {
                            Label("Add to Library", systemImage: "plus.circle.fill")
                                .foregroundStyle(Theme.accentText)
                        }
                        .accessibilityHint("Import a book, article, link, scan, or text")
                    }
                    Section {
                        Label("Home", systemImage: "house.fill").tag(AppTab.home)
                        Label("Library", systemImage: "books.vertical.fill").tag(AppTab.library)
                        Label("Voices", systemImage: "waveform").tag(AppTab.voices)
                    }
                    Section("More") {
                        Label("Clone a Voice", systemImage: "person.wave.2.fill").tag(AppTab.clone)
                        Button {
                            appState.pendingLibraryFilter = "Offline"
                            appState.selectedTab = .library
                        } label: {
                            let activeCount = appState.offlineQueue.pendingCount + (appState.offlineQueue.runningJob != nil ? 1 : 0)
                            Label(activeCount > 0 ? "Offline Queue (\(activeCount))" : "Offline Studio",
                                  systemImage: "arrow.down.circle.fill")
                                .foregroundStyle(activeCount > 0 ? Theme.accentText : Theme.textPrimary)
                        }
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

    /// Tab bar/FAB hide with the keyboard, but the mini-player
    /// transport stays reachable above it (V3): pausing while
    /// searching/editing must not require dismissing the keyboard.
    private var showsTabChrome: Bool {
        !isKeyboardVisible
    }

    private var phoneTabs: some View {
        ZStack {
            AppBackground()
            tabPages
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // Limrun QA 2027-01-01: mini-player overlapped page
                // content. Chrome is now real layout in the bottom
                // safe-area inset, not an overlay with a clear spacer:
                // scroll content ends above the mini-player/tab bar
                // and can never run underneath either. Keyboard hides
                // tab/FAB only; the mini-player stays above it (V3).
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    bottomChrome
                }
        }
        .background(Theme.backgroundColor)
    }

    private var bottomChrome: some View {
        VStack(spacing: 10) {
            if hasActiveAudio && !appState.presentLiveReader {
                NowPlayingBar(onOpen: openNowPlaying)
                    .matchedTransitionSource(id: "playback", in: playbackZoom)
                    .transition(reduceMotionPhone ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
            if showsTabChrome {
            HStack(spacing: 10) {
                FloatingTabBar()
                Button {
                    dismissKeyboard()
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    appState.importCoordinator.request(.addPicker)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(Theme.onAccent)
                        .frame(width: 60, height: 60)
                        .background(
                            LinearGradient(
                                colors: [
                                    Color(red: 0.90, green: 0.52, blue: 0.14),
                                    Color(red: 0.80, green: 0.39, blue: 0.08)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            in: Circle()
                        )
                        .overlay(
                            Circle().strokeBorder(Color.white.opacity(0.32), lineWidth: 1.0)
                        )
                        .shadow(color: Color(red: 0.82, green: 0.42, blue: 0.08).opacity(0.38), radius: 14, x: 0, y: 6)
                        .contentShape(Circle())
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel("Add to Library")
                .accessibilityHint("Import a book, article, link, scan, or text")
            }
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .animation(reduceMotionPhone ? nil : .spring(response: 0.35, dampingFraction: 0.85), value: hasActiveAudio)
    }

    private func dismissKeyboard() {
        KeyboardDismissal.dismiss()
    }

    private func openNowPlaying() {
        appState.openNowPlayingInReader()
    }
}

/// Bottom-chrome heights for phone tabs. Chrome lives in the layout
/// safe-area inset (Limrun QA 2027-01-01), so these document the
/// reserved space, kept honest by the unit test: tab bar + padding
/// ≈ 86pt, mini-player adds ≈ 70pt; keyboard keeps the mini-player.
enum BottomChromeLayout {
    static func contentInset(hasActiveAudio: Bool, keyboardVisible: Bool) -> CGFloat {
        // Keyboard hides tab/FAB only; mini-player transport stays
        // above it when audio is active (V3).
        if keyboardVisible { return hasActiveAudio ? 70 : 0 }
        return hasActiveAudio ? 156 : 86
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
                if hasActiveAudio && !appState.presentLiveReader {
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
}

/// One visited tab page. Equality deliberately ignores the content view
/// (tab roots take no parameters; everything they read comes from the
/// environment / observable stores, which invalidate them directly), so
/// SwiftUI skips re-evaluating inactive pages on parent re-renders.
private struct TabPage<Content: View>: View, Equatable {
    let isActive: Bool
    let content: Content

    init(isActive: Bool, @ViewBuilder content: () -> Content) {
        self.isActive = isActive
        self.content = content()
    }

    static func == (lhs: TabPage, rhs: TabPage) -> Bool {
        lhs.isActive == rhs.isActive
    }

    var body: some View {
        content
            .opacity(isActive ? 1 : 0)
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
    @State private var showStopConfirm = false
    @State private var stopSource: Source?
    var onOpen: () -> Void

    private enum Source { case reader, clip, live }
    private var source: Source {
        // A preview (even paused) is the transport the user hears;
        // the reader behind it is paused for restore and must not
        // be resumed/skipped/stopped from the mini-player.
        if appState.player.isPreviewActive { return .clip }
        if appState.hasLiveReaderSession && appState.liveReader.isPlaybackRequested { return .reader }
        if appState.player.playingKey != nil && appState.player.isPlaying { return .clip }
        if appState.liveStream.isActive && !appState.liveStream.isPaused { return .live }
        if appState.hasLiveReaderSession { return .reader }
        if appState.player.playingKey != nil { return .clip }
        return .live
    }
    private var isPlaying: Bool {
        switch source {
        case .reader: return appState.liveReader.showsPauseAffordance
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
            let state = reader.isFinished ? "Finished"
                : reader.isBuffering && reader.isPlaybackRequested ? "Buffering"
                : (reader.showsPauseAffordance ? "Reading" : "Paused")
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
    private var nowPlayingClip: LibraryClip? {
        if let clipID = appState.liveReaderClipID,
           let clip = appState.libraryStore.clip(withID: clipID) {
            return clip
        }
        if let key = appState.player.playingKey, let uuid = UUID(uuidString: key) {
            return appState.libraryStore.clip(withID: uuid)
        }
        return nil
    }

    private var speedLabel: String {
        switch source {
        case .reader: return PocketFormatters.speed(appState.liveReader.playbackRate)
        case .clip: return PocketFormatters.speed(appState.player.playbackRate)
        case .live: return PocketFormatters.speed(appState.liveStream.playbackRate)
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onOpen) {
                HStack(spacing: 10) {
                    BookCoverArtwork(
                        title: title,
                        width: 34,
                        height: 34,
                        cornerRadius: 17,
                        image: nowPlayingClip.flatMap { CoverArt.cachedImage(for: $0) },
                        coverStyle: .editorial,
                        coverClip: nowPlayingClip
                    )

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 5) {
                            Text(title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Theme.textPrimary)
                                .lineLimit(1)
                                .layoutPriority(1)
                            Text("· \(speedLabel)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(Theme.textSecondary)
                                .lineLimit(1)
                        }
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                        if let progress {
                            PaperProgressBar(fraction: progress, height: 2.5)
                        }
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Now playing: \(title), \(subtitle)")
            .accessibilityHint(source == .reader ? "Reopens the reader"
                               : source == .live ? "Opens Write studio"
                               : "Opens full player")
            // Title area only (V4): long-pressing transport buttons
            // must not summon this menu over their own press.
            .contextMenu {
                if source == .reader || source == .clip {
                    Button { skip(by: -15) } label: {
                        Label("Back 15 seconds", systemImage: "gobackward.15")
                    }
                    Button { skip(by: 15) } label: {
                        Label("Forward 15 seconds", systemImage: "goforward.15")
                    }
                }
                Button(role: .destructive) { stopSource = source; showStopConfirm = true } label: {
                    Label("Stop and close", systemImage: "xmark.circle")
                }
            }

            if source == .reader || source == .clip {
                Button {
                    skip(by: -15)
                } label: {
                    Image(systemName: "gobackward.15")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                        .contentShape(Circle())
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel("Back 15 seconds")
            }

            Button { stopSource = source; showStopConfirm = true } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                    .contentShape(Circle())
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel("Stop and close player")

            Button { toggle() } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(Theme.textPrimary)
                    .offset(x: isPlaying ? 0 : 1)
                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                    .contentShape(Circle())
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel(isPlaying ? "Pause playback" : "Resume playback")
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .padding(.vertical, 6)
        .frame(minHeight: 50)
        .floatingGlass(isCapsule: true)
        .padding(.horizontal, 10)
        .accessibilityHint("Tap the title to open the reader.")
        // Stop is destructive and sits beside play/pause (V2):
        // confirm instead of one-tap session kill.
        .confirmationDialog(
            "Stop and close player?",
            isPresented: $showStopConfirm,
            titleVisibility: .visible
        ) {
            Button("Stop and close", role: .destructive) { stop() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Playback stops and the mini-player closes. Your place is saved.")
        }
    }

    private func skip(by seconds: Double) {
        switch source {
        case .reader: appState.liveReader.skip(bySeconds: seconds)
        case .clip: appState.player.skip(by: seconds)
        case .live: break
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
        // Act on the source the user confirmed, not whichever source
        // became current while the dialog was up (e.g. a preview
        // ending and the reader resuming behind the dialog).
        switch stopSource ?? source {
        case .reader: appState.liveReader.stop()
        case .clip: appState.player.stop()
        case .live: appState.liveStream.stop()
        }
    }
}

/// Floating translucent warm-glass 4-tab capsule paired beside the detached amber + FAB.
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
        Item(tab: .about, title: "Settings", icon: "gearshape"),
    ]

    private func tabIcon(_ icon: String, selected: Bool) -> String {
        guard selected else { return icon }
        switch icon {
        case "house": return "house.fill"
        case "books.vertical": return "books.vertical.fill"
        case "gearshape": return "gearshape.fill"
        default: return icon
        }
    }

    private func isSelected(_ tab: AppTab) -> Bool {
        // Stats/Clone are secondary routes: no tab claims to be selected
        // (visually or to VoiceOver) while they are showing.
        appState.selectedTab == tab
    }

    private var activeTabTint: Color {
        colorScheme == .dark ? Theme.accentColor : Color(red: 0.80, green: 0.44, blue: 0.08)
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
                            .font(.system(size: 19, weight: selected ? .semibold : .regular))
                        Text(item.title)
                            .font(.system(size: 10, weight: selected ? .semibold : .medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Circle()
                            .fill(selected ? activeTabTint : Color.clear)
                            .frame(width: 4, height: 4)
                    }
                    .foregroundStyle(selected ? activeTabTint : Theme.textSecondary)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 52)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.title)
                .accessibilityAddTraits(selected ? [.isSelected] : [])
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .frame(height: 62)
        .floatingGlass(isCapsule: true)
    }
}

/// Listening-first Home: greeting, Continue Listening / first-run welcome,
/// visible Up Next queue, Quick Add link + chips, Recent shelf, and Streak summary.
struct HomeView: View {
    @Environment(AppState.self) private var appState
    @AppStorage("dailyListeningGoalMinutes") private var dailyGoalMinutes = 30
    @AppStorage("homeSafariTipDismissed") private var safariTipDismissed = false
    @ScaledMetric(relativeTo: .largeTitle) private var greetingTitleSize: CGFloat = 36
    @State private var showClearUpNextConfirm = false
    /// Home sections memoised by library revision: progress ticks
    /// and queue/download updates re-render Home without changing
    /// the clip set, so they no longer re-sort the whole library.
    /// Any clip mutation bumps the revision and recomputes, so
    /// sections (and the clip snapshots in them) are identical to
    /// deriving them fresh on every body pass.
    private final class HomeSectionsCache {
        var revision: Int?
        var sections: HomeSections?
    }
    @State private var homeSectionsCache = HomeSectionsCache()

    /// Drop stale/duplicate reader-queue IDs so Up Next never renders
    /// an empty card (or duplicate ForEach identities) for clips that
    /// no longer exist.
    private func pruneReaderQueue() {
        var seen = Set<UUID>()
        let pruned = appState.readerQueue.filter { id in
            seen.insert(id).inserted
                && appState.libraryStore.clip(withID: id) != nil
        }
        if pruned != appState.readerQueue {
            appState.readerQueue = pruned
        }
    }

    private func greeting(for date: Date) -> String {
        let hour = Calendar.current.component(.hour, from: date)
        if hour < 12 { return "Good morning" }
        if hour < 18 { return "Good afternoon" }
        return "Good evening"
    }

    /// Home sections derived once per body pass from a single
    /// recency-sorted clip list (newest first; the model has no
    /// last-opened timestamp, so `createdAt` is the explicit order
    /// instead of assuming store order is recency).
    private struct HomeSections {
        var continueClip: LibraryClip?
        var shelfItems: [LibraryClip]
        var shelfTitle: String
    }

    private func homeSections() -> HomeSections {
        let revision = appState.libraryStore.clipsRevision
        if homeSectionsCache.revision == revision,
           let cached = homeSectionsCache.sections {
            return cached
        }
        let sections = deriveHomeSections()
        homeSectionsCache.revision = revision
        homeSectionsCache.sections = sections
        return sections
    }

    private func deriveHomeSections() -> HomeSections {
        let sorted = appState.libraryStore.clips.sorted { $0.createdAt > $1.createdAt }
        let shelf = CoverArt.continueClips(from: sorted)
        let continueClip = shelf.first
            ?? sorted.first(where: { !$0.isClipFinished })
            ?? sorted.first
        if shelf.count > 1 {
            return HomeSections(continueClip: continueClip,
                                shelfItems: Array(shelf.dropFirst()),
                                shelfTitle: "ON YOUR SHELF")
        }
        let shelfIDs = Set(shelf.map(\.id))
        let recent = Array(sorted.filter { !shelfIDs.contains($0.id) }.prefix(8))
        return HomeSections(continueClip: continueClip,
                            shelfItems: recent,
                            shelfTitle: "RECENTLY ADDED")
    }

    private var streakDays: Int {
        appState.currentStreakDays
    }

    private var todayMinutes: Double {
        appState.listeningMinutes(onDayKey: AppState.dayKey())
    }

    private var goalFraction: Double {
        DailyGoalLogic.fraction(todayMinutes: todayMinutes, goalMinutes: dailyGoalMinutes)
    }

    private var showActiveModelStatus: Bool {
        switch appState.engine.modelState {
        case .preparing, .loading, .failed: return true
        case .ready, .notPrepared: return false
        }
    }

    var body: some View {
        let sections = homeSections()
        let hasContinueSource = appState.hasLiveReaderSession
            || appState.lastDocumentSummary != nil
            || sections.continueClip != nil
        let hasActiveAudio = appState.hasLiveReaderSession
            || appState.player.playingKey != nil
            || appState.liveStream.isActive
        return NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        homeHeader
                        if showActiveModelStatus {
                            ModelStatusView()
                        }
                        if appState.offlineQueue.hasActiveOrPausedJobs || appState.offlineQueue.failedCount > 0 || appState.libraryStore.downloadProgress != nil {
                            homeOfflineQueueCard
                        }
                        if hasContinueSource {
                            continueListeningHero(continueClip: sections.continueClip)
                        } else if appState.libraryStore.clips.isEmpty {
                            emptyReadingRoomHero
                        }
                        if appState.pendingClipboardURLChangeCount != nil {
                            clipboardURLPill
                        }
                        if !sections.shelfItems.isEmpty {
                            ContinueCoverShelf(
                                title: sections.shelfTitle,
                                clips: sections.shelfItems,
                                downloadClipID: appState.libraryStore.downloadProgress?.clipID,
                                downloadPercent: appState.libraryStore.downloadProgress?.percent
                            ) { clip in
                                openClip(clip)
                            }
                        }
                        if !safariTipDismissed && appState.libraryStore.clips.isEmpty {
                            safariTipBanner
                        }
                        if !appState.readerQueue.isEmpty || !appState.player.queue.isEmpty {
                            upNextCard
                        }
                        streakSummaryCard
                    }
                    .padding(.horizontal, Theme.screenMargin)
                    .padding(.top, 10)
                    // Clear the floating tab bar, plus the mini-player
                    // when it is showing, instead of a fixed 140pt.
                    .padding(.bottom, 24)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .task(id: appState.readerQueue) {
                pruneReaderQueue()
            }
            .navigationTitle("Pocket Reader")
            .toolbar(.hidden, for: .navigationBar)
        }
    }

    private static let eyebrowDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = .current
        df.setLocalizedDateFormatFromTemplate("EEEE d MMM")
        return df
    }()

    // MARK: - Active Offline Queue Pill

    private var homeOfflineQueueCard: some View {
        let queue = appState.offlineQueue
        let active = appState.libraryStore.downloadProgress
        let percent = active?.percent ?? 0
        let fraction = active.map { min(1, max(0, $0.progress.fraction)) } ?? 0
        let titleText: String = {
            if let running = queue.runningJob {
                return "Offline · \(running.title)"
            }
            if let active, let clip = appState.libraryStore.clip(withID: active.clipID) {
                return "Offline · \(clip.displayTitle)"
            }
            if queue.isPaused {
                return "Offline queue paused"
            }
            if queue.failedCount > 0 {
                return "\(queue.failedCount) offline job\(queue.failedCount == 1 ? "" : "s") need attention"
            }
            return "Offline queue"
        }()
        let subtitleText: String = {
            if let active, let eta = active.progress.etaSeconds {
                return "\(percent)% · \(PocketFormatters.eta(eta)) · Private"
            }
            return queue.statusSummary
        }()
        return HStack(spacing: 12) {
            Button {
                appState.pendingLibraryFilter = "Offline"
                appState.selectedTab = .library
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .stroke(Theme.accentColor.opacity(0.22), lineWidth: 2.5)
                            .frame(width: 34, height: 34)
                        if active != nil {
                            Circle()
                                .trim(from: 0, to: CGFloat(fraction))
                                .stroke(Theme.accentColor, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                                .frame(width: 34, height: 34)
                            Text("\(percent)%")
                                .font(.system(size: 9, weight: .bold).monospacedDigit())
                                .foregroundStyle(Theme.accentText)
                        } else {
                            Image(systemName: queue.isPaused ? "pause.fill" : (queue.failedCount > 0 ? "exclamationmark" : "arrow.down"))
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(queue.failedCount > 0 ? Theme.danger : Theme.accentText)
                        }
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(titleText)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                        Text(subtitleText)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }
                .frame(minHeight: Theme.minTouchTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(titleText), \(subtitleText). Opens Offline Studio.")

            if queue.hasActiveOrPausedJobs {
                Button(queue.isPaused ? "Resume" : "Pause") {
                    if queue.isPaused {
                        appState.resumeOfflineQueue()
                    } else {
                        appState.pauseOfflineQueue()
                    }
                }
                .font(.caption.weight(.bold))
                .foregroundStyle(Theme.accentText)
                .padding(.horizontal, 11)
                .frame(minHeight: Theme.minTouchTarget)
                .background(Theme.accentColor.opacity(0.14), in: Capsule())
                .buttonStyle(PressableButtonStyle())
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Theme.surfaceColor, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.accentColor.opacity(0.32), lineWidth: 0.9)
        )
    }

    // MARK: - Header

    private var homeHeader: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 6) {
                Spacer(minLength: 4)
                narratorPill
                AppearanceToggleButton()
            }
            // Refreshes each minute so the date/greeting cannot go stale
            // across midnight while the Home tab stays alive.
            TimelineView(.periodic(from: .now, by: 60)) { context in
                VStack(alignment: .leading, spacing: 2) {
                    Text(Self.eyebrowDateFormatter.string(from: context.date).uppercased())
                        .font(.caption2.weight(.bold)).tracking(1.4)
                        .foregroundStyle(Theme.accentText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Text(greeting(for: context.date))
                        .font(.system(size: greetingTitleSize, weight: .semibold, design: .serif))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityAddTraits(.isHeader)
                }
            }
        }
    }

    private var narratorPill: some View {
        Button { appState.selectedTab = .voices } label: {
            HStack(spacing: 6) {
                Image(systemName: "waveform")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Theme.accentColor)
                Text(appState.selectedVoice.name)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: Theme.minTouchTarget)
            .background(Theme.surfaceColor.opacity(0.90), in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: 140, alignment: .trailing)
        .accessibilityLabel("Voices, current narrator \(appState.selectedVoice.name)")
    }

    private var emptyReadingRoomHero: some View {
        Card(style: .hero, padding: 20) {
            VStack(alignment: .leading, spacing: 14) {
                Text("YOUR READING ROOM")
                    .font(.caption2.weight(.bold)).tracking(1.3)
                    .foregroundStyle(Theme.accentText)
                Text("A quiet shelf for everything you want to hear.")
                    .font(.system(size: 24, weight: .semibold, design: .serif))
                    .foregroundStyle(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Import an EPUB, PDF, web article, or scan — narrated privately on this iPhone.")
                    .font(.subheadline)
                    .foregroundStyle(Theme.textSecondary)
                Button {
                    appState.importCoordinator.request(.addPicker)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "plus")
                            .font(.subheadline.weight(.bold))
                        Text("Add your first book or article")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(Theme.onAccent)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 44)
                    .background(Theme.accentColor, in: Capsule())
                }
                .buttonStyle(PressableButtonStyle())
            }
        }
    }

    // MARK: - Continue Listening Hero

    @ViewBuilder
    private func continueListeningHero(continueClip: LibraryClip?) -> some View {
        if appState.hasLiveReaderSession {
            let reader = appState.liveReader
            let title = appState.liveReaderTitle.isEmpty ? "Current Reading" : appState.liveReaderTitle
            let remaining = max(0, reader.totalDuration - reader.elapsedDuration)
            let leftText = remaining >= 60 ? "\(Int((remaining / 60).rounded())) MIN LEFT" : "\(Int(remaining.rounded()))S LEFT"
            let activeClip = appState.liveReaderClipID.flatMap { appState.libraryStore.clip(withID: $0) }
            let eyebrow: String = {
                if let ch = activeClip?.currentChapterIndex, activeClip?.isBook == true {
                    return "CHAPTER \(ch + 1) · \(leftText)"
                }
                return "SENTENCE \(reader.currentIndex + 1) OF \(max(1, reader.sentences.count)) · \(leftText)"
            }()
            let byline = activeClip?.author.flatMap { $0.isEmpty ? nil : "by \($0)" } ?? "Narrated by \(appState.selectedVoice.name)"
            heroCard(
                eyebrow: eyebrow,
                author: activeClip?.author,
                title: title,
                subtitle: byline,
                progress: reader.playedFraction,
                isPlaying: reader.showsPauseAffordance,
                coverClip: activeClip,
                onTogglePlayback: {
                    appState.liveReader.togglePlayPause()
                }
            ) {
                appState.presentLiveReader = true
            }
        } else if let last = appState.lastDocumentSummary {
            let clip = appState.lastDocumentClip ?? appState.libraryStore.clips.first { $0.displayTitle == last.title }
            let byline = clip?.author.flatMap { $0.isEmpty ? nil : "by \($0)" } ?? "Narrated by \(appState.selectedVoice.name)"
            let eyebrow = (clip?.isBook == true && clip?.currentChapterIndex != nil)
                ? "CHAPTER \((clip?.currentChapterIndex ?? 0) + 1) · SENTENCE \(last.sentence + 1)"
                : "SENTENCE \(last.sentence + 1)"
            heroCard(
                eyebrow: eyebrow,
                author: clip?.author,
                title: clip?.displayTitle ?? last.title,
                subtitle: byline,
                progress: clip?.isBook == true ? clip?.bookProgressFraction : nil,
                isPlaying: false,
                coverClip: clip
            ) {
                _ = appState.resumeLastDocumentIfNeeded(autoplay: true)
            }
        } else if let clip = continueClip {
            let progress: Double? = clip.isBook
                ? clip.bookProgressFraction
                : clip.durationSeconds.flatMap { d in d > 0 ? min(1, max(0, clip.lastPosition / d)) : nil }
            let eyebrow: String = {
                if clip.isBook, let ch = clip.currentChapterIndex {
                    return "CHAPTER \(ch + 1)"
                }
                if let d = clip.durationSeconds, d > 0 {
                    let rem = max(0, d - clip.lastPosition)
                    let minLeft = max(1, Int((rem / 60).rounded()))
                    return "\(minLeft) MIN LEFT"
                }
                return clip.isClipInProgress ? "IN PROGRESS" : "READY TO LISTEN"
            }()
            let byline = clip.author.flatMap { $0.isEmpty ? nil : "by \($0)" } ?? "Narrated by \(clip.voiceName)"
            let isPlayingClip = appState.player.playingKey == clip.id.uuidString && appState.player.isPlaying
            heroCard(
                eyebrow: eyebrow,
                author: clip.author,
                title: clip.displayTitle,
                subtitle: byline,
                progress: progress,
                isPlaying: isPlayingClip,
                coverClip: clip,
                onTogglePlayback: appState.player.playingKey == clip.id.uuidString ? {
                    if appState.player.isPlaying {
                        appState.player.pause()
                    } else {
                        appState.player.resume()
                    }
                } : nil
            ) {
                openClip(clip)
            }
        }
    }

    private func heroCard(
        eyebrow: String,
        author: String?,
        title: String,
        subtitle: String,
        progress: Double?,
        isPlaying: Bool,
        coverClip: LibraryClip? = nil,
        onTogglePlayback: (() -> Void)? = nil,
        action: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Continue Reading")
                .font(.system(.title3, design: .serif).weight(.semibold))
                .foregroundStyle(Theme.textPrimary)
            Card(style: .hero, padding: 16) {
                HStack(alignment: .top, spacing: 16) {
                    Button(action: action) {
                        BookCoverArtwork(
                            title: title,
                            badge: nil,
                            durationLabel: nil,
                            width: 84,
                            height: 119,
                            cornerRadius: 8,
                            progress: nil,
                            // Cached image only; BookCoverArtwork decodes
                            // off-main via coverClip when uncached. No
                            // synchronous CoverArt.image(for:) in body.
                            image: coverClip.flatMap { CoverArt.cachedImage(for: $0) },
                            author: author,
                            coverStyle: .editorial,
                            coverClip: coverClip
                        )
                        .shadow(color: .black.opacity(0.20), radius: 12, x: 0, y: 7)
                    }
                    .buttonStyle(PressableButtonStyle())
                    .accessibilityLabel("Open \(title)")

                    VStack(alignment: .leading, spacing: 6) {
                        Button(action: action) {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(eyebrow)
                                    .font(.system(size: 10.5, weight: .bold)).tracking(1.1)
                                    .foregroundStyle(Theme.accentText)
                                    .lineLimit(1)
                                Text(title)
                                    .font(.system(size: 21, weight: .semibold, design: .serif))
                                    .foregroundStyle(Theme.textPrimary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                Text(subtitle)
                                    .font(.caption)
                                    .foregroundStyle(Theme.textSecondary)
                                    .lineLimit(1)
                                PaperProgressBar(fraction: progress ?? 0, height: 5)
                                    .padding(.top, 3)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(eyebrow.capitalized): \(title), \(subtitle)")

                        HStack {
                            Button(action: onTogglePlayback ?? action) {
                                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                                    .font(.system(size: 15, weight: .bold))
                                    .foregroundStyle(Theme.onAccent)
                                    .offset(x: isPlaying ? 0 : 1.5)
                                    .frame(width: 44, height: 44)
                                    .background(
                                        LinearGradient(
                                            colors: [
                                                Color(red: 0.90, green: 0.52, blue: 0.14),
                                                Color(red: 0.82, green: 0.41, blue: 0.09)
                                            ],
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing
                                        ),
                                        in: Circle()
                                    )
                                    .shadow(color: Color(red: 0.82, green: 0.42, blue: 0.08).opacity(0.32), radius: 8, x: 0, y: 4)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(PressableButtonStyle())
                            .accessibilityLabel(isPlaying ? "Pause \(title)" : "Play \(title)")
                            Spacer(minLength: 0)
                        }
                        .padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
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
                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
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
        var seenReaderIDs = Set<UUID>()
        let readerItems = appState.readerQueue.compactMap { id -> LibraryClip? in
            guard seenReaderIDs.insert(id).inserted else { return nil }
            return appState.libraryStore.clip(withID: id)
        }
        let displayedReader = Array(readerItems.prefix(3))
        let displayedPlayer = Array(appState.player.queue.prefix(3))
        let total = readerItems.count + appState.player.queue.count
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("UP NEXT")
                    .font(.caption2.weight(.bold)).tracking(1.3)
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
                if total > 0 {
                    Button("Clear") {
                        showClearUpNextConfirm = true
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(minWidth: Theme.minTouchTarget, minHeight: Theme.minTouchTarget)
                    .contentShape(Rectangle())
                    .confirmationDialog(
                        "Clear Up Next?",
                        isPresented: $showClearUpNextConfirm,
                        titleVisibility: .visible
                    ) {
                        Button("Clear \(total) item\(total == 1 ? "" : "s")", role: .destructive) {
                            appState.readerQueue = []
                            appState.player.clearQueue()
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Playback of the current item continues.")
                    }
                }
            }
            ForEach(Array(displayedReader.enumerated()), id: \.element.id) { idx, clip in
                Button {
                    // Resolve fresh: a clip deleted since render must
                    // not be opened, and its queue entry is pruned.
                    appState.readerQueue.removeAll { $0 == clip.id }
                    if let fresh = appState.libraryStore.clip(withID: clip.id) {
                        appState.openLibraryClip(fresh)
                    }
                } label: {
                    HStack(spacing: 12) {
                        Text(String(format: "%02d", idx + 1))
                            .font(.subheadline.weight(.medium).monospacedDigit())
                            .foregroundStyle(Theme.textSecondary.opacity(0.75))
                            .frame(width: 24, alignment: .leading)
                        HStack(spacing: 6) {
                            Text(clip.displayTitle)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Theme.textPrimary)
                                .lineLimit(1)
                            Text("· \(clip.durationSeconds.map { PocketFormatters.time($0) } ?? CoverArt.readingTimeLabel(characterCount: clip.text.count))")
                                .font(.caption)
                                .foregroundStyle(Theme.textSecondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "play.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button(role: .destructive) {
                        appState.readerQueue.removeAll { $0 == clip.id }
                    } label: {
                        Label("Remove from Up Next", systemImage: "xmark.circle")
                    }
                }
                .overlay(alignment: .bottom) {
                    Divider().overlay(Theme.hairline)
                }
            }
            ForEach(Array(displayedPlayer.enumerated()), id: \.element.id) { idx, item in
                Button {
                    appState.player.jumpToQueueItem(item)
                    appState.openNowPlayingInReader()
                } label: {
                    HStack(spacing: 12) {
                        Text(String(format: "%02d", displayedReader.count + idx + 1))
                            .font(.subheadline.weight(.medium).monospacedDigit())
                            .foregroundStyle(Theme.textSecondary.opacity(0.75))
                            .frame(width: 24, alignment: .leading)
                        HStack(spacing: 6) {
                            Text(item.title)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Theme.textPrimary)
                                .lineLimit(1)
                            if let sub = item.subtitle {
                                Text("· \(sub)")
                                    .font(.caption)
                                    .foregroundStyle(Theme.textSecondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "play.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button(role: .destructive) {
                        appState.player.removeFromQueue(item)
                    } label: {
                        Label("Remove from Up Next", systemImage: "xmark.circle")
                    }
                }
                .overlay(alignment: .bottom) {
                    Divider().overlay(Theme.hairline)
                }
            }
        }
    }

    // MARK: - Smart Clipboard Link

    private var clipboardURLPill: some View {
        HStack(spacing: 10) {
            Button {
                appState.importPendingClipboardURL()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "link.circle.fill")
                        .font(.title3)
                        .foregroundStyle(Theme.accentColor)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Listen to copied link")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                        Text("Detected on your clipboard · tap to import")
                            .font(.caption2)
                            .foregroundStyle(Theme.textSecondary)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "arrow.right")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Theme.accentText)
                }
                .frame(minHeight: Theme.minTouchTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Listen to copied link from clipboard")

            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    appState.dismissPendingClipboardURL()
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 28, height: 28)
                    .background(Theme.elevatedColor, in: Circle())
                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss copied link suggestion")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(Theme.surfaceColor, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.accentColor.opacity(0.35), lineWidth: 1)
        )
    }

    // MARK: - Listening Streak Footer

    private var streakSummaryCard: some View {
        Button {
            appState.selectedTab = .stats
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .stroke(Theme.elevatedColor, lineWidth: 3)
                    Circle()
                        .trim(from: 0, to: goalFraction)
                        .stroke(Theme.accentColor, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Image(systemName: "flame.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.accentText)
                }
                .frame(width: 26, height: 26)
                .accessibilityHidden(true)

                if todayMinutes >= 1 {
                    Text("\(streakDays)-day streak · \(Int(todayMinutes.rounded())) / \(dailyGoalMinutes) min")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                } else {
                    Text(streakDays > 0
                         ? "\(streakDays)-day streak · Start today's \(dailyGoalMinutes) min goal"
                         : "Start your \(dailyGoalMinutes) min daily goal")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text("Stats ›")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.accentText)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(minHeight: Theme.minTouchTarget)
            .background(Theme.surfaceColor, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 0.75)
            )
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Listening stats: \(streakDays) day streak, \(Int(todayMinutes.rounded())) of \(dailyGoalMinutes) minutes today")
    }

    // MARK: - Helpers


    private func openClip(_ clip: LibraryClip) {
        appState.openLibraryClip(clip)
    }
}

/// Stats, corrected mockup: streak ring, minutes/words, daily goal,
/// this-week bars — all from real listening data.
struct StatsView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    var isSheet = false
    @AppStorage("dailyListeningGoalMinutes") private var dailyGoalMinutes = 30

    private var streak: Int {
        appState.currentStreakDays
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
        // Locale-aware week: first weekday and day names come from the
        // user's calendar/locale, not a hardcoded Monday/English week.
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let weekday = calendar.component(.weekday, from: today)
        let offsetFromWeekStart = (weekday - calendar.firstWeekday + 7) % 7
        let weekStart = calendar.date(byAdding: .day, value: -offsetFromWeekStart, to: today) ?? today
        let symbols = calendar.veryShortWeekdaySymbols
        let fullSymbols = calendar.weekdaySymbols
        return (0..<7).map { offset in
            let date = calendar.date(byAdding: .day, value: offset, to: weekStart) ?? weekStart
            let dayIndex = calendar.component(.weekday, from: date) - 1
            let key = AppState.dayKey(for: date)
            return WeekDay(
                id: offset,
                label: symbols.indices.contains(dayIndex) ? symbols[dayIndex] : "",
                fullLabel: fullSymbols.indices.contains(dayIndex) ? fullSymbols[dayIndex] : "",
                listened: appState.listeningDays.contains(key),
                isToday: calendar.isDate(date, inSameDayAs: today),
                minutes: appState.listeningMinutes(onDayKey: key))
        }
    }

    private var clips: [LibraryClip] { appState.libraryStore.clips }

    /// Memo box (reference type in @State, so filling it during body
    /// does not invalidate the view). Stores only a bounded fingerprint
    /// per clip (id, character count, head/tail hash) — never the full
    /// text of every clip — so the cache cannot retain the library.
    private final class WordCountCache {
        var entries: [(id: UUID, count: Int, fingerprint: Int)] = []
        var hasValue = false
        var value: Int = 0
    }
    @State private var wordCountCache = WordCountCache()

    private static func textFingerprint(_ text: String) -> Int {
        var hasher = Hasher()
        hasher.combine(text.count)
        hasher.combine(String(text.prefix(128)))
        hasher.combine(String(text.suffix(128)))
        return hasher.finalize()
    }

    private var totalWords: Int {
        let current = clips
        let fingerprints = current.map {
            (id: $0.id, count: $0.text.count, fingerprint: Self.textFingerprint($0.text))
        }
        let same = wordCountCache.hasValue
            && wordCountCache.entries.count == fingerprints.count
            && zip(wordCountCache.entries, fingerprints).allSatisfy {
                $0.0.id == $0.1.id && $0.0.count == $0.1.count
                    && $0.0.fingerprint == $0.1.fingerprint
            }
        if same { return wordCountCache.value }
        let value = TextWordCounter.count(in: current.map(\.text))
        wordCountCache.entries = fingerprints
        wordCountCache.hasValue = true
        wordCountCache.value = value
        return value
    }
    private var listenedMinutes: Double { appState.totalListeningMinutes }
    private var todayMinutes: Double {
        appState.listeningMinutes(onDayKey: AppState.dayKey())
    }
    private var goalFraction: Double {
        DailyGoalLogic.fraction(todayMinutes: todayMinutes, goalMinutes: dailyGoalMinutes)
    }

    var body: some View {
        // Derived once per body pass and threaded into the cards below;
        // previously weekDays/totalWords were recomputed by each card.
        let days = weekDays
        let words = totalWords
        return NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        HStack(alignment: .center) {
                            if isSheet {
                                Text("This week")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Theme.textSecondary)
                                Spacer()
                                Button("Done") { dismiss() }
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(Theme.backgroundColor)
                                    .padding(.horizontal, 16)
                                    .frame(minHeight: Theme.minTouchTarget)
                                    .background(Theme.textPrimary, in: Capsule())
                                    .buttonStyle(PressableButtonStyle())
                                    .accessibilityLabel("Close Stats")
                            } else {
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
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            Text("YOUR RHYTHM")
                                .font(.caption2.weight(.bold)).tracking(1.3)
                                .foregroundStyle(Theme.accentText)
                            Text("Stats")
                                .font(.system(.largeTitle, design: .serif).weight(.semibold))
                                .foregroundStyle(Theme.textPrimary)
                        }

                        streakCard(days: days)

                        HStack(alignment: .top, spacing: 20) {
                            metricColumn(
                                label: "TOTAL TIME",
                                value: "\(Int(listenedMinutes.rounded()))",
                                unit: "min",
                                detail: "listened offline"
                            )
                            metricColumn(
                                label: "LIBRARY",
                                value: words >= 1000
                                    ? String(format: "%.1fk", Double(words) / 1000.0)
                                    : "\(words)",
                                unit: nil,
                                detail: "words · \(clips.count) \(clips.count == 1 ? "clip" : "clips")"
                            )
                        }
                        .padding(.vertical, 4)

                        Divider().overlay(Theme.hairline)

                        dailyGoalCard

                        Divider().overlay(Theme.hairline)

                        weekCard(days: days)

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
                    .padding(.bottom, isSheet ? 28 : 96)
                }
            }
            .navigationTitle("Stats")
            .toolbar(.hidden, for: .navigationBar)
        }
    }

    private func streakCard(days: [WeekDay]) -> some View {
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
                .accessibilityLabel("\(streak) day streak. Ring fills at 14 days.")

                VStack(alignment: .leading, spacing: 8) {
                    Text(streak >= 3 ? "Quiet consistency" : streak > 0 ? "Keep it going" : "Start today")
                        .font(.system(.title3, design: .serif).weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Text("Ring fills at 14 days")
                        .font(.caption2)
                        .foregroundStyle(Theme.textSecondary)
                    HStack(spacing: 6) {
                        ForEach(days) { day in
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
                        dailyGoalMinutes = DailyGoalLogic.stepped(dailyGoalMinutes, by: -5)
                    } label: {
                        Image(systemName: "minus")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Theme.textPrimary)
                            .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(dailyGoalMinutes <= 5)
                    .accessibilityLabel("Decrease daily goal by 5 minutes")

                    Text("\(DailyGoalLogic.clamped(dailyGoalMinutes))m")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(Theme.textPrimary)
                        .frame(minWidth: 34)

                    Button {
                        dailyGoalMinutes = DailyGoalLogic.stepped(dailyGoalMinutes, by: 5)
                    } label: {
                        Image(systemName: "plus")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Theme.textPrimary)
                            .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(dailyGoalMinutes >= 120)
                    .accessibilityLabel("Increase daily goal by 5 minutes")
                }
                .padding(.horizontal, 4)
                .frame(minHeight: Theme.minTouchTarget)
                .background(Theme.surfaceColor, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
            }
            PaperProgressBar(fraction: goalFraction, height: 4)
        }
    }

    private var goalText: String {
        let done = Int(todayMinutes.rounded())
        let goal = DailyGoalLogic.clamped(dailyGoalMinutes)
        let remaining = max(0, goal - done)
        if remaining == 0 { return "\(done) of \(goal) min today · goal reached" }
        return "\(done) of \(goal) min today · \(remaining) min left"
    }

    private func weekCard(days: [WeekDay]) -> some View {
        let maxMinutes = max(days.map(\.minutes).max() ?? 0, 1)
        let weekMinutes = days.reduce(0) { $0 + $1.minutes }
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
                ForEach(days) { day in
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
    @AppStorage(AppearanceMode.storageKey) private var appearanceModeRaw = AppearanceMode.system.rawValue
    var onFinish: () -> Void
    @State private var page = 0
    @State private var downloadStartedAt: Date?
    @State private var downloadStartProgress: Double = 0
    @State private var sampleState: SampleState = .idle
    @State private var sampleTask: Task<Void, Never>?
    @State private var sampleGeneration = 0
    @State private var showSampleDownloadConfirm = false
    @State private var notificationsAsked = false
    @State private var notificationsDenied = false
    @State private var onboardingPreviewMessage: String?
    @State private var showAllOnboardingVoices = false
    @ScaledMetric(relativeTo: .largeTitle) private var titleSizeLarge: CGFloat = 36
    @ScaledMetric(relativeTo: .largeTitle) private var titleSize: CGFloat = 34

    private enum SampleState { case idle, preparing, failed }

    private var sampleIsPlaying: Bool {
        appState.player.playingKey == onboardingSampleKey && appState.player.isPlaying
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
        // Cover content must honour appearance itself: the shell's
        // preferredColorScheme does not reliably re-apply inside a
        // presented cover, so Dark -> Light did not revert (Limrun).
        .preferredColorScheme(
            (AppearanceMode(rawValue: appearanceModeRaw) ?? .system).colorScheme)
        .confirmationDialog(
            "Download voice model?",
            isPresented: $showSampleDownloadConfirm,
            titleVisibility: .visible
        ) {
            Button("Download \(appState.engine.precision.shortTitle) & play sample") {
                startSampleSynthesis()
            }
            Button("Choose model size on step 3") {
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
                        .frame(minHeight: Theme.minTouchTarget)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Previous onboarding page")
            } else {
                Text("POCKET READER")
                    .font(.caption2.weight(.bold)).tracking(1.6)
                    .foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            if page == 2 {
                HStack(spacing: 8) {
                    OnboardingAppearanceButtons()
                    Text("STEP 3 OF 3")
                        .font(.caption2.weight(.bold)).tracking(1.1)
                        .foregroundStyle(Theme.textSecondary)
                }
            } else {
                OnboardingAppearanceButtons()
                Button("Skip") {
                    stopOnboardingSample()
                    onFinish()
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.textPrimary)
                .padding(.horizontal, 14)
                .frame(minHeight: Theme.minTouchTarget)
                .background(Theme.surfaceColor, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
                .accessibilityLabel("Skip onboarding")
            }
        }
        .padding(.horizontal, Theme.screenMargin)
        .padding(.top, 8)
    }

    private var welcomePage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Text("Turn anything\ninto calm,\nnatural audio")
                    .font(.system(size: titleSizeLarge, weight: .semibold, design: .serif))
                    .foregroundStyle(Theme.textPrimary)
                    .lineSpacing(2)
                    .padding(.top, 16)
                    .accessibilityAddTraits(.isHeader)

                sampleCard

                VStack(alignment: .leading, spacing: 16) {
                    promiseRow(icon: "book",
                               title: "Import books & articles",
                               detail: "Save from anywhere. Read without distractions.")
                    promiseRow(icon: "waveform",
                               title: "Natural offline voices",
                               detail: "Realistic voices that work beautifully offline.")
                    promiseRow(icon: "lock.shield",
                               title: "Private on-device cloning",
                               detail: "Clone your voice privately. Your data stays yours.")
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
                        .font(.system(size: titleSize, weight: .semibold, design: .serif))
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
                        .font(.system(size: titleSize, weight: .semibold, design: .serif))
                        .foregroundStyle(Theme.textPrimary)
                    Text("You can switch voices or clone your own anytime.")
                        .font(.subheadline)
                        .foregroundStyle(Theme.textSecondary)
                }
                .padding(.top, 8)

                narratorGrid
                if let onboardingPreviewMessage {
                    Text(onboardingPreviewMessage)
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .accessibilityLabel(onboardingPreviewMessage)
                }
                modelCard
                Spacer(minLength: 12)
            }
            .padding(.horizontal, Theme.screenMargin)
        }
    }

    private var narratorGrid: some View {
        let columns = [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]
        let featured = showAllOnboardingVoices ? PresetVoices.all : Array(PresetVoices.all.prefix(4))
        return VStack(alignment: .leading, spacing: 10) {
            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(featured) { voice in
                    let selected = appState.isSelected(voice)
                    let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
                    Button {
                        appState.select(voice)
                        previewOnboardingVoice(voice)
                    } label: {
                        HStack(spacing: 8) {
                            AcousticVoiceOrb(name: voice.name, size: 34, isCloned: false, isActive: selected)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(voice.name)
                                    .font(.system(.subheadline, design: .serif).weight(.semibold))
                                    .foregroundStyle(Theme.textPrimary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                                Text(selected ? "Selected · \(PresetVoices.shortTone(for: voice))" : PresetVoices.shortTone(for: voice))
                                    .font(.caption2)
                                    .foregroundStyle(selected ? Theme.accentText : Theme.textSecondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 2)
                            Image(systemName: selected ? "checkmark.circle.fill" : "play.circle")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(selected ? Theme.accentColor : Theme.textSecondary)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 10)
                        .frame(minHeight: 58)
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
                    .accessibilityLabel("\(voice.name), \(voice.toneDescription)\(selected ? ", selected" : "")")
                }
            }
            if PresetVoices.all.count > 4 {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showAllOnboardingVoices.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(showAllOnboardingVoices ? "Show fewer voices" : "Show all \(PresetVoices.all.count) voices")
                        Image(systemName: showAllOnboardingVoices ? "chevron.up" : "chevron.down")
                            .font(.caption2.weight(.bold))
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.accentText)
                    .frame(maxWidth: .infinity, minHeight: Theme.minTouchTarget)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func promiseRow(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.body.weight(.medium))
                .foregroundStyle(Theme.accentText)
                .frame(width: 44, height: 44)
                .background(Theme.elevatedColor, in: Circle())
                .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 0.75))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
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
                Text(page < 2
                     ? "Continue"
                     : (appState.engine.isReady ? "Start listening" : "Enter Pocket Reader"))
                    .font(.headline.weight(.semibold))
                .foregroundStyle(Theme.backgroundColor)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 54)
                .background(
                    Theme.textPrimary,
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                )
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel(page < 2 ? "Next onboarding page" : "Continue to Pocket Reader")
        }
        .padding(.horizontal, Theme.screenMargin)
        .padding(.top, 10)
        .padding(.bottom, 16)
    }

    private var onboardingSampleKey: String {
        "onboarding-sample-\(VoiceStore.favouriteKey(for: appState.selectedVoice))"
    }

    private func stopOnboardingSample() {
        sampleGeneration += 1
        sampleTask?.cancel()
        sampleTask = nil
        sampleState = .idle
        if appState.player.playingKey == "onboarding-sample"
            || appState.player.playingKey?.hasPrefix("onboarding-sample-") == true
            || appState.player.playingKey?.hasPrefix("onboarding-voice-") == true {
            appState.player.stop(persistPosition: false)
        }
    }

    private func previewOnboardingVoice(_ voice: VoiceProfile) {
        let key = "onboarding-voice-\(VoiceStore.favouriteKey(for: voice))"
        if appState.player.playingKey == key, appState.player.isPlaying {
            appState.player.pause()
            return
        }
        if let bundledURL = PresetVoices.bundledPreviewURL(for: voice) {
            sampleGeneration += 1
        sampleTask?.cancel()
            sampleTask = nil
            sampleState = .idle
            appState.player.play(
                url: bundledURL,
                key: key,
                title: "\(voice.name) preview",
                subtitle: voice.name
            )
            return
        }
        guard appState.engine.isReady else {
            // No bundled preview for this voice and the model is not
            // downloaded yet: say so and offer the download instead of
            // a tap that silently does nothing.
            onboardingPreviewMessage =
                "\(voice.name) previews after the voice model downloads."
            showSampleDownloadConfirm = true
            return
        }
        onboardingPreviewMessage = nil
        sampleGeneration += 1
        sampleTask?.cancel()
        let generation = sampleGeneration
        sampleTask = Task { @MainActor in
            defer { if generation == sampleGeneration { sampleTask = nil } }
            do {
                let data = try await appState.engine.synthesize(
                    text: "Hello. This is \(voice.name), reading with Pocket Reader.",
                    voice: voice
                )
                try Task.checkCancellation()
                guard generation == sampleGeneration,
                      appState.isSelected(voice) else { return }
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("\(key)-\(UUID().uuidString).wav")
                try data.write(to: url, options: .atomic)
                appState.player.play(url: url, key: key, title: "\(voice.name) preview", subtitle: voice.name)
            } catch is CancellationError {
                return
            } catch {
                onboardingPreviewMessage =
                    "Preview failed: \(TTSEngine.friendlyMessage(for: error))"
            }
        }
    }

    private var sampleDurationText: String {
        if appState.player.playingKey == onboardingSampleKey,
           appState.player.duration.isFinite, appState.player.duration > 0 {
            return PocketFormatters.time(appState.player.duration)
        }
        return "Sample"
    }

    private var sampleCard: some View {
        let quoteHeights: [CGFloat] = [8, 16, 22, 12, 26, 18, 10, 22, 28, 16, 10, 20, 14, 8, 16, 12, 6, 10]
        let sampleQuote = appState.engine.isReady
            ? "“The mind that comes to rest\ngrows still, like a quiet shore.”"
            : "“\(PresetVoices.previewSentence)”"
        return Card(style: .hero, padding: 18) {
            VStack(spacing: 14) {
                Text("SAMPLE · \(appState.selectedVoice.name.uppercased())")
                    .font(.caption2.weight(.bold)).tracking(1.4)
                    .foregroundStyle(Theme.accentText)

                Text(sampleQuote)
                    .font(.system(.title3, design: .serif).italic())
                    .foregroundStyle(Theme.textPrimary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                Divider().overlay(Theme.hairline)

                HStack(spacing: 12) {
                    Button { playSample() } label: {
                        ZStack {
                            Circle().fill(Theme.recordColor).frame(width: 48, height: 48)
                            if sampleState == .preparing {
                                ProgressView().controlSize(.small).tint(Theme.onCover)
                            } else {
                                Image(systemName: sampleIsPlaying ? "pause.fill" : "play.fill")
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(Theme.onCover)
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
                                .fill(idx < (sampleIsPlaying ? 12 : 8) ? Theme.accentColor : Theme.accentColor.opacity(0.35))
                                .frame(width: 3, height: quoteHeights[idx])
                        }
                    }
                    .accessibilityHidden(true)

                    Spacer(minLength: 0)

                    Text(sampleState == .failed ? "Retry" : sampleDurationText)
                        .font(.caption.weight(.semibold).monospacedDigit())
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
                Button(notificationsAsked ? "Enabled"
                       : notificationsDenied ? "Open Settings" : "Notify me") {
                    if notificationsDenied {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    } else {
                        requestNotifications()
                    }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(notificationsAsked ? Theme.textSecondary : Theme.accentText)
                .frame(minWidth: 64, minHeight: Theme.minTouchTarget)
                .disabled(notificationsAsked)
                .accessibilityLabel(notificationsAsked ? "Notifications enabled" : notificationsDenied ? "Open Settings to allow notifications" : "Allow notifications when speech is ready")
            }
        }
        .task {
            let state = await BackgroundGeneration.shared
                .notificationPermissionState()
            notificationsAsked = state == .enabled
            notificationsDenied = state == .denied
        }
    }

    /// Requests notification permission and reflects the *actual*
    /// authorization status (polled until the user answers the system
    /// prompt), never an optimistic "enabled".
    private func requestNotifications() {
        Task { @MainActor in
            let state = await BackgroundGeneration.shared
                .requestNotificationPermissionAndReport()
            notificationsAsked = state == .enabled
            notificationsDenied = state == .denied
        }
    }

    private func playSample() {
        let key = onboardingSampleKey
        if sampleIsPlaying {
            appState.player.pause()
            return
        }
        if appState.player.playingKey == key {
            appState.player.resume()
            return
        }
        if !appState.engine.isReady {
            if let bundledURL = PresetVoices.bundledPreviewURL(for: appState.selectedVoice) {
                sampleGeneration += 1
        sampleTask?.cancel()
                sampleTask = nil
                sampleState = .idle
                appState.player.play(
                    url: bundledURL,
                    key: key,
                    title: "Pocket Reader sample",
                    subtitle: appState.selectedVoice.name
                )
                return
            }
            showSampleDownloadConfirm = true
            return
        }
        startSampleSynthesis()
    }

    private func startSampleSynthesis() {
        sampleGeneration += 1
        sampleTask?.cancel()
        let generation = sampleGeneration
        sampleState = .preparing
        let voice = appState.selectedVoice
        let key = onboardingSampleKey
        sampleTask = Task { @MainActor in
            defer { if generation == sampleGeneration { sampleTask = nil } }
            await appState.engine.prepare()
            guard !Task.isCancelled else {
                sampleState = .idle
                return
            }
            do {
                let data = try await appState.engine.synthesize(
                    text: "The mind that comes to rest grows still, like a quiet shore.",
                    voice: voice)
                try Task.checkCancellation()
                guard generation == sampleGeneration, appState.isSelected(voice) else {
                    if generation == sampleGeneration { sampleState = .idle }
                    return
                }
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("\(key)-\(UUID().uuidString).wav")
                try data.write(to: url, options: .atomic)
                guard !Task.isCancelled, generation == sampleGeneration else {
                    if generation == sampleGeneration { sampleState = .idle }
                    return
                }
                sampleState = .idle
                appState.player.play(url: url, key: key,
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
                    Text("\(appState.engine.precision == .compact ? "Compact" : "Full") English speech model")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(Theme.textPrimary)
                    Spacer()
                    Text("\(appState.engine.precision.shortTitle) · ~\(appState.engine.precision.approximateMB) MB")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(Theme.textSecondary)
                }
                // Real model choice on step 3 (V7): the sample
                // dialog promises it, so it must exist here.
                Picker("Model size", selection: Binding(
                    get: { appState.engine.precision },
                    set: { newPrecision in
                        if newPrecision != appState.engine.precision {
                            Task {
                                await appState.engine.setPrecision(
                                    newPrecision, userInitiated: true)
                            }
                        }
                    }
                )) {
                    ForEach(TTSEngine.ModelPrecision.allCases) { precision in
                        Text(precision == .compact ? "Compact ~550 MB" : "Full ~767 MB")
                            .tag(precision)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(appState.engine.modelState == .loading
                          || appState.engine.modelState == .preparing)
                .accessibilityLabel("Model size")
                switch appState.engine.modelState {
                case .ready:
                    Label("On-device model ready · works offline", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.semibold)).foregroundStyle(Theme.successColor)
                case .notPrepared:
                    HStack {
                        Text("One-time download · Wi-Fi advised")
                            .font(.caption).foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Button("Download now") { Task { await appState.engine.prepare() } }
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Theme.accentText)
                            .padding(.horizontal, 12)
                            .frame(minHeight: Theme.minTouchTarget)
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
                            requestNotifications()
                        } label: {
                            Label(notificationsAsked ? "Will notify"
                                  : notificationsDenied ? "Notifications off — open Settings"
                                  : "Notify when complete",
                                  systemImage: notificationsAsked ? "checkmark" : "bell")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(notificationsAsked ? Theme.textSecondary : Theme.textPrimary)
                        }
                        .buttonStyle(.plain)
                        .frame(minHeight: Theme.minTouchTarget)
                        .contentShape(Rectangle())
                        .disabled(notificationsAsked)
                        Spacer()
                        Button("Cancel", role: .destructive) {
                            appState.engine.cancelPrepare()
                        }
                        .font(.caption.weight(.semibold))
                        .frame(minWidth: Theme.minTouchTarget, minHeight: Theme.minTouchTarget)
                    }
                case .loading:
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Getting voice ready…")
                            .font(.headline).foregroundStyle(Theme.textPrimary)
                        Spacer()
                        Button("Cancel", role: .destructive) { appState.engine.cancelPrepare() }
                            .font(.caption.weight(.semibold))
                            .frame(minHeight: Theme.minTouchTarget)
                    }
                    Text("Preparing your voice can take up to a minute on first launch.")
                        .font(.caption).foregroundStyle(Theme.textSecondary)
                case .failed(let message):
                    Label("Download failed", systemImage: "exclamationmark.triangle.fill")
                        .font(.headline).foregroundStyle(Theme.danger)
                    Text(message).font(.subheadline).foregroundStyle(Theme.textSecondary)
                    Button("Try again") { Task { await appState.engine.prepare() } }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.accentText)
                        .frame(minHeight: Theme.minTouchTarget)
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
                     : "\(appState.engine.precision.title) voice model · ~\(appState.engine.precision.approximateMB) MB")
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
                .frame(minHeight: Theme.minTouchTarget)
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
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutPriority(1)
                    Spacer(minLength: 4)
                    if let progress = appState.engine.downloadProgress {
                        Text("\(Int((progress * 100).rounded()))%")
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(Theme.accentText)
                    }
                    Button("Cancel", role: .destructive) { appState.engine.cancelPrepare() }
                        .font(.caption.weight(.semibold))
                        .frame(minWidth: Theme.minTouchTarget, minHeight: Theme.minTouchTarget)
                        .contentShape(Rectangle())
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
                    .frame(minHeight: Theme.minTouchTarget)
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
                    Button("Retry") { Task { await appState.engine.prepare() } }
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Theme.accentText)
                        .padding(.horizontal, 10)
                        .frame(minHeight: Theme.minTouchTarget)
                        .background(Theme.accentColor.opacity(0.14), in: Capsule())
                }
            }
        }
    }
}

/// Single keyboard-dismissal route (Limrun QA 2027-01-01): every
/// text-entry surface gets a Done key, and navigation resigns first
/// responder, so the keyboard can never persist with no way out.
enum KeyboardDismissal {
    static func dismiss() {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}

extension View {
    func keyboardDoneToolbar() -> some View {
        toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { KeyboardDismissal.dismiss() }
                    .accessibilityLabel("Dismiss keyboard")
            }
        }
    }
}
