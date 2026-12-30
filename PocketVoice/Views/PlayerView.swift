import AVFoundation
import AVKit
import SwiftUI

/// Paper Reader audio player opening at full height so artwork/live caption,
/// waveform scrubber, all 5 transport buttons, and the 4-item utility dock sit cleanly above the fold.
struct PlayerView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage("playerShowsRemaining") private var showRemainingTime = true
    @ScaledMetric(relativeTo: .title) private var artworkBaseSize: CGFloat = 158
    @State private var selectedDetent: PresentationDetent = .large
    @State private var scrubPosition: Double?
    @State private var scrubClipKey: String?
    @State private var showTranscript = false
    @State private var waveformBins: [Float] = []
    @State private var showQueueAndSleepSheet = false
    @State private var bookmarkNotice: String?
    @State private var bookmarkNoticeTask: Task<Void, Never>?
    @State private var lastAddedBookmark: (clipID: UUID, bookmarkID: UUID)?
    @State private var routeMonitor = AudioRouteMonitor()
    @State private var isSavingForBookmark = false
    @State private var showBookmarks = false
    @State private var showChapters = false
    @State private var showDocSearch = false
    @State private var docSearch = ""
    @State private var cachedClipID: UUID?
    @State private var cachedChapters: [ChapterMarker] = []
    @State private var cachedSearchQuery = ""
    @State private var cachedSearchHits: [(snippet: String, fraction: Double)] = []
    @FocusState private var isSearchFocused: Bool

    private let quickSpeeds: [Float] = [0.75, 1.0, 1.25, 1.5, 2.0]
    private let allSpeeds: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0, 3.5, 4.0]

    private var activeTranscript: String? {
        if let active = appState.player.activeText, !active.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return active
        }
        if let clipText = currentClip?.text, !clipText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return clipText
        }
        return nil
    }

    private var transcriptProgress: Double? {
        guard appState.player.duration.isFinite,
              appState.player.currentTime.isFinite,
              appState.player.duration > 0 else { return nil }
        return min(1, max(0, appState.player.currentTime / appState.player.duration))
    }

    /// Matches `VoiceAvatar(name:)` so the orb and avatar stay visually unified across the app.
    private var artworkSeed: String {
        appState.player.nowPlayingSubtitle ?? appState.player.nowPlayingTitle ?? "Pocket Reader"
    }

    private var currentClip: LibraryClip? {
        guard let key = appState.player.playingKey, let id = UUID(uuidString: key) else { return nil }
        return appState.libraryStore.clips.first { $0.id == id }
    }

    private var resolvedWaveformBins: [Float] {
        if waveformBins.count == 48 { return waveformBins }
        var seed: UInt64 = 1469598103934665603
        for b in artworkSeed.utf8 {
            seed ^= UInt64(b)
            seed &*= 1099511628211
        }
        return (0..<48).map { i in
            let wave = sin(Double(i) * 0.42 + Double(seed % 17))
            let pseudo = Double((seed &+ UInt64(i * 7919)) % 100) / 100.0
            let amp = 0.25 + 0.45 * abs(wave) + 0.25 * pseudo
            return Float(max(0.14, min(0.95, amp)))
        }
    }

    var body: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        NavigationStack {
            ZStack {
                AppBackground()
                if !reduceTransparency {
                    Circle()
                        .fill(Theme.orbGradient(seed: artworkSeed))
                        .frame(width: 280, height: 280)
                        .blur(radius: 78)
                        .opacity(colorScheme == .dark ? 0.24 : 0.14)
                        .offset(y: -180)
                        .allowsHitTesting(false)
                }

                ScrollView {
                    VStack(spacing: showTranscript ? 14 : 18) {
                        if activeTranscript != nil {
                            HStack {
                                Spacer()
                                Button {
                                    showTranscript.toggle()
                                } label: {
                                    Label(showTranscript ? "Show audio" : "Show page",
                                          systemImage: showTranscript ? "waveform" : "book.pages")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Theme.textPrimary)
                                        .padding(.horizontal, 12)
                                        .frame(minHeight: 36)
                                        .background(Theme.surfaceColor, in: Capsule())
                                        .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Switch between Audio player and Page transcript")
                            }
                        }

                        if showTranscript, let transcript = activeTranscript {
                            compactTranscriptHeader
                            Card(style: .hero, padding: 14) {
                                TranscriptHighlightView(
                                    text: transcript,
                                    progress: transcriptProgress,
                                    paragraphTimings: appState.player.activeParagraphTimings,
                                    compact: false,
                                    maxHeight: 370,
                                    showsFontControls: true,
                                    onTapSentence: { fraction in
                                        appState.player.seek(to: fraction * appState.player.duration)
                                    }
                                )
                            }
                        } else {
                            VStack(spacing: 16) {
                                artwork
                                titles
                                if let transcript = activeTranscript {
                                    LiveCaptionTicker(
                                        text: transcript,
                                        progress: transcriptProgress,
                                        paragraphTimings: appState.player.activeParagraphTimings
                                    ) {
                                        selectedDetent = .large
                                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                                            showTranscript = true
                                        }
                                    }
                                }
                            }
                        }

                        scrubber(accent: accent)
                        transportControls(accent: accent)
                        utilityDock(accent: accent)

                        if let bookmarkNotice {
                            HStack(spacing: 10) {
                                Label(bookmarkNotice, systemImage: "checkmark.circle.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Theme.success(for: colorScheme))
                                if let added = lastAddedBookmark,
                                   let clip = appState.libraryStore.clip(withID: added.clipID) {
                                    Button("Undo") {
                                        appState.libraryStore.removeBookmark(clip, bookmarkID: added.bookmarkID)
                                        bookmarkNoticeTask?.cancel()
                                        lastAddedBookmark = nil
                                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                                            self.bookmarkNotice = nil
                                        }
                                    }
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(Theme.accentText)
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                Theme.success(for: colorScheme).opacity(colorScheme == .dark ? 0.16 : 0.10),
                                in: Capsule()
                            )
                            .transition(.opacity.combined(with: .scale(scale: 0.94)))
                        }

                        if !appState.player.queue.isEmpty {
                            queueSection(accent: accent)
                        }
                        if let clip = currentClip {
                            navigationSection(clip, accent: accent)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
                    .padding(.bottom, 26)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .navigationTitle("Now Playing")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let url = appState.player.currentURL {
                    ToolbarItem(placement: .topBarLeading) {
                        ShareLink(item: url) {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .accessibilityLabel("Share audio")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { isSearchFocused = false }
                }
            }
            .task(id: appState.player.currentURL) {
                guard let url = appState.player.currentURL else {
                    waveformBins = []
                    return
                }
                let envelope = await Task.detached(priority: .utility) {
                    CloneSafety.waveformEnvelope(url: url, bins: 48)
                }.value
                if !Task.isCancelled {
                    waveformBins = envelope
                }
            }
            .sheet(isPresented: $showQueueAndSleepSheet) {
                queueAndSleepSheet(accent: accent)
            }
            .onChange(of: appState.player.isPlaying) { _, playing in
                guard appState.player.playingKey != nil else { return }
                AccessibilityAnnouncer.announce(playing ? "Playing" : "Paused")
            }
            .onChange(of: appState.player.playingKey) { _, newKey in
                scrubPosition = nil
                scrubClipKey = nil
                docSearch = ""
                refreshNavigationCache()
                if newKey == nil {
                    dismiss()
                }
            }
            .onChange(of: docSearch) { _, _ in
                refreshSearchCache()
            }
            .onAppear {
                if appState.player.playingKey == nil {
                    dismiss()
                    return
                }
                refreshNavigationCache()
            }
            .onDisappear {
                bookmarkNoticeTask?.cancel()
            }
        }
        .presentationDetents([.large], selection: $selectedDetent)
        .paperSheet()
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(28)
    }

    private func refreshNavigationCache() {
        guard let clip = currentClip else {
            cachedClipID = nil
            cachedChapters = []
            cachedSearchQuery = ""
            cachedSearchHits = []
            return
        }
        if cachedClipID != clip.id {
            cachedClipID = clip.id
            cachedChapters = DocumentNavigation.chapters(in: clip.text)
            cachedSearchQuery = ""
            cachedSearchHits = []
        }
        refreshSearchCache()
    }

    private func refreshSearchCache() {
        guard let clip = currentClip else {
            cachedSearchQuery = ""
            cachedSearchHits = []
            return
        }
        if cachedSearchQuery != docSearch {
            cachedSearchQuery = docSearch
            cachedSearchHits = DocumentNavigation.search(docSearch, in: clip.text)
        }
    }

    private func addQuickBookmark(_ clip: LibraryClip, position: Double? = nil) {
        let pos = position ?? appState.player.currentTime
        let existingIDs = Set((appState.libraryStore.clip(withID: clip.id)?.bookmarks ?? []).map(\.id))
        appState.libraryStore.addBookmark(clip, position: pos, label: "Bookmark")
        let updatedBookmarks = appState.libraryStore.clip(withID: clip.id)?.bookmarks ?? []
        if let created = updatedBookmarks.first(where: { !existingIDs.contains($0.id) }) {
            lastAddedBookmark = (clipID: clip.id, bookmarkID: created.id)
        } else {
            lastAddedBookmark = nil
        }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            bookmarkNotice = "Saved at \(PocketFormatters.time(pos))"
        }
        bookmarkNoticeTask?.cancel()
        bookmarkNoticeTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    bookmarkNotice = nil
                    lastAddedBookmark = nil
                }
            }
        }
    }

    // MARK: - Header & Artwork

    private var compactTranscriptHeader: some View {
        HStack(spacing: 12) {
            VoiceAvatar(name: artworkSeed, size: 38)
            VStack(alignment: .leading, spacing: 2) {
                Text(appState.player.nowPlayingTitle ?? "Nothing playing")
                    .font(.system(.subheadline, design: .serif).weight(.bold))
                    .lineLimit(1)
                HStack(spacing: 6) {
                    if let subtitle = appState.player.nowPlayingSubtitle {
                        Text(subtitle)
                            .lineLimit(1)
                    }
                    if abs(appState.player.playbackRate - 1.0) > 0.01 {
                        Text("· \(PocketFormatters.speed(appState.player.playbackRate))")
                            .monospacedDigit()
                    }
                }
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 4)
            Button {
                appState.switchPlayerToLiveReader()
            } label: {
                Label("Full Page", systemImage: "arrow.up.left.and.arrow.down.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Theme.accentText)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 34)
                    .background(Theme.elevatedColor, in: Capsule())
                    .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Expand into full-screen Live Reader")
        }
        .padding(.horizontal, 4)
    }

    private var artwork: some View {
        let clipTitle = appState.player.nowPlayingTitle ?? "Pocket Reader"
        let isM4A = currentClip?.filename.lowercased().hasSuffix(".m4a") == true
        let badge = currentClip != nil ? (isM4A ? "OFFLINE M4A" : "OFFLINE WAV") : "AUDIO"
        let progress: Double? = appState.player.duration > 0
            ? min(1, max(0, appState.player.currentTime / appState.player.duration))
            : nil
        let isPlaying = appState.player.isPlaying

        return BookCoverArtwork(
            title: clipTitle,
            badge: badge,
            width: 146,
            height: 192,
            cornerRadius: 16,
            progress: progress,
            image: currentClip.flatMap { CoverArt.image(for: $0) }
        )
        .shadow(
            color: Color.black.opacity(colorScheme == .dark ? 0.36 : 0.14),
            radius: isPlaying ? 20 : 12,
            x: 0,
            y: isPlaying ? 10 : 6
        )
        .scaleEffect(reduceMotion ? 1.0 : (isPlaying ? 1.0 : 0.96))
        .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.78), value: isPlaying)
        .padding(.vertical, 4)
        .accessibilityHidden(true)
    }

    private var titles: some View {
        VStack(spacing: 6) {
            Text(appState.player.nowPlayingTitle ?? "Nothing playing")
                .font(.system(.title3, design: .serif).weight(.bold))
                .foregroundStyle(Theme.textPrimary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                if let subtitle = appState.player.nowPlayingSubtitle {
                    Text(subtitle)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Theme.textSecondary)
                }
                if abs(appState.player.playbackRate - 1.0) > 0.01 {
                    StatusPill(title: PocketFormatters.speed(appState.player.playbackRate))
                }
                if appState.player.isSleepTimerActive {
                    StatusPill(title: sleepLabel, systemImage: "moon.zzz.fill")
                }
            }
            if let clip = currentClip, !clip.voiceName.isEmpty {
                Menu {
                    Button {
                        appState.switchPlayerToLiveReader()
                    } label: {
                        Label("Switch voice in Live Reader", systemImage: "person.wave.2")
                    }
                    Text("Saved M4A clips keep their recorded voice. Open Live Reader to switch voices instantly.")
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "waveform")
                            .font(.caption2)
                        Text("\(clip.voiceName) · Saved")
                            .font(.caption2.weight(.medium))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                    }
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Theme.elevatedColor, in: Capsule())
                    .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.6))
                }
                .accessibilityLabel("Recorded with \(clip.voiceName). Tap for voice switching options")
            }
        }
    }

    // MARK: - Waveform Scrubber & Transport

    private func scrubber(accent: Color) -> some View {
        let total = max(appState.player.duration.isFinite ? appState.player.duration : 0, 0)
        let shownTime = min(max(scrubPosition ?? appState.player.currentTime, 0), max(total, 0))
        let rawRemaining = max(0, total - shownTime)
        let rate = max(0.5, Double(appState.player.playbackRate))
        let scaledRemaining = rawRemaining / rate
        let fraction = total > 0 ? min(1, max(0, shownTime / total)) : 0
        return VStack(spacing: 6) {
            PlayerWaveformScrubberView(
                bins: resolvedWaveformBins,
                fraction: fraction,
                accent: accent,
                onChanged: { newFrac in
                    if scrubClipKey == nil {
                        scrubClipKey = appState.player.playingKey
                    }
                    scrubPosition = newFrac * max(total, 0)
                },
                onEnded: { newFrac in
                    if scrubClipKey == appState.player.playingKey, total > 0 {
                        appState.player.seek(to: newFrac * total)
                    }
                    scrubPosition = nil
                    scrubClipKey = nil
                }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Playback position")
            .accessibilityValue("\(PocketFormatters.time(shownTime)) of \(PocketFormatters.time(total)), \(PocketFormatters.time(scaledRemaining)) remaining")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: appState.player.skip(by: 15)
                case .decrement: appState.player.skip(by: -15)
                @unknown default: break
                }
            }
            HStack {
                Text(PocketFormatters.time(shownTime))
                Spacer()
                Button {
                    showRemainingTime.toggle()
                } label: {
                    let remText = abs(rate - 1.0) > 0.01
                        ? "−\(PocketFormatters.time(scaledRemaining)) at \(PocketFormatters.speed(appState.player.playbackRate))"
                        : "−\(PocketFormatters.time(scaledRemaining))"
                    Text(showRemainingTime ? remText : PocketFormatters.time(total))
                        .frame(minWidth: Theme.minTouchTarget, minHeight: 34, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(showRemainingTime ? "Time remaining \(PocketFormatters.time(scaledRemaining))" : "Total duration \(PocketFormatters.time(total))")
                .accessibilityHint("Tap to toggle between remaining and total time")
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(Theme.textSecondary)
        }
    }

    private func transportControls(accent: Color) -> some View {
        HStack(spacing: 0) {
            Button {
                appState.player.previousSentence()
            } label: {
                Image(systemName: "backward.end.fill")
                    .font(.title3)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Previous sentence")

            Button {
                appState.player.skip(by: -15)
            } label: {
                Image(systemName: "gobackward.15")
                    .font(.system(size: 26, weight: .medium))
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Skip back 15 seconds")

            Button {
                if appState.player.isPlaying {
                    appState.player.pause()
                } else {
                    appState.player.resume()
                }
            } label: {
                ZStack {
                    Circle()
                        .fill(Theme.gradient(for: colorScheme))
                        .frame(width: 72, height: 72)

                    Image(systemName: appState.player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title.weight(.bold))
                        .foregroundStyle(Theme.palette.primaryButtonForeground(for: colorScheme))
                        .offset(x: appState.player.isPlaying ? 0 : 2)
                }
                .padding(.horizontal, 8)
            }
            .buttonStyle(PressableButtonStyle())
            .sensoryFeedback(.impact(weight: .medium), trigger: appState.player.isPlaying)
            .accessibilityLabel(appState.player.isPlaying ? "Pause" : "Play")

            Button {
                appState.player.skip(by: 15)
            } label: {
                Image(systemName: "goforward.15")
                    .font(.system(size: 26, weight: .medium))
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Skip forward 15 seconds")

            Button {
                appState.player.nextSentence()
            } label: {
                Image(systemName: "forward.end.fill")
                    .font(.title3)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Next sentence")
        }
        .foregroundStyle(Theme.textPrimary)
    }

    // MARK: - Equal-Weight 5-Item Utility Dock

    private func utilityDock(accent: Color) -> some View {
        let speedActive = abs(appState.player.playbackRate - 1.0) > 0.01
        let sleepActive = appState.player.isSleepTimerActive
        let queueActive = !appState.player.queue.isEmpty
        let airPlayActive = routeMonitor.isExternalOutputActive
        let tileShape = RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)

        return HStack(spacing: 6) {
            Menu {
                Section("Quick presets") {
                    ForEach(quickSpeeds, id: \.self) { speed in
                        speedOptionButton(speed)
                    }
                }
                Menu("All speeds (0.5× – 4×)") {
                    ForEach(allSpeeds, id: \.self) { speed in
                        speedOptionButton(speed)
                    }
                }
            } label: {
                dockTileLabel(
                    title: PocketFormatters.speed(appState.player.playbackRate),
                    systemImage: "gauge.with.dots.needle.50percent",
                    isActive: speedActive,
                    accent: accent,
                    shape: tileShape
                )
            }
            .accessibilityLabel("Playback speed \(PocketFormatters.speed(appState.player.playbackRate))")

            Button {
                showQueueAndSleepSheet = true
            } label: {
                dockTileLabel(
                    title: queueActive ? "Queue (\(appState.player.queue.count))" : "Queue",
                    systemImage: "list.bullet",
                    isActive: queueActive,
                    accent: accent,
                    shape: tileShape
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(queueActive ? "Up Next queue, \(appState.player.queue.count) items" : "Up Next queue")

            Button {
                showQueueAndSleepSheet = true
            } label: {
                dockTileLabel(
                    title: sleepActive ? sleepLabel : "Sleep",
                    systemImage: sleepActive ? "moon.zzz.fill" : "moon.zzz",
                    isActive: sleepActive,
                    accent: accent,
                    shape: tileShape
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(sleepActive ? "Sleep timer, \(sleepLabel)" : "Sleep timer")

            let canSaveAndMark = currentClip == nil && appState.player.playingKey == "speak-preview" && appState.onSaveActiveSpeak != nil
            Button {
                if let clip = currentClip {
                    addQuickBookmark(clip)
                } else if canSaveAndMark, !isSavingForBookmark, let saveAction = appState.onSaveActiveSpeak {
                    let capturedTime = appState.player.currentTime
                    isSavingForBookmark = true
                    Task { @MainActor in
                        defer { isSavingForBookmark = false }
                        if let saved = await saveAction() {
                            addQuickBookmark(saved, position: capturedTime)
                        }
                    }
                }
            } label: {
                if isSavingForBookmark {
                    VStack(spacing: 4) {
                        ProgressView().controlSize(.small)
                        Text("Saving")
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(Theme.accentText)
                    .frame(maxWidth: .infinity, minHeight: 54)
                    .background(Theme.palette.surface(for: .standard, scheme: colorScheme), in: tileShape)
                    .overlay(tileShape.strokeBorder(Theme.hairlineBorder(for: .standard, scheme: colorScheme), lineWidth: 0.7))
                } else {
                    dockTileLabel(
                        title: canSaveAndMark ? "Save" : "Mark",
                        systemImage: currentClip != nil && !(currentClip?.bookmarks.isEmpty ?? true) ? "bookmark.fill" : "bookmark",
                        isActive: false,
                        accent: accent,
                        shape: tileShape
                    )
                    .opacity(currentClip == nil && !canSaveAndMark ? 0.45 : 1)
                }
            }
            .disabled((currentClip == nil && !canSaveAndMark) || isSavingForBookmark)
            .sensoryFeedback(.success, trigger: currentClip?.bookmarks.count ?? 0)
            .accessibilityLabel(
                currentClip != nil
                    ? "Add bookmark at \(PocketFormatters.time(appState.player.currentTime))"
                    : (canSaveAndMark ? "Save clip to Library and bookmark at \(PocketFormatters.time(appState.player.currentTime))" : "Bookmark (save clip to Library first)")
            )

            VStack(spacing: 3) {
                AirPlayButton(accentColor: UIColor(airPlayActive ? accent : Theme.textSecondary))
                    .frame(width: Theme.minTouchTarget, height: 28)
                Text("AirPlay")
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
                    .foregroundStyle(airPlayActive ? accent : Theme.textPrimary)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, minHeight: 54)
            .background(
                airPlayActive
                    ? accent.opacity(colorScheme == .dark ? 0.20 : 0.12)
                    : Theme.surfaceColor,
                in: tileShape
            )
            .overlay(
                tileShape.strokeBorder(
                    airPlayActive ? AnyShapeStyle(accent.opacity(0.35)) : AnyShapeStyle(Theme.hairline),
                    lineWidth: 0.75
                )
            )
            .accessibilityElement(children: .contain)
            .accessibilityLabel(airPlayActive ? "AirPlay audio output, connected" : "AirPlay audio output")
        }
    }

    private func dockTileLabel(
        title: String,
        systemImage: String,
        isActive: Bool,
        accent: Color,
        shape: RoundedRectangle
    ) -> some View {
        VStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.subheadline.weight(.semibold))
            Text(title)
                .font(.caption2.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.82)
        }
        .foregroundStyle(isActive ? accent : .primary)
        .frame(maxWidth: .infinity, minHeight: 54)
        .background(
            isActive
                ? accent.opacity(colorScheme == .dark ? 0.20 : 0.12)
                : Theme.palette.surface(for: .standard, scheme: colorScheme),
            in: shape
        )
        .overlay(
            shape.strokeBorder(
                isActive
                    ? AnyShapeStyle(accent.opacity(0.35))
                    : AnyShapeStyle(Theme.hairlineBorder(for: .standard, scheme: colorScheme)),
                lineWidth: 0.7
            )
        )
    }

    private func speedOptionButton(_ speed: Float) -> some View {
        Button {
            appState.player.playbackRate = speed
            if let key = appState.player.playingKey, let clipID = UUID(uuidString: key) {
                appState.libraryStore.setPreferredRate(clipID: clipID, rate: speed)
            }
        } label: {
            if abs(appState.player.playbackRate - speed) < 0.01 {
                Label(PocketFormatters.speed(speed), systemImage: "checkmark")
            } else {
                Text(PocketFormatters.speed(speed))
            }
        }
    }

    // MARK: - Up Next & Sleep Timer Sheet

    private func queueAndSleepSheet(accent: Color) -> some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Card(style: .standard, padding: 16) {
                            VStack(alignment: .leading, spacing: 12) {
                                HStack {
                                    Label("Sleep timer", systemImage: "moon.zzz.fill")
                                        .font(.system(.title3, design: .serif).weight(.semibold))
                                        .foregroundStyle(Theme.textPrimary)
                                    Spacer()
                                    if appState.player.isSleepTimerActive {
                                        StatusPill(title: sleepLabel, systemImage: "timer", tint: accent)
                                    }
                                }
                                let options: [Int?] = [nil, 5, 10, 15, 30, 45, 60]
                                let activeMinutes: Int? = {
                                    guard let ends = appState.player.sleepTimerEndsAt else { return nil }
                                    let remainingMins = ends.timeIntervalSinceNow / 60
                                    return [5, 10, 15, 30, 45, 60].min(by: { abs(Double($0) - remainingMins) < abs(Double($1) - remainingMins) })
                                }()
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 68), spacing: 8)], spacing: 8) {
                                    ForEach(Array(options.enumerated()), id: \.offset) { _, mins in
                                        let isSelected = (mins == nil && !appState.player.isSleepTimerActive)
                                            || (mins != nil && !appState.player.sleepAtEndOfClip && activeMinutes == mins)
                                        Button {
                                            appState.player.setSleepTimer(minutes: mins)
                                            if let mins {
                                                AccessibilityAnnouncer.announce("Sleep timer set for \(mins) minutes")
                                            } else {
                                                AccessibilityAnnouncer.announce("Sleep timer off")
                                            }
                                        } label: {
                                            Text(mins.map { "\($0)m" } ?? "Off")
                                                .font(.caption.weight(.semibold).monospacedDigit())
                                                .foregroundStyle(isSelected ? Theme.onAccent : Theme.textPrimary)
                                                .frame(maxWidth: .infinity, minHeight: 38)
                                                .background(isSelected ? accent : Theme.elevatedColor, in: Capsule())
                                                .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                Button {
                                    let nextState = !appState.player.sleepAtEndOfClip
                                    appState.player.setSleepAtEndOfClip(nextState)
                                    AccessibilityAnnouncer.announce(nextState ? "Sleep timer set for end of clip" : "Sleep timer off")
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: appState.player.sleepAtEndOfClip ? "checkmark.circle.fill" : "stop.circle")
                                            .font(.caption.weight(.semibold))
                                        Text("End of chapter / clip")
                                            .font(.caption.weight(.semibold))
                                    }
                                    .foregroundStyle(appState.player.sleepAtEndOfClip ? Theme.onAccent : Theme.textPrimary)
                                    .frame(maxWidth: .infinity, minHeight: 40)
                                    .background(appState.player.sleepAtEndOfClip ? accent : Theme.elevatedColor, in: Capsule())
                                    .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        Card(style: .standard, padding: 16) {
                            VStack(alignment: .leading, spacing: 12) {
                                HStack {
                                    Text("Up Next (\(appState.player.queue.count))")
                                        .font(.system(.title3, design: .serif).weight(.semibold))
                                        .foregroundStyle(Theme.textPrimary)
                                    Spacer()
                                    if !appState.player.queue.isEmpty {
                                        Button("Clear") {
                                            appState.player.clearQueue()
                                        }
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Theme.danger)
                                    }
                                }
                                if appState.player.queue.isEmpty {
                                    Text("Queue clips from your Library to play back-to-back.")
                                        .font(.subheadline)
                                        .foregroundStyle(Theme.textSecondary)
                                } else {
                                    ForEach(Array(appState.player.queue.enumerated()), id: \.element.id) { idx, item in
                                        HStack(spacing: 8) {
                                            Button {
                                                appState.player.jumpToQueueItem(item)
                                            } label: {
                                                HStack(spacing: 10) {
                                                    Image(systemName: "play.circle.fill")
                                                        .foregroundStyle(accent)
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
                                                    Spacer(minLength: 0)
                                                }
                                                .contentShape(Rectangle())
                                            }
                                            .buttonStyle(.plain)

                                            Button {
                                                appState.player.moveQueueItem(fromOffsets: IndexSet(integer: idx), toOffset: max(0, idx - 1))
                                            } label: {
                                                Image(systemName: "chevron.up")
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(idx == 0 ? Theme.textSecondary.opacity(0.35) : Theme.textSecondary)
                                                    .frame(width: 30, height: 36)
                                            }
                                            .buttonStyle(.plain)
                                            .disabled(idx == 0)

                                            Button {
                                                appState.player.moveQueueItem(fromOffsets: IndexSet(integer: idx), toOffset: min(appState.player.queue.count, idx + 2))
                                            } label: {
                                                Image(systemName: "chevron.down")
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(idx == appState.player.queue.count - 1 ? Theme.textSecondary.opacity(0.35) : Theme.textSecondary)
                                                    .frame(width: 30, height: 36)
                                            }
                                            .buttonStyle(.plain)
                                            .disabled(idx == appState.player.queue.count - 1)

                                            Button {
                                                appState.player.removeFromQueue(item)
                                            } label: {
                                                Image(systemName: "xmark.circle.fill")
                                                    .foregroundStyle(Theme.textSecondary)
                                                    .frame(width: 32, height: 36)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .padding(Theme.screenMargin)
                }
            }
            .navigationTitle("Up Next & Sleep")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showQueueAndSleepSheet = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .paperSheet()
        .presentationDragIndicator(.visible)
    }

    // MARK: - Queue & Document Navigation

    private func navigationSection(_ clip: LibraryClip, accent: Color) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                SectionTitle(title: "Chapters, bookmarks & search")

                if !clip.bookmarks.isEmpty {
                    DisclosureGroup("Bookmarks (\(clip.bookmarks.count))", isExpanded: $showBookmarks) {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(clip.bookmarks) { mark in
                                HStack {
                                    Button {
                                        appState.player.seek(to: mark.positionSeconds)
                                    } label: {
                                        Label("\(mark.label) · \(PocketFormatters.time(mark.positionSeconds))", systemImage: "bookmark.fill")
                                            .font(.subheadline)
                                            .foregroundStyle(Theme.textPrimary)
                                    }
                                    Spacer()
                                    Button {
                                        appState.libraryStore.removeBookmark(clip, bookmarkID: mark.id)
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.caption)
                                            .foregroundStyle(Theme.textSecondary)
                                            .frame(minWidth: Theme.minTouchTarget, minHeight: Theme.minTouchTarget)
                                            .contentShape(Rectangle())
                                    }
                                    .accessibilityLabel("Delete bookmark")
                                }
                            }
                        }
                        .padding(.top, 6)
                    }
                    .tint(accent)
                }

                if !cachedChapters.isEmpty {
                    DisclosureGroup("Chapters (\(cachedChapters.count))", isExpanded: $showChapters) {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(cachedChapters) { chapter in
                                Button {
                                    appState.player.seek(to: chapter.fraction * appState.player.duration)
                                } label: {
                                    Label(chapter.title, systemImage: "list.bullet.rectangle")
                                        .font(.subheadline)
                                        .foregroundStyle(Theme.textPrimary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .padding(.top, 6)
                    }
                    .tint(accent)
                }

                DisclosureGroup("Search in document", isExpanded: $showDocSearch) {
                    VStack(alignment: .leading, spacing: 8) {
                        TextField("Find word or phrase", text: $docSearch)
                            .focused($isSearchFocused)
                            .accessibilityLabel("Find word or phrase")
                            .paperField()
                        ForEach(Array(cachedSearchHits.enumerated()), id: \.offset) { _, hit in
                            Button {
                                appState.player.seek(to: hit.fraction * appState.player.duration)
                            } label: {
                                Text(hit.snippet)
                                    .font(.caption)
                                    .foregroundStyle(Theme.textSecondary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                            }
                        }
                    }
                    .padding(.top, 6)
                }
                .tint(accent)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func queueSection(accent: Color) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    SectionTitle(title: "Up next")
                    Spacer()
                    Button("Manage") {
                        showQueueAndSleepSheet = true
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(accent)
                }
                ForEach(Array(appState.player.queue.prefix(4).enumerated()), id: \.element.id) { index, item in
                    HStack(spacing: 10) {
                        Button {
                            appState.player.jumpToQueueItem(item)
                        } label: {
                            HStack(spacing: 10) {
                                Text("\(index + 1)")
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(Theme.textSecondary)
                                    .frame(width: 18, alignment: .leading)
                                Text(item.title)
                                    .font(.subheadline)
                                    .foregroundStyle(Theme.textPrimary)
                                    .lineLimit(1)
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Button {
                            appState.player.removeFromQueue(item)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(Theme.textSecondary)
                                .frame(minWidth: Theme.minTouchTarget, minHeight: Theme.minTouchTarget)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Remove \(item.title) from queue")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var sleepLabel: String {
        if appState.player.sleepAtEndOfClip {
            return "End of clip"
        }
        if let ends = appState.player.sleepTimerEndsAt {
            let seconds = ends.timeIntervalSinceNow
            if seconds <= 0 { return "0:00" }
            return PocketFormatters.time(seconds)
        }
        return "Sleep"
    }
}

/// Interactive 48-bar waveform scrubber for PlayerView.
private struct PlayerWaveformScrubberView: View {
    var bins: [Float]
    var fraction: Double
    var accent: Color
    var onChanged: (Double) -> Void
    var onEnded: (Double) -> Void

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let count = max(1, bins.count)
            HStack(alignment: .center, spacing: 2.5) {
                ForEach(Array(bins.enumerated()), id: \.offset) { idx, amp in
                    let barFrac = (Double(idx) + 0.5) / Double(count)
                    Capsule()
                        .fill(barFrac <= fraction ? accent : Theme.textSecondary.opacity(0.28))
                        .frame(maxWidth: .infinity)
                        .frame(height: max(6, CGFloat(amp) * 40))
                }
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let frac = max(0, min(1, Double(value.location.x / width)))
                        onChanged(frac)
                    }
                    .onEnded { value in
                        let frac = max(0, min(1, Double(value.location.x / width)))
                        onEnded(frac)
                    }
            )
        }
        .frame(height: 44)
    }
}

/// System AirPlay route picker that tracks the active Studio Palette live.
struct AirPlayButton: UIViewRepresentable {
    var accentColor: UIColor

    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = accentColor
        view.activeTintColor = accentColor
        view.prioritizesVideoDevices = false
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.tintColor = accentColor
        uiView.activeTintColor = accentColor
    }
}

/// Tracks whether audio is currently routed to an external output (AirPlay,
/// Bluetooth, headphones, CarPlay, USB, etc.) so AirPlay controls can tint active.
@Observable
@MainActor
final class AudioRouteMonitor {
    private(set) var isExternalOutputActive = false
    private(set) var routeName: String?
    @ObservationIgnored private var observer: NSObjectProtocol?

    init() {
        refresh()
        observer = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        }
    }

    deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func refresh() {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        if let external = outputs.first(where: { $0.portType != .builtInSpeaker && $0.portType != .builtInReceiver }) {
            isExternalOutputActive = true
            routeName = external.portName
        } else {
            isExternalOutputActive = false
            routeName = nil
        }
    }
}
