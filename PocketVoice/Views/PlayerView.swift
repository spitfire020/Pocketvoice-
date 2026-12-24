import AVFoundation
import AVKit
import SwiftUI

/// Redesigned studio audio player opening at full height so artwork/live caption,
/// scrubber, all 5 transport buttons, and the 4-item utility dock sit cleanly above the fold.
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
    @State private var bookmarkNotice: String?
    @State private var bookmarkNoticeTask: Task<Void, Never>?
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
        appState.player.nowPlayingSubtitle ?? appState.player.nowPlayingTitle ?? "PocketVoice"
    }

    private var currentClip: LibraryClip? {
        guard let key = appState.player.playingKey, let id = UUID(uuidString: key) else { return nil }
        return appState.libraryStore.clips.first { $0.id == id }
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
                            Picker("Player view", selection: $showTranscript) {
                                Text("Controls").tag(false)
                                Text("Transcript").tag(true)
                            }
                            .pickerStyle(.segmented)
                            .sensoryFeedback(.selection, trigger: showTranscript)
                            .accessibilityLabel("Switch between controls and live transcript")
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
                                        let target = fraction * appState.player.duration
                                        appState.player.seek(to: target)
                                        if !appState.player.isPlaying {
                                            appState.player.resume()
                                        }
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
                            Label(bookmarkNotice, systemImage: "checkmark.circle.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Theme.success(for: colorScheme))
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
                refreshNavigationCache()
            }
            .onDisappear {
                bookmarkNoticeTask?.cancel()
            }
        }
        .presentationDetents([.medium, .large], selection: $selectedDetent)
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
        appState.libraryStore.addBookmark(clip, position: pos, label: "Bookmark")
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            bookmarkNotice = "Saved bookmark at \(PocketFormatters.time(pos))"
        }
        bookmarkNoticeTask?.cancel()
        bookmarkNoticeTask = Task {
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    bookmarkNotice = nil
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
                    .font(.system(.subheadline, design: .rounded).weight(.bold))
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
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            WaveformView(isActive: appState.player.isPlaying, barCount: 8, maxHeight: 24)
                .frame(width: 45, height: 24)
                .clipped()
        }
        .padding(.horizontal, 4)
    }

    private var artwork: some View {
        let initials = artworkSeed
            .split(separator: " ").prefix(2).compactMap { $0.first }.map(String.init).joined().uppercased()
        let size = min(max(artworkBaseSize, 132), 178)
        let ringSize = size + 22
        let isPlaying = appState.player.isPlaying

        return ZStack {
            Circle()
                .strokeBorder(
                    Theme.orbGradient(seed: artworkSeed),
                    lineWidth: 2
                )
                .opacity(isPlaying ? 0.36 : 0.14)
                .frame(width: ringSize, height: ringSize)
                .scaleEffect(reduceMotion ? 1.0 : (isPlaying ? 1.03 : 0.96))
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.45), value: isPlaying)

            Circle()
                .fill(Theme.orbGradient(seed: artworkSeed))
                .frame(width: size, height: size)
                .overlay(
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [Color.white.opacity(0.32), .clear],
                                center: .topLeading,
                                startRadius: 4,
                                endRadius: size * 0.78
                            )
                        )
                )
                .overlay(
                    Circle()
                        .strokeBorder(Color.white.opacity(0.28), lineWidth: 1.0)
                )
                .shadow(
                    color: Color.black.opacity(colorScheme == .dark ? 0.42 : 0.18),
                    radius: isPlaying ? 24 : 16,
                    x: 0,
                    y: isPlaying ? 12 : 8
                )
                .scaleEffect(reduceMotion ? 1.0 : (isPlaying ? 1.0 : 0.94))
                .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.76), value: isPlaying)

            VStack(spacing: 10) {
                Text(initials.isEmpty ? "PV" : initials)
                    .font(.system(size: size * 0.28, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                WaveformView(isActive: isPlaying, color: .white, barCount: 14, maxHeight: 28)
                    .frame(width: 81, height: 28)
                    .clipped()
            }
        }
        .padding(.vertical, 2)
        .accessibilityHidden(true)
    }

    private var titles: some View {
        VStack(spacing: 6) {
            Text(appState.player.nowPlayingTitle ?? "Nothing playing")
                .font(.system(.title3, design: .rounded).weight(.bold))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                if let subtitle = appState.player.nowPlayingSubtitle {
                    Text(subtitle)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                if abs(appState.player.playbackRate - 1.0) > 0.01 {
                    StatusPill(title: PocketFormatters.speed(appState.player.playbackRate))
                }
                if appState.player.sleepTimerEndsAt != nil {
                    StatusPill(title: sleepLabel, systemImage: "moon.zzz.fill")
                }
            }
        }
    }

    // MARK: - Scrubber & Transport

    private func scrubber(accent: Color) -> some View {
        let shownTime = scrubPosition ?? appState.player.currentTime
        let total = max(appState.player.duration, 0)
        let remaining = max(0, total - shownTime)
        return VStack(spacing: 4) {
            Slider(
                value: Binding(
                    get: { shownTime },
                    set: { scrubPosition = $0 }
                ),
                in: 0...max(total, 1)
            ) { editing in
                if editing {
                    scrubClipKey = appState.player.playingKey
                } else {
                    if let scrubPosition, scrubClipKey == appState.player.playingKey {
                        appState.player.seek(to: scrubPosition)
                    }
                    scrubPosition = nil
                    scrubClipKey = nil
                }
            }
            .tint(accent)
            .frame(minHeight: 32)
            .accessibilityLabel("Playback position")
            .accessibilityValue("\(PocketFormatters.time(shownTime)) of \(PocketFormatters.time(total)), \(PocketFormatters.time(remaining)) remaining")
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
                    Text(showRemainingTime ? "-\(PocketFormatters.time(remaining))" : PocketFormatters.time(total))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(showRemainingTime ? "Time remaining \(PocketFormatters.time(remaining))" : "Total duration \(PocketFormatters.time(total))")
                .accessibilityHint("Tap to toggle between remaining and total time")
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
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
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.30), lineWidth: 1))
                        .shadow(color: accent.opacity(appState.player.isPlaying ? 0.42 : 0.28), radius: 16, x: 0, y: 8)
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
        .foregroundStyle(.primary)
    }

    // MARK: - Equal-Weight 4-Item Utility Dock

    private func utilityDock(accent: Color) -> some View {
        let speedActive = abs(appState.player.playbackRate - 1.0) > 0.01
        let sleepActive = appState.player.sleepTimerEndsAt != nil
        let tileShape = RoundedRectangle(cornerRadius: 16, style: .continuous)

        return HStack(spacing: 8) {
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

            Menu {
                Button("Off") { appState.player.setSleepTimer(minutes: nil) }
                ForEach([5, 10, 15, 30, 45, 60], id: \.self) { minutes in
                    Button("\(minutes) minutes") {
                        appState.player.setSleepTimer(minutes: minutes)
                        AccessibilityAnnouncer.announce("Sleep timer set for \(minutes) minutes")
                    }
                }
            } label: {
                dockTileLabel(
                    title: sleepLabel,
                    systemImage: "moon.zzz.fill",
                    isActive: sleepActive,
                    accent: accent,
                    shape: tileShape
                )
            }
            .accessibilityLabel("Sleep timer \(sleepLabel)")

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
                    .foregroundStyle(accent)
                    .frame(maxWidth: .infinity, minHeight: 54)
                    .background(Theme.palette.surface(for: .standard, scheme: colorScheme), in: tileShape)
                    .overlay(tileShape.strokeBorder(Theme.hairlineBorder(for: .standard, scheme: colorScheme), lineWidth: 0.7))
                } else {
                    dockTileLabel(
                        title: canSaveAndMark ? "Save & Mark" : "Bookmark",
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
                AirPlayButton(accentColor: UIColor(accent))
                    .frame(width: 24, height: 20)
                Text("AirPlay")
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .foregroundStyle(.primary)
            }
            .frame(maxWidth: .infinity, minHeight: 54)
            .background(Theme.palette.surface(for: .standard, scheme: colorScheme), in: tileShape)
            .overlay(tileShape.strokeBorder(Theme.hairlineBorder(for: .standard, scheme: colorScheme), lineWidth: 0.7))
            .accessibilityElement(children: .combine)
            .accessibilityLabel("AirPlay audio output")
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
                                            .foregroundStyle(.primary)
                                    }
                                    Spacer()
                                    Button {
                                        appState.libraryStore.removeBookmark(clip, bookmarkID: mark.id)
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .frame(minWidth: 36, minHeight: 36)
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
                                        .foregroundStyle(.primary)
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
                            .padding(10)
                            .background(Theme.palette.surface(for: .subtle, scheme: colorScheme), in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                        ForEach(Array(cachedSearchHits.enumerated()), id: \.offset) { _, hit in
                            Button {
                                appState.player.seek(to: hit.fraction * appState.player.duration)
                            } label: {
                                Text(hit.snippet)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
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
                    Button {
                        appState.player.playNextInQueue()
                    } label: {
                        Label("Skip", systemImage: "forward.end.alt.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(accent)
                    }
                    .accessibilityLabel("Skip to next item in queue")
                }
                ForEach(Array(appState.player.queue.enumerated()), id: \.element.id) { index, item in
                    HStack(spacing: 10) {
                        Text("\(index + 1)")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 18, alignment: .leading)
                        Text(item.title)
                            .font(.subheadline)
                            .lineLimit(1)
                        Spacer()
                        Button {
                            appState.player.removeFromQueue(item)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 36, minHeight: 36)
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
        if let ends = appState.player.sleepTimerEndsAt {
            let seconds = ends.timeIntervalSinceNow
            if seconds <= 0 { return "<1m" }
            let remaining = Int(ceil(seconds / 60))
            return "\(remaining)m"
        }
        return "Sleep"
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
