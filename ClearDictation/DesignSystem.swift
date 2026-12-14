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
    // System-adaptive grayscale palette (Light, Dark, Elevated Dark sheets, and Increase Contrast).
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

    static let danger = Color(uiColor: .systemRed)
    static let dangerSurface = danger.opacity(0.10)
    static let warning = Color(uiColor: .systemOrange)
    static let success = Color(uiColor: .systemGreen)

    static let accent = Color(uiColor: .adaptive(
        light: ClearDictationPalette.accentLight,
        dark: ClearDictationPalette.accentDark
    ))
    static let cardRadius: CGFloat = 16
    static let controlRadius: CGFloat = 14
    static let pageMargin: CGFloat = 20
    static let maxColumnWidth: CGFloat = 500
    static let editorDetents: Set<PresentationDetent> = [.height(490), .large]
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

/// Group related controls on one surface. Avoid outlining every section.
struct PlainCard<Content: View>: View {
    @Environment(\.colorSchemeContrast) private var contrast
    @ViewBuilder var content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.bgBase, in: shape)
        .clipShape(shape)
        .overlay {
            if contrast == .increased {
                shape.strokeBorder(AppTheme.borderStrong)
                    .allowsHitTesting(false)
            }
        }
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
            .font(.headline)
            .foregroundStyle(AppTheme.textBase)
            .padding(.leading, 2)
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

struct PlainLinkRow: View {
    let title: LocalizedStringKey
    let icon: String
    var trailingIcon = "chevron.right"

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .foregroundStyle(AppTheme.textMuted)
                .frame(width: 24)
                .accessibilityHidden(true)
            Text(title).foregroundStyle(AppTheme.textBase)
            Spacer(minLength: 8)
            Image(systemName: trailingIcon)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(AppTheme.textFaint)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(minHeight: 54)
        .contentShape(Rectangle())
    }
}

struct PlainPageScaffold<Content: View>: View {
    let title: String
    var onClose: (() -> Void)?
    @ViewBuilder var content: Content

    var body: some View {
        if let onClose {
            NavigationStack {
                page
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(role: .close, action: onClose)
                        }
                    }
            }
        } else {
            page
        }
    }

    private var page: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                content
            }
            .frame(maxWidth: AppTheme.maxColumnWidth, alignment: .leading)
            .padding(.horizontal, AppTheme.pageMargin)
            .padding(.top, 8)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
        .background(AppTheme.bgDeep.ignoresSafeArea())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct EditorPage<Content: View>: View {
    let title: String
    var actionTitle: LocalizedStringKey = "Save"
    let canSave: Bool
    var hasUnsavedChanges = false
    let onSave: () -> Void
    @ViewBuilder var content: Content
    @Environment(\.dismiss) private var dismiss
    @State private var confirmDiscard = false

    var body: some View {
        PlainPageScaffold(title: title, onClose: close) {
            content
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Button {
                onSave()
                dismiss()
            } label: {
                PlainPrimaryButtonLabel(title: actionTitle)
            }
            .buttonStyle(PlainActionButtonStyle())
            .disabled(!canSave)
            .opacity(canSave ? 1 : 0.45)
            .frame(maxWidth: AppTheme.maxColumnWidth)
            .padding(.horizontal, AppTheme.pageMargin)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(AppTheme.bgDeep)
        }
        .interactiveDismissDisabled(hasUnsavedChanges)
        .confirmationDialog("Discard unsaved changes?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard Changes", role: .destructive) { dismiss() }
            Button("Keep Editing", role: .cancel) {}
        }
    }

    private func close() {
        if hasUnsavedChanges { confirmDiscard = true }
        else { dismiss() }
    }
}

struct PlainPrimaryButtonLabel: View {
    let title: LocalizedStringKey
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
            AppTheme.accent,
            in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
        )
    }
}

