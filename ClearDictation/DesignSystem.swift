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
                    .navigationBarTitleDisplayMode(.inline)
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

struct LibraryStart: View {
    var title: LocalizedStringKey?
    let action: LocalizedStringKey
    var icon = "plus"
    var onImport: (() -> Void)?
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
            if let onImport {
                LibraryImportButton(action: onImport)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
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

private struct LibraryImportButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Import", systemImage: "square.and.arrow.down")
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Import Template")
        .buttonStyle(PlainActionButtonStyle())
        .foregroundStyle(AppTheme.accent)
    }
}

struct LibraryTemplateActions: View {
    let template: ClearDictTemplate
    let onImport: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            LibraryImportButton(action: onImport)
            Divider().frame(height: 18)
            ShareLink(
                item: ShareableClearDictTemplate(template: template),
                preview: SharePreview(
                    template.suggestedFileName,
                    image: Image(systemName: template.kind == .snippets ? "text.quote" : "text.book.closed")
                )
            ) {
                Label("Share", systemImage: "square.and.arrow.up")
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(template.kind == .snippets ? "Share All Snippets" : "Share \(template.name) Dictionary")
            .buttonStyle(PlainActionButtonStyle())
            .foregroundStyle(AppTheme.accent)
        }
        .font(.subheadline.weight(.medium))
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }
}

struct LibraryDeleteAll: View {
    let title: String
    let message: Text
    let onDelete: () -> Void
    @State private var showConfirmation = false

    var body: some View {
        Section {
            Button("\(title)…", role: .destructive) {
                showConfirmation = true
            }
            .tint(AppTheme.danger)
            .alert("\(title)?", isPresented: $showConfirmation) {
                Button(title, role: .destructive, action: onDelete)
                Button("Cancel", role: .cancel) {}
            } message: {
                message
            }
        }
        .listRowBackground(AppTheme.bgBase)
    }
}
