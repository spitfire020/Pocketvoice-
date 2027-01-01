import AVFoundation
import AVKit
import Observation
import SwiftUI
import UIKit

// MARK: - PocketVoice design system
//
// Paper Reader: one system for every screen, light and dark.
//   Light: cream #FAF6EF · card #FFFFFF · ink #1C1917 · muted #6B645E
//          amber #D97706 · highlight #FDE68A
//   Dark:  charcoal #171512 · card #221F1B · cream #F5EFE6
//          muted #A8A29E · amber #F59E0B · highlight #784C14
// Amber is the only accent (interactive / playing). SF Pro for UI,
// New York (`.serif`) for titles and the reader. 20pt margins, 20pt
// card radius, hairline borders. Tokens are dynamic colours, so every
// screen, sheet and state follows Settings → Appearance automatically.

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
    /// Sleep mode arms a 15-minute fade-out timer; other modes arm none.
    var sleepTimerMinutes: Int? { self == .sleep ? 15 : nil }
    /// Focus keeps chrome visible; Flow/Sleep fade it while playing.
    var fadesChromeWhilePlaying: Bool { self != .focus }
    /// Focus highlights word-by-word (karaoke); Flow/Sleep by sentence.
    var usesWordHighlight: Bool { self == .focus }

    /// Speed-coach suggestion: dense, long sentences suggest slower;
    /// light text suggests brisker. Always a suggestion, never forced,
    /// and always clamped to the reader's 0.75x-2x rate range in
    /// 0.05 steps. Non-finite / empty input falls back to the mode rate.
    func coachedRate(averageSentenceCharacters: Double?) -> Float {
        guard let average = averageSentenceCharacters,
              average.isFinite, average > 0 else { return suggestedRate }
        var rate = suggestedRate
        if average > 180 { rate -= 0.15 }
        else if average > 130 { rate -= 0.05 }
        else if average < 70 { rate += 0.1 }
        return min(2.0, max(0.75, (rate * 20).rounded() / 20))
    }
}

/// Pure transition plan for applying a listening mode: what the
/// reader must change when moving `previous -> next`. Leaving Sleep
/// cancels its timer (a stale fade-out must not pause Flow/Focus);
/// entering Sleep (re)arms it; re-applying the same mode is
/// idempotent apart from the Sleep re-arm, which the reader relies
/// on when a pending mode applies to an existing session.
struct ListeningModeTransition: Equatable {
    var mode: ListeningMode
    var cancelsSleepTimer: Bool
    var sleepTimerMinutes: Int?
    var usesWordHighlight: Bool
    var dimsPlayedSentences: Bool
    var showsChromeImmediately: Bool
    var fadesChromeWhilePlaying: Bool
    var followsPlayback: Bool

    static func plan(
        from previous: ListeningMode, to next: ListeningMode
    ) -> ListeningModeTransition {
        ListeningModeTransition(
            mode: next,
            cancelsSleepTimer: previous == .sleep && next != .sleep,
            sleepTimerMinutes: next.sleepTimerMinutes,
            usesWordHighlight: next.usesWordHighlight,
            dimsPlayedSentences: true,
            showsChromeImmediately: next == .focus,
            fadesChromeWhilePlaying: next.fadesChromeWhilePlaying,
            followsPlayback: true)
    }

    /// Persisted raw values from older/corrupt defaults resolve to
    /// Focus, never to a mode the user did not choose.
    static func resolvedMode(rawValue: String?) -> ListeningMode {
        rawValue.flatMap(ListeningMode.init(rawValue:)) ?? .focus
    }
}

/// App appearance, persisted from Settings. `system` follows iOS.
enum AppearanceMode: String, CaseIterable, Identifiable {
    case light, dark, system
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var systemImage: String {
        switch self {
        case .light: return "sun.max.fill"
        case .dark: return "moon.fill"
        case .system: return "circle.lefthalf.filled"
        }
    }
    var colorScheme: ColorScheme? {
        switch self {
        case .light: return .light
        case .dark: return .dark
        case .system: return nil
        }
    }
    static let storageKey = "appearanceMode"
}

enum SurfaceStyle {
    case hero
    case standard
    case subtle
}

/// Legacy palette cases are kept so persisted values and the widget app
/// group keep decoding, but every case now resolves to the single
/// Paper Reader system above.
enum StudioPalette: String, CaseIterable, Identifiable {
    case iris
    case ember
    case emerald
    case graphite

