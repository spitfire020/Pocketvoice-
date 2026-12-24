import Observation
import SwiftUI
import UIKit

// MARK: - Studio Palettes & Live Theme Manager

/// Four handcrafted acoustic studio themes with dedicated light and dark values.
/// Every palette is contrast-tuned for legibility on OLED dark and archival light canvases.
enum StudioPalette: String, CaseIterable, Identifiable {
    case iris
    case ember
    case emerald
    case graphite

    var id: String { rawValue }

    var title: String {
        switch self {
        case .iris: return "Iris"
        case .ember: return "Ember"
        case .emerald: return "Emerald"
        case .graphite: return "Graphite"
        }
    }

    var tagline: String {
        switch self {
        case .iris: return "Cobalt & cyan"
        case .ember: return "Coral & brass"
        case .emerald: return "Teal & linen"
        case .graphite: return "Monochrome"
        }
    }

    var primaryLight: Color {
        switch self {
        case .iris: return Color(red: 0.29, green: 0.26, blue: 0.91)      // #4A42E8
        case .ember: return Color(red: 0.85, green: 0.28, blue: 0.12)     // #D9481F
        case .emerald: return Color(red: 0.04, green: 0.50, blue: 0.44)   // #0A8070
        case .graphite: return Color(red: 0.13, green: 0.14, blue: 0.18)  // #21242E
        }
    }

    var primaryDark: Color {
        switch self {
        case .iris: return Color(red: 0.44, green: 0.41, blue: 1.00)      // #7068FF
        case .ember: return Color(red: 0.96, green: 0.39, blue: 0.24)     // #F5643D
        case .emerald: return Color(red: 0.16, green: 0.78, blue: 0.67)   // #29C7AB
        case .graphite: return Color(red: 0.88, green: 0.89, blue: 0.93)  // #E0E3ED
        }
    }

    var secondaryLight: Color {
        switch self {
        case .iris: return Color(red: 0.05, green: 0.56, blue: 0.72)      // #0D8FB8
        case .ember: return Color(red: 0.78, green: 0.49, blue: 0.11)     // #C77D1C
        case .emerald: return Color(red: 0.12, green: 0.44, blue: 0.66)   // #1F70A8
        case .graphite: return Color(red: 0.34, green: 0.36, blue: 0.42)  // #575C6B
        }
    }

    var secondaryDark: Color {
        switch self {
        case .iris: return Color(red: 0.15, green: 0.75, blue: 0.88)      // #26BFE0
        case .ember: return Color(red: 0.95, green: 0.68, blue: 0.25)     // #F2AD40
        case .emerald: return Color(red: 0.28, green: 0.69, blue: 0.90)   // #47B0E6
        case .graphite: return Color(red: 0.60, green: 0.63, blue: 0.70)  // #99A1B3
        }
    }

    var tertiary: Color {
        switch self {
        case .iris: return Color(red: 0.90, green: 0.33, blue: 0.48)      // rose coral
        case .ember: return Color(red: 0.12, green: 0.62, blue: 0.60)     // deep teal counterbalance
        case .emerald: return Color(red: 0.88, green: 0.56, blue: 0.22)   // warm amber
        case .graphite: return Color(red: 0.85, green: 0.38, blue: 0.30)  // Leica signal red-amber
        }
    }

    /// Primary button foreground keeps strong WCAG contrast even on bright Graphite dark fill.
    func primaryButtonForeground(for scheme: ColorScheme) -> Color {
        if self == .graphite && scheme == .dark {
            return Color(red: 0.06, green: 0.07, blue: 0.09)
        }
        return .white
    }

