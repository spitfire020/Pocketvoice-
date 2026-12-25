import Observation
import SwiftUI
import UIKit

// MARK: - PocketVoice design system
//
// One calm, warm-charcoal system for every screen (shell, Add and Stats
// included — no second hardcoded-grey system):
//   background #0E0E11 · surface #1A1A1E · elevated #232329
//   mint #2EE6A8 is the only accent, reserved for interactive / playing
//   states. Everything else is warm neutral. SF Pro for UI, New York
//   (`.serif`) for titles and the reader. 20pt screen margins, 20pt card
//   radius, hairline borders, no decorative colour or gradients.

/// Listening modes: one tap retunes chrome, highlight, speed and sleep.
enum ListeningMode: String, CaseIterable, Identifiable {
    case focus, flow, sleep
    var id: String { rawValue }
    var title: String {
        switch self {
        case .focus: return "Focus"
        case .flow: return "Flow"
        case .sleep: return "Sleep"
        }
    }
    var systemImage: String {
        switch self {
        case .focus: return "scope"
        case .flow: return "wind"
        case .sleep: return "moon.zzz.fill"
        }
    }
    var detail: String {
        switch self {
        case .focus: return "Controls stay, word karaoke, follow along."
        case .flow: return "Zero-chrome, sentence highlight, brisker pace."
        case .sleep: return "Dimmed, slower, 15-minute fade-out timer."
        }
    }
    var suggestedRate: Float {
        switch self {
        case .focus: return 1.0
        case .flow: return 1.25
        case .sleep: return 0.9
        }
    }
}

enum SurfaceStyle {
    case hero
    case standard
    case subtle
}

/// Legacy palette cases are kept so persisted values and the widget app
/// group keep decoding, but every case now resolves to the single
/// warm-charcoal / mint system above.
enum StudioPalette: String, CaseIterable, Identifiable {
    case iris
    case ember
    case emerald
    case graphite

    var id: String { rawValue }
    var title: String { "Warm charcoal" }
    var tagline: String { "Mint accent" }

    var primaryLight: Color { Theme.accentColor }
    var primaryDark: Color { Theme.accentColor }
    var secondaryLight: Color { Theme.textSecondary }
    var secondaryDark: Color { Theme.textSecondary }
    var tertiary: Color { Theme.accentColor }

    func primaryButtonForeground(for scheme: ColorScheme) -> Color { Theme.onAccent }
    func canvas(for scheme: ColorScheme) -> Color { Theme.backgroundColor }

    func surface(for style: SurfaceStyle, scheme: ColorScheme) -> Color {
        switch style {
        case .hero: return Theme.elevatedColor
        case .standard: return Theme.surfaceColor
        case .subtle: return Theme.elevatedColor
        }
    }