    var id: String { rawValue }
    var title: String { "Paper Reader" }
    var tagline: String { "Amber accent" }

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
    // Core palette: dynamic, so light/dark share one layout exactly.
    private static func dynamic(light: (Double, Double, Double),
                                dark: (Double, Double, Double),
                                lightAlpha: Double = 1, darkAlpha: Double = 1) -> Color {
        Color(uiColor: UIColor { traits in
            let c = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: c.0 / 255, green: c.1 / 255, blue: c.2 / 255,
                           alpha: traits.userInterfaceStyle == .dark ? darkAlpha : lightAlpha)
        })
    }
    static let backgroundColor = dynamic(light: (250, 246, 239), dark: (23, 21, 18))   // #FAF6EF / #171512
    static let surfaceColor = dynamic(light: (255, 255, 255), dark: (34, 31, 27))       // #FFFFFF / #221F1B
    static let elevatedColor = dynamic(light: (243, 237, 226), dark: (42, 38, 33))
    static let accentColor = dynamic(light: (217, 119, 6), dark: (245, 158, 11))        // #D97706 / #F59E0B
    static let highlightColor = dynamic(light: (253, 230, 138), dark: (120, 76, 20))    // #FDE68A / #784C14
    static let onAccent = dynamic(light: (28, 25, 23), dark: (23, 21, 18))
    static let textPrimary = dynamic(light: (28, 25, 23), dark: (245, 239, 230))        // #1C1917 / #F5EFE6
    static let textSecondary = dynamic(light: (107, 100, 94), dark: (168, 162, 158))
    /// Quieter than secondary: placeholders and tertiary metadata.
    static let textHint = dynamic(light: (138, 130, 122), dark: (140, 134, 128))
    /// Amber dark enough for small text on cream (bright amber is ~3:1).
    static let accentText = dynamic(light: (154, 52, 18), dark: (245, 158, 11))
    static let recordColor = dynamic(light: (185, 65, 18), dark: (224, 108, 48))
    static let hairline = dynamic(light: (28, 25, 23), dark: (245, 239, 230),
                                  lightAlpha: 0.10, darkAlpha: 0.10)
    /// Fixed cream for text sitting on book-cloth cover tiles (both modes).
    static let onCover = Color(red: 245 / 255, green: 239 / 255, blue: 230 / 255)
    /// Semantic only (errors / recording), never decorative.
    /// Adaptive so small danger text meets WCAG AA (4.5:1) on cream,
    /// white, elevated, charcoal, card and elevated-dark surfaces.
    /// Light #B91C1C (6.0/6.5/5.6:1), dark #F87171 (6.6/5.9/5.4:1).
    static let danger = dynamic(light: (185, 28, 28), dark: (248, 113, 113))
    /// Distinct semantic success green (not amber, which means
    /// interactive/playing). AA on every surface above:
    /// light #156534 (6.6/7.1/6.1:1), dark #4ADE80 (10.5/9.4/8.6:1).
    static let successColor = dynamic(light: (21, 101, 52), dark: (74, 222, 128))
    /// Sepia reader paper (light-only theme, forces .light scheme).
    static let sepiaBackground = PaperPalette.sepiaBackground.color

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

    /// Text/icon accent: accentText meets WCAG AA in both modes;
    /// bright accentColor is fills/playing state only.
    static func adaptiveAccent(for scheme: ColorScheme) -> Color { accentText }
    static func success(for scheme: ColorScheme) -> Color { successColor }
    static func secondaryText(for scheme: ColorScheme) -> Color { textSecondary }
    static func hintText(for scheme: ColorScheme) -> Color { textHint }

    static var gradient: LinearGradient {
        LinearGradient(colors: [accentColor, accentColor], startPoint: .top, endPoint: .bottom)
    }
    static func gradient(for scheme: ColorScheme) -> LinearGradient { gradient }

    /// Ambient cover colour: a muted, book-cloth tone derived from the
    /// document or voice name. It tints covers/orbs only — amber stays
    /// the interactive/playing signal.
    static func coverColor(seed: String, scale: Double = 1) -> Color {
        let palette: [(Double, Double, Double)] = [
            (0.45, 0.32, 0.22), // terracotta cloth
            (0.32, 0.42, 0.34), // sage
            (0.30, 0.38, 0.52), // dusty blue
            (0.44, 0.34, 0.48), // plum
            (0.47, 0.38, 0.20), // ochre (darkened: onCover text AA)
            (0.28, 0.44, 0.46), // deep teal
            (0.50, 0.30, 0.34), // burgundy
            (0.36, 0.36, 0.30), // olive stone
        ]
        let index = abs(seed.unicodeScalars.reduce(0) { $0 + Int($1.value) * 31 }) % palette.count
        let (r, g, b) = palette[index]
        return Color(red: r * scale, green: g * scale, blue: b * scale)
    }

    static func coverGradient(seed: String) -> LinearGradient {
        // Both stops opaque: a faded stop dropped onCover text to
        // ~2.6:1 over cream. Second stop is the same cloth darkened
        // (palette scaled 0.78), so onCover stays AA at both ends.
        let base = coverColor(seed: seed)
        let dark = coverColor(seed: seed, scale: 0.78)
        return LinearGradient(colors: [base, dark],
                              startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    static func orbGradient(seed: String) -> LinearGradient {
        coverGradient(seed: seed)
    }

    static func hairlineBorder(for style: SurfaceStyle, scheme: ColorScheme) -> LinearGradient {
        LinearGradient(colors: [hairline, hairline], startPoint: .top, endPoint: .bottom)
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

// MARK: - Fixed page skeleton

/// Every page: eyebrow + serif title left, one round action right.
/// Body scrolls below; shell owns the fixed mini-player + tab bar.

// MARK: - Background & cards

/// User-selectable book-page surface texture.
enum PaperTextureMode: String, CaseIterable, Identifiable {
    case page
    case linen
    case subtle
    case flat

    static let storageKey = "paperTextureMode"
    var id: String { rawValue }

    var title: String {
        switch self {
        case .page: return "Page"
        case .linen: return "Linen"
        case .subtle: return "Subtle"
        case .flat: return "Flat"
        }
    }
}

/// Generates seamless procedural paper grain tiles once and caches them in memory.
enum PaperTextureCache {
    private static let tileSize = 180

    /// High-key warm-rag tile (base ~251) designed for `.multiply` on cream/sepia canvases
    /// so text contrast and brightness stay crisp while showing authentic laid-paper grain.
    static let pageLightTile: UIImage = makeTile(linen: false, darkMode: false)
    static let linenLightTile: UIImage = makeTile(linen: true, darkMode: false)

    /// Mid-grey centered tile (base 128) designed for `.softLight` on charcoal canvases
    /// for matte book-cloth grain without shifting overall luminance.
    static let pageDarkTile: UIImage = makeTile(linen: false, darkMode: true)
    static let linenDarkTile: UIImage = makeTile(linen: true, darkMode: true)

    private struct SeededRNG {
        var state: UInt64
        mutating func next() -> UInt64 {
            var x = state
            x ^= x << 13
            x ^= x >> 7
            x ^= x << 17
            state = x
            return x
        }
        mutating func nextUnit() -> Double {
            Double(next() & 0xFFFF_FFFF) / Double(0xFFFF_FFFF)
        }
    }

    private static func makeTile(linen: Bool, darkMode: Bool) -> UIImage {
        let size = tileSize
        let count = size * size
        var values = [Double](repeating: darkMode ? 128.0 : 251.0, count: count)
        var rng = SeededRNG(state: linen ? 0x9E37_79B9_7F4A_7C15 : 0xA076_1D64_78BD_642F)

        // Base grain + laid-paper lines (and vertical weave for linen).
        for y in 0..<size {
            let laidLine: Double = (y % 6 == 0) ? (darkMode ? -7.0 : -5.5) : ((y % 6 == 3) ? (darkMode ? 4.0 : 2.0) : 0.0)
            for x in 0..<size {
                let n1 = (rng.nextUnit() - 0.5) * (darkMode ? 24.0 : 18.0)
                let weave: Double = linen && (x % 6 == 0) ? (darkMode ? -5.5 : -4.5) : 0.0
                let speck: Double = rng.nextUnit() < 0.018 ? (darkMode ? -14.0 : -20.0) : 0.0
                values[y * size + x] += n1 + laidLine + weave + speck
            }
        }

        // Wrapped rag fibers for organic paper character without tile seams.
        let fiberCount = linen ? 10 : 14
        for _ in 0..<fiberCount {
            var fx = rng.nextUnit() * Double(size)
            var fy = rng.nextUnit() * Double(size)
            let angle = rng.nextUnit() * .pi * 2.0
            let steps = 4 + Int(rng.nextUnit() * 7.0)
            let delta = darkMode ? (rng.nextUnit() > 0.5 ? 16.0 : -18.0) : -(18.0 + rng.nextUnit() * 14.0)
            for s in 0..<steps {
                let wobble = sin(Double(s) * 0.9) * 0.35
                fx = (fx + cos(angle + wobble)).truncatingRemainder(dividingBy: Double(size))
                fy = (fy + sin(angle + wobble)).truncatingRemainder(dividingBy: Double(size))
                if fx < 0 { fx += Double(size) }
                if fy < 0 { fy += Double(size) }
                let px = Int(fx) % size
                let py = Int(fy) % size
                values[py * size + px] += delta
            }
        }

        // Convert to RGBA pixel buffer (warm tint for light paper, neutral charcoal for dark cloth).
        var bytes = [UInt8](repeating: 255, count: count * 4)
        for i in 0..<count {
            let v = max(0.0, min(255.0, values[i]))
            if darkMode {
                let c = UInt8(v)
                bytes[i * 4 + 0] = c
                bytes[i * 4 + 1] = c
                bytes[i * 4 + 2] = c
                bytes[i * 4 + 3] = 255
            } else {
                bytes[i * 4 + 0] = UInt8(min(255.0, v + 2.0))
                bytes[i * 4 + 1] = UInt8(v)
                bytes[i * 4 + 2] = UInt8(max(0.0, v - 3.5))
                bytes[i * 4 + 3] = 255
            }
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let cgImage = CGImage(
                width: size,
                height: size,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: size * 4,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              ) else {
            return UIImage()
        }
        return UIImage(cgImage: cgImage, scale: 2.0, orientation: .up)
    }
}

/// Paper canvas (cream / sepia / charcoal) with optional cached rag-paper grain,
/// subtle top-left reading light wash, and soft edge curvature vignette.
struct AppBackground: View {
    var baseColor: Color = Theme.backgroundColor
    @AppStorage(PaperTextureMode.storageKey) private var textureModeRaw = PaperTextureMode.page.rawValue
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var mode: PaperTextureMode {
        PaperTextureMode(rawValue: textureModeRaw) ?? .page
    }

    private var grainOpacity: Double {
        switch (mode, colorScheme) {
        case (.page, .dark): return 0.24
        case (.linen, .dark): return 0.22
        case (.subtle, .dark): return 0.12
        case (.page, _): return 0.55
        case (.linen, _): return 0.48
        case (.subtle, _): return 0.26
        case (.flat, _): return 0
        }
    }

    private var tileImage: UIImage {
        switch (mode, colorScheme) {
        case (.linen, .dark): return PaperTextureCache.linenDarkTile
        case (_, .dark): return PaperTextureCache.pageDarkTile
        case (.linen, _): return PaperTextureCache.linenLightTile
        default: return PaperTextureCache.pageLightTile
        }
    }

    var body: some View {
        ZStack {
            baseColor.ignoresSafeArea()
            if !reduceTransparency && mode != .flat {
                LinearGradient(
                    colors: [
                        Color.white.opacity(colorScheme == .dark ? 0.03 : 0.22),
                        Color.clear
                    ],
                    startPoint: .topLeading,
                    endPoint: .center
                )
                .ignoresSafeArea()

                Image(uiImage: tileImage)
                    .resizable(resizingMode: .tile)
                    .ignoresSafeArea()
                    .blendMode(colorScheme == .dark ? .softLight : .multiply)
                    .opacity(grainOpacity)

                RadialGradient(
                    colors: [
                        Color.clear,
                        colorScheme == .dark
                            ? Color.black.opacity(0.28)
                            : Color(red: 0.38, green: 0.28, blue: 0.16).opacity(0.07)
                    ],
                    center: .center,
                    startRadius: 140,
                    endRadius: 560
                )
                .ignoresSafeArea()
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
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
            .shadow(color: Color.black.opacity(style == .subtle ? 0 : (colorScheme == .dark ? 0.25 : 0.08)),
                    radius: 12, x: 0, y: 6)
    }
}

// MARK: - Buttons, chips & pills

/// Primary action: ink fill, background-colour label. Amber means playing/selected.
struct PrimaryButton: View {
    @Environment(\.colorScheme) private var colorScheme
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
                    ProgressView().tint(isEnabled ? Theme.backgroundColor : Theme.textSecondary)
                } else if let systemImage {
                    Image(systemName: systemImage).font(.subheadline.weight(.semibold))
                        .accessibilityHidden(true)
                }
                Text(title).font(.headline.weight(.semibold))
                    .lineLimit(2).minimumScaleFactor(0.8)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // Dark mode: pure ink-inverse (near-white) fill glares
            // against charcoal (Library Import screenshot). Use the
            // elevated paper tone with primary text instead; light
            // mode keeps the ink fill.
            .foregroundStyle(isEnabled
                             ? (colorScheme == .dark ? Theme.textPrimary : Theme.backgroundColor)
                             : Theme.textSecondary)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
            .frame(minHeight: 52)
            .background(isEnabled
                        ? (colorScheme == .dark ? Theme.elevatedColor : Theme.textPrimary)
                        : Theme.elevatedColor, in: shape)
            .overlay(shape.strokeBorder(Theme.hairline, lineWidth: colorScheme == .dark ? 0.75 : 0))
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

/// 44pt action chip. Active = amber (interactive state only).

/// Numbered Paper Reader stepper: amber current circle, quiet upcoming
/// circles, labels under each step (Clone studio mockup).
struct StepIndicator: View {
    var steps: [String]
    var currentIndex: Int

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, title in
                let isDone = index < currentIndex
                let isCurrent = index == currentIndex
                VStack(spacing: 6) {
                    ZStack {
                        Circle()
                            .fill(isDone || isCurrent ? Theme.accentColor : Theme.surfaceColor)
                            .frame(width: 26, height: 26)
                        Circle()
                            .strokeBorder(isDone || isCurrent ? Color.clear : Theme.hairline, lineWidth: 0.75)
                            .frame(width: 26, height: 26)
                        if isDone {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(Theme.onAccent)
                        } else {
                            Text("\(index + 1)")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(isCurrent ? Theme.onAccent : Theme.textSecondary)
                        }
                    }
                    Text(title)
                        .font(.caption2.weight(isCurrent ? .bold : .medium))
                        .foregroundStyle(isCurrent ? Theme.accentText : Theme.textSecondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity)
                if index < steps.count - 1 {
                    Capsule()
                        .fill(isDone ? Theme.accentColor.opacity(0.55) : Theme.hairline)
                        .frame(height: 1.5)
                        .padding(.top, 12)
                        .frame(maxWidth: 36)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(min(currentIndex + 1, steps.count)) of \(steps.count): \(steps.indices.contains(currentIndex) ? steps[currentIndex] : "")")
    }
}

// MARK: - Media identity & visuals

/// Neutral circular avatar: initials on elevated surface, hairline ring.
/// Amber is reserved for the cloned badge / selection ring drawn by callers.
struct VoiceAvatar: View {
    var name: String
    var size: CGFloat = 46
    var isCloned = false
    var isPlaceholder = false

    private static let presetMonograms: [String: String] = [
        "alba": "AL", "anna": "AN", "azelma": "AZ",
        "charles": "CH", "eponine": "EP", "eve": "EV",
        "fantine": "FA", "george": "GE", "jane": "JN",
        "javert": "JV", "marius": "MR", "mary": "MY",
        "michael": "MI", "paul": "PA", "vera": "VE",
    ]

    private var initials: String {
        if isPlaceholder { return "" }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let mapped = Self.presetMonograms[trimmed.lowercased()] {
            return mapped
        }
        let words = trimmed.split(separator: " ")
        if words.count >= 2 {
            return words.prefix(2).compactMap { $0.first }
                .map(String.init).joined().uppercased()
        }
        return String(trimmed.prefix(2)).uppercased()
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
                    .font(.system(size: size * 0.32, weight: .semibold, design: .serif))
                    .foregroundStyle(Theme.onCover)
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

/// Equalizer bars: amber while playing, warm grey at rest.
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
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let actionTitle, let action {
                PrimaryButton(title: actionTitle, action: action)
                    .frame(maxWidth: 280)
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
                    .fixedSize(horizontal: false, vertical: true)
                if let actionTitle, let action {
                    Button(actionTitle, action: action)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.accentText)
                        .frame(minHeight: Theme.minTouchTarget)
                        .contentShape(Rectangle())
                }
            }
            Spacer()
        }
        .padding(14)
        .background(Theme.surfaceColor, in: shape)
        .overlay(shape.strokeBorder(Theme.danger.opacity(0.35), lineWidth: 0.75))
        // .contain (not .combine): combining trapped the retry button
        // inside one VoiceOver element so it could not be activated.
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Corrected Paper Reader components

/// Round half-circle appearance toggle shown top-right on every page
/// header in the corrected mockups. Toggles Light <-> Dark and
/// persists through the same key Settings uses.
struct AppearanceToggleButton: View {
    @AppStorage("appearanceMode") private var appearanceMode = "system"

    private var currentLabel: String {
        switch appearanceMode {
        case "light": return "Light"
        case "dark": return "Dark"
        default: return "System"
        }
    }

    var body: some View {
        Menu {
            Picker("Appearance", selection: $appearanceMode) {
                Label("Light", systemImage: "sun.max").tag("light")
                Label("Dark", systemImage: "moon").tag("dark")
                Label("System", systemImage: "circle.lefthalf.filled").tag("system")
            }
        } label: {
            Image(systemName: appearanceMode == "dark" ? "moon.fill"
                  : appearanceMode == "light" ? "sun.max.fill" : "circle.lefthalf.filled")
                .font(.body.weight(.semibold))
                .foregroundStyle(Theme.textPrimary)
                .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                .background(Theme.surfaceColor, in: Circle())
                .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 0.75))
                .contentShape(Circle())
        }
        .accessibilityLabel("Appearance")
        .accessibilityValue(currentLabel)
    }
}

struct PaperProgressBar: View {
    var fraction: Double
    var height: CGFloat = 4

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.elevatedColor)
                Capsule().fill(Theme.accentColor)
                    .frame(width: max(0, geo.size.width * CGFloat(min(max(fraction, 0), 1))))
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

/// Serif section title with an amber "See all ›" trailing action.

// MARK: - Rounded sentence / word highlighting

/// Marks the currently spoken sentence. Drawn by
/// `RoundedHighlightRenderer` as a rounded rect behind each line
/// fragment (AttributedString backgroundColor only paints square
/// corners, which looked harsh against the paper theme).
struct SentenceHighlightAttribute: TextAttribute {}
/// Marks the currently spoken word inside the sentence.
struct WordHighlightAttribute: TextAttribute {}
/// Marks a search match inside the reader text.
struct SearchHighlightAttribute: TextAttribute {}

/// Reusable book-cloth cover artwork matching the v2 deck:
/// title-case serif typography, subtle spine highlight, optional
/// eyebrow/duration badge, and zero mid-word uppercase breaking.
struct BookCoverArtwork: View {
    enum CoverStyle {
        case editorial
        case cloth
        case classic
        case monogram
    }

    var title: String
    var badge: String? = nil
    var durationLabel: String? = nil
    var width: CGFloat
    var height: CGFloat
    var cornerRadius: CGFloat = 10
    var progress: Double? = nil
    var image: UIImage? = nil
    var author: String? = nil
    var coverStyle: CoverStyle = .editorial
    /// When set (and `image` is nil), the cover is decoded off the main
    /// actor and swapped in, instead of the caller decoding synchronously
    /// inside a view body on the scroll path.
    var coverClip: LibraryClip? = nil

    @State private var loadedImage: UIImage? = nil

    private var resolvedImage: UIImage? { image ?? loadedImage }

    private var effectiveStyle: CoverStyle {
        if coverStyle == .editorial && width < 52 {
            return .monogram
        }
        return coverStyle
    }

    private static let editorialPalettes: [(bg: Color, a: Color, b: Color, c: Color)] = [
        // Deep teal + warm ochre + terracotta (The Art of Clear Thinking)
        (Color(red: 0.14, green: 0.34, blue: 0.38),
         Color(red: 0.87, green: 0.67, blue: 0.42),
         Color(red: 0.78, green: 0.38, blue: 0.22),
         Color(red: 0.10, green: 0.22, blue: 0.26)),
        // Deep indigo + plum + amber arc (Stolen Focus)
        (Color(red: 0.20, green: 0.20, blue: 0.38),
         Color(red: 0.88, green: 0.62, blue: 0.30),
         Color(red: 0.36, green: 0.26, blue: 0.48),
         Color(red: 0.14, green: 0.13, blue: 0.27)),
        // Olive sage + warm sienna (The Creative Act)
        (Color(red: 0.45, green: 0.46, blue: 0.32),
         Color(red: 0.76, green: 0.36, blue: 0.20),
         Color(red: 0.62, green: 0.56, blue: 0.38),
         Color(red: 0.30, green: 0.32, blue: 0.22)),
        // Warm terracotta + cream arch + charcoal
        (Color(red: 0.56, green: 0.24, blue: 0.17),
         Color(red: 0.91, green: 0.77, blue: 0.54),
         Color(red: 0.36, green: 0.16, blue: 0.13),
         Color(red: 0.22, green: 0.19, blue: 0.17)),
        // Slate navy + muted gold + dusty rose
        (Color(red: 0.16, green: 0.24, blue: 0.36),
         Color(red: 0.80, green: 0.64, blue: 0.40),
         Color(red: 0.52, green: 0.34, blue: 0.36),
         Color(red: 0.11, green: 0.16, blue: 0.24)),
    ]

    private static let clothPalettes: [(base: Color, dark: Color)] = [
        (Color(red: 0.55, green: 0.23, blue: 0.15), Color(red: 0.40, green: 0.15, blue: 0.10)), // rust terracotta
        (Color(red: 0.42, green: 0.50, blue: 0.42), Color(red: 0.32, green: 0.39, blue: 0.32)), // muted sage
        (Color(red: 0.13, green: 0.18, blue: 0.25), Color(red: 0.08, green: 0.12, blue: 0.17)), // midnight navy
        (Color(red: 0.36, green: 0.26, blue: 0.34), Color(red: 0.26, green: 0.18, blue: 0.25)), // plum cloth
        (Color(red: 0.46, green: 0.36, blue: 0.20), Color(red: 0.34, green: 0.26, blue: 0.14)), // antique ochre
        (Color(red: 0.44, green: 0.20, blue: 0.22), Color(red: 0.31, green: 0.13, blue: 0.15)), // deep burgundy
    ]

    private static let monogramPalettes: [(bg: Color, fg: Color, hasBorder: Bool)] = [
        (Color(red: 0.72, green: 0.38, blue: 0.22), Color(red: 0.99, green: 0.97, blue: 0.94), false), // terracotta
        (Color(red: 0.11, green: 0.11, blue: 0.11), Color(red: 0.98, green: 0.97, blue: 0.95), false), // ink charcoal
        (Color(red: 0.94, green: 0.91, blue: 0.85), Color(red: 0.16, green: 0.15, blue: 0.14), true),  // warm cream
        (Color(red: 0.24, green: 0.29, blue: 0.52), Color(red: 0.98, green: 0.97, blue: 0.95), false), // slate indigo
        (Color(red: 0.26, green: 0.40, blue: 0.34), Color(red: 0.98, green: 0.97, blue: 0.94), false), // deep sage
        (Color(red: 0.46, green: 0.22, blue: 0.26), Color(red: 0.98, green: 0.96, blue: 0.93), false), // burgundy
    ]

    private var titleHash: Int {
        abs(title.lowercased().utf8.reduce(5381) { (($0 << 5) &+ $0) &+ Int($1) })
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let style = effectiveStyle
        let cleanAuthor = author?.trimmingCharacters(in: .whitespacesAndNewlines)
        ZStack(alignment: .bottomLeading) {
            if let image = resolvedImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: width, height: height)
                    .clipped()
                if style != .monogram {
                    spineHighlight(isImage: true)
                }
                if style != .monogram, let durationLabel {
                    VStack(alignment: .leading) {
                        Text(durationLabel)
                            .font(.system(size: 9, weight: .bold).monospacedDigit())
                            .foregroundStyle(Theme.onCover)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.55), in: Capsule())
                        Spacer(minLength: 0)
                    }
                    .padding(7)
                }
            } else {
                switch style {
                case .monogram:
                    monogramContent(shape: shape)
                case .cloth:
                    clothContent(shape: shape, author: cleanAuthor)
                case .classic:
                    classicContent(shape: shape, author: cleanAuthor)
                case .editorial:
                    editorialContent(shape: shape, author: cleanAuthor)
                }
            }

            if let progress, progress > 0.01 {
                if style == .cloth {
                    VStack {
                        Spacer(minLength: 0)
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.white.opacity(0.24))
                                Capsule()
                                    .fill(Color(red: 0.93, green: 0.78, blue: 0.56))
                                    .frame(width: geo.size.width * min(1, max(0, progress)))
                            }
                        }
                        .frame(height: 3.5)
                        .padding(.horizontal, 10)
                        .padding(.bottom, 10)
                    }
                } else {
                    VStack {
                        Spacer(minLength: 0)
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Rectangle().fill(Color.black.opacity(0.28))
                                Rectangle()
                                    .fill(Theme.accentColor)
                                    .frame(width: geo.size.width * min(1, max(0, progress)))
                            }
                        }
                        .frame(height: 3)
                    }
                }
            }
        }
        .frame(width: width, height: height)
        .clipShape(shape)
        .task(id: coverClip.map { "\($0.id.uuidString)-\($0.coverFilename ?? "")" } ?? "") {
            guard image == nil, let coverClip else {
                loadedImage = nil
                return
            }
            if let cached = CoverArt.cachedImage(for: coverClip) {
                loadedImage = cached
                return
            }
            loadedImage = await CoverArt.loadImage(for: coverClip)
        }
        .overlay {
            if style == .monogram && resolvedImage == nil {
                let p = Self.monogramPalettes[titleHash % Self.monogramPalettes.count]
                shape.strokeBorder(p.hasBorder ? Color.black.opacity(0.10) : Color.clear, lineWidth: 0.75)
            } else {
                shape.strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5)
            }
        }
        .accessibilityHidden(true)
    }

    private func monogramContent(shape: RoundedRectangle) -> some View {
        let p = Self.monogramPalettes[titleHash % Self.monogramPalettes.count]
        let letter = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)).uppercased()
        return ZStack {
            shape.fill(p.bg)
            Text(letter.isEmpty ? "P" : letter)
                .font(.system(size: max(16, width * 0.48), weight: .medium, design: .serif))
                .foregroundStyle(p.fg)
        }
    }

    private func clothContent(shape: RoundedRectangle, author: String?) -> some View {
        let p = Self.clothPalettes[titleHash % Self.clothPalettes.count]
        let topPad = max(32, height * 0.21)
        let leadPad = max(14, width * 0.13)
        let titleSize: CGFloat = width >= 140 ? 20 : (width >= 96 ? 16.5 : 12.5)
        return ZStack(alignment: .topLeading) {
            shape.fill(
                LinearGradient(colors: [p.base, p.dark], startPoint: .topLeading, endPoint: .bottomTrailing)
            )
            // Tactile vertical hardcover spine groove inset slightly from leading edge
            spineGroove
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.system(size: titleSize, weight: .medium, design: .serif))
                    .foregroundStyle(Theme.onCover)
                    .lineLimit(3)
                    .minimumScaleFactor(0.70)
                    .multilineTextAlignment(.leading)
                    .lineSpacing(1.5)
                Spacer(minLength: 4)
                if let author, !author.isEmpty {
                    Text(author)
                        .font(.system(size: max(9.5, width * 0.10), weight: .regular, design: .serif))
                        .foregroundStyle(Theme.onCover.opacity(0.84))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
            }
            .padding(.top, topPad)
            .padding(.leading, leadPad)
            .padding(.trailing, 10)
            .padding(.bottom, progress.map { $0 > 0.01 ? 20 : 14 } ?? 14)
        }
    }

    private func classicContent(shape: RoundedRectangle, author: String?) -> some View {
        let gold = Color(red: 0.87, green: 0.76, blue: 0.52)
        let deepPalettes: [(Color, Color)] = [
            (Color(red: 0.11, green: 0.25, blue: 0.30), Color(red: 0.07, green: 0.17, blue: 0.21)),
            (Color(red: 0.17, green: 0.16, blue: 0.28), Color(red: 0.11, green: 0.10, blue: 0.19)),
            (Color(red: 0.28, green: 0.15, blue: 0.14), Color(red: 0.18, green: 0.09, blue: 0.09)),
            (Color(red: 0.14, green: 0.24, blue: 0.19), Color(red: 0.09, green: 0.16, blue: 0.13)),
        ]
        let p = deepPalettes[titleHash % deepPalettes.count]
        return ZStack {
            shape.fill(LinearGradient(colors: [p.0, p.1], startPoint: .topLeading, endPoint: .bottomTrailing))
            spineHighlight(isImage: false)
            // Inset thin gold publisher border frame
            RoundedRectangle(cornerRadius: max(3, cornerRadius - 8), style: .continuous)
                .strokeBorder(gold.opacity(0.58), lineWidth: 1)
                .padding(10)
            VStack(spacing: 0) {
                Text(title.uppercased())
                    .font(.system(size: width >= 170 ? 18 : 13, weight: .regular, design: .serif))
                    .tracking(1.3)
                    .foregroundStyle(Color(red: 0.94, green: 0.86, blue: 0.67))
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .minimumScaleFactor(0.68)
                    .padding(.horizontal, 22)
                    .padding(.top, max(24, height * 0.13))

                Spacer(minLength: 6)

                // Refined geometric publisher emblem
                Canvas { context, size in
                    let stroke = GraphicsContext.Shading.color(gold.opacity(0.55))
                    let cx = size.width / 2
                    let cy = size.height / 2
                    let r = min(size.width, size.height) * 0.26
                    var h1 = Path()
                    h1.move(to: CGPoint(x: size.width * 0.12, y: cy - 3))
                    h1.addLine(to: CGPoint(x: size.width * 0.88, y: cy - 3))
                    h1.move(to: CGPoint(x: size.width * 0.18, y: cy + 5))
                    h1.addLine(to: CGPoint(x: size.width * 0.82, y: cy + 5))
                    context.stroke(h1, with: stroke, lineWidth: 0.8)
                    context.stroke(Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)),
                                   with: stroke, lineWidth: 0.9)
                    context.stroke(Path(ellipseIn: CGRect(x: cx - r * 0.45, y: cy - r * 1.15, width: r * 1.1, height: r * 1.1)),
                                   with: stroke, lineWidth: 0.85)
                    var diamond = Path()
                    diamond.move(to: CGPoint(x: cx - r * 0.7, y: cy + r * 0.7))
                    diamond.addLine(to: CGPoint(x: cx, y: cy - r * 0.85))
                    diamond.addLine(to: CGPoint(x: cx + r * 0.7, y: cy + r * 0.7))
                    diamond.closeSubpath()
                    context.stroke(diamond, with: stroke, lineWidth: 0.8)
                }
                .frame(width: width * 0.66, height: height * 0.24)

                Spacer(minLength: 6)

                if let author, !author.isEmpty {
                    Text(author.uppercased())
                        .font(.system(size: max(9, width * 0.056), weight: .regular, design: .serif))
                        .tracking(1.6)
                        .foregroundStyle(Color(red: 0.90, green: 0.82, blue: 0.66).opacity(0.85))
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                }
                Spacer(minLength: max(18, height * 0.09))
            }
        }
    }

    private func editorialContent(shape: RoundedRectangle, author: String?) -> some View {
        let p = Self.editorialPalettes[titleHash % Self.editorialPalettes.count]
        return ZStack(alignment: .topLeading) {
            shape.fill(p.bg)
            // Painterly mid-century geometric color blocks
            Canvas { context, size in
                let w = size.width
                let h = size.height
                context.fill(
                    Path(ellipseIn: CGRect(x: w * 0.28, y: -h * 0.16, width: w * 1.05, height: w * 1.05)),
                    with: .color(p.a.opacity(0.86))
                )
                context.fill(
                    Path(ellipseIn: CGRect(x: -w * 0.36, y: h * 0.48, width: w * 1.02, height: w * 1.02)),
                    with: .color(p.b.opacity(0.86))
                )
                context.fill(
                    Path(ellipseIn: CGRect(x: w * 0.26, y: h * 0.56, width: w * 0.98, height: w * 0.92)),
                    with: .color(p.c.opacity(0.82))
                )
                context.fill(
                    Path(ellipseIn: CGRect(x: w * 0.48, y: h * 0.26, width: w * 0.36, height: w * 0.36)),
                    with: .color(p.a.opacity(0.55))
                )
            }
            // Gentle scrim for crisp serif contrast in upper half
            LinearGradient(
                colors: [Color.black.opacity(0.28), Color.black.opacity(0.14), Color.black.opacity(0.32)],
                startPoint: .top,
                endPoint: .bottom
            )
            spineHighlight(isImage: false)
            // Delicate top sheen
            VStack(spacing: 0) {
                LinearGradient(colors: [Color.white.opacity(0.12), Color.clear],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: max(10, height * 0.14))
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 4) {
                if let durationLabel {
                    Text(durationLabel)
                        .font(.system(size: 8.5, weight: .bold).monospacedDigit())
                        .foregroundStyle(Theme.onCover)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.black.opacity(0.34), in: Capsule())
                } else if let badge {
                    Text(badge.uppercased())
                        .font(.system(size: 8, weight: .bold))
                        .tracking(0.9)
                        .foregroundStyle(Theme.onCover.opacity(0.86))
                }
                Text(title)
                    .font(.system(size: width >= 140 ? 17 : (width >= 96 ? 14.5 : 11.5),
                                  weight: .semibold, design: .serif))
                    .foregroundStyle(Theme.onCover)
                    .lineLimit(width >= 84 ? 3 : 2)
                    .minimumScaleFactor(0.72)
                    .multilineTextAlignment(.leading)
                    .lineSpacing(1.2)
                    .shadow(color: .black.opacity(0.25), radius: 2, x: 0, y: 1)
                    .padding(.top, badge == nil && durationLabel == nil ? max(8, height * 0.08) : 2)
                Spacer(minLength: 4)
                if let author, !author.isEmpty {
                    Text(author)
                        .font(.system(size: max(8.5, width * 0.095), weight: .medium, design: .serif))
                        .foregroundStyle(Theme.onCover.opacity(0.92))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
            }
            .padding(width >= 140 ? 14 : (width >= 84 ? 11 : 7))
        }
    }

    private func spineHighlight(isImage: Bool) -> some View {
        HStack(spacing: 0) {
            LinearGradient(
                colors: [
                    Color.black.opacity(isImage ? 0.16 : 0.24),
                    Color.white.opacity(0.14),
                    Color.black.opacity(0.10),
                    Color.clear
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(width: max(5, width * 0.085))
            Spacer(minLength: 0)
        }
    }

    private var spineGroove: some View {
        HStack(spacing: 0) {
            Color.black.opacity(0.16).frame(width: 2)
            Color.white.opacity(0.14).frame(width: 1.5)
            Color.black.opacity(0.10).frame(width: 1)
            Color.clear.frame(width: 4)
            Color.black.opacity(0.14).frame(width: 1)
            Color.white.opacity(0.10).frame(width: 1)
            Spacer(minLength: 0)
        }
    }

    static func sourceBadge(sourceURL: String?, isDownloaded: Bool) -> String {
        guard let url = sourceURL?.lowercased(), !url.isEmpty else {
            return isDownloaded ? "AUDIO" : "BOOK"
        }
        if url.contains("rss") || url.contains("podcast") || url.contains("feed") { return "RSS" }
        if url.hasSuffix(".pdf") { return "PDF" }
        if url.hasSuffix(".epub") { return "EPUB" }
        if url.hasPrefix("http") { return "WEB" }
        return isDownloaded ? "AUDIO" : "BOOK"
    }
}

/// Multi-layered organic acoustic orb for the Voices Casting Studio:
/// active narrator shows a luminous golden layered petal/star aura,
/// inactive narrators show a smooth painterly warm gradient sphere.
struct AcousticVoiceOrb: View {
    var name: String
    var size: CGFloat = 48
    var isCloned = false
    var isActive = false

    private static let palettes: [(Color, Color, Color)] = [
        (Color(red: 0.98, green: 0.80, blue: 0.44), Color(red: 0.91, green: 0.58, blue: 0.24), Color(red: 0.72, green: 0.37, blue: 0.14)), // golden amber
        (Color(red: 0.86, green: 0.60, blue: 0.46), Color(red: 0.64, green: 0.34, blue: 0.24), Color(red: 0.38, green: 0.18, blue: 0.14)), // terracotta sienna
        (Color(red: 0.96, green: 0.72, blue: 0.48), Color(red: 0.86, green: 0.52, blue: 0.32), Color(red: 0.62, green: 0.30, blue: 0.18)), // warm peach
        (Color(red: 0.84, green: 0.66, blue: 0.36), Color(red: 0.58, green: 0.42, blue: 0.18), Color(red: 0.34, green: 0.22, blue: 0.10)), // antique bronze
        (Color(red: 0.58, green: 0.70, blue: 0.64), Color(red: 0.30, green: 0.46, blue: 0.42), Color(red: 0.18, green: 0.28, blue: 0.28)), // sage teal
        (Color(red: 0.66, green: 0.64, blue: 0.80), Color(red: 0.40, green: 0.40, blue: 0.58), Color(red: 0.24, green: 0.24, blue: 0.38)), // dusty indigo
    ]

    private var palette: (Color, Color, Color) {
        let hash = name.lowercased().utf8.reduce(5381) { (($0 << 5) &+ $0) &+ Int($1) }
        return Self.palettes[abs(hash) % Self.palettes.count]
    }

    var body: some View {
        let (light, mid, deep) = palette
        ZStack {
            if isActive {
                // Soft golden outer halo + dual layered rounded-square acoustic petals (Alba mockup)
                Circle()
                    .fill(Color(red: 0.96, green: 0.68, blue: 0.24).opacity(0.28))
                    .frame(width: size * 1.32, height: size * 1.32)
                    .blur(radius: size * 0.16)
                RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                    .fill(LinearGradient(colors: [light.opacity(0.82), mid.opacity(0.75)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: size * 0.86, height: size * 0.86)
                RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 1.0, green: 0.88, blue: 0.56).opacity(0.85), mid.opacity(0.72)],
                                         startPoint: .top, endPoint: .bottom))
                    .frame(width: size * 0.86, height: size * 0.86)
                    .rotationEffect(.degrees(45))
                Circle()
                    .fill(RadialGradient(
                        colors: [Color(red: 1.0, green: 0.95, blue: 0.72), Color(red: 0.95, green: 0.68, blue: 0.24), deep.opacity(0.55)],
                        center: UnitPoint(x: 0.40, y: 0.36),
                        startRadius: 1,
                        endRadius: size * 0.40
                    ))
                    .frame(width: size * 0.62, height: size * 0.62)
                    .shadow(color: Color(red: 0.96, green: 0.64, blue: 0.18).opacity(0.42), radius: 8, x: 0, y: 3)
            } else {
                // Smooth painterly sphere with offset translucent inner wave crescent
                Circle()
                    .fill(RadialGradient(
                        colors: [light, mid, deep],
                        center: UnitPoint(x: 0.30, y: 0.26),
                        startRadius: size * 0.04,
                        endRadius: size * 0.72
                    ))
                    .frame(width: size, height: size)
                    .overlay {
                        Circle()
                            .fill(LinearGradient(
                                colors: [Color.white.opacity(0.36), Color.clear],
                                startPoint: .topLeading,
                                endPoint: .center
                            ))
                            .scaleEffect(0.78)
                            .offset(x: -size * 0.08, y: -size * 0.08)
                        Circle()
                            .fill(deep.opacity(0.35))
                            .frame(width: size * 0.72, height: size * 0.72)
                            .offset(x: size * 0.22, y: size * 0.22)
                            .blur(radius: size * 0.08)
                    }
                    .clipShape(Circle())
                    .shadow(color: mid.opacity(0.22), radius: 6, x: 0, y: 3)
            }
            if isCloned {
                Image(systemName: "person.wave.2.fill")
                    .font(.system(size: max(8, size * 0.22), weight: .bold))
                    .foregroundStyle(Color.white)
                    .padding(size > 38 ? 4 : 3)
                    .background(Theme.accentColor, in: Circle())
                    .overlay(Circle().strokeBorder(Theme.backgroundColor, lineWidth: 1.5))
                    .frame(width: size, height: size, alignment: .bottomTrailing)
                    .offset(x: 2, y: 2)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Compact 11-bar acoustic signature waveform for narrator casting cards.
struct MiniVoiceWaveform: View {
    var seed: String
    var isActive = false
    var isPlaying = false
    var accent: Color = Theme.accentColor

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    private var heights: [CGFloat] {
        let base = abs(seed.lowercased().utf8.reduce(17) { ($0 &* 31) &+ Int($1) })
        return (0..<11).map { idx in
            let wave = sin(Double(idx) * 0.65 + Double(base % 11) * 0.45)
            let bell = sin(Double(idx + 1) / 12.0 * .pi)
            return CGFloat(max(0.18, min(1.0, (0.35 + 0.55 * abs(wave)) * (0.45 + 0.65 * bell))))
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 2.5) {
            ForEach(Array(heights.enumerated()), id: \.offset) { idx, h in
                let animatedScale: CGFloat = (isPlaying && !reduceMotion)
                    ? (pulse ? (idx.isMultiple(of: 2) ? 0.52 : 1.0) : (idx.isMultiple(of: 2) ? 1.0 : 0.48))
                    : 1.0
                Capsule()
                    .fill(isActive || isPlaying ? accent : Theme.textSecondary.opacity(0.32))
                    .frame(width: 2.5, height: max(4, 22 * h * animatedScale))
            }
        }
        .frame(height: 24)
        .onChange(of: isPlaying) { _, playing in
            if playing && !reduceMotion {
                withAnimation(.easeInOut(duration: 0.45).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            } else {
                withAnimation(.easeOut(duration: 0.18)) { pulse = false }
            }
        }
        .onAppear {
            if isPlaying && !reduceMotion {
                withAnimation(.easeInOut(duration: 0.45).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// Draws rounded-corner highlights behind marked runs, then the text.
/// Sentence = subtle warm paper wash, word = crisp amber pill, search =
/// accent wash. Radius stays compact so multi-line sentences read like
/// calm book ink instead of chunky opaque bars.
struct RoundedHighlightRenderer: TextRenderer {
    var sentenceColor: Color = Theme.highlightColor.opacity(0.82)
    var wordColor: Color = Theme.accentColor.opacity(0.38)
    var searchColor: Color = Theme.accentColor.opacity(0.22)

    var displayPadding: EdgeInsets {
        EdgeInsets(top: 1, leading: 3, bottom: 1, trailing: 3)
    }

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout {
            for run in line {
                if run[SentenceHighlightAttribute.self] != nil {
                    fill(run, color: sentenceColor, insetX: 2, insetY: 0.5, radiusScale: 0.16, maxRadius: 4, in: &context)
                }
                if run[SearchHighlightAttribute.self] != nil {
                    fill(run, color: searchColor, insetX: 2, insetY: 0.5, radiusScale: 0.22, maxRadius: 5, in: &context)
                }
                if run[WordHighlightAttribute.self] != nil {
                    fill(run, color: wordColor, insetX: 2.5, insetY: 1, radiusScale: 0.24, maxRadius: 5, in: &context)
                }
            }
        }
        for line in layout {
            for run in line {
                context.draw(run)
            }
        }
    }

    private func fill(_ run: Text.Layout.Run, color: Color,
                      insetX: CGFloat, insetY: CGFloat,
                      radiusScale: CGFloat, maxRadius: CGFloat,
                      in context: inout GraphicsContext) {
        let rect = run.typographicBounds.rect
            .insetBy(dx: -insetX, dy: -insetY)
        guard rect.width > 0, rect.height > 0 else { return }
        let radius = min(maxRadius, max(3, rect.height * radiusScale))
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            .path(in: rect)
        context.fill(shape, with: .color(color))
    }
}

// MARK: - Paper segmented control & field

/// Paper replacement for the system segmented picker (whose grey-lavender
/// track breaks the cream/charcoal palette in both modes).
struct PaperSegmentedPicker<Value: Hashable>: View {
    let options: [(value: Value, title: String, systemImage: String?)]
    @Binding var selection: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: 4) {
            ForEach(options.indices, id: \.self) { index in
                let option = options[index]
                let selected = option.value == selection
                Button {
                    if reduceMotion { selection = option.value } else {
                        withAnimation(.easeInOut(duration: 0.18)) { selection = option.value }
                    }
                } label: {
                    HStack(spacing: 5) {
                        if let systemImage = option.systemImage {
                            Image(systemName: systemImage).font(.caption.weight(.semibold))
                        }
                        Text(option.title)
                            .font(.subheadline.weight(selected ? .semibold : .regular))
                            .lineLimit(2)
                            .minimumScaleFactor(0.7)
                            .multilineTextAlignment(.center)
                    }
                    .foregroundStyle(selected ? Theme.textPrimary : Theme.textSecondary)
                    .padding(.horizontal, 8).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, minHeight: Theme.minTouchTarget)
                    .background(selected ? Theme.surfaceColor : Color.clear,
                                in: Capsule())
                    .overlay(Capsule().strokeBorder(
                        selected ? Theme.hairline : Color.clear, lineWidth: 0.75))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(option.title)
                .accessibilityAddTraits(selected ? [.isSelected] : [])
            }
        }
        .padding(4)
        .background(Theme.elevatedColor, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
        .opacity(isEnabled ? 1 : 0.5)
        .sensoryFeedback(.selection, trigger: selection)
    }
}

private struct FloatingGlassModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var cornerRadius: CGFloat
    var isCapsule: Bool

    func body(content: Content) -> some View {
        let shadowOpacity = colorScheme == .dark ? 0.42 : 0.12
        let borderTop = colorScheme == .dark ? Color.white.opacity(0.16) : Color.white.opacity(0.85)
        let borderBottom = colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.08)
        let tint = colorScheme == .dark
            ? PaperPalette.cardDark.color.opacity(0.72)
            : PaperPalette.canvasLight.color.opacity(0.78)
        if isCapsule {
            content
                .background {
                    if reduceTransparency {
                        Capsule().fill(Theme.surfaceColor)
                    } else {
                        Capsule()
                            .fill(.ultraThinMaterial)
                            .overlay(Capsule().fill(tint))
                    }
                }
                .overlay(
                    Capsule().strokeBorder(
                        LinearGradient(colors: [borderTop, borderBottom], startPoint: .top, endPoint: .bottom),
                        lineWidth: 0.85
                    )
                )
                .shadow(color: .black.opacity(shadowOpacity), radius: 18, x: 0, y: 10)
        } else {
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            content
                .background {
                    if reduceTransparency {
                        shape.fill(Theme.surfaceColor)
                    } else {
                        shape
                            .fill(.ultraThinMaterial)
                            .overlay(shape.fill(tint))
                    }
                }
                .overlay(
                    shape.strokeBorder(
                        LinearGradient(colors: [borderTop, borderBottom], startPoint: .top, endPoint: .bottom),
                        lineWidth: 0.85
                    )
                )
                .shadow(color: .black.opacity(shadowOpacity), radius: 18, x: 0, y: 10)
        }
    }
}

extension View {
    /// Warm translucent glass container used for the floating tab bar,
    /// mini-player, and reader transport capsule. Honors Reduce Transparency.
    func floatingGlass(cornerRadius: CGFloat = 24, isCapsule: Bool = false) -> some View {
        modifier(FloatingGlassModifier(cornerRadius: cornerRadius, isCapsule: isCapsule))
    }

    /// One Paper text-field recipe: surface fill, hairline, 14pt radius
    /// (capsule for search fields).
    func paperField(capsule: Bool = false) -> some View {
        self
            .font(.body)
            .foregroundStyle(Theme.textPrimary)
            .padding(.horizontal, 14)
            .frame(minHeight: Theme.minTouchTarget)
            .background(Theme.surfaceColor,
                        in: RoundedRectangle(cornerRadius: capsule ? 22 : Theme.controlRadius,
                                             style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: capsule ? 22 : Theme.controlRadius,
                                      style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.75))
    }

    /// Paper sheet container: cream/charcoal instead of system grey.
    func paperSheet() -> some View {
        self
            .presentationBackground(Theme.backgroundColor)
            .presentationCornerRadius(28)
    }
}

/// Shared 44pt settings gear used on Home, Library, Voices, and Speak.
struct SettingsGearButton: View {
    @Environment(\.colorScheme) private var colorScheme
    var isBare: Bool = false
    var isActive: Bool = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: isActive ? "gearshape.fill" : "gearshape")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(isActive ? Theme.accentText : Theme.textPrimary)
                .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                .background {
                    if !isBare {
                        Circle()
                            .fill(Theme.surfaceColor.opacity(0.94))
                            .shadow(
                                color: Color.black.opacity(colorScheme == .dark ? 0.25 : 0.08),
                                radius: 4, x: 0, y: 2
                            )
                    }
                }
                .overlay {
                    if !isBare {
                        Circle().strokeBorder(Theme.hairline, lineWidth: 0.75)
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel("Settings")
        .accessibilityHint("Opens app settings")
    }
}

/// Horizontal editorial shelf: borderless tall hardcover covers with
/// soft ground shadows, crisp titles, and a uniform 4pt progress hairline.
struct ContinueCoverShelf: View {
    @Environment(\.colorScheme) private var colorScheme
    var title: String = "ON YOUR SHELF"
    var clips: [LibraryClip]
    var downloadClipID: UUID? = nil
    var downloadPercent: Int? = nil
    var onOpen: (LibraryClip) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.caption2.weight(.bold)).tracking(1.3)
                .foregroundStyle(Theme.textSecondary)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(clips.prefix(12)) { clip in
                        let frac = progress(for: clip)
                        Button { onOpen(clip) } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                BookCoverArtwork(
                                    title: clip.displayTitle,
                                    badge: nil,
                                    durationLabel: nil,
                                    width: 108,
                                    height: 152,
                                    cornerRadius: 8,
                                    progress: nil,
                                    image: CoverArt.cachedImage(for: clip),
                                    author: clip.author,
                                    coverStyle: .editorial,
                                    coverClip: clip
                                )
                                .shadow(
                                    color: .black.opacity(colorScheme == .dark ? 0.45 : 0.16),
                                    radius: 10, x: 0, y: 8
                                )
                                .overlay(alignment: .topTrailing) {
                                    if downloadClipID == clip.id, let downloadPercent {
                                        Text("\(downloadPercent)%")
                                            .font(.caption2.weight(.bold).monospacedDigit())
                                            .foregroundStyle(Theme.onCover)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 3)
                                            .background(Color.black.opacity(0.45), in: Capsule())
                                            .padding(6)
                                    }
                                }
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(clip.displayTitle)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(Theme.textPrimary)
                                        .lineLimit(1)
                                        .frame(width: 108, alignment: .leading)
                                    PaperProgressBar(
                                        fraction: (frac ?? 0) > 0.01 ? max(0.06, frac ?? 0) : 0,
                                        height: 4
                                    )
                                    .frame(width: 108)
                                }
                            }
                        }
                        .buttonStyle(PressableButtonStyle())
                        .accessibilityLabel("Continue \(clip.displayTitle)")
                    }
                }
                .padding(.bottom, 4)
            }
        }
    }

    private func progress(for clip: LibraryClip) -> Double? {
        if clip.isBook { return clip.bookProgressFraction }
        guard let duration = clip.durationSeconds, duration > 0 else { return nil }
        return min(1, max(0, clip.lastPosition / duration))
    }

    private func durationLabel(for clip: LibraryClip) -> String? {
        if downloadClipID == clip.id, let downloadPercent {
            return "\(downloadPercent)%"
        }
        guard let duration = clip.durationSeconds, duration > 0 else { return nil }
        return duration >= 60 ? "\(Int((duration / 60).rounded()))m" : "\(Int(duration.rounded()))s"
    }

    private func subtitle(for clip: LibraryClip) -> String {
        if downloadClipID == clip.id, let downloadPercent {
            return "Downloading · \(downloadPercent)%"
        }
        if let duration = clip.durationSeconds, duration > 0 {
            let remaining = max(0, duration - clip.lastPosition)
            if remaining < 60 { return "Less than a minute left" }
            return "\(Int((remaining / 60).rounded()))m left"
        }
        if let chapters = clip.chapters, !chapters.isEmpty {
            let current = min(max(0, clip.currentChapterIndex ?? 0), chapters.count - 1) + 1
            return "Ch \(current) of \(chapters.count)"
        }
        return CoverArt.readingTimeLabel(characterCount: clip.text.count)
    }
}

