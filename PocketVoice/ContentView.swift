import SwiftUI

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

    var body: some View {
        tabContainer
            .tint(Theme.accentColor)
            .preferredColorScheme(appearanceMode.colorScheme)
            .background(Theme.backgroundColor)
            .sheet(isPresented: playerPresentationBinding) { playerSheetContent }
            // One cover only: two fullScreenCover modifiers on the same
            // view conflict in SwiftUI presentation. Onboarding and the
            // reader are mutually exclusive, so they share one cover.
            .fullScreenCover(isPresented: coverPresentationBinding) { coverContent }
            .task {
                // Book-first: reopen the last document, paused in place.
                if hasSeenOnboarding {
                    appState.resumeLastDocumentIfNeeded()
                }
            }
            .alert(
                "Something went wrong",
                isPresented: serviceErrorPresentationBinding
            ) {
                Button("OK", role: .cancel) { appState.dismissActiveServiceError() }
            } message: {
                Text(appState.activeServiceError ?? "")
            }
    }

    // MARK: - Presentation bindings & cover content
    // Hoisted out of `body` so each binding and each cover's content
    // type-checks as its own expression instead of one long modifier
    // chain (the inline `Binding(get:set:)` closures plus cover content
    // in a single chain are a classic type-checker timeout / exit 65).

    private var playerPresentationBinding: Binding<Bool> {
        Binding(
            get: { appState.presentPlayer },
            set: { appState.presentPlayer = $0 }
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

    private var playerSheetContent: some View {
        PlayerView()
            .environment(appState)
            .presentationBackground(Theme.backgroundColor)
    }

    @ViewBuilder
    private var liveReaderCoverContent: some View {
        if let settings = appState.liveReaderSettings {
            LiveReaderView(
                text: appState.liveReaderText,
                title: appState.liveReaderTitle,
                initialSettings: settings,
                onSave: { url in
                    if let onSave = appState.onSaveLiveReader {
                        onSave(url)
                    } else {
                        appState.saveResumedReaderFile(url)
                    }
                }
            )
            .environment(appState)
        }
    }

    private var onboardingCoverContent: some View {
        OnboardingView { hasSeenOnboarding = true }
            .environment(appState)
    }

    @ViewBuilder
    private var tabContainer: some View {
        if horizontalSizeClass == .regular {
            NavigationSplitView {
                List(selection: sidebarSelectionBinding) {
                    Label("Home", systemImage: "house.fill").tag(AppTab.speak)
                    Label("Library", systemImage: "books.vertical.fill").tag(AppTab.library)
                    Label("Add", systemImage: "plus").tag(AppTab.add)
                    Label("Clone", systemImage: "person.wave.2.fill").tag(AppTab.clone)
                    Label("Voices", systemImage: "person.2.wave.2.fill").tag(AppTab.voices)
                    Label("Stats", systemImage: "chart.bar.fill").tag(AppTab.stats)
                    Label("Settings", systemImage: "gearshape.fill").tag(AppTab.about)
                }
                .scrollContentBackground(.hidden)
                .background(Theme.backgroundColor)
                .navigationTitle("PocketVoice")
            } detail: {
                ZStack {
                    AppBackground()
                    SpeakView().tabPage(appState.selectedTab == .speak)
                    CloneView().tabPage(appState.selectedTab == .clone)
                    VoicesView().tabPage(appState.selectedTab == .voices)
                    LibraryView().tabPage(appState.selectedTab == .library)
                    AddHubView().tabPage(appState.selectedTab == .add)
                    StatsView().tabPage(appState.selectedTab == .stats)
                    AboutView().tabPage(appState.selectedTab == .about)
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
        appState.hasLiveReaderSession
            || appState.player.playingKey != nil
            || appState.liveStream.isActive
    }

    private var phoneTabs: some View {
        VStack(spacing: 0) {
            ZStack {
                AppBackground()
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
                if hasActiveAudio && !appState.presentLiveReader {
                    NowPlayingBar(onOpen: openNowPlaying)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                FloatingTabBar()
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 6)
            .background(Theme.backgroundColor)
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: hasActiveAudio)
        }
        .background(Theme.backgroundColor)
    }

    private func openNowPlaying() {
        if appState.hasLiveReaderSession {
            appState.presentLiveReader = true
        } else if appState.player.playingKey != nil {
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
        appState.hasLiveReaderSession
            || appState.player.playingKey != nil
            || appState.liveStream.isActive
    }

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom) {
                if hasActiveAudio && !appState.presentLiveReader {
                    NowPlayingBar(onOpen: {
                        if appState.hasLiveReaderSession {
                            appState.presentLiveReader = true
                        } else if appState.player.playingKey != nil {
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
            .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.85),
                       value: hasActiveAudio)
    }
}

private extension View {
    func nowPlayingBarInset() -> some View { modifier(NowPlayingBarInset()) }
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

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onOpen) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title)
                            .font(.system(size: 9, weight: .semibold, design: .serif))
                            .foregroundStyle(Theme.onCover)
                            .lineLimit(2)
                        Rectangle().fill(Color.white.opacity(0.35)).frame(height: 0.75)
                        Text(subtitle)
                            .font(.system(size: 8))
                            .foregroundStyle(Color.white.opacity(0.75))
                            .lineLimit(2)
                        Spacer(minLength: 0)
                    }
                    .padding(7)
                    .frame(width: 44, height: 44, alignment: .topLeading)
                    .background(Theme.coverGradient(seed: title),
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.75))
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(title)
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Now playing: \(title), \(subtitle)")
            .accessibilityHint(source == .reader ? "Reopens the reader" : "Opens full player")

            Button { toggle() } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Theme.backgroundColor)
                    .frame(width: 48, height: 48)
                    .background(Theme.textPrimary, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel(isPlaying ? "Pause playback" : "Resume playback")
        }
        .padding(.horizontal, 10)
        .frame(height: 64)
        .background(Theme.surfaceColor,
                    in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
        .overlay(alignment: .bottom) {
            if let progress {
                GeometryReader { geo in
                    Capsule().fill(Theme.accentColor)
                        .frame(width: max(0, geo.size.width * CGFloat(progress)), height: 2.5)
                }
                .frame(height: 2.5)
                .padding(.horizontal, 16)
                .offset(y: -1)
                .accessibilityHidden(true)
            }
        }
        .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
            .strokeBorder(Theme.hairline, lineWidth: 0.75))
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.12), radius: 16, x: 0, y: 8)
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
        Item(tab: .speak, title: "Home", icon: "house"),
        Item(tab: .library, title: "Library", icon: "book"),
        Item(tab: .add, title: "Add", icon: "plus"),
        Item(tab: .stats, title: "Stats", icon: "chart.bar"),
        Item(tab: .about, title: "Settings", icon: "gearshape"),
    ]

    private func isSelected(_ tab: AppTab) -> Bool {
        if appState.selectedTab == tab { return true }
        return tab == .add && (appState.selectedTab == .clone || appState.selectedTab == .voices)
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items) { item in
                let selected = isSelected(item.tab)
                Button {
                    appState.selectedTab = item.tab
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: item.icon)
                            .font(.system(size: 21, weight: selected ? .semibold : .regular))
                        Text(item.title).font(.caption2.weight(selected ? .semibold : .regular))
                        Capsule().fill(selected ? Theme.accentColor : Color.clear)
                            .frame(width: 18, height: 2.5)
                    }
                    .foregroundStyle(selected ? Theme.textPrimary : Theme.textSecondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 56)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.title)
                .accessibilityAddTraits(selected ? [.isSelected] : [])
            }
        }
        .padding(6)
        .frame(height: 68)
        .background(Theme.surfaceColor,
                    in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
            .strokeBorder(Theme.hairline, lineWidth: 0.75))
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.12), radius: 16, x: 0, y: 8)
    }
}

