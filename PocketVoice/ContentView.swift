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
    @State private var isKeyboardVisible = false

    var body: some View {
        tabContainer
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

    private var tabPages: some View {
        ZStack {
            SpeakView().tabPage(appState.selectedTab == .speak)
            CloneView().tabPage(appState.selectedTab == .clone)
            VoicesView().tabPage(appState.selectedTab == .voices)
            LibraryView().tabPage(appState.selectedTab == .library)
            AddHubView().tabPage(appState.selectedTab == .add)
            StatsView().tabPage(appState.selectedTab == .stats)
            AboutView().tabPage(appState.selectedTab == .about)
        }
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
                    tabPages
                        .frame(maxWidth: 860)
                        .frame(maxWidth: .infinity)
                }
                .nowPlayingBarInset(isKeyboardVisible: isKeyboardVisible)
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
                tabPages
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if !isKeyboardVisible {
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
    var isKeyboardVisible: Bool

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
    func nowPlayingBarInset(isKeyboardVisible: Bool) -> some View {
        modifier(NowPlayingBarInset(isKeyboardVisible: isKeyboardVisible))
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
    private var sourceIcon: String {
        switch source {
        case .reader: return isPlaying ? "waveform" : "book.fill"
        case .clip: return isPlaying ? "waveform" : "headphones"
        case .live: return "dot.radiowaves.left.and.right"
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
                    Image(systemName: sourceIcon)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(Theme.onAccent)
                        .frame(width: 38, height: 38)
                        .background(Theme.accentColor,
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                        if let progress {
                            PaperProgressBar(fraction: progress, height: 2.5)
                                .padding(.top, 2)
                        }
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
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(Theme.textPrimary)
                    .frame(width: 44, height: 48)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel(isPlaying ? "Pause playback" : "Resume playback")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(minHeight: 64)
        .background(Theme.surfaceColor,
                    in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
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
        appState.selectedTab == tab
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

/// Add, corrected mockup: paste-a-link card, 2x2 bring-it-in tiles,
/// recent imports. Every tile executes immediately via Home.
struct AddHubView: View {
    @Environment(AppState.self) private var appState
    @State private var linkText = ""
    @State private var showShareHelp = false
    @FocusState private var linkFocused: Bool

    private var recentClips: [LibraryClip] {
        Array(appState.libraryStore.clips.sorted { $0.createdAt > $1.createdAt }.prefix(3))
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        PageHeader(eyebrow: "PocketVoice · Share-first", title: "Add",
                                   showAppearanceToggle: true)
                        pasteLinkCard
                        tileGrid
                        SectionHeaderRow(title: "Recent imports") {
                            appState.selectedTab = .library
                        }
                        if recentClips.isEmpty {
                            Card(style: .standard) {
                                Text("Nothing imported yet. Paste a link above, or share an article from Safari.")
                                    .font(.subheadline)
                                    .foregroundStyle(Theme.textSecondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        } else {
                            ForEach(recentClips) { clip in
                                recentRow(clip)
                            }
                        }
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 18) { secondaryLinks }
                            VStack(alignment: .leading, spacing: 2) { secondaryLinks }
                        }
                        .padding(.top, 4)
                    }
                    .padding(.horizontal, Theme.screenMargin)
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .navigationTitle("Add")
            .toolbar(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { linkFocused = false }
                }
            }
            .onChange(of: appState.selectedTab) { _, tab in
                if tab != .add { linkFocused = false }
            }
            .alert("Share from any app", isPresented: $showShareHelp) {
                Button("Got it", role: .cancel) {}
            } message: {
                Text("In Safari or any app, tap Share → PocketVoice. The article arrives ready — tap Listen.")
            }
        }
    }

    @ViewBuilder private var secondaryLinks: some View {
        secondaryLink("Feed / Podcast", icon: "antenna.radiowaves.left.and.right") { go(.feed) }
        secondaryLink("Clone a voice", icon: "person.wave.2.fill") {
            linkFocused = false
            appState.selectedTab = .clone
        }
        secondaryLink("Voices", icon: "person.2.wave.2.fill") {
            linkFocused = false
            appState.selectedTab = .voices
        }
    }

    @State private var addNotice: String?

    private var pasteLinkCard: some View {
        Card(style: .standard, padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Paste a link")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(Theme.textPrimary)
                HStack(spacing: 8) {
                    TextField("https://…", text: $linkText)
                        .focused($linkFocused)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .onSubmit { submitLink() }
                        .font(.subheadline)
                        .foregroundStyle(Theme.textPrimary)
                    Button("Paste") {
                        if let pasted = UIPasteboard.general.string,
                           !pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            linkText = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                            addNotice = nil
                        } else {
                            addNotice = "Clipboard is empty — copy a link first."
                        }
                    }
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Theme.textPrimary)
                    .padding(.horizontal, 14)
                    .frame(minHeight: Theme.minTouchTarget)
                    .background(Theme.surfaceColor, in: Capsule())
                    .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
                    .accessibilityLabel("Paste link from clipboard")
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 48)
                .background(Theme.elevatedColor,
                            in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))

                Button { submitLink() } label: {
                    Text("Extract article  →")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.backgroundColor)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 48)
                        .background(Theme.textPrimary, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel("Extract article from link")
                if let addNotice {
                    Text(addNotice)
                        .font(.caption)
                        .foregroundStyle(Theme.danger)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func submitLink() {
        let trimmed = linkText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            addNotice = "Paste a link first, then tap Extract article."
            linkFocused = true
            return
        }
        let candidate = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let url = URL(string: candidate), url.host != nil else {
            addNotice = "That doesn't look like a link. Check it and try again."
            linkFocused = true
            return
        }
        addNotice = nil
        linkFocused = false
        linkText = ""
        appState.pendingAddAction = .link(candidate)
        appState.selectedTab = .speak
    }

    private var tileGrid: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)],
                  spacing: 12) {
            tile(icon: "pencil", title: "Paste text", subtitle: "Type or paste") { go(.paste) }
            if DocumentScanView.isAvailable {
                tile(icon: "doc.viewfinder", title: "Scan page", subtitle: "Camera OCR") { go(.scan) }
            }
            tile(icon: "doc.text", title: "Import file", subtitle: "PDF · EPUB · TXT") { go(.file) }
            tile(icon: "square.and.arrow.up", title: "Share sheet", subtitle: "From any app") {
                showShareHelp = true
            }
        }
    }

    private func tile(icon: String, title: String, subtitle: String,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: icon)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Theme.accentColor)
                    .accessibilityHidden(true)
                Spacer(minLength: 10)
                Text(title)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(Theme.textPrimary)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 92, alignment: .leading)
            .background(Theme.surfaceColor,
                        in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.75))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel("\(title). \(subtitle)")
    }

    private func recentRow(_ clip: LibraryClip) -> some View {
        Button {
            linkFocused = false
            if clip.isDownloaded {
                if appState.player.playingKey != clip.id.uuidString {
                    appState.player.play(
                        url: appState.libraryStore.url(for: clip),
                        key: clip.id.uuidString,
                        title: clip.displayTitle,
                        subtitle: clip.voiceName,
                        startAt: clip.lastPosition,
                        text: clip.text,
                        preferredRate: clip.preferredRate,
                        paragraphTimings: clip.paragraphTimings)
                }
                appState.presentPlayer = true
            } else {
                appState.selectedTab = .library
            }
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(clip.displayTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    Text(recentMeta(clip))
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: clip.isDownloaded ? "play.fill" : "arrow.down.circle")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Theme.accentText)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 60)
            .background(Theme.surfaceColor,
                        in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.75))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel("\(clip.displayTitle), \(recentMeta(clip))")
        .accessibilityHint(clip.isDownloaded ? "Plays this clip" : "Opens Library to regenerate this clip")
    }

    private func recentMeta(_ clip: LibraryClip) -> String {
        var parts: [String] = []
        if let domain = PocketFormatters.cleanDomain(from: clip.sourceURL) {
            parts.append(domain)
        } else {
            parts.append(clip.voiceName)
        }
        if let duration = clip.durationSeconds {
            parts.append(PocketFormatters.time(duration))
        }
        parts.append(clip.isDownloaded ? "ready" : "not downloaded")
        return parts.joined(separator: " · ")
    }

    private func secondaryLink(_ title: String, icon: String,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.textSecondary)
                .frame(minHeight: Theme.minTouchTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func go(_ action: AppState.PendingAddAction) {
        linkFocused = false
        appState.pendingAddAction = action
        appState.selectedTab = .speak
    }
}

