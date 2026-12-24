import SwiftUI
import UIKit

/// PocketVoice design system: a calm, premium consumer look built on a
/// violet-to-cyan gradient, soft materials, and generous rounded corners.
/// All colours adapt to light/dark mode; text uses Dynamic Type styles.
enum Theme {
    static let accent = Color(red: 0.45, green: 0.35, blue: 0.95)      // violet
    static let accentSecondary = Color(red: 0.05, green: 0.50, blue: 0.65) // deep cyan
    static let accentTertiary = Color(red: 0.85, green: 0.25, blue: 0.50)  // rose

    static var gradient: LinearGradient {
        LinearGradient(
            colors: [accent, accentSecondary],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    static func orbGradient(seed: String) -> LinearGradient {
        let palettes: [[Color]] = [
            [accent, accentSecondary],
            [accentTertiary, accent],
            [accentSecondary, Color(red: 0.10, green: 0.56, blue: 0.36)],
            [Color(red: 0.80, green: 0.38, blue: 0.10), accentTertiary],
            [accent, Color(red: 0.22, green: 0.38, blue: 0.88)],
        ]
        let index = abs(seed.unicodeScalars.reduce(0) { $0 + Int($1.value) }) % palettes.count
        return LinearGradient(colors: palettes[index], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    static let cardRadius: CGFloat = 20
    static let controlRadius: CGFloat = 14
}

/// VoiceOver announcements for state changes that are otherwise visual only.
enum AccessibilityAnnouncer {
    static func announce(_ message: String) {
        UIAccessibility.post(notification: .announcement, argument: message)
    }
}

/// Subtle gradient wash behind every screen.
struct AppBackground: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        ZStack {
            Color(.systemBackground)
            LinearGradient(
                colors: [
                    Theme.accent.opacity(reduceTransparency ? 0 : (colorScheme == .dark ? 0.22 : 0.12)),
                    Theme.accentSecondary.opacity(reduceTransparency ? 0 : (colorScheme == .dark ? 0.10 : 0.06)),
                    Color.clear,
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
        .ignoresSafeArea()
    }
}

/// Rounded material card with a soft shadow.
struct Card<Content: View>: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(16)
            .background(reduceTransparency ? AnyShapeStyle(Color(.secondarySystemBackground)) : AnyShapeStyle(.regularMaterial), in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
            .shadow(color: .black.opacity(reduceTransparency ? 0 : 0.06), radius: 14, x: 0, y: 6)
    }
}

/// Primary gradient call-to-action button with a pressed state.
struct PrimaryButton: View {
    var title: String
    var systemImage: String?
    var isLoading = false
    var isEnabled = true
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if isLoading {
                    ProgressView()
                        .tint(isEnabled ? .white : .secondary)
                } else if let systemImage {
                    Image(systemName: systemImage)
                }
                Text(title)
                    .font(.headline)
            }
            .foregroundStyle(isEnabled ? Color.white : Color.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .frame(minHeight: 44)
            .background(
                isEnabled ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Color(.tertiarySystemFill)),
                in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
            )
            .shadow(color: Theme.accent.opacity(isEnabled ? 0.35 : 0), radius: 12, x: 0, y: 6)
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
            .scaleEffect(reduceMotion ? 1 : (configuration.isPressed ? 0.97 : 1))
            .opacity(configuration.isPressed ? 0.9 : 1)
            .animation(reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// Gradient orb with the voice's initials.
struct VoiceAvatar: View {
    var name: String
    var size: CGFloat = 46
    var isCloned = false

    private var initials: String {
        name.split(separator: " ").prefix(2).compactMap { $0.first }.map(String.init).joined().uppercased()
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(Theme.orbGradient(seed: name))
            Text(initials.isEmpty ? "?" : initials)
                .font(.system(size: size * 0.36, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
            if isCloned {
                Image(systemName: "person.wave.2.fill")
                    .font(.system(size: size * 0.22, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(3)
                    .background(Theme.accent, in: Circle())
                    .offset(x: size * 0.34, y: size * 0.34)
            }
        }
        .frame(width: size, height: size)
        .shadow(color: Theme.accent.opacity(0.25), radius: 8, x: 0, y: 4)
        .accessibilityHidden(true)
    }
}

/// Animated bars used for recording level and playback visualisation.
struct WaveformView: View {
    var isActive: Bool
    var color: Color = Theme.accent
    var barCount = 28
    /// Optional normalized amplitude (0...1) for live microphone metering.
    var level: Float? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isActive || reduceMotion)) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate
            HStack(alignment: .center, spacing: 3) {
                ForEach(0..<barCount, id: \.self) { index in
                    Capsule()
                        .fill(color.gradient)
                        .frame(width: 3, height: barHeight(index: index, time: time))
                }
            }
            .frame(height: 44)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isActive)
        }
        .accessibilityHidden(true)
    }

    private func barHeight(index: Int, time: TimeInterval) -> CGFloat {
        guard isActive else { return 5 }
        if reduceMotion { return 18 }
        let phase = Double(index) * 0.55
        let wave = sin(time * 6 + phase) * 0.5 + sin(time * 9.3 + phase * 1.7) * 0.3 + 0.8
        let amplitude: Double
        if let level {
            let clamped = Double(max(0, min(1, level)))
            amplitude = 0.2 + clamped * 0.8
        } else {
            amplitude = 1.0
        }
        return CGFloat(max(5, min(44, wave * 26 * amplitude)))
    }
}

/// Section heading with rounded typography.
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

/// Polished empty state with a gradient icon medallion.
struct EmptyStateView: View {
    var systemImage: String
    var title: String
    var message: String

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: systemImage)
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 72, height: 72)
                .background(Theme.gradient, in: Circle())
                .shadow(color: Theme.accent.opacity(0.35), radius: 14, x: 0, y: 8)
            Text(title)
                .font(.system(.title3, design: .rounded).weight(.bold))
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(28)
        .frame(maxWidth: .infinity)
    }
}

/// Inline error banner.
struct ErrorBanner: View {
    var message: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 6) {
                Text(message)
                    .font(.subheadline)
                if let actionTitle, let action {
                    Button(actionTitle, action: action)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                }
            }
            Spacer()
        }
        .padding(12)
        .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
    }
}
