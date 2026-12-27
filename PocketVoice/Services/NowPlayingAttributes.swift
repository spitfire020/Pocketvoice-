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
        var clipKey: String = ""
        var subtitle: String? = nil
        var chapterTitle: String? = nil

        /// Finite, clamped values: a NaN/infinite duration or an
        /// elapsed past the end must never reach ProgressView.
        var safeDuration: Double { duration.isFinite ? max(0, duration) : 0 }
        var safeElapsed: Double {
            elapsed.isFinite ? min(max(0, elapsed), safeDuration) : 0
        }
        var progressFraction: Double {
            safeDuration > 0 ? safeElapsed / safeDuration : 0
        }
        /// Wall-clock interval for a self-ticking progress bar while
        /// playing; nil when paused/finished (static bar instead).
        func progressInterval(now: Date = .now) -> ClosedRange<Date>? {
            guard isPlaying, safeDuration > 0, safeElapsed < safeDuration else { return nil }
            let start = now.addingTimeInterval(-safeElapsed)
            return start...start.addingTimeInterval(safeDuration)
        }
    }
    var clipKey: String = "player"
}

/// Shared App Group palette key + color lookup so widgets and Live Activities
/// match the user's selected StudioPalette live without extra target files.
enum WidgetPalette {
    /// Resolved (provisioned) App Group, or nil. See AppGroupResolver.
    static var appGroupID: String? { AppGroupResolver.resolvedID }
    static let defaultsKey = "studioPalette"

    /// Paper Reader amber — the single accent, for playing/interactive states.
    static func accentColor(for scheme: ColorScheme = .dark) -> Color {
        scheme == .dark
            ? Color(red: 245 / 255, green: 158 / 255, blue: 11 / 255)   // #F59E0B
            : Color(red: 217 / 255, green: 119 / 255, blue: 6 / 255)    // #D97706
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
