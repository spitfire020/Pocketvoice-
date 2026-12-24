import AVFoundation
import AVKit
import SwiftUI

/// Expanded player: scrubber, 15-second skips, speed, sleep timer,
/// AirPlay routing, and the play-next queue. Presented from the mini
/// now-playing bar.
struct PlayerView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .title) private var artworkSize: CGFloat = 190
    @State private var scrubPosition: Double?
    @State private var scrubClipKey: String?
    @State private var showTranscript = false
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
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(spacing: 20) {
                        if activeTranscript != nil {
                            Picker("Player view", selection: $showTranscript) {
                                Text("Controls").tag(false)
                                Text("Transcript").tag(true)
                            }
                            .pickerStyle(.segmented)
                            .accessibilityLabel("Switch between controls and live transcript")
                        }

                        if showTranscript, let transcript = activeTranscript {
                            Card {
                                TranscriptHighlightView(
                                    text: transcript,
                                    progress: transcriptProgress,
                                    compact: false,
                                    maxHeight: 340,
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
                        }
                        titles
                        scrubber
                        transportControls
                        optionsRow

                        if !appState.player.queue.isEmpty {
                            queueSection
                        }
                        if let clip = currentClip {
                            navigationSection(clip)
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 20)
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
        }
        .presentationDetents([.medium, .large])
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

    private var artwork: some View {
        let seed = (appState.player.nowPlayingTitle ?? "") + (appState.player.nowPlayingSubtitle ?? "")
        let initials = (appState.player.nowPlayingSubtitle ?? appState.player.nowPlayingTitle ?? "PV")
            .split(separator: " ").prefix(2).compactMap { $0.first }.map(String.init).joined().uppercased()
        return ZStack {
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(Theme.orbGradient(seed: seed.isEmpty ? "PocketVoice" : seed))
                .frame(width: min(artworkSize, 260), height: min(artworkSize, 260))
                .shadow(color: Theme.accent.opacity(reduceMotion ? 0.15 : 0.4), radius: 24, x: 0, y: 12)
            VStack(spacing: 14) {
                Text(initials.isEmpty ? "PV" : initials)
                    .font(.system(.largeTitle, design: .rounded).weight(.bold))
                    .foregroundStyle(.white)
                WaveformView(isActive: appState.player.isPlaying, color: .white, barCount: 22)
                    .frame(width: 140)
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

    private var scrubber: some View {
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
            .tint(Theme.accent)
            .frame(minHeight: 44)
            .accessibilityLabel("Playback position")
            .accessibilityValue("\(timeString(scrubPosition ?? appState.player.currentTime)) of \(timeString(appState.player.duration)), \(timeString(max(0, appState.player.duration - (scrubPosition ?? appState.player.currentTime)))) remaining")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: appState.player.skip(by: 15)
                case .decrement: appState.player.skip(by: -15)
                @unknown default: break
                }
            }
            HStack {
                Text(timeString(scrubPosition ?? appState.player.currentTime))
                Spacer()
                Text("-" + timeString(max(0, appState.player.duration - (scrubPosition ?? appState.player.currentTime))))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    private var transportControls: some View {
        HStack(spacing: 14) {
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
                Image(systemName: appState.player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 68))
                    .foregroundStyle(Theme.gradient)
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

    private var optionsRow: some View {
        HStack(spacing: 14) {
            Menu {
                Picker("Playback speed", selection: Binding(get: { appState.player.playbackRate }, set: { rate in
                        appState.player.playbackRate = rate
                        if let key = appState.player.playingKey, let clipID = UUID(uuidString: key) {
                            appState.libraryStore.setPreferredRate(clipID: clipID, rate: rate)
                        }
                    })) {
                    ForEach(speeds, id: \.self) { speed in
                        Text(speedLabel(speed)).tag(speed)
                    }
                }
            } label: {
                Label(speedLabel(appState.player.playbackRate), systemImage: "gauge.with.dots.needle.50percent")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(minHeight: 44)
                    .background(.regularMaterial, in: Capsule())
            }
            .accessibilityLabel("Playback speed \(speedLabel(appState.player.playbackRate))")

            Menu {
                Button("Off") { appState.player.setSleepTimer(minutes: nil) }
                ForEach([5, 10, 15, 30, 45, 60], id: \.self) { minutes in
                    Button("\(minutes) minutes") { appState.player.setSleepTimer(minutes: minutes); AccessibilityAnnouncer.announce("Sleep timer set for \(minutes) minutes") }
                }
            } label: {
                Label(sleepLabel, systemImage: "moon.zzz.fill")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(minHeight: 44)
                    .background(.regularMaterial, in: Capsule())
            }
            .accessibilityLabel("Sleep timer \(sleepLabel)")

            AirPlayButton()
                .frame(width: 52, height: 44)
                .background(.regularMaterial, in: Capsule())
                .accessibilityLabel("AirPlay audio output")
        }
    }

    private var currentClip: LibraryClip? {
        guard let key = appState.player.playingKey, let id = UUID(uuidString: key) else { return nil }
        return appState.libraryStore.clips.first { $0.id == id }
    }

    private func navigationSection(_ clip: LibraryClip) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                SectionTitle(title: "Bookmarks & chapters")
                Button {
                    appState.libraryStore.addBookmark(clip, position: appState.player.currentTime, label: "Bookmark")
                } label: { Label("Add bookmark here", systemImage: "bookmark") }
                ForEach(clip.bookmarks) { mark in
                    HStack {
                        Button { appState.player.seek(to: mark.positionSeconds) } label: {
                            Label("\(mark.label) · \(timeString(mark.positionSeconds))", systemImage: "bookmark.fill").font(.subheadline)
                        }
                        Spacer()
                        Button { appState.libraryStore.removeBookmark(clip, bookmarkID: mark.id) } label: {
                            Image(systemName: "trash")
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Delete bookmark")
                    }
                }
                ForEach(cachedChapters) { chapter in
                    Button { appState.player.seek(to: chapter.fraction * appState.player.duration) } label: {
                        Label(chapter.title, systemImage: "list.bullet.rectangle").font(.subheadline).lineLimit(1)
                    }
                }
                TextField("Search in document", text: $docSearch)
                    .textFieldStyle(.roundedBorder)
                    .focused($isSearchFocused)
                ForEach(Array(cachedSearchHits.enumerated()), id: \.offset) { _, hit in
                    Button { appState.player.seek(to: hit.fraction * appState.player.duration) } label: {
                        Text(hit.snippet).font(.caption).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.leading)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var queueSection: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    SectionTitle(title: "Up next")
                    Spacer()
                    Button {
                        appState.player.playNextInQueue()
                    } label: {
                        Label("Play next", systemImage: "forward.end.alt.fill")
                            .font(.caption.weight(.semibold))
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
                                .frame(minWidth: 44, minHeight: 44)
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

    private func speedLabel(_ speed: Float) -> String {
        let rounded = (speed * 100).rounded() / 100
        if rounded == rounded.rounded() {
            return String(format: "%.0f×", rounded)
        }
        let formatted = String(format: "%.2f", rounded)
        let trimmed = formatted.replacingOccurrences(of: "0+$", with: "", options: .regularExpression)
        return "\(trimmed)×"
    }

    private func timeString(_ seconds: TimeInterval) -> String {
        let safe = seconds.isFinite ? max(0, seconds) : 0
        let total = Int(safe.rounded())
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// System AirPlay route picker.
struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = UIColor(Theme.accent)
        view.activeTintColor = UIColor(Theme.accent)
        view.prioritizesVideoDevices = false
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
