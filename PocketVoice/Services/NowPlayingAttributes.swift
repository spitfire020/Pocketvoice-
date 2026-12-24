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
    static let appGroupID = "group.com.vignesh.pocketvoice"
    static let defaultsKey = "studioPalette"

    static func accentColor(for scheme: ColorScheme = .dark) -> Color {
        var raw: String?
        if FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) != nil,
           let group = UserDefaults(suiteName: appGroupID) {
            raw = group.string(forKey: defaultsKey)
        }
        let palette = raw ?? UserDefaults.standard.string(forKey: defaultsKey) ?? "iris"
        switch palette {
        case "ember":
            return scheme == .dark
                ? Color(red: 0.96, green: 0.39, blue: 0.24)
                : Color(red: 0.85, green: 0.28, blue: 0.12)
        case "emerald":
            return scheme == .dark
                ? Color(red: 0.16, green: 0.78, blue: 0.67)
                : Color(red: 0.04, green: 0.50, blue: 0.44)
        case "graphite":
            return scheme == .dark
                ? Color(red: 0.88, green: 0.89, blue: 0.93)
                : Color(red: 0.13, green: 0.14, blue: 0.18)
        default:
            return scheme == .dark
                ? Color(red: 0.44, green: 0.41, blue: 1.00)
                : Color(red: 0.29, green: 0.26, blue: 0.91)
        }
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
