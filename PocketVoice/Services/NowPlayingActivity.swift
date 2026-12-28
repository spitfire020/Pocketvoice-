import ActivityKit
import Foundation
import WidgetKit

/// Starts/updates the Live Activity and the home-screen widget snapshot.
/// All failures are silent: Live Activities need user permission and an
/// App Group for the widget, neither of which free sideloading guarantees.
@MainActor
final class NowPlayingActivity {
    static let shared = NowPlayingActivity()
    private var activity: Activity<NowPlayingAttributes>?
    private var lastWidgetTitle: String?
    private var lastWidgetIsPlaying: Bool?
    private var lastWidgetProgressBucket: Int = -1
    private var generation = 0

    func update(
        title: String?,
        isPlaying: Bool,
        elapsed: Double,
        duration: Double,
        clipKey: String?,
        subtitle: String? = nil,
        chapterTitle: String? = nil,
        upNextTitles: [String] = []
    ) {
        let safeDuration = duration.isFinite ? max(0, duration) : 0
        let safeElapsed = elapsed.isFinite ? min(max(0, elapsed), safeDuration) : 0
        let progress = safeDuration > 0 ? safeElapsed / safeDuration : 0

        // Widget snapshot via App Group (no-op if group not provisioned).
        if let defaults = AppGroupResolver.defaults {
            defaults.set(progress, forKey: "widgetNowPlayingProgress")
            defaults.set(subtitle, forKey: "widgetNowPlayingSubtitle")
            defaults.set(chapterTitle, forKey: "widgetNowPlayingChapter")
            defaults.set(Array(upNextTitles.prefix(3)), forKey: "widgetUpNextTitles")
            let progressBucket = Int((progress * 20).rounded())
            if title != lastWidgetTitle
                || isPlaying != lastWidgetIsPlaying
                || progressBucket != lastWidgetProgressBucket {
                lastWidgetTitle = title
                lastWidgetIsPlaying = isPlaying
                lastWidgetProgressBucket = progressBucket
                defaults.set(title, forKey: "widgetNowPlayingTitle")
                defaults.set(isPlaying, forKey: "widgetNowPlayingIsPlaying")
                WidgetCenter.shared.reloadTimelines(ofKind: "PocketVoiceNowPlaying")
            }
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled, let title, let clipKey else {
            if title == nil { end() }
            return
        }
        generation += 1
        let currentGeneration = generation
        let state = NowPlayingAttributes.ContentState(
            title: title,
            isPlaying: isPlaying,
            elapsed: safeElapsed,
            duration: safeDuration,
            clipKey: clipKey,
            subtitle: subtitle,
            chapterTitle: chapterTitle
        )
        let staleDate = (isPlaying && safeDuration > safeElapsed)
            ? Date().addingTimeInterval(safeDuration - safeElapsed) : nil
        let content = ActivityContent(state: state, staleDate: staleDate)

        Task { [weak self] in
            guard let self, self.generation == currentGeneration else { return }
            let existing = Activity<NowPlayingAttributes>.activities
            if let match = existing.first {
                for other in existing.dropFirst() {
                    await other.end(nil, dismissalPolicy: .immediate)
                }
                guard self.generation == currentGeneration else { return }
                self.activity = match
                await match.update(content)
                // A newer update/end may have landed during the await;
                // do not keep pointing at a superseded activity.
                if self.generation != currentGeneration { self.activity = nil }
            } else {
                guard self.generation == currentGeneration else { return }
                self.activity = try? Activity.request(
                    attributes: NowPlayingAttributes(clipKey: "player"),
                    content: content
                )
            }
        }
    }

    func end() {
        generation += 1
        let currentGeneration = generation
        activity = nil
        // Clear the widget snapshot too, or the home-screen widget
        // keeps showing a finished clip as "Now playing".
        lastWidgetTitle = nil
        lastWidgetIsPlaying = nil
        lastWidgetProgressBucket = -1
        if let defaults = AppGroupResolver.defaults {
            defaults.removeObject(forKey: "widgetNowPlayingTitle")
            defaults.removeObject(forKey: "widgetNowPlayingSubtitle")
            defaults.removeObject(forKey: "widgetNowPlayingChapter")
            defaults.removeObject(forKey: "widgetUpNextTitles")
            defaults.set(0.0, forKey: "widgetNowPlayingProgress")
            defaults.set(false, forKey: "widgetNowPlayingIsPlaying")
            WidgetCenter.shared.reloadTimelines(ofKind: "PocketVoiceNowPlaying")
        }
        Task { [weak self] in
            guard let self, self.generation == currentGeneration else { return }
            for existing in Activity<NowPlayingAttributes>.activities {
                await existing.end(nil, dismissalPolicy: .immediate)
            }
        }
    }
}
