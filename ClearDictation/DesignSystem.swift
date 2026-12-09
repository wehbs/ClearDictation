// Minimal dark theme & card primitives adapted from Hex's plain iOS aesthetic
// (https://github.com/anomalyco/hex — MIT License).

import SwiftUI

enum AppTheme {
    // Cool-neutral dark palette matching Hex iOS.
    static let bgDeep = Color(red: 0x0A / 255.0, green: 0x0B / 255.0, blue: 0x0D / 255.0)
    static let bgBase = Color(red: 0x11 / 255.0, green: 0x13 / 255.0, blue: 0x16 / 255.0)
    static let layer01 = Color(red: 0x17 / 255.0, green: 0x19 / 255.0, blue: 0x1D / 255.0)
    static let layer02 = Color(red: 0x20 / 255.0, green: 0x23 / 255.0, blue: 0x29 / 255.0)

    static let textBase = Color.white.opacity(0.94)
    static let textMuted = Color.white.opacity(0.56)
    static let textFaint = Color.white.opacity(0.36)

    static let borderWeak = Color.white.opacity(0.06)
    static let borderStrong = Color.white.opacity(0.11)

    static let bgContrast = Color.white.opacity(0.96)
    static let textContrast = Color(red: 0x0A / 255.0, green: 0x0B / 255.0, blue: 0x0D / 255.0)

    static let danger = Color(red: 0xE5 / 255.0, green: 0x4D / 255.0, blue: 0x42 / 255.0)
    static let dangerSurface = Color(red: 0xE5 / 255.0, green: 0x4D / 255.0, blue: 0x42 / 255.0).opacity(0.14)
    static let warning = Color(red: 0xFF / 255.0, green: 0x95 / 255.0, blue: 0x00 / 255.0)
    static let success = Color(red: 0x34 / 255.0, green: 0xC7 / 255.0, blue: 0x59 / 255.0)

    static let cardRadius: CGFloat = 18
    static let controlRadius: CGFloat = 10
    static let pageMargin: CGFloat = 16
    static let maxColumnWidth: CGFloat = 500
}

enum AppMotion {
    static let settle = Animation.spring(duration: 0.28, bounce: 0.0)
    static let subtle = Animation.easeInOut(duration: 0.18)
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

/// Single clean navigation or action row inside a `PlainCard`.
struct PlainLinkRow: View {
    let title: String
    var subtitle: String? = nil
    var subtitleColor: Color = AppTheme.textMuted
    let icon: String
    var trailingIcon: String = "chevron.right"

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(AppTheme.textMuted)
                .frame(width: 24, alignment: .center)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(AppTheme.textBase)

                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(subtitleColor)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            Image(systemName: trailingIcon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(AppTheme.textFaint)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .contentShape(Rectangle())
    }
}

/// Standard single-column settings/subpage scaffold matching Hex's `SettingsPageScaffold`.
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
        }
        .foregroundStyle(AppTheme.textContrast)
        .frame(maxWidth: .infinity)
        .frame(height: 46)
        .background(
            AppTheme.bgContrast,
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
    }
}

struct PlainToastBanner: View {
    let message: String

    var body: some View {
        HStack(spacing: 8) {
            PlainStatusDot(color: AppTheme.success, size: 6)
            Text(message)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(AppTheme.textBase)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            AppTheme.layer02,
            in: Capsule()
        )
        .overlay(
            Capsule()
                .strokeBorder(AppTheme.borderStrong, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.35), radius: 12, y: 6)
    }
}
