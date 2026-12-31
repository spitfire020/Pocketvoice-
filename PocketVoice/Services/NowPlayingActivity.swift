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
    private var lastWidgetSubtitle: String?
    private var lastWidgetChapter: String?
    private var lastWidgetUpNext: [String] = []
    private var generation = 0
    /// Serialises Activity update/end so an older update cannot land
    /// after a newer one (generation check alone was before the await).
    private var activityTask: Task<Void, Never>?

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
        // Write only when the snapshot actually changed.
        if let defaults = AppGroupResolver.defaults {
            let progressBucket = Int((progress * 20).rounded())
            let upNext = Array(upNextTitles.prefix(3))
            if title != lastWidgetTitle
                || isPlaying != lastWidgetIsPlaying
                || progressBucket != lastWidgetProgressBucket
                || subtitle != lastWidgetSubtitle
                || chapterTitle != lastWidgetChapter
                || upNext != lastWidgetUpNext {
                lastWidgetTitle = title
                lastWidgetIsPlaying = isPlaying
                lastWidgetProgressBucket = progressBucket
                lastWidgetSubtitle = subtitle
                lastWidgetChapter = chapterTitle
                lastWidgetUpNext = upNext
                defaults.set(progress, forKey: "widgetNowPlayingProgress")
                defaults.set(subtitle, forKey: "widgetNowPlayingSubtitle")
                defaults.set(chapterTitle, forKey: "widgetNowPlayingChapter")
                defaults.set(upNext, forKey: "widgetUpNextTitles")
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
        // Always set a stale date so a killed app's activity expires
        // instead of showing stale playback forever.
        let staleDate = (isPlaying && safeDuration > safeElapsed)
            ? Date().addingTimeInterval(safeDuration - safeElapsed)
            : Date().addingTimeInterval(15 * 60)
        let content = ActivityContent(state: state, staleDate: staleDate)

        let previousTask = activityTask
        activityTask = Task { [weak self] in
            await previousTask?.value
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
        lastWidgetSubtitle = nil
        lastWidgetChapter = nil
        lastWidgetUpNext = []
        if let defaults = AppGroupResolver.defaults {
            defaults.removeObject(forKey: "widgetNowPlayingTitle")
            defaults.removeObject(forKey: "widgetNowPlayingSubtitle")
            defaults.removeObject(forKey: "widgetNowPlayingChapter")
            defaults.removeObject(forKey: "widgetUpNextTitles")
            defaults.set(0.0, forKey: "widgetNowPlayingProgress")
            defaults.set(false, forKey: "widgetNowPlayingIsPlaying")
            WidgetCenter.shared.reloadTimelines(ofKind: "PocketVoiceNowPlaying")
        }
        let previousTask = activityTask
        activityTask = Task { [weak self] in
            await previousTask?.value
            guard let self, self.generation == currentGeneration else { return }
            for existing in Activity<NowPlayingAttributes>.activities {
                await existing.end(nil, dismissalPolicy: .immediate)
            }
        }
    }
}
