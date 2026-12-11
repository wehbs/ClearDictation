import ClearDictationKit
import SwiftUI
import UIKit

private extension UIColor {
    convenience init(token: ClearDictationPalette.RGBA) {
        self.init(red: token.r, green: token.g, blue: token.b, alpha: token.a)
    }

    static func adaptive(
        light: ClearDictationPalette.RGBA,
        dark: ClearDictationPalette.RGBA,
        darkElevated: ClearDictationPalette.RGBA? = nil,
        lightHighContrast: ClearDictationPalette.RGBA? = nil,
        darkHighContrast: ClearDictationPalette.RGBA? = nil
    ) -> UIColor {
        UIColor { traits in
            let isDark = traits.userInterfaceStyle == .dark
            let isHighContrast = traits.accessibilityContrast == .high
            let isElevated = traits.userInterfaceLevel == .elevated
            if isDark {
                if isHighContrast, let darkHighContrast {
                    return UIColor(token: darkHighContrast)
                }
                if isElevated, let darkElevated {
                    return UIColor(token: darkElevated)
                }
                return UIColor(token: dark)
            } else {
                if isHighContrast, let lightHighContrast {
                    return UIColor(token: lightHighContrast)
                }
                return UIColor(token: light)
            }
        }
    }
}

enum AppTheme {
    // System-adaptive cool-neutral palette (Light, Dark, Elevated Dark sheets, and Increase Contrast).
    static let bgDeep = Color(uiColor: .adaptive(
        light: ClearDictationPalette.bgDeepLight,
        dark: ClearDictationPalette.bgDeep,
        darkElevated: ClearDictationPalette.bgDeepDarkElevated
    ))
    static let bgBase = Color(uiColor: .adaptive(
        light: ClearDictationPalette.bgBaseLight,
        dark: ClearDictationPalette.bgBase,
        darkElevated: ClearDictationPalette.bgBaseDarkElevated
    ))
    static let layer01 = Color(uiColor: .adaptive(
        light: ClearDictationPalette.layer01Light,
        dark: ClearDictationPalette.layer01,
        darkElevated: ClearDictationPalette.layer01DarkElevated
    ))
    static let layer02 = Color(uiColor: .adaptive(
        light: ClearDictationPalette.layer02Light,
        dark: ClearDictationPalette.layer02,
        darkElevated: ClearDictationPalette.layer02DarkElevated
    ))

    static let textBase = Color(uiColor: .adaptive(
        light: ClearDictationPalette.textBaseLight,
        dark: ClearDictationPalette.textBaseDark
    ))
    static let textMuted = Color(uiColor: .adaptive(
        light: ClearDictationPalette.textMutedLight,
        dark: ClearDictationPalette.textMutedDark,
        lightHighContrast: ClearDictationPalette.textMutedLightHighContrast,
        darkHighContrast: ClearDictationPalette.textMutedDarkHighContrast
    ))
    static let textFaint = Color(uiColor: .adaptive(
        light: ClearDictationPalette.textFaintLight,
        dark: ClearDictationPalette.textFaintDark,
        lightHighContrast: ClearDictationPalette.textFaintLightHighContrast,
        darkHighContrast: ClearDictationPalette.textFaintDarkHighContrast
    ))

    static let borderWeak = Color(uiColor: .adaptive(
        light: ClearDictationPalette.borderWeakLight,
        dark: ClearDictationPalette.borderWeakDark,
        lightHighContrast: ClearDictationPalette.borderStrongLight,
        darkHighContrast: ClearDictationPalette.borderStrongDark
    ))
    static let borderStrong = Color(uiColor: .adaptive(
        light: ClearDictationPalette.borderStrongLight,
        dark: ClearDictationPalette.borderStrongDark,
        lightHighContrast: ClearDictationPalette.borderHighContrastLight,
        darkHighContrast: ClearDictationPalette.borderHighContrastDark
    ))

