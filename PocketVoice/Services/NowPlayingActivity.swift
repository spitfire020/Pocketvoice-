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

        // Blank titles/subtitles become nil (widget placeholder, no
        // blank Live Activity); Up Next is capped and de-duplicated.
        let cappedTitle = WidgetSnapshotLogic.cappedText(title)
        let cappedSubtitle = WidgetSnapshotLogic.cappedText(subtitle)
        let cappedChapter = WidgetSnapshotLogic.cappedText(chapterTitle)
        let cappedUpNext = WidgetSnapshotLogic.cappedUpNext(upNextTitles)
        // Widget snapshot via App Group (no-op if group not provisioned).
        if let defaults = AppGroupResolver.defaults {
            defaults.set(progress, forKey: "widgetNowPlayingProgress")
            // Timestamp on every update: the widget's stale-playing
            // guard is inert without it.
            defaults.set(Date(), forKey: "widgetNowPlayingUpdatedAt")
            let progressBucket = WidgetSnapshotLogic.progressBucket(progress)
            if WidgetSnapshotLogic.shouldReload(
                title: cappedTitle, subtitle: cappedSubtitle,
                chapter: cappedChapter, upNext: cappedUpNext,
                isPlaying: isPlaying, progress: progress,
                lastTitle: lastWidgetTitle,
                lastSubtitle: lastWidgetSubtitle,
                lastChapter: lastWidgetChapter,
                lastUpNext: lastWidgetUpNext,
                lastIsPlaying: lastWidgetIsPlaying,
                lastProgressBucket: lastWidgetProgressBucket) {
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
                WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshotLogic.kind)
            }
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled,
              let state = LiveActivityLogic.contentState(
                title: cappedTitle, isPlaying: isPlaying,
                elapsed: safeElapsed, duration: safeDuration,
                clipKey: clipKey, subtitle: cappedSubtitle,
                chapterTitle: cappedChapter) else {
            if cappedTitle == nil {
                end()
            } else {
                // Live Activities disabled (or no clip identity):
                // end any existing activity so it cannot show
                // stale playback, but keep the widget snapshot
                // updated above.
                endLiveActivityOnly()
            }
            return
        }
        generation += 1
        let currentGeneration = generation
        // Always set a stale date (paused: 15 min, main's stricter
        // bound) so a killed app's activity expires instead of
        // showing stale playback forever.
        let staleDate = LiveActivityLogic.staleDate(
            isPlaying: isPlaying, elapsed: safeElapsed,
            duration: safeDuration)
        let content = ActivityContent(state: state, staleDate: staleDate)

        let previousTask = activityTask
        activityTask = Task { [weak self] in
            await previousTask?.value
            guard let self, self.generation == currentGeneration else { return }
            let existing = Activity<NowPlayingAttributes>.activities
            let match = existing.first {
                $0.content.state.clipKey == state.clipKey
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
                    attributes: NowPlayingAttributes(clipKey: state.clipKey),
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
            WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshotLogic.kind)
        }
        endLiveActivityOnly(generation: currentGeneration)
    }

    private func endLiveActivityOnly(generation existingGeneration: Int? = nil) {
        let currentGeneration: Int
        if let existingGeneration {
            currentGeneration = existingGeneration
        } else {
            generation += 1
            currentGeneration = generation
            activity = nil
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
