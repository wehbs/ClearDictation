import ClearDictationKit
import SwiftUI

private extension Color {
    init(token: ClearDictationPalette.RGBA) {
        self.init(red: token.r, green: token.g, blue: token.b, opacity: token.a)
    }
}

enum AppTheme {
    // Cool-neutral dark palette sourced from ClearDictationPalette.
    static let bgDeep = Color(token: ClearDictationPalette.bgDeep)
    static let bgBase = Color(token: ClearDictationPalette.bgBase)
    static let layer01 = Color(token: ClearDictationPalette.layer01)
    static let layer02 = Color(token: ClearDictationPalette.layer02)

    static let textBase = Color(token: ClearDictationPalette.textBaseDark)
    static let textMuted = Color(token: ClearDictationPalette.textMutedDark)
    static let textFaint = Color(token: ClearDictationPalette.textFaintDark)

    static let borderWeak = Color(token: ClearDictationPalette.borderWeakDark)
    static let borderStrong = Color(token: ClearDictationPalette.borderStrongDark)

    static let bgContrast = Color(token: ClearDictationPalette.bgContrastDark)
    static let textContrast = Color(token: ClearDictationPalette.textContrastDark)

    static let danger = Color(token: ClearDictationPalette.danger)
    static let dangerSurface = Color(token: ClearDictationPalette.dangerSurface)
    static let warning = Color(token: ClearDictationPalette.warning)
    static let success = Color(token: ClearDictationPalette.success)

    static let cardRadius: CGFloat = 18
    static let controlRadius: CGFloat = 10
    static let pageMargin: CGFloat = 16
    static let maxColumnWidth: CGFloat = 500
}

enum AppMotion {
    static let settle = Animation.spring(duration: 0.28, bounce: 0.0)
}

/// Simple geometric waveform glyph for Clear Dictation (monochrome, no neon accents).
struct ClearDictationMark: View {
    var size: CGFloat = 20
    var color: Color = AppTheme.textBase

    var body: some View {
        Image(systemName: "waveform")
            .font(.system(size: size * 0.88, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: size, height: size)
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

/// Plain dark rounded card (`bgBase`, 18 pt continuous corners).
struct PlainCard<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            AppTheme.bgBase,
            in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
        )
    }
}

struct PlainDivider: View {
    var leading: CGFloat = 16

    var body: some View {
        Rectangle()
            .fill(AppTheme.borderWeak)
            .frame(height: 1)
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
            .padding(.horizontal, 16)
            .padding(.top, 2)
    }
}

/// Single clean 54 pt navigation or action row inside a `PlainCard`.
struct PlainLinkRow: View {
    let title: String
    let icon: String
    var trailingIcon: String = "chevron.right"
    var badgeColor: Color? = nil

    @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 24
    @ScaledMetric(relativeTo: .body) private var minHeight: CGFloat = 54

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.body)
                .foregroundStyle(AppTheme.textMuted)
                .frame(width: iconWidth, alignment: .center)

            Text(title)
                .font(.body)
                .foregroundStyle(AppTheme.textBase)

            Spacer(minLength: 8)

            if let badgeColor {
                PlainStatusDot(color: badgeColor, size: 7)
            }

            Image(systemName: trailingIcon)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(AppTheme.textMuted)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(minHeight: minHeight)
        .contentShape(Rectangle())
    }
}

/// Standard single-column settings/subpage scaffold.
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
        .toolbarBackground(AppTheme.bgDeep, for: .navigationBar)
    }
}

struct PlainPrimaryButtonLabel: View {
    let title: String
    var icon: String? = nil

    var body: some View {
        HStack(spacing: 8) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
            }
            Text(title)
                .font(.subheadline.weight(.semibold))
                .multilineTextAlignment(.center)
        }
        .foregroundStyle(AppTheme.textContrast)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, minHeight: 46)
        .background(
            AppTheme.bgContrast,
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
    }
}

struct PlainToastBanner: View {
    let message: String
    var isError: Bool = false

    var body: some View {
        HStack(spacing: 8) {
            PlainStatusDot(color: isError ? AppTheme.danger : AppTheme.success, size: 6)
            Text(message)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(AppTheme.textBase)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            AppTheme.layer02,
            in: RoundedRectangle(cornerRadius: 20, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(AppTheme.borderStrong, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.35), radius: 12, y: 6)
    }
}
