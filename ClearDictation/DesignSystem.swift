import SwiftUI

enum CDTheme {
    /// Warm editorial canvas in Light Mode, deep obsidian in Dark Mode.
    static func canvasBackground(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.055, green: 0.055, blue: 0.065)
            : Color(red: 0.968, green: 0.965, blue: 0.953)
    }

    /// Crisp elevated card surface.
    static func cardBackground(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.11, green: 0.11, blue: 0.125)
            : Color.white
    }

    /// Subtle nested pill/bubble surface inside a card.
    static func subtleSurface(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.06)
            : Color(red: 0.945, green: 0.943, blue: 0.935)
    }

    /// Refined hairline card border.
    static func cardBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.08)
            : Color.black.opacity(0.06)
    }

    /// Signature Clear Dictation forest emerald accent (high contrast in both modes).
    static func emeraldAccent(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.24, green: 0.84, blue: 0.60)
            : Color(red: 0.07, green: 0.49, blue: 0.35)
    }

    /// High-contrast primary button fill (ink in light mode, alabaster in dark mode).
    static func primaryButtonFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.95, green: 0.95, blue: 0.94)
            : Color(red: 0.13, green: 0.13, blue: 0.15)
    }

    /// Foreground color on `primaryButtonFill`.
    static func primaryButtonForeground(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.08, green: 0.08, blue: 0.10)
            : Color.white
    }

    static func serif(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .serif)
    }
}

struct CDToastBanner: View {
    let message: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color(red: 0.24, green: 0.84, blue: 0.60))
            Text(message)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(
            Capsule(style: .continuous)
                .fill(Color(red: 0.12, green: 0.12, blue: 0.14))
                .shadow(color: .black.opacity(0.22), radius: 14, y: 6)
        )
    }
}

struct CDStatusPill: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.14), in: Capsule())
            .foregroundStyle(color)
    }
}

struct CDSettingsGearButton: View {
    let showIndicator: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "gearshape")
                    .font(.system(size: 16, weight: .medium))

                if showIndicator {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 7, height: 7)
                        .offset(x: 2, y: -2)
                }
            }
        }
        .accessibilityLabel("Settings")
    }
}
