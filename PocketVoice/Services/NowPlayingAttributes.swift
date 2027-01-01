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

// MARK: - Widget snapshot / timeline logic (pure, shared app+widget)

/// Sanitisation and timeline planning for the home-screen widget.
/// Lives in this shared file (compiled into both the app and the
/// widget extension) so the app-side snapshot writer and the
/// widget-side reader apply identical bounds, and so the logic is
/// unit testable from the app test target.
enum WidgetSnapshotLogic {
    static let kind = "PocketVoiceNowPlaying"
    static let maxTextCharacters = 200
    static let maxUpNext = 3
    /// Stops showing "playing" after 15 minutes without an update
    /// (covers long chapters without false pauses; a killed app must
    /// not show playing forever).
    static let stalePlayingThreshold: TimeInterval = 15 * 60
    /// Clock-skew allowance: an update timestamp slightly in the
    /// future still counts as proof of life.
    static let futureSkewAllowance: TimeInterval = 60

    /// Caps and trims display text; blank becomes nil so the widget
    /// shows its placeholder instead of an empty title with a play
    /// button.
    static func cappedText(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(maxTextCharacters))
    }

    static func cappedUpNext(_ titles: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for title in titles {
            guard let capped = cappedText(title),
                  seen.insert(capped).inserted else { continue }
            result.append(capped)
            if result.count == maxUpNext { break }
        }
        return result
    }

    static func safeProgress(_ progress: Double) -> Double {
        progress.isFinite ? min(1.0, max(0.0, progress)) : 0
    }

    /// 5%-step bucket used to avoid reloading widget timelines on
    /// every progress tick.
    static func progressBucket(_ progress: Double) -> Int {
        Int((safeProgress(progress) * 20).rounded())
    }

    static func resolvedIsPlaying(
        rawIsPlaying: Bool, updatedAt: Date?, now: Date = .now
    ) -> Bool {
        guard rawIsPlaying, let updatedAt,
              updatedAt.timeIntervalSince1970.isFinite else { return false }
        let age = now.timeIntervalSince(updatedAt)
        return age >= -futureSkewAllowance && age <= stalePlayingThreshold
    }

    /// Timeline plan: while playing, a second entry flips the widget
    /// to not-playing at the stale instant even if the app never
    /// updates again, and the timeline refreshes within a minute;
    /// while paused/idle it refreshes hourly.
    struct TimelinePlan: Equatable {
        var staleEntryDate: Date?
        var refreshDate: Date
    }

    static func timelinePlan(
        isPlaying: Bool, updatedAt: Date?, now: Date
    ) -> TimelinePlan {
        guard isPlaying else {
            return TimelinePlan(
                staleEntryDate: nil,
                refreshDate: now.addingTimeInterval(3_600))
        }
        let staleDate = (updatedAt ?? now)
            .addingTimeInterval(stalePlayingThreshold)
        return TimelinePlan(
            staleEntryDate: staleDate > now ? staleDate : nil,
            refreshDate: min(
                now.addingTimeInterval(60),
                max(now.addingTimeInterval(15), staleDate)))
    }

    /// Whether a snapshot change is worth a timeline reload.
    static func shouldReload(
        title: String?, subtitle: String?, chapter: String?,
        upNext: [String], isPlaying: Bool, progress: Double,
        lastTitle: String?, lastSubtitle: String?, lastChapter: String?,
        lastUpNext: [String], lastIsPlaying: Bool?, lastProgressBucket: Int
    ) -> Bool {
        title != lastTitle || subtitle != lastSubtitle
            || chapter != lastChapter || upNext != lastUpNext
            || isPlaying != lastIsPlaying
            || progressBucket(progress) != lastProgressBucket
    }

    static let continueURL = URL(string: "pocketvoice://continue")
    static func tabURL(_ tab: String) -> URL? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        guard !tab.isEmpty,
              tab.unicodeScalars.allSatisfy({ allowed.contains($0) })
        else { return nil }
        return URL(string: "pocketvoice://tab/\(tab)")
    }
}

// MARK: - Live Activity logic (pure, shared app+widget)

/// Content-state sanitisation and stale-date planning for the Live
/// Activity. The ActivityKit lifecycle itself (request/update/end,
/// authorisation, Dynamic Island rendering) is device-only; every
/// value that can be decided without ActivityKit is decided here.
enum LiveActivityLogic {
    /// Paused activities expire after 15 minutes so a killed app's
    /// activity does not show stale playback forever.
    static let pausedStaleInterval: TimeInterval = 15 * 60

    /// Builds a sanitised content state, or nil when there is
    /// nothing truthful to show (blank title or clip key). Elapsed /
    /// duration are clamped finite and in range.
    static func contentState(
        title: String?, isPlaying: Bool,
        elapsed: Double, duration: Double, clipKey: String?,
        subtitle: String? = nil, chapterTitle: String? = nil
    ) -> NowPlayingAttributes.ContentState? {
        guard let title = WidgetSnapshotLogic.cappedText(title),
              let clipKey = WidgetSnapshotLogic.cappedText(clipKey)
        else { return nil }
        let safeDuration = duration.isFinite ? max(0, duration) : 0
        let safeElapsed = elapsed.isFinite
            ? min(max(0, elapsed), safeDuration) : 0
        return NowPlayingAttributes.ContentState(
            title: title,
            isPlaying: isPlaying,
            elapsed: safeElapsed,
            duration: safeDuration,
            clipKey: clipKey,
            subtitle: WidgetSnapshotLogic.cappedText(subtitle),
            chapterTitle: WidgetSnapshotLogic.cappedText(chapterTitle))
    }

    /// Playing with time remaining: stale at the expected end.
    /// Paused, finished, or unknown duration: stale in 15 minutes.
    static func staleDate(
        isPlaying: Bool, elapsed: Double, duration: Double,
        now: Date = .now
    ) -> Date {
        let safeDuration = duration.isFinite ? max(0, duration) : 0
        let safeElapsed = elapsed.isFinite
            ? min(max(0, elapsed), safeDuration) : 0
        if isPlaying, safeDuration > safeElapsed {
            return now.addingTimeInterval(safeDuration - safeElapsed)
        }
        return now.addingTimeInterval(pausedStaleInterval)
    }

    /// Progress the Lock Screen bar should show: a stale playing
    /// activity reads as finished, never as still ticking.
    static func displayedElapsed(
        state: NowPlayingAttributes.ContentState, isStale: Bool
    ) -> Double {
        (isStale && state.isPlaying) ? state.safeDuration : state.safeElapsed
    }

    static func effectivelyPlaying(
        state: NowPlayingAttributes.ContentState, isStale: Bool
    ) -> Bool {
        state.isPlaying && !isStale
    }
}