/// Add: every row executes immediately. Paste/URL/File/Scan/Feed hand a
/// pending action to Home, which runs it on arrival — no second menu.
struct AddHubView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        PageHeader(eyebrow: "PocketVoice", title: "Add")
                        shareHero
                        SectionTitle(title: "Or bring it in",
                                     subtitle: "One tap starts it — no extra steps.")
                        actionRow(icon: "doc.text", title: "File",
                                  subtitle: "PDF, EPUB, DOCX, text or subtitles") {
                            go(.file)
                        }
                        if DocumentScanView.isAvailable {
                            actionRow(icon: "doc.viewfinder", title: "Scan",
                                      subtitle: "Photograph pages and listen") {
                                go(.scan)
                            }
                        }
                        actionRow(icon: "antenna.radiowaves.left.and.right", title: "Feed / Podcast",
                                  subtitle: "RSS or Apple Podcasts episode") {
                            go(.feed)
                        }

                        SectionTitle(title: "Voices")
                            .padding(.top, 10)
                        actionRow(icon: "person.wave.2.fill", title: "Clone a voice",
                                  subtitle: "Record a few seconds to speak in your voice") {
                            appState.selectedTab = .clone
                        }
                        actionRow(icon: "person.2.wave.2.fill", title: "Voices",
                                  subtitle: "Tap to select, play badge to preview") {
                            appState.selectedTab = .voices
                        }
                    }
                    .padding(.horizontal, Theme.screenMargin)
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                }
            }
            .navigationTitle("Add")
            .toolbar(.hidden, for: .navigationBar)
        }
    }

    /// Share-first hero: the fastest path is Safari Share → PocketVoice,
    /// then Listen. Paste is the one-tap equivalent already on-device.
    private var shareHero: some View {
        Card(style: .hero, padding: 18) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(Theme.accentColor)
                        .frame(width: 52, height: 52)
                        .background(Theme.elevatedColor, in: Circle())
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Share it, hear it")
                            .font(Theme.titleFont(.title3)).foregroundStyle(Theme.textPrimary)
                        Text("In Safari, tap Share → PocketVoice. "
                             + "The article arrives ready — tap Listen.")
                            .font(.subheadline).foregroundStyle(Theme.textSecondary)
                    }
                }
                HStack(spacing: 10) {
                    PrimaryButton(title: "Paste & listen", systemImage: "doc.on.clipboard") {
                        go(.paste)
                    }
                    Button { go(.url) } label: {
                        Label("Link", systemImage: "link")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .padding(.horizontal, 16)
                            .frame(minHeight: 52)
                            .background(Theme.elevatedColor,
                                        in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
                                .strokeBorder(Theme.hairline, lineWidth: 0.75))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PressableButtonStyle())
                    .accessibilityLabel("Extract an article from a link")
                }
            }
        }
    }

    private func go(_ action: AppState.PendingAddAction) {
        appState.pendingAddAction = action
        appState.selectedTab = .speak
    }

    private func actionRow(icon: String, title: String, subtitle: String,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .font(.title3.weight(.medium))
                    .foregroundStyle(Theme.textPrimary)
                    .frame(width: 48, height: 48)
                    .background(Theme.elevatedColor,
                                in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline).foregroundStyle(Theme.textPrimary)
                    Text(subtitle).font(.subheadline).foregroundStyle(Theme.textSecondary)
                        .multilineTextAlignment(.leading)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textHint)
            }
            .padding(14)
            .frame(minHeight: 72)
            .background(Theme.surfaceColor,
                        in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.75))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel("\(title). \(subtitle)")
    }
}