    func swatchGradient(for scheme: ColorScheme) -> LinearGradient {
        LinearGradient(colors: [Theme.accentColor, Theme.accentColor],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    func ctaGradient(for scheme: ColorScheme) -> LinearGradient {
        LinearGradient(colors: [Theme.accentColor, Theme.accentColor],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

@Observable
final class ThemeManager {
    static let shared = ThemeManager()
    private static let defaultsKey = "studioPalette"

    var palette: StudioPalette {
        didSet {
            UserDefaults.standard.set(palette.rawValue, forKey: Self.defaultsKey)
            Self.syncToAppGroup(palette.rawValue)
        }
    }

    private init() {
        let saved = UserDefaults.standard.string(forKey: Self.defaultsKey)
        let resolved = saved.flatMap(StudioPalette.init(rawValue:)) ?? .graphite
        palette = resolved
        Self.syncToAppGroup(resolved.rawValue)
    }

    private static func syncToAppGroup(_ rawValue: String) {
        if let group = AppGroupResolver.defaults {
            group.set(rawValue, forKey: defaultsKey)
        }
    }
}

/// PocketVoice design tokens.
enum Theme {
    // Core palette (exact values from the redesign spec).
    static let backgroundColor = Color(red: 14 / 255, green: 14 / 255, blue: 17 / 255)   // #0E0E11
    static let surfaceColor = Color(red: 26 / 255, green: 26 / 255, blue: 30 / 255)      // #1A1A1E
    static let elevatedColor = Color(red: 35 / 255, green: 35 / 255, blue: 41 / 255)     // #232329
    static let accentColor = Color(red: 46 / 255, green: 230 / 255, blue: 168 / 255)     // #2EE6A8
    static let onAccent = backgroundColor
    static let textPrimary = Color(red: 244 / 255, green: 241 / 255, blue: 234 / 255)    // warm white
    static let textSecondary = Color(red: 169 / 255, green: 164 / 255, blue: 155 / 255)  // warm grey
    static let textHint = Color(red: 142 / 255, green: 138 / 255, blue: 130 / 255)
    static let hairline = Color.white.opacity(0.08)
    /// Semantic only (errors / recording), never decorative.
    static let danger = Color(red: 1.0, green: 0.42, blue: 0.37)

    static let screenMargin: CGFloat = 20
    static let cardRadius: CGFloat = 20
    static let controlRadius: CGFloat = 14
    static let pillRadius: CGFloat = 999
    static let minTouchTarget: CGFloat = 44

    // Type: SF Pro for UI, New York for titles / reader.
    static func titleFont(_ style: Font.TextStyle = .title2) -> Font {
        .system(style, design: .serif).weight(.semibold)
    }
    static var headlineFont: Font { .system(.headline, design: .serif).weight(.semibold) }

    static var palette: StudioPalette { ThemeManager.shared.palette }
    static var accent: Color { accentColor }
    static var accentDark: Color { accentColor }
    static var accentSecondary: Color { textSecondary }
    static var accentTertiary: Color { accentColor }

    static func adaptiveAccent(for scheme: ColorScheme) -> Color { accentColor }
    static func success(for scheme: ColorScheme) -> Color { accentColor }
    static func secondaryText(for scheme: ColorScheme) -> Color { textSecondary }
    static func hintText(for scheme: ColorScheme) -> Color { textHint }

    static var gradient: LinearGradient {
        LinearGradient(colors: [accentColor, accentColor], startPoint: .top, endPoint: .bottom)
    }
    static func gradient(for scheme: ColorScheme) -> LinearGradient { gradient }

    /// Ambient cover colour: a muted, book-cloth tone derived from the
    /// document or voice name. It tints covers/orbs only — mint stays
    /// the interactive/playing signal.
    static func coverColor(seed: String) -> Color {
        let palette: [(Double, Double, Double)] = [
            (0.45, 0.32, 0.22), // terracotta cloth
            (0.32, 0.42, 0.34), // sage
            (0.30, 0.38, 0.52), // dusty blue
            (0.44, 0.34, 0.48), // plum
            (0.52, 0.42, 0.24), // ochre
            (0.28, 0.44, 0.46), // deep teal
            (0.50, 0.30, 0.34), // burgundy
            (0.36, 0.36, 0.30), // olive stone
        ]
        let index = abs(seed.unicodeScalars.reduce(0) { $0 + Int($1.value) * 31 }) % palette.count
        let (r, g, b) = palette[index]
        return Color(red: r, green: g, blue: b)
    }

    static func coverGradient(seed: String) -> LinearGradient {
        let base = coverColor(seed: seed)
        return LinearGradient(colors: [base, base.opacity(0.72)],
                              startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    static func orbGradient(seed: String) -> LinearGradient {
        coverGradient(seed: seed)
    }

    static func hairlineBorder(for style: SurfaceStyle, scheme: ColorScheme) -> LinearGradient {
        LinearGradient(colors: [Color.white.opacity(0.09), Color.white.opacity(0.05)],
                       startPoint: .top, endPoint: .bottom)
    }
}

// MARK: - Shared Formatters

enum PocketFormatters {
    static func time(_ seconds: TimeInterval) -> String {
        let safe = seconds.isFinite ? max(0, seconds) : 0
        let total = Int(safe.rounded())
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// Formats playback rates cleanly without rounding 1.25× to 1.2×.
    static func speed(_ rate: Float) -> String {
        let safe = rate.isFinite ? max(0.25, rate) : 1.0
        let rounded = (Double(safe) * 100).rounded() / 100
        if rounded == rounded.rounded() {
            return String(format: "%.0f×", rounded)
        }
        var formatted = String(format: "%.2f", rounded)
        while formatted.hasSuffix("0") {
            formatted.removeLast()
        }
        if formatted.hasSuffix(".") {
            formatted.removeLast()
        }
        return "\(formatted)×"
    }

    static func eta(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "Estimating time…" }
        if seconds < 1 { return "Almost done" }
        let rounded = Int(seconds.rounded())
        if rounded < 60 { return "About \(rounded)s left" }
        let mins = rounded / 60
        let secs = rounded % 60
        return secs == 0 ? "About \(mins)m left" : "About \(mins)m \(secs)s left"
    }

    static func elapsed(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0s" }
        let rounded = Int(seconds.rounded(.down))
        if rounded < 60 { return "\(rounded)s" }
        return "\(rounded / 60)m \(String(format: "%02d", rounded % 60))s"
    }

    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, count), countStyle: .file)
    }

    static func cleanDomain(from urlString: String?) -> String? {
        guard let urlString, let host = URL(string: urlString)?.host, !host.isEmpty else {
            return nil
        }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}

/// VoiceOver announcements for state changes that are otherwise visual only.
enum AccessibilityAnnouncer {
    static func announce(_ message: String) {
        UIAccessibility.post(notification: .announcement, argument: message)
    }
}

// MARK: - Background & cards

/// Solid warm-charcoal canvas. No glows, no decorative colour.
struct AppBackground: View {
    var body: some View {
        Theme.backgroundColor.ignoresSafeArea()
    }
}

/// Solid surface card: 20pt radius, hairline border, quiet shadow.
struct Card<Content: View>: View {
    var style: SurfaceStyle = .standard
    var padding: CGFloat = 16
    @Environment(\.colorScheme) private var colorScheme
    @ViewBuilder var content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
        content
            .padding(padding)
            .background(Theme.palette.surface(for: style, scheme: colorScheme), in: shape)
            .overlay(shape.strokeBorder(Theme.hairline, lineWidth: 0.75))
            .shadow(color: Color.black.opacity(style == .subtle ? 0 : 0.25),
                    radius: 12, x: 0, y: 6)
    }
}

// MARK: - Buttons, chips & pills

/// Primary action: solid mint, charcoal label. Mint means "tap / playing".
struct PrimaryButton: View {
    var title: String
    var systemImage: String?
    var isLoading = false
    var isEnabled = true
    var action: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
        Button(action: action) {
            HStack(spacing: 8) {
                if isLoading {
                    ProgressView().tint(isEnabled ? Theme.onAccent : Theme.textSecondary)
                } else if let systemImage {
                    Image(systemName: systemImage).font(.subheadline.weight(.semibold))
                }
                Text(title).font(.headline.weight(.semibold)).lineLimit(1)
            }
            .foregroundStyle(isEnabled ? Theme.onAccent : Theme.textSecondary)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
            .frame(minHeight: 52)
            .background(isEnabled ? Theme.accentColor : Theme.elevatedColor, in: shape)
            .contentShape(shape)
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(!isEnabled || isLoading)
        .accessibilityLabel(title)
    }
}

struct PressableButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(reduceMotion ? 1 : (configuration.isPressed ? 0.98 : 1))
            .opacity(configuration.isPressed ? 0.88 : 1)
            .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.8),
                       value: configuration.isPressed)
    }
}