    func canvas(for scheme: ColorScheme) -> Color {
        if scheme == .dark {
            switch self {
            case .iris: return Color(red: 0.032, green: 0.036, blue: 0.060)     // #08090F OLED midnight
            case .ember: return Color(red: 0.043, green: 0.035, blue: 0.032)    // #0B0908 carbon espresso
            case .emerald: return Color(red: 0.027, green: 0.045, blue: 0.042)  // #070B0B pine obsidian
            case .graphite: return Color(red: 0.028, green: 0.029, blue: 0.034) // #070709 pure studio black
            }
        }
        switch self {
        case .iris: return Color(red: 0.960, green: 0.964, blue: 0.982)     // #F5F6FA cool porcelain
        case .ember: return Color(red: 0.972, green: 0.958, blue: 0.940)    // #F8F4F0 warm archival ivory
        case .emerald: return Color(red: 0.949, green: 0.968, blue: 0.961)  // #F2F7F5 soft linen sage
        case .graphite: return Color(red: 0.958, green: 0.958, blue: 0.962) // #F4F4F5 gallery paper
        }
    }

    func surface(for style: SurfaceStyle, scheme: ColorScheme) -> Color {
        if scheme == .dark {
            switch style {
            case .hero: return Color.white.opacity(0.088)
            case .standard: return Color.white.opacity(0.056)
            case .subtle: return Color.white.opacity(0.035)
            }
        }
        switch style {
        case .hero: return Color.white.opacity(0.95)
        case .standard: return Color.white.opacity(0.78)
        case .subtle: return Color.black.opacity(0.038)
        }
    }