/// 44pt circular (or bare) chrome button used on reader, Home, and sheets.
struct PaperChromeButton: View {
    var systemImage: String
    var label: String
    var isBare: Bool = false
    var tint: Color = Theme.textPrimary
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: isBare ? 20 : 17, weight: isBare ? .medium : .semibold))
                .foregroundStyle(tint)
                .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                .background {
                    if !isBare {
                        Circle().fill(Theme.surfaceColor)
                    }
                }
                .overlay {
                    if !isBare {
                        Circle().strokeBorder(Theme.hairline, lineWidth: 0.75)
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel(label)
    }
}

/// Subtle LIVE / SAVED pill under the reader title.

/// Home Quick Add tile: white paper capsule, icon over label.

/// Paper section used instead of system Form grouped boxes.
struct PaperSheetSection<Content: View>: View {
    var title: String? = nil
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title {
                Text(title.uppercased())
                    .font(.caption2.weight(.bold)).tracking(1.1)
                    .foregroundStyle(Theme.textSecondary)
            }
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surfaceColor, in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
            .strokeBorder(Theme.hairline, lineWidth: 0.75))
    }
}

/// Separate sun / moon appearance buttons used on onboarding.
struct OnboardingAppearanceButtons: View {
    @AppStorage(AppearanceMode.storageKey) private var appearanceMode = AppearanceMode.system.rawValue

