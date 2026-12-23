import ActivityKit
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
        let defaults = UserDefaults(suiteName: "group.com.vignesh.pocketvoice")
        return NowPlayingEntry(
            date: .now,
            title: defaults?.string(forKey: "widgetNowPlayingTitle"),
            isPlaying: defaults?.bool(forKey: "widgetNowPlayingIsPlaying") ?? false)
    }
}

struct NowPlayingWidgetView: View {
    var entry: NowPlayingEntry
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: entry.isPlaying ? "waveform" : "text.bubble.fill")
                .foregroundStyle(.purple)
            Text(entry.title ?? "Read with PocketVoice")
                .font(.headline).lineLimit(2)
            Text(entry.isPlaying ? "Now playing" : "Tap to open")
                .font(.caption).foregroundStyle(.secondary)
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
            HStack {
                Image(systemName: context.state.isPlaying ? "waveform" : "pause.circle.fill")
                    .foregroundStyle(.purple)
                VStack(alignment: .leading) {
                    Text(context.state.title).font(.headline).lineLimit(1)
                    if context.state.duration > 0 {
                        ProgressView(value: min(context.state.elapsed, context.state.duration),
                                     total: context.state.duration)
                    }
                }
            }
            .padding()
            .activityBackgroundTint(.black.opacity(0.85))
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: "waveform").foregroundStyle(.purple)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.state.title).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Image(systemName: context.state.isPlaying ? "pause.fill" : "play.fill")
                }
            } compactLeading: {
                Image(systemName: "waveform").foregroundStyle(.purple)
            } compactTrailing: {
                Image(systemName: context.state.isPlaying ? "pause.fill" : "play.fill")
            } minimal: {
                Image(systemName: "waveform").foregroundStyle(.purple)
            }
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
