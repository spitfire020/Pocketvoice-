import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

struct NowPlayingEntry: TimelineEntry {
    var date: Date
    var title: String?
    var subtitle: String?
    var chapter: String?
    var progress: Double
    var isPlaying: Bool
    var upNext: [String]
}

struct NowPlayingProvider: TimelineProvider {
    /// Optional Unix timestamp key written by the host app whenever playback state updates.
    static let lastUpdatedKey = "widgetNowPlayingUpdatedAt"
    /// Stops showing "playing" after 15 minutes without an update (covers long chapters without false pauses).
    static let stalePlayingThreshold: TimeInterval = 15 * 60

    static func resolvedIsPlaying(rawIsPlaying: Bool, updatedAt: Date?, now: Date = .now) -> Bool {
        guard rawIsPlaying else { return false }
        // No timestamp = no proof of life; do not show playing forever.
        guard let updatedAt else { return false }
        guard updatedAt.timeIntervalSince1970.isFinite else { return false }
        let age = now.timeIntervalSince(updatedAt)
        return age >= -60 && age <= stalePlayingThreshold
    }

    func placeholder(in context: Context) -> NowPlayingEntry {
        NowPlayingEntry(
            date: .now,
            title: "Pocket Reader",
            subtitle: "Alba",
            chapter: "Chapter 1",
            progress: 0.38,
            isPlaying: false,
            upNext: ["Morning Essays", "Design Notes"]
        )
    }

    func getSnapshot(in context: Context, completion: @escaping (NowPlayingEntry) -> Void) {
        completion(entryWithTimestamp(now: .now).entry)
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<NowPlayingEntry>) -> Void) {
        let now = Date()
        let (snapshot, updatedAt) = entryWithTimestamp(now: now)
        if snapshot.isPlaying {
            let staleEntryDate = (updatedAt ?? now).addingTimeInterval(Self.stalePlayingThreshold)
            var entries = [snapshot]
            if staleEntryDate > now {
                var staleSnapshot = snapshot
                staleSnapshot.date = staleEntryDate
                staleSnapshot.isPlaying = false
                entries.append(staleSnapshot)
            }
            let refreshDate = min(
                now.addingTimeInterval(60),
                max(now.addingTimeInterval(15), staleEntryDate))
            completion(Timeline(entries: entries, policy: .after(refreshDate)))
        } else {
            completion(Timeline(
                entries: [snapshot],
                policy: .after(now.addingTimeInterval(3_600))))
        }
    }

    private func entryWithTimestamp(now: Date) -> (entry: NowPlayingEntry, updatedAt: Date?) {
        guard let defaults = AppGroupResolver.defaults else {
            return (
                NowPlayingEntry(
                    date: now,
                    title: nil,
                    subtitle: nil,
                    chapter: nil,
                    progress: 0,
                    isPlaying: false,
                    upNext: []
                ),
                nil
            )
        }
        let rawProgress = defaults.double(forKey: "widgetNowPlayingProgress")
        let safeProgress = rawProgress.isFinite ? min(1.0, max(0.0, rawProgress)) : 0
        let rawUpdatedAt: Date? = {
            if let date = defaults.object(forKey: Self.lastUpdatedKey) as? Date {
                return date
            }
            if let epoch = defaults.object(forKey: Self.lastUpdatedKey) as? Double, epoch.isFinite, epoch > 0 {
                return Date(timeIntervalSince1970: epoch)
            }
            return nil
        }()
        let rawIsPlaying = defaults.bool(forKey: "widgetNowPlayingIsPlaying")
        let isPlaying = Self.resolvedIsPlaying(rawIsPlaying: rawIsPlaying, updatedAt: rawUpdatedAt, now: now)
        return (
            NowPlayingEntry(
                date: now,
                title: defaults.string(forKey: "widgetNowPlayingTitle")
                    .map { String($0.prefix(200)) },
                subtitle: defaults.string(forKey: "widgetNowPlayingSubtitle")
                    .map { String($0.prefix(200)) },
                chapter: defaults.string(forKey: "widgetNowPlayingChapter")
                    .map { String($0.prefix(200)) },
                progress: safeProgress,
                isPlaying: isPlaying,
                upNext: Array((defaults.stringArray(forKey: "widgetUpNextTitles") ?? [])
                    .prefix(3)).map { String($0.prefix(200)) }
            ),
            rawUpdatedAt
        )
    }
}