    var body: some View {
        HStack(spacing: 8) {
            appearanceButton(mode: .light, icon: "sun.max")
            appearanceButton(mode: .dark, icon: "moon")
        }
    }

    private func appearanceButton(mode: AppearanceMode, icon: String) -> some View {
        let selected = appearanceMode == mode.rawValue
        return Button {
            appearanceMode = mode.rawValue
        } label: {
            // Icon + word: bare sun/moon glyphs read as decoration,
            // not appearance choices (onboarding screenshot).
            HStack(spacing: 5) {
                Image(systemName: selected ? "\(icon).fill" : icon)
                    .font(.subheadline.weight(.semibold))
                Text(mode.title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(selected ? Theme.accentText : Theme.textPrimary)
            .padding(.horizontal, 12)
            .frame(minHeight: Theme.minTouchTarget)
            .background(Theme.surfaceColor, in: Capsule())
            .overlay(Capsule().strokeBorder(selected ? Theme.accentColor.opacity(0.45) : Theme.hairline, lineWidth: 0.75))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(mode.title) appearance")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

// MARK: - AirPlay (live home; former dead player removed, V1)

/// System AirPlay route picker that tracks the active Studio Palette live.
struct AirPlayButton: UIViewRepresentable {
    var accentColor: UIColor

    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = accentColor
        view.activeTintColor = accentColor
        view.prioritizesVideoDevices = false
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.tintColor = accentColor
        uiView.activeTintColor = accentColor
        // Audio-only app: never offer video routes, even if the
        // representable is reused after a trait/environment change.
        uiView.prioritizesVideoDevices = false
    }
}

/// Pure classification of an audio output port. "External" (any
/// non-built-in output) is not the same as "AirPlay": wired
/// headphones or Bluetooth must not light the AirPlay control or be
/// announced as an AirPlay connection.
enum AudioRouteClassification: Equatable {
    case builtIn
    case airPlay
    case external

    static func classify(portType: AVAudioSession.Port) -> AudioRouteClassification {
        switch portType {
        case .builtInSpeaker, .builtInReceiver:
            return .builtIn
        case .airPlay:
            return .airPlay
        default:
            return .external
        }
    }

    /// The route the UI should describe: AirPlay wins over other
    /// external outputs when both are present, then any external
    /// output, then built-in. Empty routes classify as built-in.
    static func dominant(
        _ classifications: [AudioRouteClassification]
    ) -> AudioRouteClassification {
        if classifications.contains(.airPlay) { return .airPlay }
        if classifications.contains(.external) { return .external }
        return .builtIn
    }

    var isExternal: Bool { self != .builtIn }
    var isAirPlay: Bool { self == .airPlay }

    /// Accessibility label for the route-picker control.
    var airPlayAccessibilityLabel: String {
        self == .airPlay ? "AirPlay, connected" : "AirPlay"
    }
}

/// Tracks whether audio is currently routed to an external output (AirPlay,
/// Bluetooth, headphones, CarPlay, USB, etc.) so AirPlay controls can tint active.
@Observable
@MainActor
final class AudioRouteMonitor {
    private(set) var isExternalOutputActive = false
    private(set) var isAirPlayActive = false
    private(set) var routeClassification: AudioRouteClassification = .builtIn
    private(set) var routeName: String?
    @ObservationIgnored private var observer: NSObjectProtocol?

    init() {
        refresh()
        observer = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        }
    }

    deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func refresh() {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        let classified = outputs.map {
            (output: $0, kind: AudioRouteClassification.classify(portType: $0.portType))
        }
        routeClassification = AudioRouteClassification.dominant(
            classified.map(\.kind))
        isExternalOutputActive = routeClassification.isExternal
        isAirPlayActive = routeClassification.isAirPlay
        // Name the output the classification describes, preferring
        // the AirPlay device over e.g. simultaneously routed USB.
        routeName = classified.first(where: { $0.kind == routeClassification })
            .flatMap { $0.kind == .builtIn ? nil : $0.output.portName }
    }
}
