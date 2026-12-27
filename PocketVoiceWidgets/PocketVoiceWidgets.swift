import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

struct NowPlayingEntry: TimelineEntry {
    var date: Date
    var title: String?
    var isPlaying: Bool
}

struct NowPlayingProvider: TimelineProvider {
    func placeholder(in context: Context) -> NowPlayingEntry {
        NowPlayingEntry(date: .now, title: "Pocket Reader", isPlaying: false)
    }
    func getSnapshot(in context: Context, completion: @escaping (NowPlayingEntry) -> Void) {
        completion(entry())
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<NowPlayingEntry>) -> Void) {
        completion(Timeline(entries: [entry()], policy: .never))
    }
    private func entry() -> NowPlayingEntry {
        guard let defaults = AppGroupResolver.defaults else {
            return NowPlayingEntry(date: .now, title: nil, isPlaying: false)
        }
        return NowPlayingEntry(
            date: .now,
            title: defaults.string(forKey: "widgetNowPlayingTitle"),
            isPlaying: defaults.bool(forKey: "widgetNowPlayingIsPlaying"))
    }
}

struct NowPlayingWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var colorScheme
    var entry: NowPlayingEntry

    var body: some View {
        let accent = WidgetPalette.accentColor(for: colorScheme)
        Group {
            if family == .accessoryRectangular {
                HStack(spacing: 6) {
                    Image(systemName: entry.isPlaying ? "waveform" : "text.bubble.fill")
                    VStack(alignment: .leading, spacing: 1) {
                        Text(entry.title ?? "Pocket Reader")
                            .font(.caption.weight(.semibold)).lineLimit(1)
                        Text(entry.isPlaying ? "Now playing" : "Tap to open")
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Image(systemName: entry.isPlaying ? "waveform" : "text.bubble.fill")
                        .foregroundStyle(accent)
                    Text(entry.title ?? "Read with Pocket Reader")
                        .font(.headline).lineLimit(2)
                    Text(entry.isPlaying ? "Now playing" : "Tap to open")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(entry.title.map {
            "\($0), \(entry.isPlaying ? "now playing" : "paused")"
        } ?? "Pocket Reader, tap to open")
        .widgetURL(URL(string: "pocketvoice://tab/home"))
    }
}

struct PocketVoiceNowPlayingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "PocketVoiceNowPlaying", provider: NowPlayingProvider()) { entry in
            NowPlayingWidgetView(entry: entry)
                .containerBackground(.background, for: .widget)
        }
        .configurationDisplayName("Now Playing")
        .description("See what's playing in Pocket Reader.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular])
    }
}

struct PocketVoiceLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: NowPlayingAttributes.self) { context in
            let accent = WidgetPalette.accentColor(for: .dark)
            HStack(spacing: 12) {
                Image(systemName: context.state.isPlaying ? "waveform" : "pause.circle.fill")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(accent)
                VStack(alignment: .leading, spacing: 4) {
                    Text(context.state.title)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if context.state.safeDuration > 0 {
                        // Self-ticking while playing; static when paused.
                        if let interval = context.state.progressInterval() {
                            ProgressView(timerInterval: interval, countsDown: false)
                                .tint(accent)
                        } else {
                            ProgressView(value: context.state.safeElapsed,
                                         total: context.state.safeDuration)
                                .tint(accent)
                        }
                    }
                }
                Button(intent: TogglePlaybackIntent()) {
                    Image(systemName: context.state.isPlaying ? "pause.fill" : "play.fill")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.black)
                        .frame(width: 44, height: 44)
                        .background(accent, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(context.state.isPlaying ? "Pause" : "Play")
            }
            .padding()
            .widgetURL(URL(string: "pocketvoice://speak"))
            .activityBackgroundTint(.black.opacity(0.88))
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: context.state.isPlaying ? "waveform" : "pause.circle.fill")
                        .foregroundStyle(WidgetPalette.accentColor(for: .dark))
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.state.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Button(intent: TogglePlaybackIntent()) {
                        Image(systemName: context.state.isPlaying ? "pause.fill" : "play.fill")
                            .foregroundStyle(WidgetPalette.accentColor(for: .dark))
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(context.state.isPlaying ? "Pause" : "Play")
                }
            } compactLeading: {
                Image(systemName: "waveform")
                    .foregroundStyle(context.state.isPlaying ? WidgetPalette.accentColor(for: .dark) : .secondary)
            } compactTrailing: {
                Image(systemName: context.state.isPlaying ? "speaker.wave.2.fill" : "pause.fill")
                    .foregroundStyle(WidgetPalette.accentColor(for: .dark))
            } minimal: {
                Image(systemName: context.state.isPlaying ? "waveform" : "pause.fill")
                    .foregroundStyle(WidgetPalette.accentColor(for: .dark))
            }
            .widgetURL(URL(string: "pocketvoice://speak"))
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