/// Listening/library stats on the shared theme, with a CTA when empty.
struct StatsView: View {
    @Environment(AppState.self) private var appState
    @AppStorage("weeklyListeningGoalDays") private var weeklyGoalDays = 5

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private var streak: Int {
        let days = appState.listeningDays
        var count = 0
        var date = Date()
        // Today not yet listened doesn't break yesterday's streak.
        if !days.contains(Self.dayFormatter.string(from: date)) {
            date = Calendar.current.date(byAdding: .day, value: -1, to: date) ?? date
        }
        while days.contains(Self.dayFormatter.string(from: date)) {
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
        let listened: Bool
        let isToday: Bool
    }

    private var weekDays: [WeekDay] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let weekday = calendar.component(.weekday, from: today) // 1 = Sunday
        let mondayOffset = (weekday + 5) % 7
        let monday = calendar.date(byAdding: .day, value: -mondayOffset, to: today) ?? today
        let labels = ["M", "T", "W", "T", "F", "S", "S"]
        return (0..<7).map { offset in
            let date = calendar.date(byAdding: .day, value: offset, to: monday) ?? monday
            return WeekDay(
                id: offset,
                label: labels[offset],
                listened: appState.listeningDays.contains(Self.dayFormatter.string(from: date)),
                isToday: calendar.isDate(date, inSameDayAs: today))
        }
    }