    func swatchGradient(for scheme: ColorScheme) -> LinearGradient {
        let p = scheme == .dark ? primaryDark : primaryLight
        let s = scheme == .dark ? secondaryDark : secondaryLight
        return LinearGradient(colors: [p, s], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    func ctaGradient(for scheme: ColorScheme) -> LinearGradient {
        switch self {
        case .iris:
            return LinearGradient(
                colors: [
                    Color(red: 0.34, green: 0.30, blue: 0.95),
                    Color(red: 0.08, green: 0.56, blue: 0.78),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case .ember:
            return LinearGradient(
                colors: [
                    Color(red: 0.92, green: 0.34, blue: 0.16),
                    Color(red: 0.80, green: 0.21, blue: 0.27),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case .emerald:
            return LinearGradient(
                colors: [
                    Color(red: 0.06, green: 0.58, blue: 0.49),
                    Color(red: 0.09, green: 0.46, blue: 0.68),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case .graphite:
            if scheme == .dark {
                return LinearGradient(
                    colors: [
                        Color(red: 0.95, green: 0.96, blue: 0.98),
                        Color(red: 0.78, green: 0.81, blue: 0.86),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
            return LinearGradient(
                colors: [
                    Color(red: 0.18, green: 0.19, blue: 0.24),
                    Color(red: 0.09, green: 0.10, blue: 0.13),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }
}

enum SurfaceStyle {
    case hero
    case standard
    case subtle
}

@Observable
final class ThemeManager {
    static let shared = ThemeManager()
    private static let defaultsKey = "studioPalette"
    private static let appGroupID = "group.com.vignesh.pocketvoice"

    var palette: StudioPalette {
        didSet {
            UserDefaults.standard.set(palette.rawValue, forKey: Self.defaultsKey)
            Self.syncToAppGroup(palette.rawValue)
        }
    }

    private init() {
        let saved = UserDefaults.standard.string(forKey: Self.defaultsKey)
        let resolved = saved.flatMap(StudioPalette.init(rawValue:)) ?? .iris
        palette = resolved
        Self.syncToAppGroup(resolved.rawValue)
    }

    private static func syncToAppGroup(_ rawValue: String) {
        if FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) != nil,
           let group = UserDefaults(suiteName: appGroupID) {
            group.set(rawValue, forKey: defaultsKey)
        }
    }
}

/// PocketVoice design tokens backed by the live `ThemeManager`.
enum Theme {
    static var palette: StudioPalette { ThemeManager.shared.palette }
    static var accent: Color { palette.primaryLight }
    static var accentDark: Color { palette.primaryDark }
    static var accentSecondary: Color { palette.secondaryLight }
    static var accentTertiary: Color { palette.tertiary }

    static func adaptiveAccent(for scheme: ColorScheme) -> Color {
        scheme == .dark ? palette.primaryDark : palette.primaryLight
    }

    /// Contrast-tuned confirmation green (>= 5.0:1 on white cards and tinted pills).
    static func success(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.28, green: 0.88, blue: 0.52)
            : Color(red: 0.04, green: 0.48, blue: 0.22)
    }

    /// Secondary body copy tuned for strict WCAG AA (>= 4.6:1) on light cards.
    static func secondaryText(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.secondary : Color(red: 0.35, green: 0.35, blue: 0.38)
    }

    /// Subtle helper / hint micro-copy that still clears WCAG AA (>= 4.5:1) in light mode.
    static func hintText(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.secondary : Color(red: 0.40, green: 0.40, blue: 0.43)
    }

    static var gradient: LinearGradient {
        palette.ctaGradient(for: .light)
    }

    static func gradient(for scheme: ColorScheme) -> LinearGradient {
        palette.ctaGradient(for: scheme)
    }

    static func orbGradient(seed: String) -> LinearGradient {
        let palettes: [[Color]] = [
            [Color(red: 0.34, green: 0.30, blue: 0.94), Color(red: 0.07, green: 0.62, blue: 0.78)],
            [Color(red: 0.91, green: 0.34, blue: 0.22), Color(red: 0.80, green: 0.22, blue: 0.44)],
            [Color(red: 0.05, green: 0.57, blue: 0.48), Color(red: 0.14, green: 0.48, blue: 0.76)],
            [Color(red: 0.86, green: 0.50, blue: 0.13), Color(red: 0.82, green: 0.24, blue: 0.32)],
            [Color(red: 0.42, green: 0.28, blue: 0.86), Color(red: 0.76, green: 0.28, blue: 0.58)],
            [Color(red: 0.16, green: 0.34, blue: 0.68), Color(red: 0.12, green: 0.66, blue: 0.64)],
            [Color(red: 0.24, green: 0.27, blue: 0.36), Color(red: 0.48, green: 0.52, blue: 0.64)],
        ]
        let index = abs(seed.unicodeScalars.reduce(0) { $0 + Int($1.value) }) % palettes.count
        return LinearGradient(colors: palettes[index], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    static func hairlineBorder(for style: SurfaceStyle, scheme: ColorScheme) -> LinearGradient {
        if scheme == .dark {
            let topOpacity: Double = style == .hero ? 0.24 : (style == .standard ? 0.13 : 0.07)
            return LinearGradient(
                colors: [
                    Color.white.opacity(topOpacity),
                    Color.white.opacity(0.03),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        let opacity: Double = style == .hero ? 0.12 : (style == .standard ? 0.075 : 0.05)
        return LinearGradient(
            colors: [
                Color.white.opacity(style == .hero ? 0.90 : 0.65),
                Color.black.opacity(opacity),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    static let cardRadius: CGFloat = 22
    static let controlRadius: CGFloat = 14
    static let pillRadius: CGFloat = 999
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

// MARK: - Ambient Background & Tiered Cards

/// Atmospheric dual-glow canvas tailored to light archival paper and dark OLED obsidian.
struct AppBackground: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let palette = Theme.palette
        let primaryGlow = colorScheme == .dark ? palette.primaryDark : palette.primaryLight
        let secondaryGlow = colorScheme == .dark ? palette.secondaryDark : palette.secondaryLight
        let primaryAlpha: Double = reduceTransparency ? 0 : (colorScheme == .dark ? 0.24 : 0.08)
        let secondaryAlpha: Double = reduceTransparency ? 0 : (colorScheme == .dark ? 0.16 : 0.05)

        ZStack {
            palette.canvas(for: colorScheme)
            if !reduceTransparency {
                GeometryReader { geo in
                    let span = max(geo.size.width, geo.size.height)
                    ZStack {
                        RadialGradient(
                            colors: [primaryGlow.opacity(primaryAlpha), .clear],
                            center: .center,
                            startRadius: 10,
                            endRadius: span * 0.56
                        )
                        .frame(width: span * 1.15, height: span * 1.15)
                        .position(x: geo.size.width * 0.12, y: geo.size.height * 0.04)

                        RadialGradient(
                            colors: [secondaryGlow.opacity(secondaryAlpha), .clear],
                            center: .center,
                            startRadius: 10,
                            endRadius: span * 0.50
                        )
                        .frame(width: span, height: span)
                        .position(x: geo.size.width * 0.92, y: geo.size.height * 0.36)

                        if colorScheme == .dark {
                            RadialGradient(
                                colors: [palette.tertiary.opacity(0.07), .clear],
                                center: .center,
                                startRadius: 10,
                                endRadius: span * 0.42
                            )
                            .frame(width: span * 0.85, height: span * 0.85)
                            .position(x: geo.size.width * 0.24, y: geo.size.height * 0.92)
                        }
                    }
                }
                .allowsHitTesting(false)
            }
        }
        .ignoresSafeArea()
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: palette)
    }
}

/// Tiered surface card with specular glass catchlight rim and subtle depth.
struct Card<Content: View>: View {
    var style: SurfaceStyle = .standard
    var padding: CGFloat = 16
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ViewBuilder var content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
        let fill: Color = reduceTransparency
            ? (colorScheme == .dark ? Color(.secondarySystemBackground) : Color(.systemBackground))
            : Theme.palette.surface(for: style, scheme: colorScheme)
        let borderWidth: CGFloat = style == .hero ? 1.0 : 0.75
        let shadowOpacity: Double = {
            if reduceTransparency || style == .subtle { return 0 }
            if style == .hero { return colorScheme == .dark ? 0.34 : 0.08 }
            return colorScheme == .dark ? 0.16 : 0.04
        }()
        let shadowRadius: CGFloat = style == .hero ? 22 : 12
        let shadowY: CGFloat = style == .hero ? 10 : 5

        content
            .padding(padding)
            .background {
                ZStack {
                    if !reduceTransparency && style == .hero {
                        shape.fill(.ultraThinMaterial)
                    }
                    shape.fill(fill)
                }
            }
            .overlay(
                shape.strokeBorder(
                    style == .hero && colorScheme == .light
                        ? LinearGradient(
                            colors: [
                                Theme.adaptiveAccent(for: colorScheme).opacity(0.18),
                                Color.black.opacity(0.06),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        : Theme.hairlineBorder(for: style, scheme: colorScheme),
                    lineWidth: borderWidth
                )
            )
            .shadow(color: Color.black.opacity(shadowOpacity), radius: shadowRadius, x: 0, y: shadowY)
    }
}

// MARK: - Buttons, Chips & Pills

/// Primary studio call-to-action with inner specular rim and ambient glow.
struct PrimaryButton: View {
    var title: String
    var systemImage: String?
    var isLoading = false
    var isEnabled = true
    var action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
        let fg = isEnabled ? Theme.palette.primaryButtonForeground(for: colorScheme) : Color.secondary
        let glowColor = Theme.adaptiveAccent(for: colorScheme)

        Button(action: action) {
            HStack(spacing: 8) {
                if isLoading {
                    ProgressView()
                        .tint(fg)
                } else if let systemImage {
                    Image(systemName: systemImage)
                        .font(.subheadline.weight(.semibold))
                }
                Text(title)
                    .font(.headline.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(fg)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 14)
            .padding(.vertical, 13)
            .frame(minHeight: 46)
            .background(
                isEnabled
                    ? AnyShapeStyle(Theme.gradient(for: colorScheme))
                    : AnyShapeStyle(Color(.tertiarySystemFill)),
                in: shape
            )
            .overlay(
                shape.strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(isEnabled ? 0.30 : 0.0), .clear],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.9
                )
            )
            .shadow(
                color: isEnabled ? glowColor.opacity(colorScheme == .dark ? 0.38 : 0.28) : .clear,
                radius: 14,
                x: 0,
                y: 7
            )
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(!isEnabled || isLoading)
        .sensoryFeedback(.impact(weight: .medium), trigger: isLoading) { _, newValue in
            newValue
        }
    }
}

struct PressableButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(reduceMotion ? 1 : (configuration.isPressed ? 0.965 : 1))
            .opacity(configuration.isPressed ? 0.90 : 1)
            .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.68), value: configuration.isPressed)
    }
}

/// Compact capsule badge for metadata like Offline, Live, Warm, or Active.
struct StatusPill: View {
    var title: String
    var systemImage: String? = nil
    var tint: Color? = nil
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let color = tint ?? Theme.adaptiveAccent(for: colorScheme)
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.caption2.weight(.bold))
            }
            Text(title)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(color.opacity(colorScheme == .dark ? 0.16 : 0.11), in: Capsule())
        .overlay(Capsule().strokeBorder(color.opacity(0.18), lineWidth: 0.5))
    }
}

/// Tactile pill action chip used in quick actions, active control strips, and filters.
struct QuickActionChip: View {
    var title: String
    var systemImage: String? = nil
    var isActive = false
    var action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        Button(action: action) {
            HStack(spacing: 5) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.caption.weight(.semibold))
                }
                Text(title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(isActive ? accent : Color.primary)
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .frame(minHeight: 34)
            .background(
                isActive
                    ? accent.opacity(colorScheme == .dark ? 0.20 : 0.12)
                    : (colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.045)),
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(
                    isActive ? accent.opacity(0.35) : (colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.06)),
                    lineWidth: 0.7
                )
            )
        }
        .buttonStyle(PressableButtonStyle())
    }
}

/// Minimal horizontal step indicator for multi-step flows (e.g. CloneView).
struct StepIndicator: View {
    var steps: [String]
    var currentIndex: Int
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        HStack(spacing: 6) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, title in
                let isDone = index < currentIndex
                let isCurrent = index == currentIndex
                HStack(spacing: 5) {
                    ZStack {
                        Circle()
                            .fill(isDone || isCurrent ? accent : Color(.tertiarySystemFill))
                            .frame(width: 22, height: 22)
                        if isDone {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(Theme.palette.primaryButtonForeground(for: colorScheme))
                        } else {
                            Text("\(index + 1)")
                                .font(.system(size: 11, weight: .bold, design: .rounded))
                                .foregroundStyle(isCurrent ? Theme.palette.primaryButtonForeground(for: colorScheme) : .secondary)
                        }
                    }
                    Text(title)
                        .font(.caption.weight(isCurrent ? .bold : .medium))
                        .foregroundStyle(isCurrent ? .primary : .secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                if index < steps.count - 1 {
                    Capsule()
                        .fill(isDone ? accent.opacity(0.65) : Color(.separator).opacity(0.35))
                        .frame(minWidth: 10, maxWidth: .infinity)
                        .frame(height: 2)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(min(currentIndex + 1, steps.count)) of \(steps.count): \(steps.indices.contains(currentIndex) ? steps[currentIndex] : "")")
    }
}

// MARK: - Media Identity & Visuals

/// Bespoke gradient orb with specular sheen and optional cloned badge.
struct VoiceAvatar: View {
    var name: String
    var size: CGFloat = 46
    var isCloned = false
    var isPlaceholder = false
    @Environment(\.colorScheme) private var colorScheme

    private var initials: String {
        if isPlaceholder { return "" }
        return name.split(separator: " ").prefix(2).compactMap { $0.first }.map(String.init).joined().uppercased()
    }

    var body: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        ZStack {
            Circle()
                .fill(
                    isPlaceholder
                        ? AnyShapeStyle(Color(.tertiarySystemFill))
                        : AnyShapeStyle(Theme.orbGradient(seed: name))
                )
            if !isPlaceholder {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [Color.white.opacity(0.28), .clear],
                            center: .topLeading,
                            startRadius: 1,
                            endRadius: size * 0.72
                        )
                    )
                Circle()
                    .strokeBorder(Color.white.opacity(0.24), lineWidth: 0.75)
            }
            if isPlaceholder {
                Image(systemName: "waveform")
                    .font(.system(size: size * 0.36, weight: .semibold))
                    .foregroundStyle(.secondary)
            } else {
                Text(initials.isEmpty ? "?" : initials)
                    .font(.system(size: size * 0.35, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
            }
            if isCloned && !isPlaceholder {
                Image(systemName: "person.wave.2.fill")
                    .font(.system(size: max(8, size * 0.21), weight: .bold))
                    .foregroundStyle(Theme.palette.primaryButtonForeground(for: colorScheme))
                    .padding(size > 38 ? 3.5 : 2.5)
                    .background(accent, in: Circle())
                    .overlay(Circle().strokeBorder(Theme.palette.canvas(for: colorScheme), lineWidth: 1.5))
                    .offset(x: size * 0.34, y: size * 0.34)
            }
        }
        .frame(width: size, height: size)
        .shadow(
            color: isPlaceholder ? .clear : Color.black.opacity(colorScheme == .dark ? 0.32 : 0.14),
            radius: size * 0.18,
            x: 0,
            y: size * 0.08
        )
        .accessibilityHidden(true)
    }
}

/// Tapered multi-harmonic acoustic equalizer bars reacting smoothly to playback or mic level.
struct WaveformView: View {
    var isActive: Bool
    var color: Color? = nil
    var barCount = 28
    /// Optional normalized amplitude (0...1) for live microphone metering.
    var level: Float? = nil
    /// Maximum vertical envelope so compact bars never overflow their container.
    var maxHeight: CGFloat = 44
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let baseColor = color ?? Theme.adaptiveAccent(for: colorScheme)
        let secondaryColor = color == nil ? (colorScheme == .dark ? Theme.palette.secondaryDark : Theme.palette.secondaryLight) : baseColor.opacity(0.75)
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isActive || reduceMotion)) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate
            HStack(alignment: .center, spacing: 3) {
                ForEach(0..<barCount, id: \.self) { index in
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [baseColor, secondaryColor],
                                startPoint: .bottom,
                                endPoint: .top
                            )
                        )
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
        // Taper envelope so outer bars stay calmer than center bars.
        let center = Double(max(1, barCount - 1)) / 2.0
        let normalizedDist = abs(Double(index) - center) / max(1.0, center)
        let envelope = max(0.38, 1.0 - normalizedDist * normalizedDist * 0.58)
        let phase = Double(index) * 0.58
        let wave = sin(time * 5.8 + phase) * 0.45 + sin(time * 9.1 + phase * 1.65) * 0.30 + 0.85
        let amplitude: Double
        if let level {
            let clamped = Double(max(0, min(1, level)))
            amplitude = 0.22 + clamped * 0.78
        } else {
            amplitude = 1.0
        }
        let scale = Double(maxHeight) / 44.0
        let ceiling = max(idle + 2, maxHeight - 2)
        return CGFloat(max(Double(idle), min(Double(ceiling), wave * 28 * envelope * amplitude * scale)))
    }
}

/// Section heading with rounded studio typography.
struct SectionTitle: View {
    var title: String
    var subtitle: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(.headline, design: .rounded).weight(.bold))
            if let subtitle {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Polished empty state with a glowing studio icon medallion.
struct EmptyStateView: View {
    var systemImage: String
    var title: String
    var message: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(Theme.gradient(for: colorScheme))
                    .frame(width: 72, height: 72)
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.28), lineWidth: 1))
                    .shadow(color: Theme.adaptiveAccent(for: colorScheme).opacity(0.32), radius: 16, x: 0, y: 8)
                Image(systemName: systemImage)
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(Theme.palette.primaryButtonForeground(for: colorScheme))
            }
            Text(title)
                .font(.system(.title3, design: .rounded).weight(.bold))
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity)
    }
}

/// Inline error banner.
struct ErrorBanner: View {
    var message: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 6) {
                Text(message)
                    .font(.subheadline)
                if let actionTitle, let action {
                    Button(actionTitle, action: action)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.adaptiveAccent(for: colorScheme))
                }
            }
            Spacer()
        }
        .padding(12)
        .background(Color.red.opacity(colorScheme == .dark ? 0.14 : 0.09), in: shape)
        .overlay(shape.strokeBorder(Color.red.opacity(0.24), lineWidth: 0.7))
    }
}
