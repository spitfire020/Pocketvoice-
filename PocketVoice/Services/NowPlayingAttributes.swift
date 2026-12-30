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

    /// Shared Paper Reader tokens for widgets, Live Activities, and the
    /// Share Extension. Values match `Theme` in DesignSystem.swift.
    static func canvas(for scheme: ColorScheme) -> Color {
        PaperPalette.canvas(dark: scheme == .dark).color
    }
    static func card(for scheme: ColorScheme) -> Color {
        PaperPalette.card(dark: scheme == .dark).color
    }
    static func ink(for scheme: ColorScheme) -> Color {
        PaperPalette.ink(dark: scheme == .dark).color
    }
    static func muted(for scheme: ColorScheme) -> Color {
        PaperPalette.muted(dark: scheme == .dark).color
    }
    static func onAccent(for scheme: ColorScheme) -> Color {
        PaperPalette.ink(dark: scheme == .dark).color
    }

    /// Paper Reader amber — the single accent, for playing/interactive states.
    static func accentColor(for scheme: ColorScheme = .dark) -> Color {
        PaperPalette.amber(dark: scheme == .dark).color
    }
}

extension Notification.Name {
    static let pocketVoiceTogglePlayback = Notification.Name("com.vignesh.pocketvoice.togglePlayback")
    static let pocketVoiceSkipBackward = Notification.Name("com.vignesh.pocketvoice.skipBackward")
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

/// Interactive Lock Screen / Dynamic Island -15s rewind button.
/// Runs in the host app process and notifies `AppState`.
struct SkipBackwardIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Back 15 Seconds"
    static let openAppWhenRun = false

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            NotificationCenter.default.post(name: .pocketVoiceSkipBackward, object: nil)
        }
        return .result()
    }
}