    private var listenedThisWeek: Int { weekDays.filter(\.listened).count }

    private var clips: [LibraryClip] { appState.libraryStore.clips }
    private var totalSeconds: Double { clips.compactMap(\.durationSeconds).reduce(0, +) }
    private var totalWords: Int {
        clips.reduce(0) { $0 + $1.text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count }
    }
    private var listenedSeconds: Double {
        clips.reduce(0) { $0 + min($1.lastPosition, $1.durationSeconds ?? $1.lastPosition) }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(spacing: 12) {
                        PageHeader(eyebrow: "PocketVoice", title: "Stats")
                        streakCard
                        HStack(spacing: 12) {
                            statCard(value: "\(clips.count)",
                                     label: clips.count == 1 ? "Saved clip" : "Saved clips",
                                     icon: "book")
                            statCard(value: durationText(totalSeconds), label: "Total audio", icon: "clock.fill")
                        }
                        HStack(spacing: 12) {
                            statCard(value: "\(totalWords)", label: "Words saved", icon: "text.word.spacing")
                            statCard(value: durationText(listenedSeconds), label: "Listened", icon: "headphones")
                        }
                        HStack(spacing: 12) {
                            statCard(value: "\(clips.filter(\.isFavourite).count)", label: "Favourites", icon: "heart.fill")
                            statCard(value: "\(appState.voiceStore.clonedVoices.count)",
                                     label: "Cloned voices", icon: "person.wave.2.fill")
                        }
                        if clips.isEmpty {
                            Card(style: .standard) {
                                EmptyStateView(
                                    systemImage: "waveform",
                                    title: "Nothing to count yet",
                                    message: "Listen to your first article and your stats will appear here.",
                                    actionTitle: "Add something to listen to"
                                ) {
                                    appState.selectedTab = .add
                                }
                            }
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
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Image(systemName: "flame.fill")
                        .font(.title2)
                        .foregroundStyle(streak > 0 ? Theme.accentColor : Theme.textHint)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(streak == 1 ? "1-day streak" : "\(streak)-day streak")
                            .font(Theme.headlineFont).foregroundStyle(Theme.textPrimary)
                        Text(listenedThisWeek >= weeklyGoalDays
                             ? "Weekly goal reached — \(listenedThisWeek) of \(weeklyGoalDays) days."
                             : "\(listenedThisWeek) of \(weeklyGoalDays) listening days this week.")
                            .font(.caption).foregroundStyle(Theme.textSecondary)
                    }
                    Spacer(minLength: 0)
                }
                HStack(spacing: 8) {
                    ForEach(weekDays) { day in
                        VStack(spacing: 4) {
                            Circle()
                                .fill(day.listened ? Theme.accentColor : Theme.elevatedColor)
                                .frame(width: 30, height: 30)
                                .overlay(Circle().strokeBorder(
                                    day.isToday ? Theme.textPrimary : Theme.hairline,
                                    lineWidth: day.isToday ? 1.5 : 0.75))
                                .overlay {
                                    if day.listened {
                                        Image(systemName: "checkmark")
                                            .font(.caption2.weight(.bold))
                                            .foregroundStyle(Theme.onAccent)
                                    }
                                }
                            Text(day.label)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(day.isToday ? Theme.textPrimary : Theme.textSecondary)
                        }
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel("\(day.label)\(day.isToday ? ", today" : "")\(day.listened ? ", listened" : "")")
                    }
                }
                Stepper(value: $weeklyGoalDays, in: 1...7) {
                    Text("Goal: listen \(weeklyGoalDays) \(weeklyGoalDays == 1 ? "day" : "days") a week")
                        .font(.subheadline).foregroundStyle(Theme.textPrimary)
                }
                .accessibilityLabel("Weekly listening goal, \(weeklyGoalDays) days")
            }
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
            Image(systemName: icon).font(.title3).foregroundStyle(Theme.textSecondary)
            Text(value).font(Theme.titleFont(.title)).foregroundStyle(Theme.textPrimary)
            Text(label).font(.subheadline).foregroundStyle(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Theme.surfaceColor,
                    in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
            .strokeBorder(Theme.hairline, lineWidth: 0.75))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label): \(value)")
    }
}

