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
    private var generation = 0

    func update(title: String?, isPlaying: Bool, elapsed: Double, duration: Double, clipKey: String?) {
        // Widget snapshot via App Group (no-op if group not provisioned).
        if (title != lastWidgetTitle || isPlaying != lastWidgetIsPlaying),
           let defaults = AppGroupResolver.defaults {
            lastWidgetTitle = title
            lastWidgetIsPlaying = isPlaying
            defaults.set(title, forKey: "widgetNowPlayingTitle")
            defaults.set(isPlaying, forKey: "widgetNowPlayingIsPlaying")
            WidgetCenter.shared.reloadTimelines(ofKind: "PocketVoiceNowPlaying")
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled, let title, let clipKey else {
            if title == nil { end() }
            return
        }
        generation += 1
        let currentGeneration = generation
        let safeDuration = duration.isFinite ? max(0, duration) : 0
        let safeElapsed = elapsed.isFinite ? min(max(0, elapsed), safeDuration) : 0
        let state = NowPlayingAttributes.ContentState(
            title: title, isPlaying: isPlaying, elapsed: safeElapsed, duration: safeDuration)
        let staleDate = (isPlaying && safeDuration > safeElapsed)
            ? Date().addingTimeInterval(safeDuration - safeElapsed) : nil
        let content = ActivityContent(state: state, staleDate: staleDate)

        Task { [weak self] in
            guard let self, self.generation == currentGeneration else { return }
            let existing = Activity<NowPlayingAttributes>.activities
            if let match = existing.first(where: { $0.attributes.clipKey == clipKey }) {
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
                for other in existing {
                    await other.end(nil, dismissalPolicy: .immediate)
                }
                guard self.generation == currentGeneration else { return }
                self.activity = try? Activity.request(
                    attributes: NowPlayingAttributes(clipKey: clipKey),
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
        if let defaults = AppGroupResolver.defaults {
            defaults.removeObject(forKey: "widgetNowPlayingTitle")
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