/// Quiet metadata pill. Neutral unless a semantic tint is passed.
struct StatusPill: View {
    var title: String
    var systemImage: String? = nil
    var tint: Color? = nil

    var body: some View {
        let color = tint ?? Theme.textSecondary
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage).font(.caption2.weight(.bold))
            }
            Text(title).font(.caption2.weight(.semibold)).lineLimit(1)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(Theme.elevatedColor, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.5))
    }
}

/// 44pt action chip. Active = mint (interactive state only).
struct QuickActionChip: View {
    var title: String
    var systemImage: String? = nil
    var isActive = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let systemImage {
                    Image(systemName: systemImage).font(.subheadline.weight(.semibold))
                }
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
            }
            .foregroundStyle(isActive ? Theme.accentColor : Theme.textPrimary)
            .padding(.horizontal, 14)
            .frame(minHeight: Theme.minTouchTarget)
            .background(isActive ? Theme.accentColor.opacity(0.14) : Theme.elevatedColor,
                        in: Capsule())
            .overlay(Capsule().strokeBorder(
                isActive ? Theme.accentColor.opacity(0.45) : Theme.hairline, lineWidth: 0.75))
            .contentShape(Capsule())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel(title)
        .accessibilityAddTraits(isActive ? [.isSelected] : [])
    }
}

