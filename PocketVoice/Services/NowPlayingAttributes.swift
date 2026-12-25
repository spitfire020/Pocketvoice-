import ActivityKit
import AppIntents
import Foundation
import SwiftUI

/// Shared between the app and the widget extension (compiled into both targets).
struct NowPlayingAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var title: String
        var isPlaying: Bool
        var elapsed: Double
        var duration: Double
    }
    var clipKey: String
}

/// Shared App Group palette key + color lookup so widgets and Live Activities
/// match the user's selected StudioPalette live without extra target files.
enum WidgetPalette {
    /// Resolved (provisioned) App Group, or nil. See AppGroupResolver.
    static var appGroupID: String? { AppGroupResolver.resolvedID }
    static let defaultsKey = "studioPalette"

    /// Mint #2EE6A8 — the single accent, for playing/interactive states.
    static func accentColor(for scheme: ColorScheme = .dark) -> Color {
        Color(red: 46 / 255, green: 230 / 255, blue: 168 / 255)
    }
}

extension Notification.Name {
    static let pocketVoiceTogglePlayback = Notification.Name("com.vignesh.pocketvoice.togglePlayback")
}

/// Interactive Lock Screen / Dynamic Island play/pause button.
/// Runs in the host app process and notifies `AppState`.
struct TogglePlaybackIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Play or Pause"
    static let openAppWhenRun = false

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            NotificationCenter.default.post(name: .pocketVoiceTogglePlayback, object: nil)
        }
        return .result()
    }
}
