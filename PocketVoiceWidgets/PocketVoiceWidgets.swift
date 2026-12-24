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
        NowPlayingEntry(date: .now, title: "PocketVoice", isPlaying: false)
    }
    func getSnapshot(in context: Context, completion: @escaping (NowPlayingEntry) -> Void) {
        completion(entry())
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<NowPlayingEntry>) -> Void) {
        completion(Timeline(entries: [entry()], policy: .never))
    }
    private func entry() -> NowPlayingEntry {
        let appGroupID = WidgetPalette.appGroupID
        guard FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) != nil,
              let defaults = UserDefaults(suiteName: appGroupID) else {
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
                        Text(entry.title ?? "PocketVoice")
                            .font(.caption.weight(.semibold)).lineLimit(1)
                        Text(entry.isPlaying ? "Now playing" : "Tap to open")
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Image(systemName: entry.isPlaying ? "waveform" : "text.bubble.fill")
                        .foregroundStyle(accent)
                    Text(entry.title ?? "Read with PocketVoice")
                        .font(.headline).lineLimit(2)
                    Text(entry.isPlaying ? "Now playing" : "Tap to open")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .widgetURL(URL(string: "pocketvoice://speak"))
    }
}

struct PocketVoiceNowPlayingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "PocketVoiceNowPlaying", provider: NowPlayingProvider()) { entry in
            NowPlayingWidgetView(entry: entry)
                .containerBackground(.background, for: .widget)
        }
        .configurationDisplayName("Now Playing")
        .description("See what's playing in PocketVoice.")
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
                    if context.state.duration.isFinite, context.state.duration > 0 {
                        let safeElapsed = context.state.elapsed.isFinite
                            ? min(max(0, context.state.elapsed), context.state.duration)
                            : 0
                        ProgressView(value: safeElapsed, total: context.state.duration)
                            .tint(accent)
                    }
                }
                Button(intent: TogglePlaybackIntent()) {
                    Image(systemName: context.state.isPlaying ? "pause.fill" : "play.fill")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.black)
                        .frame(width: 34, height: 34)
                        .background(accent, in: Circle())
                }
                .buttonStyle(.plain)
            }
            .padding()
            .widgetURL(URL(string: "pocketvoice://speak"))
            .activityBackgroundTint(.black.opacity(0.88))
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: "waveform")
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
                    }
                    .buttonStyle(.plain)
                }
            } compactLeading: {
                Image(systemName: "waveform")
                    .foregroundStyle(WidgetPalette.accentColor(for: .dark))
            } compactTrailing: {
                Image(systemName: context.state.isPlaying ? "pause.fill" : "play.fill")
                    .foregroundStyle(WidgetPalette.accentColor(for: .dark))
            } minimal: {
                Image(systemName: "waveform")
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