    static let bgContrast = Color(uiColor: .adaptive(
        light: ClearDictationPalette.bgContrastLight,
        dark: ClearDictationPalette.bgContrastDark
    ))
    static let textContrast = Color(uiColor: .adaptive(
        light: ClearDictationPalette.textContrastLight,
        dark: ClearDictationPalette.textContrastDark
    ))

    static let danger = Color(uiColor: .adaptive(
        light: ClearDictationPalette.dangerLight,
        dark: ClearDictationPalette.danger
    ))
    static let dangerSurface = Color(uiColor: .adaptive(
        light: ClearDictationPalette.dangerSurfaceLight,
        dark: ClearDictationPalette.dangerSurface
    ))
    static let warning = Color(uiColor: .adaptive(
        light: ClearDictationPalette.warningLight,
        dark: ClearDictationPalette.warning
    ))
    static let success = Color(uiColor: .adaptive(
        light: ClearDictationPalette.successLight,
        dark: ClearDictationPalette.success
    ))

    static let cardRadius: CGFloat = 24
    static let controlRadius: CGFloat = 14
    static let pageMargin: CGFloat = 16
    static let maxColumnWidth: CGFloat = 500
}

enum AppMotion {
    static let settle = Animation.spring(duration: 0.28, bounce: 0.0)
}

/// Tactile press state for full-row navigation/selection buttons inside `PlainCard`.
struct PlainRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? AppTheme.layer01.opacity(0.75) : Color.clear)
            .contentShape(Rectangle())
    }
}

/// Tactile press state for pill, capsule, and primary/secondary action buttons.
struct PlainActionButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.78 : 1.0)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Simple geometric waveform glyph for Clear Dictation (scales with Dynamic Type).
struct ClearDictationMark: View {
    var color: Color = AppTheme.textBase
    @ScaledMetric(relativeTo: .title3) private var size: CGFloat = 20

    var body: some View {
        Image(systemName: "waveform")
            .font(.title3.weight(.semibold))
            .foregroundStyle(color)
            .frame(minWidth: size, minHeight: size)
            .accessibilityHidden(true)
    }
}

struct PlainStatusDot: View {
    let color: Color
    var size: CGFloat = 7

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Adaptive rounded card (`bgBase`, 24 pt continuous corners matching iOS 27 grouped lists)
/// with a crisp hairline stroke that strengthens automatically when Increase Contrast is enabled.
struct PlainCard<Content: View>: View {
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @ViewBuilder var content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
        let strokeWidth: CGFloat = colorSchemeContrast == .increased ? 1.0 : (1.0 / max(displayScale, 1.0))

        VStack(alignment: .leading, spacing: 0) {
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.bgBase, in: shape)
        .clipShape(shape)
        .overlay(
            shape
                .strokeBorder(
                    colorSchemeContrast == .increased ? AppTheme.borderStrong : AppTheme.borderWeak,
                    lineWidth: strokeWidth
                )
        )
    }
}

struct PlainDivider: View {
    var leading: CGFloat = 16
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Rectangle()
            .fill(AppTheme.borderWeak)
            .frame(height: 1.0 / max(displayScale, 1.0))
            .padding(.leading, leading)
    }
}

struct PlainSectionHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(AppTheme.textMuted)
            .padding(.leading, 16)
            .padding(.top, 10)
            .padding(.bottom, 2)
            .accessibilityAddTraits(.isHeader)
    }
}

struct PlainSectionFooter: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(AppTheme.textFaint)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 16)
            .padding(.top, 2)
    }
}