/// First launch: hear a sample, choose notifications, model downloads
/// in the background — then straight in.
struct OnboardingView: View {
    @Environment(AppState.self) private var appState
    var onFinish: () -> Void
    @State private var downloadStartedAt: Date?
    @State private var downloadStartProgress: Double = 0
    @State private var sampleState: SampleState = .idle
    @State private var notificationsAsked = false

    private enum SampleState { case idle, preparing, failed }

    private var sampleIsPlaying: Bool {
        appState.player.playingKey == "onboarding-sample" && appState.player.isPlaying
    }

    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Spacer(minLength: 12)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("PocketVoice")
                            .font(Theme.titleFont(.largeTitle))
                            .foregroundStyle(Theme.textPrimary)
                        Text("Private on-device speech and voice cloning. "
                             + "Share an article, tap Listen, done.")
                            .font(.subheadline)
                            .foregroundStyle(Theme.textSecondary)
                    }

                    sampleCard
                    notificationCard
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
                    Spacer(minLength: 12)
                }
                .padding(.horizontal, Theme.screenMargin)
            }
        }
    }

    private var sampleCard: some View {
        Card(style: .hero, padding: 16) {
            HStack(spacing: 14) {
                Button { playSample() } label: {
                    ZStack {
                        Circle().fill(Theme.accentColor).frame(width: 56, height: 56)
                        if sampleState == .preparing {
                            ProgressView().tint(Theme.onAccent)
                        } else {
                            Image(systemName: sampleIsPlaying ? "pause.fill" : "play.fill")
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(Theme.onAccent)
                        }
                    }
                    .contentShape(Circle())
                }
                .buttonStyle(PressableButtonStyle())
                .disabled(sampleState == .preparing)
                .accessibilityLabel(sampleIsPlaying ? "Pause sample" : "Listen to a sample")

                VStack(alignment: .leading, spacing: 3) {
                    Text("Hear it first")
                        .font(Theme.headlineFont).foregroundStyle(Theme.textPrimary)
                    Text(sampleState == .failed
                         ? "Sample needs the model below — try again once it's ready."
                         : appState.engine.isReady
                            ? "A few seconds of \(PresetVoices.defaultVoice.name), generated on this phone."
                            : "Downloads the model, then plays a short sample.")
                        .font(.subheadline).foregroundStyle(Theme.textSecondary)
                }
                Spacer(minLength: 0)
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
                .foregroundStyle(notificationsAsked ? Theme.textSecondary : Theme.accentColor)
                .frame(minWidth: 64, minHeight: Theme.minTouchTarget)
                .disabled(notificationsAsked)
                .accessibilityLabel("Allow notifications when speech is ready")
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
        sampleState = .preparing
        Task { @MainActor in
            await appState.engine.prepare()
            do {
                let voice = PresetVoices.defaultVoice
                let data = try await appState.engine.synthesize(
                    text: "Welcome to PocketVoice. Share any article, and I'll read it aloud — "
                        + "entirely on this phone, no account and no cloud.",
                    voice: voice)
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("onboarding-sample.wav")
                try data.write(to: url, options: .atomic)
                sampleState = .idle
                appState.player.play(url: url, key: "onboarding-sample",
                                     title: "PocketVoice sample", subtitle: voice.name)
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
        Card(style: .standard) {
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
                        .font(.caption).foregroundStyle(Theme.textSecondary)
                }
                switch appState.engine.modelState {
                case .ready:
                    Label("On-device model ready", systemImage: "checkmark.circle.fill")
                        .font(.headline).foregroundStyle(Theme.accentColor)
                    Text("Everything works offline now.")
                        .font(.subheadline).foregroundStyle(Theme.textSecondary)
                case .notPrepared:
                    Label("One-time model download", systemImage: "arrow.down.circle")
                        .font(.headline).foregroundStyle(Theme.textPrimary)
                    Text("Downloads once · \(appState.engine.precision.shortTitle) · over Wi-Fi, then runs completely offline.")
                        .font(.subheadline).foregroundStyle(Theme.textSecondary)
                    Button("Download now") { Task { await appState.engine.prepare() } }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.accentColor)
                        .frame(minHeight: Theme.minTouchTarget)
                case .preparing:
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            if appState.engine.downloadProgress == nil { ProgressView() }
                            Text(appState.engine.downloadPhaseText.isEmpty
                                 ? "Downloading English model…" : appState.engine.downloadPhaseText)
                                .font(.headline).foregroundStyle(Theme.textPrimary)
                            Spacer()
                            if let progress = appState.engine.downloadProgress {
                                Text("\(Int((progress * 100).rounded()))%")
                                    .font(.subheadline.weight(.bold).monospacedDigit())
                                    .foregroundStyle(Theme.accentColor)
                            }
                        }
                        if let progress = appState.engine.downloadProgress {
                            ProgressView(value: progress).tint(Theme.accentColor)
                            Text(downloadSizeText(progress: progress))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(Theme.textSecondary)
                        }
                    }
                    Button("Cancel download", role: .destructive) {
                        appState.engine.cancelPrepare()
                    }
                    .font(.caption.weight(.semibold))
                    .frame(minHeight: Theme.minTouchTarget)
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
                            .foregroundStyle(Theme.accentColor)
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

/// Compact banner showing model preparation state inside the app.
struct ModelStatusView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        switch appState.engine.modelState {
        case .ready:
            EmptyView()
        case .notPrepared:
            Card(style: .standard, padding: 14) {
                HStack(spacing: 12) {
                    Image(systemName: appState.engine.isCachedOnDisk
                          ? "internaldrive.fill" : "arrow.down.circle")
                        .foregroundStyle(Theme.textSecondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(appState.engine.isCachedOnDisk ? "Model ready to wake" : "Model not loaded")
                            .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                        Text(appState.engine.isCachedOnDisk
                             ? "Cached on-device · loads automatically when needed."
                             : "Downloads automatically when you generate · \(appState.engine.precision.shortTitle).")
                            .font(.caption).foregroundStyle(Theme.textSecondary)
                    }
                    Spacer()
                    Button("Load") { Task { await appState.engine.prepare() } }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.accentColor)
                        .frame(minWidth: 44, minHeight: Theme.minTouchTarget)
                }
            }
        case .preparing:
            Card(style: .standard, padding: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        if appState.engine.downloadProgress == nil { ProgressView() }
                        Text(appState.engine.downloadPhaseText.isEmpty
                             ? "Preparing model…" : appState.engine.downloadPhaseText)
                            .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                        Spacer()
                        if let progress = appState.engine.downloadProgress {
                            Text("\(Int((progress * 100).rounded()))%")
                                .font(.caption.weight(.bold).monospacedDigit())
                                .foregroundStyle(Theme.accentColor)
                        }
                        Button("Cancel", role: .destructive) { appState.engine.cancelPrepare() }
                            .font(.caption.weight(.semibold))
                            .frame(minHeight: Theme.minTouchTarget)
                    }
                    if let progress = appState.engine.downloadProgress {
                        ProgressView(value: progress).tint(Theme.accentColor)
                        Text("\(Int((progress * Double(appState.engine.precision.approximateMB)).rounded())) of ~\(appState.engine.precision.approximateMB) MB")
                            .font(.caption.monospacedDigit()).foregroundStyle(Theme.textSecondary)
                    }
                }
            }
            .accessibilityElement(children: .combine)
        case .loading:
            Card(style: .standard, padding: 14) {
                HStack(spacing: 12) {
                    ProgressView()
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Loading on-device model…")
                            .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                        Text("Warming up CoreML — up to a minute on first launch.")
                            .font(.caption).foregroundStyle(Theme.textSecondary)
                    }
                    Spacer()
                    Button("Cancel", role: .destructive) { appState.engine.cancelPrepare() }
                        .font(.caption.weight(.semibold))
                        .frame(minHeight: Theme.minTouchTarget)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Loading on-device model.")
        case .failed(let message):
            Card(style: .standard, padding: 14) {
                HStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Theme.danger)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Model download failed")
                            .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                        Text(message).font(.caption).foregroundStyle(Theme.textSecondary)
                            .lineLimit(3)
                    }
                    Spacer()
                    VStack(spacing: 6) {
                        Button("Retry") { Task { await appState.engine.prepare() } }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.accentColor)
                            .frame(minHeight: Theme.minTouchTarget)
                        if appState.engine.precision == .full {
                            Button("Compact") {
                                Task { await appState.engine.setPrecision(.compact) }
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .frame(minHeight: Theme.minTouchTarget)
                        }
                    }
                }
            }
        }
    }
}
