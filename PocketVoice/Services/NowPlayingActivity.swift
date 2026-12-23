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
    private let appGroupID = "group.com.vignesh.pocketvoice"

    func update(title: String?, isPlaying: Bool, elapsed: Double, duration: Double, clipKey: String?) {
        // Widget snapshot via App Group (no-op if group not provisioned).
        if FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) != nil,
           let defaults = UserDefaults(suiteName: appGroupID) {
            defaults.set(title, forKey: "widgetNowPlayingTitle")
            defaults.set(isPlaying, forKey: "widgetNowPlayingIsPlaying")
            WidgetCenter.shared.reloadTimelines(ofKind: "PocketVoiceNowPlaying")
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled, let title, let clipKey else {
            if title == nil { end() }
            return
        }
        let state = NowPlayingAttributes.ContentState(
            title: title, isPlaying: isPlaying, elapsed: elapsed, duration: duration)
        if let activity {
            Task { await activity.update(ActivityContent(state: state, staleDate: nil)) }
        } else {
            activity = try? Activity.request(
                attributes: NowPlayingAttributes(clipKey: clipKey),
                content: ActivityContent(state: state, staleDate: nil))
        }
    }

    func end() {
        guard let activity else { return }
        self.activity = nil
        Task { await activity.end(nil, dismissalPolicy: .immediate) }
    }
}
