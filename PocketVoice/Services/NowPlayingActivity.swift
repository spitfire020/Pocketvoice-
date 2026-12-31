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
    private var lastWidgetSubtitle: String?
    private var lastWidgetChapter: String?
    private var lastWidgetUpNext: [String] = []
    private var lastWidgetIsPlaying: Bool?
    private var lastWidgetProgressBucket: Int = -1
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

        let cappedTitle = title.map { String($0.prefix(200)) }
        let cappedSubtitle = subtitle.map { String($0.prefix(200)) }
        let cappedChapter = chapterTitle.map { String($0.prefix(200)) }
        let cappedUpNext = Array(upNextTitles.prefix(3)).map {
            String($0.prefix(200))
        }
        // Widget snapshot via App Group (no-op if group not provisioned).
        if let defaults = AppGroupResolver.defaults {
            defaults.set(progress, forKey: "widgetNowPlayingProgress")
            // Timestamp on every update: the widget's stale-playing
            // guard is inert without it.
            defaults.set(Date(), forKey: "widgetNowPlayingUpdatedAt")
            let progressBucket = Int((progress * 20).rounded())
            if cappedTitle != lastWidgetTitle
                || cappedSubtitle != lastWidgetSubtitle
                || cappedChapter != lastWidgetChapter
                || cappedUpNext != lastWidgetUpNext
                || isPlaying != lastWidgetIsPlaying
                || progressBucket != lastWidgetProgressBucket {
                lastWidgetTitle = cappedTitle
                lastWidgetSubtitle = cappedSubtitle
                lastWidgetChapter = cappedChapter
                lastWidgetUpNext = cappedUpNext
                lastWidgetIsPlaying = isPlaying
                lastWidgetProgressBucket = progressBucket
                defaults.set(cappedTitle, forKey: "widgetNowPlayingTitle")
                defaults.set(cappedSubtitle, forKey: "widgetNowPlayingSubtitle")
                defaults.set(cappedChapter, forKey: "widgetNowPlayingChapter")
                defaults.set(cappedUpNext, forKey: "widgetUpNextTitles")
                defaults.set(isPlaying, forKey: "widgetNowPlayingIsPlaying")
                WidgetCenter.shared.reloadTimelines(ofKind: "PocketVoiceNowPlaying")
            }
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled,
              let title = cappedTitle, let clipKey else {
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
            subtitle: cappedSubtitle,
            chapterTitle: cappedChapter
        )
        // Always set a stale date (paused: 15 min, main's stricter
        // bound) so a killed app's activity expires instead of
        // showing stale playback forever.
        let staleDate = (isPlaying && safeDuration > safeElapsed)
            ? Date().addingTimeInterval(safeDuration - safeElapsed)
            : Date().addingTimeInterval(15 * 60)
        let content = ActivityContent(state: state, staleDate: staleDate)

        let previousTask = activityTask
        activityTask = Task { [weak self] in
            await previousTask?.value
            guard let self, self.generation == currentGeneration else { return }
            let existing = Activity<NowPlayingAttributes>.activities
            let match = existing.first {
                $0.content.state.clipKey == clipKey
            } ?? existing.first
            if let match {
                for other in existing where other.id != match.id {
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
        lastWidgetSubtitle = nil
        lastWidgetChapter = nil
        lastWidgetUpNext = []
        lastWidgetIsPlaying = nil
        lastWidgetProgressBucket = -1
        if let defaults = AppGroupResolver.defaults {
            defaults.removeObject(forKey: "widgetNowPlayingUpdatedAt")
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