/// Minimal horizontal step indicator for multi-step flows (e.g. Clone).
struct StepIndicator: View {
    var steps: [String]
    var currentIndex: Int

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, title in
                let isDone = index < currentIndex
                let isCurrent = index == currentIndex
                HStack(spacing: 5) {
                    ZStack {
                        Circle()
                            .fill(isDone || isCurrent ? Theme.accentColor : Theme.elevatedColor)
                            .frame(width: 22, height: 22)
                        if isDone {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(Theme.onAccent)
                        } else {
                            Text("\(index + 1)")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(isCurrent ? Theme.onAccent : Theme.textSecondary)
                        }
                    }
                    Text(title)
                        .font(.caption.weight(isCurrent ? .bold : .medium))
                        .foregroundStyle(isCurrent ? Theme.textPrimary : Theme.textSecondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                if index < steps.count - 1 {
                    Capsule()
                        .fill(isDone ? Theme.accentColor.opacity(0.6) : Theme.hairline)
                        .frame(minWidth: 10, maxWidth: .infinity)
                        .frame(height: 2)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(min(currentIndex + 1, steps.count)) of \(steps.count): \(steps.indices.contains(currentIndex) ? steps[currentIndex] : "")")
    }
}

// MARK: - Media identity & visuals

/// Neutral circular avatar: initials on elevated surface, hairline ring.
/// Mint is reserved for the cloned badge / selection ring drawn by callers.
struct VoiceAvatar: View {
    var name: String
    var size: CGFloat = 46
    var isCloned = false
    var isPlaceholder = false

    private var initials: String {
        if isPlaceholder { return "" }
        return name.split(separator: " ").prefix(2).compactMap { $0.first }
            .map(String.init).joined().uppercased()
    }

    var body: some View {
        ZStack {
            Circle().fill(isPlaceholder
                          ? AnyShapeStyle(Theme.elevatedColor)
                          : AnyShapeStyle(Theme.coverGradient(seed: name)))
            Circle().strokeBorder(Theme.hairline, lineWidth: 0.75)
            if isPlaceholder {
                Image(systemName: "waveform")
                    .font(.system(size: size * 0.36, weight: .semibold))
                    .foregroundStyle(Theme.textSecondary)
            } else {
                Text(initials.isEmpty ? "?" : initials)
                    .font(.system(size: size * 0.34, weight: .semibold, design: .serif))
                    .foregroundStyle(Theme.textPrimary)
            }
            if isCloned && !isPlaceholder {
                Image(systemName: "person.wave.2.fill")
                    .font(.system(size: max(8, size * 0.21), weight: .bold))
                    .foregroundStyle(Theme.onAccent)
                    .padding(size > 38 ? 3.5 : 2.5)
                    .background(Theme.accentColor, in: Circle())
                    .overlay(Circle().strokeBorder(Theme.backgroundColor, lineWidth: 1.5))
                    .offset(x: size * 0.34, y: size * 0.34)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Equalizer bars: mint while playing/recording-active, warm grey at rest.
struct WaveformView: View {
    var isActive: Bool
    var color: Color? = nil
    var barCount = 28
    var level: Float? = nil
    var maxHeight: CGFloat = 44
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let barColor = color ?? (isActive ? Theme.accentColor : Theme.textHint)
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isActive || reduceMotion)) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate
            HStack(alignment: .center, spacing: 3) {
                ForEach(0..<barCount, id: \.self) { index in
                    Capsule()
                        .fill(barColor)
                        .frame(width: 3, height: barHeight(index: index, time: time))
                }
            }
            .frame(height: maxHeight)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: isActive)
        }
        .accessibilityHidden(true)
    }

    private func barHeight(index: Int, time: TimeInterval) -> CGFloat {
        let idle = max(3, min(4, maxHeight * 0.12))
        guard isActive else { return idle }
        if reduceMotion { return max(idle + 2, maxHeight * 0.42) }
        let center = Double(max(1, barCount - 1)) / 2.0
        let normalizedDist = abs(Double(index) - center) / max(1.0, center)
        let envelope = max(0.38, 1.0 - normalizedDist * normalizedDist * 0.58)
        let phase = Double(index) * 0.58
        let wave = sin(time * 5.8 + phase) * 0.45 + sin(time * 9.1 + phase * 1.65) * 0.30 + 0.85
        let amplitude: Double
        if let level {
            amplitude = 0.22 + Double(max(0, min(1, level))) * 0.78
        } else {
            amplitude = 1.0
        }
        let scale = Double(maxHeight) / 44.0
        let ceiling = max(idle + 2, maxHeight - 2)
        return CGFloat(max(Double(idle), min(Double(ceiling), wave * 28 * envelope * amplitude * scale)))
    }
}

/// Section heading: New York title, SF Pro subtitle.
struct SectionTitle: View {
    var title: String
    var subtitle: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(Theme.headlineFont).foregroundStyle(Theme.textPrimary)
            if let subtitle {
                Text(subtitle).font(.caption).foregroundStyle(Theme.textSecondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// Empty state with an optional one-tap call to action.
struct EmptyStateView: View {
    var systemImage: String
    var title: String
    var message: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 26, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
                .frame(width: 64, height: 64)
                .background(Theme.elevatedColor, in: Circle())
                .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 0.75))
                .accessibilityHidden(true)
            Text(title).font(Theme.titleFont(.title3)).foregroundStyle(Theme.textPrimary)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
            if let actionTitle, let action {
                PrimaryButton(title: actionTitle, action: action)
                    .frame(maxWidth: 240)
                    .padding(.top, 4)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity)
    }
}

/// Inline error banner (semantic danger tint on surface).
struct ErrorBanner: View {
    var message: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(Theme.danger)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(message).font(.subheadline).foregroundStyle(Theme.textPrimary)
                if let actionTitle, let action {
                    Button(actionTitle, action: action)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.accentColor)
                        .frame(minHeight: Theme.minTouchTarget)
                }
            }
            Spacer()
        }
        .padding(14)
        .background(Theme.surfaceColor, in: shape)
        .overlay(shape.strokeBorder(Theme.danger.opacity(0.35), lineWidth: 0.75))
        .accessibilityElement(children: .combine)
    }
}