/// Single clean 54 pt navigation or action row inside a `PlainCard`.
/// Displays an accessible text status alongside any badge color so status is never color-only,
/// and adapts cleanly at Accessibility Dynamic Type sizes.
struct PlainLinkRow: View {
    let title: String
    let icon: String
    var trailingIcon: String = "chevron.right"
    var badgeColor: Color? = nil
    var statusText: String? = nil

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 24
    @ScaledMetric(relativeTo: .body) private var minHeight: CGFloat = 54

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.body)
                .foregroundStyle(AppTheme.textMuted)
                .frame(width: iconWidth, alignment: .center)
                .accessibilityHidden(true)

            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.body)
                        .foregroundStyle(AppTheme.textBase)

                    if let statusText, !statusText.isEmpty {
                        statusBadge(text: statusText)
                    }
                }
            } else {
                Text(title)
                    .font(.body)
                    .foregroundStyle(AppTheme.textBase)

                Spacer(minLength: 8)

                if let statusText, !statusText.isEmpty {
                    statusBadge(text: statusText)
                } else if let badgeColor {
                    PlainStatusDot(color: badgeColor, size: 7)
                }
            }

            if dynamicTypeSize.isAccessibilitySize {
                Spacer(minLength: 8)
            }

            Image(systemName: trailingIcon)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(AppTheme.textFaint)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(minHeight: minHeight)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(statusText ?? "")
    }

    private func statusBadge(text: String) -> some View {
        HStack(spacing: 5) {
            if let badgeColor {
                PlainStatusDot(color: badgeColor, size: 7)
            }
            Text(text)
                .font(.footnote.weight(.medium))
                .foregroundStyle(badgeColor ?? AppTheme.textMuted)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
        }
    }
}

/// Standard single-column settings/subpage scaffold.
/// Leaves navigation bar background unmanaged so iOS 27 Liquid Glass and scroll edge effects apply natively.
struct PlainPageScaffold<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                content
            }
            .frame(maxWidth: AppTheme.maxColumnWidth, alignment: .leading)
            .padding(.horizontal, AppTheme.pageMargin)
            .padding(.top, 8)
            .padding(.bottom, 32)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
        .background(AppTheme.bgDeep.ignoresSafeArea())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct PlainPrimaryButtonLabel: View {
    let title: String
    var icon: String? = nil

    var body: some View {
        HStack(spacing: 8) {
            if let icon {
                Image(systemName: icon)
                    .font(.subheadline.weight(.semibold))
            }
            Text(title)
                .font(.subheadline.weight(.semibold))
                .multilineTextAlignment(.center)
        }
        .foregroundStyle(AppTheme.textContrast)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, minHeight: 46)
        .background(
            AppTheme.bgContrast,
            in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
        )
    }
}

struct PlainToastBanner: View {
    let message: String
    var isError: Bool = false
    var actionTitle: String? = nil
    var onAction: (() -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let messageContent = HStack(alignment: dynamicTypeSize.isAccessibilitySize ? .top : .center, spacing: 10) {
            PlainStatusDot(color: isError ? AppTheme.danger : AppTheme.success, size: 7)
                .padding(.top, dynamicTypeSize.isAccessibilitySize ? 8 : 0)
            Text(message)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(AppTheme.textBase)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 4 : 2)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }

        let actionButton = Group {
            if let actionTitle, let onAction {
                Button(action: onAction) {
                    Text(actionTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.textContrast)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(AppTheme.bgContrast, in: Capsule())
                        .frame(minHeight: dynamicTypeSize.isAccessibilitySize ? 44 : 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PlainActionButtonStyle())
            }
        }

        Group {
            if dynamicTypeSize.isAccessibilitySize && actionTitle != nil {
                VStack(alignment: .leading, spacing: 10) {
                    messageContent
                    actionButton
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(spacing: 10) {
                    messageContent
                    actionButton
                }
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, actionTitle != nil && !dynamicTypeSize.isAccessibilitySize ? 8 : 14)
        .padding(.vertical, actionTitle != nil && !dynamicTypeSize.isAccessibilitySize ? 6 : 10)
        .background(
            AppTheme.layer02,
            in: RoundedRectangle(cornerRadius: 22, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(AppTheme.borderStrong, lineWidth: 1)
        )
        .shadow(
            color: Color.black.opacity(colorScheme == .dark ? 0.35 : 0.12),
            radius: 12,
            y: 6
        )
    }
}