/// Stats, corrected mockup: streak ring, minutes/words, daily goal,
/// this-week bars — all from real listening data.
struct StatsView: View {
    @Environment(AppState.self) private var appState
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
                    VStack(alignment: .leading, spacing: 12) {
                        PageHeader(eyebrow: "PocketVoice · This week", title: "Stats",
                                   showAppearanceToggle: true)
                        streakCard
                        HStack(spacing: 12) {
                            metricCard(label: "Minutes",
                                       value: "\(Int(listenedMinutes.rounded())) min",
                                       detail: "listened in total")
                            metricCard(label: "Words in library",
                                       value: totalWords.formatted(),
                                       detail: "\(clips.count) saved \(clips.count == 1 ? "clip" : "clips")")
                        }
                        dailyGoalCard
                        weekCard
                        if clips.isEmpty && listenedMinutes < 0.5 && appState.listeningDays.isEmpty {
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
        Card(style: .standard, padding: 16) {
            HStack(spacing: 16) {
                ZStack {
                    Circle()
                        .stroke(Theme.elevatedColor, lineWidth: 7)
                    Circle()
                        .trim(from: 0, to: streak == 0 ? 0 : min(1, Double(streak) / 14))
                        .stroke(Theme.accentColor, style: StrokeStyle(lineWidth: 7, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    VStack(spacing: 0) {
                        Text("\(streak)")
                            .font(.system(size: 30, weight: .semibold, design: .serif))
                            .foregroundStyle(Theme.textPrimary)
                        Text("day streak")
                            .font(.caption2)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                .frame(width: 92, height: 92)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(streak) day streak")

                VStack(alignment: .leading, spacing: 4) {
                    Text(streak >= 3 ? "You're on fire" : streak > 0 ? "Keep it going" : "Start today")
                        .font(.system(.title3, design: .serif).weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                    Text(streak > 0 && listenedToday
                         ? "You've kept your streak alive today. Come back tomorrow for \(streak + 1) days."
                         : streak > 0
                            ? "Listen today to reach \(streak + 1) days."
                            : "Listen to anything today to start your streak.")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                    HStack(spacing: 4) {
                        ForEach(weekDays) { day in
                            ZStack {
                                Circle()
                                    .fill(day.listened ? Theme.accentColor : Theme.elevatedColor)
                                    .frame(width: 20, height: 20)
                                if day.listened {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(Theme.onAccent)
                                } else {
                                    Text(day.label)
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(Theme.textSecondary)
                                }
                            }
                            .overlay(Circle().strokeBorder(
                                day.isToday ? Theme.textPrimary : Color.clear, lineWidth: 1.25))
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(day.fullLabel)\(day.isToday ? ", today" : "")\(day.listened ? ", listened" : "")")
                        }
                    }
                    .padding(.top, 4)
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func metricCard(label: String, value: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
            Text(value)
                .font(.system(size: 26, weight: .semibold, design: .serif))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(detail)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Theme.accentText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Theme.surfaceColor,
                    in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
            .strokeBorder(Theme.hairline, lineWidth: 0.75))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label): \(value), \(detail)")
    }

    private var dailyGoalCard: some View {
        Card(style: .standard, padding: 16) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Daily goal")
                        .font(.system(.title3, design: .serif).weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                    Spacer()
                    Text("\(Int((goalFraction * 100).rounded()))%")
                        .font(.subheadline.weight(.bold).monospacedDigit())
                        .foregroundStyle(Theme.accentText)
                }
                PaperProgressBar(fraction: goalFraction, height: 5)
                Text(goalText)
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                Stepper(value: $dailyGoalMinutes, in: 5...120, step: 5) {
                    Text("Goal: \(dailyGoalMinutes) min a day")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                }
                .accessibilityLabel("Daily listening goal, \(dailyGoalMinutes) minutes")
            }
        }
    }

    private var goalText: String {
        let done = Int(todayMinutes.rounded())
        let remaining = max(0, dailyGoalMinutes - done)
        if remaining == 0 { return "\(done) of \(dailyGoalMinutes) min · goal reached" }
        return "\(done) of \(dailyGoalMinutes) min · \(remaining) min to go"
    }

    private var weekCard: some View {
        let maxMinutes = max(weekDays.map(\.minutes).max() ?? 0, 1)
        return Card(style: .standard, padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text("This week")
                        .font(.system(.title3, design: .serif).weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                    Spacer()
                    Text("\(durationText(weekMinutes * 60)) total")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                }
                HStack(alignment: .bottom, spacing: 10) {
                    ForEach(weekDays) { day in
                        VStack(spacing: 6) {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(day.minutes > 0 ? Theme.accentColor : Theme.elevatedColor)
                                .frame(height: day.minutes > 0
                                       ? max(10, 64 * CGFloat(day.minutes / maxMinutes)) : 4)
                                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(day.isToday ? Theme.textPrimary : Color.clear,
                                                  lineWidth: 1))
                            Text(day.label)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(day.isToday ? Theme.textPrimary : Theme.textSecondary)
                        }
                        .frame(maxWidth: .infinity)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(day.fullLabel)\(day.isToday ? ", today" : ""): \(Int(day.minutes.rounded())) minutes")
                    }
                }
                .frame(height: 92, alignment: .bottom)
            }
        }
    }

    private func durationText(_ seconds: Double) -> String {
        if seconds < 60 { return "\(Int(seconds.rounded()))s" }
        let minutes = Int((seconds / 60).rounded())
        if minutes < 60 { return "\(minutes)m" }
        return "\(minutes / 60)h \(minutes % 60)m"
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
    @State private var sampleTask: Task<Void, Never>?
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
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 6) {
                        Text("POCKETVOICE · WELCOME")
                            .font(.caption2.weight(.bold)).tracking(1.2)
                            .foregroundStyle(Theme.accentText)
                        Text("PocketVoice")
                            .font(Theme.titleFont(.largeTitle))
                            .foregroundStyle(Theme.textPrimary)
                        Text("Private on-device speech and voice cloning. "
                             + "Share an article, tap Listen, done.")
                            .font(.subheadline)
                            .foregroundStyle(Theme.textSecondary)
                        }
                        Spacer()
                        AppearanceToggleButton()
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
                        action: {
                            stopOnboardingSample()
                            onFinish()
                        }
                    )
                    .accessibilityLabel("Continue to PocketVoice")
                    Spacer(minLength: 12)
                }
                .padding(.horizontal, Theme.screenMargin)
            }
        }
        .onDisappear {
            stopOnboardingSample()
        }
    }

    private func stopOnboardingSample() {
        sampleTask?.cancel()
        sampleTask = nil
        sampleState = .idle
        if appState.player.playingKey == "onboarding-sample" {
            appState.player.stop(persistPosition: false)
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
                let voice = PresetVoices.defaultVoice
                let data = try await appState.engine.synthesize(
                    text: "Welcome to PocketVoice. Share any article, and I'll read it aloud — "
                        + "entirely on this phone, no account and no cloud.",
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
                                     title: "PocketVoice sample", subtitle: voice.name)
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
        Card(style: .standard) {
            VStack(alignment: .leading, spacing: 10) {
                if !appState.engine.isReady {
                    PaperSegmentedPicker(
                        options: [(value: TTSEngine.ModelPrecision.compact, title: "Compact ~550 MB", systemImage: String?.none),
                                  (value: TTSEngine.ModelPrecision.full, title: "Full ~767 MB", systemImage: String?.none)],
                        selection: Binding(
                            get: { appState.engine.precision },
                            set: { newValue in
                                guard newValue != appState.engine.precision else { return }
                                stopOnboardingSample()
                                downloadStartedAt = nil
                                Task { await appState.engine.setPrecision(newValue) }
                            }))
                    .disabled(appState.engine.modelState == .loading || appState.engine.modelState == .preparing)
                    Text("Compact (int8) is recommended — smaller download, less RAM.")
                        .font(.caption).foregroundStyle(Theme.textSecondary)
                }
                switch appState.engine.modelState {
                case .ready:
                    Label("On-device model ready", systemImage: "checkmark.circle.fill")
                        .font(.headline).foregroundStyle(Theme.accentText)
                    Text("Everything works offline now.")
                        .font(.subheadline).foregroundStyle(Theme.textSecondary)
                case .notPrepared:
                    Label("One-time model download", systemImage: "arrow.down.circle")
                        .font(.headline).foregroundStyle(Theme.textPrimary)
                    Text("Downloads once · \(appState.engine.precision.shortTitle) · over Wi-Fi, then runs completely offline.")
                        .font(.subheadline).foregroundStyle(Theme.textSecondary)
                    Button("Download now") { Task { await appState.engine.prepare() } }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.accentText)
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
                                    .foregroundStyle(Theme.accentText)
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
                        .foregroundStyle(Theme.accentText)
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
                                .foregroundStyle(Theme.accentText)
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
            .accessibilityElement(children: .contain)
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
            .accessibilityElement(children: .contain)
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
                            .foregroundStyle(Theme.accentText)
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