struct PlainToastBanner: View {
    let message: String
    let isError: Bool
    let actionTitle: String?
    let onAction: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let messageContent = HStack(alignment: dynamicTypeSize.isAccessibilitySize ? .top : .center, spacing: 10) {
            if isError || actionTitle == nil || !dynamicTypeSize.isAccessibilitySize {
                Image(systemName: isError ? "exclamationmark.triangle" : "checkmark")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(isError ? AppTheme.danger : AppTheme.success)
                    .accessibilityHidden(true)
            }
            Text(message)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(AppTheme.textBase)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 4 : 2)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }

        let actionButton = Group {
            if let actionTitle {
                Button(action: onAction) {
                    Text(actionTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.textContrast)
                        .padding(.horizontal, dynamicTypeSize.isAccessibilitySize ? 10 : 14)
                        .padding(.vertical, 8)
                        .background(AppTheme.bgContrast, in: Capsule())
                        .frame(minHeight: dynamicTypeSize.isAccessibilitySize ? 44 : 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PlainActionButtonStyle())
            }
        }

        let inline = HStack(spacing: dynamicTypeSize.isAccessibilitySize ? 8 : 10) {
            messageContent
            actionButton
        }

        Group {
            if dynamicTypeSize.isAccessibilitySize && actionTitle != nil {
                ViewThatFits(in: .horizontal) {
                    inline.fixedSize()
                    VStack(alignment: .leading, spacing: 10) {
                        messageContent
                        actionButton
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                inline
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, actionTitle != nil ? 8 : 14)
        .padding(.vertical, actionTitle != nil && !dynamicTypeSize.isAccessibilitySize ? 6 : 10)
        .background(
            AppTheme.layer02,
            in: RoundedRectangle(cornerRadius: 22, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(AppTheme.borderStrong, lineWidth: 1)
        )
        .allowsHitTesting(actionTitle != nil)
        .shadow(
            color: Color.black.opacity(colorScheme == .dark ? 0.35 : 0.12),
            radius: 12,
            y: 6
        )
    }
}

struct LibraryStart: View {
    var title: LocalizedStringKey?
    let action: LocalizedStringKey
    var icon = "plus"
    let onAction: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            if let title {
                Text(title)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(AppTheme.textMuted)
            }
            Button(action: onAction) {
                Label(action, systemImage: icon)
                    .font(.headline)
                    .foregroundStyle(AppTheme.textContrast)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .background(AppTheme.accent, in: Capsule())
            }
            .buttonStyle(PlainActionButtonStyle())
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
    }
}

struct LibraryRowLabel: View {
    let title: String
    let detail: String
    var showsChevron = true

    @ScaledMetric(relativeTo: .body) private var minimumHeight: CGFloat = 44

    private func preview(_ text: String) -> Text {
        Text(text.split(whereSeparator: \.isNewline).joined(separator: " "))
    }

    private var titleLabel: some View {
        preview(title)
            .font(.body.weight(.medium))
            .foregroundStyle(AppTheme.textBase)
    }

    private func twoLines(_ subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            titleLabel
            preview(subtitle)
                .font(.footnote)
                .foregroundStyle(AppTheme.textMuted)
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if detail.isEmpty {
                    // Reserve the real two-line height even when it exceeds the scaled minimum.
                    twoLines(" ")
                        .hidden()
                        .overlay(alignment: .leading) { titleLabel }
                } else {
                    twoLines(detail)
                }
            }
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)

            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(AppTheme.textFaint)
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: minimumHeight)
        .contentShape(Rectangle())
    }
}

struct LibraryMessage: View {
    let text: LocalizedStringKey

    var body: some View {
        Text(text)
            .font(.body)
            .foregroundStyle(AppTheme.textMuted)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 30)
    }
}

extension View {
    func swipeToDelete(perform action: @escaping () -> Void) -> some View {
        swipeActions(edge: .trailing, allowsFullSwipe: true) {
            // The navigation stack's white tint otherwise hides the white trash symbol.
            Button("Delete", systemImage: "trash", role: .destructive, action: action)
                .tint(AppTheme.danger)
        }
    }
}

struct LibraryPage<Rows: View>: View {
    let title: String
    @ViewBuilder var rows: Rows
    // Leave a small outer margin so the Duo's side rail doesn't absorb the list's trailing inset.
    private let listInset: CGFloat = 16

    var body: some View {
        List { rows }
            .listStyle(.insetGrouped)
            .listSectionSpacing(16)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .contentMargins(.top, 12, for: .scrollContent)
            .contentMargins(.horizontal, listInset, for: .scrollContent)
            .frame(maxWidth: AppTheme.maxColumnWidth + 2 * listInset)
            .padding(.horizontal, AppTheme.pageMargin - listInset)
            .background(AppTheme.bgDeep.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
    }
}

struct LibrarySearch: View {
    @Binding var text: String
    let prompt: String
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(AppTheme.textMuted)
                .accessibilityHidden(true)
            TextField("", text: $text, prompt: Text(prompt).foregroundStyle(AppTheme.textFaint))
                .focused($focused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { focused = false }
                .accessibilityLabel(prompt)
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(AppTheme.textMuted)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.leading, 14)
        .frame(minHeight: 44)
        .background(AppTheme.bgBase, in: RoundedRectangle(cornerRadius: AppTheme.controlRadius))
        .buttonStyle(.borderless)
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }
}

struct LibraryTemplateMenu: View {
    let title: LocalizedStringKey
    let template: ClearDictTemplate?
    let onImport: () -> Void

    var body: some View {
        Menu(title, systemImage: "ellipsis") {
            Button("Import…", systemImage: "square.and.arrow.down", action: onImport)
                .accessibilityLabel("Import Template")
            if let template {
                ShareLink(
                    item: ShareableClearDictTemplate(template: template),
                    preview: SharePreview(
                        template.suggestedFileName,
                        image: Image(systemName: template.kind == .snippets ? "text.quote" : "text.book.closed")
                    )
                ) {
                    Label(template.kind == .snippets ? "Share Snippets" : "Share Dictionary", systemImage: "square.and.arrow.up")
                }
                .accessibilityLabel(template.kind == .snippets ? "Share All Snippets" : "Share \(template.name) Dictionary")
            }
        }
    }
}