struct NowPlayingWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var colorScheme
    var entry: NowPlayingEntry

    private var paperBackground: Color { WidgetPalette.canvas(for: colorScheme) }
    private var cardSurface: Color { WidgetPalette.card(for: colorScheme) }
    private var inkPrimary: Color { WidgetPalette.ink(for: colorScheme) }
    private var inkMuted: Color { WidgetPalette.muted(for: colorScheme) }

    var body: some View {
        let accent = WidgetPalette.accentColor(for: colorScheme)
        Group {
            switch family {
            case .accessoryRectangular:
                HStack(spacing: 6) {
                    Image(systemName: entry.isPlaying ? "waveform" : "book.fill")
                    VStack(alignment: .leading, spacing: 1) {
                        Text(entry.title ?? "Pocket Reader")
                            .font(.caption.weight(.semibold)).lineLimit(1)
                        Text(entry.chapter ?? (entry.isPlaying ? "Now playing" : "Tap to open"))
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            case .systemMedium:
                mediumView(accent: accent)
            case .systemLarge:
                largeView(accent: accent)
            default:
                smallView(accent: accent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .containerBackground(paperBackground, for: .widget)
        .accessibilityElement(children: .contain)
        .widgetURL(URL(string: "pocketvoice://continue"))
    }

    private func smallView(accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: entry.isPlaying ? "waveform" : "book.fill")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(accent)
                Spacer()
                if entry.title != nil {
                    Button(intent: TogglePlaybackIntent()) {
                        Image(systemName: entry.isPlaying ? "pause.fill" : "play.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(WidgetPalette.onAccent(for: colorScheme))
                            .frame(width: 28, height: 28)
                            .background(accent, in: Circle())
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(entry.isPlaying ? "Pause" : "Play")
                }
            }
            Spacer(minLength: 0)
            Text(entry.title ?? "Pocket Reader")
                .font(.system(.subheadline, design: .serif).weight(.semibold))
                .foregroundStyle(inkPrimary)
                .lineLimit(2)
            Text(entry.chapter ?? entry.subtitle ?? (entry.isPlaying ? "Now playing" : "Tap to listen"))
                .font(.caption2)
                .foregroundStyle(inkMuted)
                .lineLimit(1)
            if entry.progress > 0.01 {
                widgetProgress(entry.progress, accent: accent)
            }
        }
    }

    private func mediumView(accent: Color) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("POCKET READER")
                    .font(.system(size: 9.5, weight: .bold))
                    .tracking(1.1)
                    .foregroundStyle(accent)
                Spacer(minLength: 0)
                Text(entry.title ?? "Your calm listening shelf")
                    .font(.system(.headline, design: .serif).weight(.semibold))
                    .foregroundStyle(inkPrimary)
                    .lineLimit(2)
                if let detail = entry.chapter ?? entry.subtitle {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(inkMuted)
                        .lineLimit(1)
                }
                if entry.title != nil {
                    widgetProgress(entry.progress, accent: accent)
                        .padding(.top, 4)
                } else {
                    Text("Tap to open your library")
                        .font(.caption2)
                        .foregroundStyle(inkMuted)
                        .padding(.top, 2)
                }
            }
            Spacer(minLength: 4)
            if entry.title != nil {
                Button(intent: TogglePlaybackIntent()) {
                    Image(systemName: entry.isPlaying ? "pause.fill" : "play.fill")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(WidgetPalette.onAccent(for: colorScheme))
                        .offset(x: entry.isPlaying ? 0 : 1)
                        .frame(width: 38, height: 38)
                        .background(accent, in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(entry.isPlaying ? "Pause" : "Play")
            } else {
                Image(systemName: "book.pages.fill")
                    .font(.headline)
                    .foregroundStyle(accent)
                    .frame(width: 38, height: 38)
                    .background(cardSurface, in: Circle())
            }
        }
    }

    private func largeView(accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            mediumView(accent: accent)
                .padding(12)
                .background(cardSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            Text("UP NEXT")
                .font(.system(size: 10, weight: .bold))
                .tracking(1.2)
                .foregroundStyle(inkMuted)

            if entry.upNext.isEmpty {
                Text("Queue articles from your Library to see them here.")
                    .font(.caption)
                    .foregroundStyle(inkMuted)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(entry.upNext.prefix(3).enumerated()), id: \.offset) { idx, title in
                        HStack(spacing: 8) {
                            Text("\(idx + 1)")
                                .font(.caption2.weight(.bold).monospacedDigit())
                                .foregroundStyle(accent)
                                .frame(width: 16)
                            Text(title)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(inkPrimary)
                                .lineLimit(1)
                            Spacer()
                        }
                    }
                }
            }

            Spacer(minLength: 0)

            HStack(spacing: 8) {
                quickLink("Home", url: "pocketvoice://tab/home", icon: "house.fill", accent: accent)
                quickLink("Library", url: "pocketvoice://tab/library", icon: "books.vertical.fill", accent: accent)
                quickLink("Add", url: "pocketvoice://tab/add", icon: "plus.circle.fill", accent: accent)
            }
        }
    }

    private func widgetProgress(_ fraction: Double, accent: Color) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(inkMuted.opacity(0.22))
                Capsule().fill(accent)
                    .frame(width: max(0, geo.size.width * CGFloat(min(max(fraction, 0), 1))))
            }
        }
        .frame(height: 4)
    }

    @ViewBuilder
    private func quickLink(_ title: String, url: String, icon: String, accent: Color) -> some View {
        if let dest = URL(string: url) {
            Link(destination: dest) {
                Label(title, systemImage: icon)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(inkPrimary)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(cardSurface, in: Capsule())
            }
        }
    }
}

struct PocketVoiceNowPlayingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "PocketVoiceNowPlaying", provider: NowPlayingProvider()) { entry in
            NowPlayingWidgetView(entry: entry)
        }
        .configurationDisplayName("Now Playing")
        .description("See what's playing in Pocket Reader.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .accessoryRectangular])
    }
}

struct PocketVoiceLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: NowPlayingAttributes.self) { context in
            let accent = WidgetPalette.accentColor(for: .dark)
            let effectivelyPlaying = context.state.isPlaying && !context.isStale
            HStack(spacing: 12) {
                Image(systemName: effectivelyPlaying ? "waveform" : "pause.circle.fill")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(accent)
                VStack(alignment: .leading, spacing: 3) {
                    Text(context.state.title)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let sub = context.state.chapterTitle ?? context.state.subtitle, !sub.isEmpty {
                        Text(sub)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                    }
                    if context.state.safeDuration > 0 {
                        if effectivelyPlaying, let interval = context.state.progressInterval() {
                            ProgressView(timerInterval: interval, countsDown: false)
                                .tint(accent)
                        } else {
                            let staticElapsed = (context.isStale && context.state.isPlaying)
                                ? context.state.safeDuration
                                : context.state.safeElapsed
                            ProgressView(value: staticElapsed,
                                         total: context.state.safeDuration)
                                .tint(accent)
                        }
                    }
                }
                HStack(spacing: 8) {
                    Button(intent: SkipBackwardIntent()) {
                        Image(systemName: "gobackward.15")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(Color.white.opacity(0.16), in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Back 15 seconds")

                    Button(intent: TogglePlaybackIntent()) {
                        Image(systemName: effectivelyPlaying ? "pause.fill" : "play.fill")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(WidgetPalette.onAccent(for: .dark))
                            .frame(width: 44, height: 44)
                            .background(accent, in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(effectivelyPlaying ? "Pause" : "Play")
                }
            }
            .padding()
            .widgetURL(URL(string: "pocketvoice://continue"))
            .activityBackgroundTint(Color(red: 23 / 255, green: 21 / 255, blue: 18 / 255))
            .activitySystemActionForegroundColor(Color(red: 245 / 255, green: 239 / 255, blue: 230 / 255))
        } dynamicIsland: { context in
            let effectivelyPlaying = context.state.isPlaying && !context.isStale
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: effectivelyPlaying ? "waveform" : "pause.circle.fill")
                        .foregroundStyle(WidgetPalette.accentColor(for: .dark))
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(spacing: 1) {
                        Text(context.state.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        if let sub = context.state.chapterTitle ?? context.state.subtitle, !sub.isEmpty {
                            Text(sub)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    HStack(spacing: 2) {
                        Button(intent: SkipBackwardIntent()) {
                            Image(systemName: "gobackward.15")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Back 15 seconds")

                        Button(intent: TogglePlaybackIntent()) {
                            Image(systemName: effectivelyPlaying ? "pause.fill" : "play.fill")
                                .foregroundStyle(WidgetPalette.accentColor(for: .dark))
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(effectivelyPlaying ? "Pause" : "Play")
                    }
                }
            } compactLeading: {
                Image(systemName: "waveform")
                    .foregroundStyle(effectivelyPlaying ? WidgetPalette.accentColor(for: .dark) : .secondary)
            } compactTrailing: {
                Image(systemName: effectivelyPlaying ? "pause.fill" : "play.fill")
                    .foregroundStyle(WidgetPalette.accentColor(for: .dark))
            } minimal: {
                Image(systemName: effectivelyPlaying ? "waveform" : "pause.fill")
                    .foregroundStyle(WidgetPalette.accentColor(for: .dark))
            }
            .widgetURL(URL(string: "pocketvoice://continue"))
        }
    }
}

@main
struct PocketVoiceWidgetsBundle: WidgetBundle {
    var body: some Widget {
        PocketVoiceNowPlayingWidget()
        PocketVoiceLiveActivity()
    }
}
