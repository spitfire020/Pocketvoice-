import AVFoundation
import AVKit
import SwiftUI

/// Expanded studio player with live transcript toggle, compact header,
/// scrubber, sentence/15s skips, speed, sleep timer, AirPlay, and queue.
struct PlayerView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .title) private var artworkSize: CGFloat = 200
    @State private var scrubPosition: Double?
    @State private var scrubClipKey: String?
    @State private var showTranscript = false
    @State private var bookmarkNotice: String?
    @State private var bookmarkNoticeTask: Task<Void, Never>?
    @State private var showChapters = false
    @State private var showDocSearch = false
    @State private var docSearch = ""
    @State private var cachedClipID: UUID?
    @State private var cachedChapters: [ChapterMarker] = []
    @State private var cachedSearchQuery = ""
    @State private var cachedSearchHits: [(snippet: String, fraction: Double)] = []
    @FocusState private var isSearchFocused: Bool

    private let speeds: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0, 3.5, 4.0]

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

    var body: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(spacing: 18) {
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
                                    compact: false,
                                    maxHeight: 330,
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
                            artwork
                            titles
                        }

                        scrubber(accent: accent)
                        transportControls(accent: accent)
                        optionsRow(accent: accent)

                        if !appState.player.queue.isEmpty {
                            queueSection(accent: accent)
                        }
                        if let clip = currentClip {
                            navigationSection(clip, accent: accent)
                        }
                    }
                    .padding(.horizontal, 22)
                    .padding(.vertical, 16)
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
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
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

    private var compactTranscriptHeader: some View {
        HStack(spacing: 12) {
            VoiceAvatar(
                name: appState.player.nowPlayingSubtitle ?? appState.player.nowPlayingTitle ?? "PV",
                size: 42
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(appState.player.nowPlayingTitle ?? "Nothing playing")
                    .font(.system(.subheadline, design: .rounded).weight(.bold))
                    .lineLimit(1)
                if let subtitle = appState.player.nowPlayingSubtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            WaveformView(isActive: appState.player.isPlaying, barCount: 10)
                .frame(width: 44)
        }
    }

    private var artwork: some View {
        let seed = (appState.player.nowPlayingTitle ?? "") + (appState.player.nowPlayingSubtitle ?? "")
        let initials = (appState.player.nowPlayingSubtitle ?? appState.player.nowPlayingTitle ?? "PV")
            .split(separator: " ").prefix(2).compactMap { $0.first }.map(String.init).joined().uppercased()
        let size = min(artworkSize, 250)
        return ZStack {
            RoundedRectangle(cornerRadius: 34, style: .continuous)
                .fill(Theme.orbGradient(seed: seed.isEmpty ? "PocketVoice" : seed))
                .frame(width: size, height: size)
                .overlay(
                    RoundedRectangle(cornerRadius: 34, style: .continuous)
                        .fill(
                            RadialGradient(
                                colors: [Color.white.opacity(0.24), .clear],
                                center: .topLeading,
                                startRadius: 4,
                                endRadius: size * 0.8
                            )
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 34, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.24), lineWidth: 1)
                )
                .shadow(
                    color: Theme.adaptiveAccent(for: colorScheme).opacity(reduceMotion ? 0.14 : (colorScheme == .dark ? 0.45 : 0.28)),
                    radius: 26,
                    x: 0,
                    y: 14
                )
            VStack(spacing: 14) {
                Text(initials.isEmpty ? "PV" : initials)
                    .font(.system(.largeTitle, design: .rounded).weight(.bold))
                    .foregroundStyle(.white)
                WaveformView(isActive: appState.player.isPlaying, color: .white, barCount: 20)
                    .frame(width: 136)
            }
        }
        .accessibilityHidden(true)
    }

    private var titles: some View {
        VStack(spacing: 4) {
            Text(appState.player.nowPlayingTitle ?? "Nothing playing")
                .font(.system(.title3, design: .rounded).weight(.bold))
                .multilineTextAlignment(.center)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
            if let subtitle = appState.player.nowPlayingSubtitle {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func scrubber(accent: Color) -> some View {
        VStack(spacing: 6) {
            Slider(
                value: Binding(
                    get: { scrubPosition ?? appState.player.currentTime },
                    set: { scrubPosition = $0 }
                ),
                in: 0...max(appState.player.duration, 1)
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
            .frame(minHeight: 36)
            .accessibilityLabel("Playback position")
            .accessibilityValue("\(PocketFormatters.time(scrubPosition ?? appState.player.currentTime)) of \(PocketFormatters.time(appState.player.duration)), \(PocketFormatters.time(max(0, appState.player.duration - (scrubPosition ?? appState.player.currentTime)))) remaining")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: appState.player.skip(by: 15)
                case .decrement: appState.player.skip(by: -15)
                @unknown default: break
                }
            }
            HStack {
                Text(PocketFormatters.time(scrubPosition ?? appState.player.currentTime))
                Spacer()
                Text("-" + PocketFormatters.time(max(0, appState.player.duration - (scrubPosition ?? appState.player.currentTime))))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    private func transportControls(accent: Color) -> some View {
        HStack(spacing: 16) {
            Button {
                appState.player.previousSentence()
            } label: {
                Image(systemName: "backward.end.fill")
                    .font(.title3)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Previous sentence")

            Button {
                appState.player.skip(by: -15)
            } label: {
                Image(systemName: "gobackward.15")
                    .font(.title)
                    .frame(minWidth: 44, minHeight: 44)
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
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.28), lineWidth: 1))
                        .shadow(color: accent.opacity(0.35), radius: 16, x: 0, y: 8)
                    Image(systemName: appState.player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title.weight(.bold))
                        .foregroundStyle(Theme.palette.primaryButtonForeground(for: colorScheme))
                        .offset(x: appState.player.isPlaying ? 0 : 2)
                }
            }
            .buttonStyle(PressableButtonStyle())
            .sensoryFeedback(.impact(weight: .medium), trigger: appState.player.isPlaying)
            .accessibilityLabel(appState.player.isPlaying ? "Pause" : "Play")

            Button {
                appState.player.skip(by: 15)
            } label: {
                Image(systemName: "goforward.15")
                    .font(.title)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Skip forward 15 seconds")

            Button {
                appState.player.nextSentence()
            } label: {
                Image(systemName: "forward.end.fill")
                    .font(.title3)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Next sentence")
        }
        .foregroundStyle(.primary)
    }

    private func optionsRow(accent: Color) -> some View {
        let speedActive = abs(appState.player.playbackRate - 1.0) > 0.01
        let sleepActive = appState.player.sleepTimerEndsAt != nil
        return HStack(spacing: 10) {
            Menu {
                Picker("Playback speed", selection: Binding(
                    get: { appState.player.playbackRate },
                    set: { rate in
                        appState.player.playbackRate = rate
                        if let key = appState.player.playingKey, let clipID = UUID(uuidString: key) {
                            appState.libraryStore.setPreferredRate(clipID: clipID, rate: rate)
                        }
                    }
                )) {
                    ForEach(speeds, id: \.self) { speed in
                        Text(PocketFormatters.speed(speed)).tag(speed)
                    }
                }
            } label: {
                Label(PocketFormatters.speed(appState.player.playbackRate), systemImage: "gauge.with.dots.needle.50percent")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(speedActive ? accent : .primary)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(
                        speedActive
                            ? accent.opacity(colorScheme == .dark ? 0.20 : 0.12)
                            : Theme.palette.surface(for: .standard, scheme: colorScheme),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            speedActive
                                ? AnyShapeStyle(accent.opacity(0.35))
                                : AnyShapeStyle(Theme.hairlineBorder(for: .standard, scheme: colorScheme)),
                            lineWidth: 0.7
                        )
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
                Label(sleepLabel, systemImage: "moon.zzz.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(sleepActive ? accent : .primary)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(
                        sleepActive
                            ? accent.opacity(colorScheme == .dark ? 0.20 : 0.12)
                            : Theme.palette.surface(for: .standard, scheme: colorScheme),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            sleepActive
                                ? AnyShapeStyle(accent.opacity(0.35))
                                : AnyShapeStyle(Theme.hairlineBorder(for: .standard, scheme: colorScheme)),
                            lineWidth: 0.7
                        )
                    )
            }
            .accessibilityLabel("Sleep timer \(sleepLabel)")

            AirPlayButton(accentColor: UIColor(accent))
                .frame(width: 56, height: 44)
                .background(Theme.palette.surface(for: .standard, scheme: colorScheme), in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.hairlineBorder(for: .standard, scheme: colorScheme), lineWidth: 0.7))
                .accessibilityLabel("AirPlay audio output")
        }
    }

    private var currentClip: LibraryClip? {
        guard let key = appState.player.playingKey, let id = UUID(uuidString: key) else { return nil }
        return appState.libraryStore.clips.first { $0.id == id }
    }

    private func navigationSection(_ clip: LibraryClip, accent: Color) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    SectionTitle(title: "Bookmarks & navigation")
                    Spacer()
                    Button {
                        let pos = appState.player.currentTime
                        appState.libraryStore.addBookmark(clip, position: pos, label: "Bookmark")
                        bookmarkNotice = "Saved at \(PocketFormatters.time(pos))"
                        bookmarkNoticeTask?.cancel()
                        bookmarkNoticeTask = Task {
                            try? await Task.sleep(nanoseconds: 3_000_000_000)
                            guard !Task.isCancelled else { return }
                            await MainActor.run { bookmarkNotice = nil }
                        }
                    } label: {
                        Label("Bookmark", systemImage: "bookmark.fill")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(accent)
                    .sensoryFeedback(.success, trigger: clip.bookmarks.count)
                }

                if let bookmarkNotice {
                    Label(bookmarkNotice, systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.green)
                }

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
