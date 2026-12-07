import ClearDictationKit
import SwiftUI

/// Physical downward press-travel button style inspired by Braun / Teenage Engineering hardware switches.
struct TactilePressStyle: ButtonStyle {
    var travel: CGFloat = 2.0

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .offset(y: configuration.isPressed ? travel : 0)
            .scaleEffect(configuration.isPressed ? 0.985 : 1.0)
            .animation(.spring(response: 0.16, dampingFraction: 0.72), value: configuration.isPressed)
    }
}

/// Recessed OLED display module with subtle inner bezel depth.
struct TactileOLEDContainer<Content: View>: View {
    let palette: TactilePalette
    var cornerRadius: CGFloat = 18
    @ViewBuilder let content: Content

    var body: some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(palette.oledBackground)
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(palette.oledBorder, lineWidth: 1)
                    )
                    .overlay(
                        // Inner recessed bezel shadow at top
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .stroke(Color.black.opacity(0.65), lineWidth: 2.5)
                            .blur(radius: 2.5)
                            .offset(y: 1.5)
                            .mask(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    )
            )
            .shadow(color: palette.topBevelHighlight.opacity(palette.isLightChassis ? 0.7 : 0.25), radius: 0.5, y: 1)
    }
}

/// Raised matte hardware card with top highlight bevel and soft depth.
struct TactileRaisedCard<Content: View>: View {
    let palette: TactilePalette
    var cornerRadius: CGFloat = 18
    var isSelected: Bool = false
    @ViewBuilder let content: Content

    var body: some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(palette.cardGradient)
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(
                                isSelected ? palette.accent : palette.cardBorder,
                                lineWidth: isSelected ? 1.75 : 1
                            )
                    )
                    .overlay(
                        // Top specular bevel edge
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [palette.topBevelHighlight, .clear, .clear],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 1
                            )
                            .allowsHitTesting(false)
                    )
            )
            .shadow(
                color: Color.black.opacity(palette.isLightChassis ? 0.08 : 0.28),
                radius: 6,
                y: 3
            )
    }
}

/// Raised physical accent hardware CTA button (e.g. Vermilion / Studio Amber).
struct TactileAccentButtonLabel: View {
    let title: String
    let trailingIcon: String
    let palette: TactilePalette

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.subheadline.weight(.bold))
            Spacer()
            Image(systemName: trailingIcon)
                .font(.caption.weight(.bold))
        }
        .foregroundStyle(palette.accentForeground)
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(palette.accentDeep)
                    .offset(y: 3)

                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(palette.accentGradient)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [Color.white.opacity(0.42), .clear],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 1
                            )
                    )
            }
        )
        .shadow(color: palette.accent.opacity(0.32), radius: 10, y: 5)
        .padding(.bottom, 3)
    }
}

/// Tactile secondary mechanical keycap button.
struct TactileKeycapButtonLabel: View {
    let title: String
    let icon: String?
    let palette: TactilePalette
    var isDark: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            if let icon {
                Image(systemName: icon)
                    .font(.caption.weight(.semibold))
            }
            Text(title)
                .font(.subheadline.weight(.semibold))
        }
        .foregroundStyle(isDark ? palette.darkKeyInk : palette.keyInk)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 11)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isDark ? palette.darkKeyLip : palette.keyLip)
                    .offset(y: 3)

                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isDark ? palette.darkKeyGradient : palette.keyGradient)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [palette.topBevelHighlight.opacity(isDark ? 0.25 : 0.85), .clear],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 1
                            )
                    )
            }
        )
        .shadow(color: Color.black.opacity(palette.isLightChassis ? 0.10 : 0.25), radius: 4, y: 3)
        .padding(.bottom, 3)
    }
}

/// Miniature glowing hardware status LED.
struct TactileLED: View {
    let color: Color
    var size: CGFloat = 7
    var glowing: Bool = true

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .shadow(color: glowing ? color.opacity(0.75) : .clear, radius: glowing ? 5 : 0)
    }
}

/// Crisp monospaced section header matching Dieter Rams / TE equipment markings.
struct TactileSectionLabel: View {
    let title: String
    var detail: String? = nil
    let palette: TactilePalette

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            if let detail {
                Text(detail)
            }
        }
        .font(.system(size: 10, weight: .bold, design: .monospaced))
        .tracking(0.8)
        .textCase(.uppercase)
        .foregroundStyle(palette.inkSecondary)
        .padding(.horizontal, 4)
    }
}

struct CDStatusPill: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .textCase(.uppercase)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(color.opacity(0.16), in: Capsule())
            .foregroundStyle(color)
    }
}

struct CDToastBanner: View {
    let message: String
    let palette: TactilePalette

    var body: some View {
        HStack(spacing: 8) {
            TactileLED(color: palette.ledGreen, size: 7)
            Text(message)
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(
            Capsule(style: .continuous)
                .fill(palette.oledBackground)
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
                .shadow(color: .black.opacity(0.32), radius: 14, y: 6)
        )
    }
}

struct CDSettingsGearButton: View {
    let showIndicator: Bool
    let palette: TactilePalette
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(palette.inkPrimary)

                if showIndicator {
                    TactileLED(color: palette.accent, size: 7)
                        .offset(x: 3, y: -3)
                }
            }
        }
        .accessibilityLabel("Settings")
    }
}
