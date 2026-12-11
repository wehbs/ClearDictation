import ClearDictationKit
import SwiftUI

struct HomeView: View {
    @Bindable var viewModel: AppViewModel
    @State private var localModels = CohereNanoDownloadManager.shared

    var body: some View {
        VStack(spacing: 0) {
            if viewModel.isEditingScratchpad {
                ScratchpadView(viewModel: viewModel)
            } else {
                GeometryReader { bounds in
                    ScrollView {
                        VStack(spacing: 16) {
                            if let held = viewModel.heldDictation {
                                HeldTextView(viewModel: viewModel, held: held)
                                    .padding(.horizontal, AppTheme.pageMargin)
                            }

                            if localModels.isBusy || localModels.isFailed {
                                ModelProgress(models: localModels)
                                    .padding(.horizontal, AppTheme.pageMargin)
                            }

                            Spacer(minLength: 0)
                            VStack(spacing: 12) {
                                ScratchpadStart(viewModel: viewModel)
                                WritingOptions(viewModel: viewModel)
                            }
                            Spacer(minLength: 0)
                            libraryLinks
                        }
                        .frame(maxWidth: 620)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .frame(minHeight: bounds.size.height)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
            }
        }
        .background(AppTheme.bgDeep.ignoresSafeArea())
        .navigationTitle(viewModel.isEditingScratchpad ? "Scratchpad" : "Clear Dictation")
        .navigationBarTitleDisplayMode(viewModel.isEditingScratchpad ? .inline : .large)
        .toolbar {
            if !viewModel.isEditingScratchpad {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink(value: AppRoute.settings) {
                        Label("Settings", systemImage: "gearshape")
                    }
                }
            }
        }
        .onAppear {
            viewModel.refreshLiveState()
            localModels.refreshStatus()
        }
    }

    private var libraryLinks: some View {
        PlainCard {
            NavigationLink(value: AppRoute.dictionary) {
                PlainLinkRow(title: "Dictionary", icon: "text.book.closed")
            }
            PlainDivider(leading: 52)
            NavigationLink(value: AppRoute.snippets) {
                PlainLinkRow(title: "Snippets", icon: "text.quote")
            }
            PlainDivider(leading: 52)
            NavigationLink(value: AppRoute.history) {
                PlainLinkRow(title: "History", icon: "clock")
            }
        }
        .buttonStyle(PlainRowButtonStyle())
        .frame(maxWidth: AppTheme.maxColumnWidth)
        .padding(.horizontal, AppTheme.pageMargin)
    }
}

private struct ScratchpadStart: View {
    let viewModel: AppViewModel
    @Environment(\.dynamicTypeSize) private var typeSize

    private var actionTitle: LocalizedStringKey {
        if !viewModel.isSetupComplete { return "Set Up Keyboard" }
        return viewModel.playgroundText.isEmpty ? "Open Keyboard" : "Continue Writing"
    }

    var body: some View {
        let needsSetup = !viewModel.isSetupComplete
        VStack(spacing: 8) {
            Button {
                if needsSetup { viewModel.isOnboardingPresented = true }
                else { viewModel.showScratchpad() }
            } label: {
                VStack(spacing: 36) {
                    VoiceTrace()
                        .frame(height: typeSize.isAccessibilitySize ? 78 : 144)

                    HStack {
                        if !typeSize.isAccessibilitySize {
                            Image(systemName: "keyboard").accessibilityHidden(true)
                        }
                        Text(actionTitle)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.headline)
                    .foregroundStyle(AppTheme.textContrast)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 15)
                    .background(AppTheme.accent, in: RoundedRectangle(cornerRadius: 26))
                    .padding(.horizontal, 16)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PlainActionButtonStyle())

            if needsSetup {
                Button(viewModel.playgroundText.isEmpty ? "Try Scratchpad" : "Continue Writing") { viewModel.showScratchpad() }
                    .fixedSize(horizontal: false, vertical: true)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.textMuted)
                    .frame(minHeight: 44)
            }
        }
    }
}

private struct WritingOptions: View {
    let viewModel: AppViewModel

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 24) { options }
                .fixedSize()
            VStack(spacing: 4) { options }
        }
        .padding(.horizontal)
        .font(.subheadline.weight(.medium))
        .foregroundStyle(AppTheme.textMuted)
    }

    @ViewBuilder private var options: some View {
        Menu {
            Picker("Language", selection: Binding(
                get: { currentLanguage },
                set: { language in
                    viewModel.config.language = language.rawValue
                    viewModel.saveConfig()
                }
            )) {
                ForEach(DictationLanguage.allCases) { language in
                    Text(language.displayName).tag(language)
                }
            }
        } label: {
            optionLabel(currentLanguage.displayName, icon: "globe")
        }
        .accessibilityLabel("Language")
        .accessibilityValue(currentLanguage.displayName)

        if viewModel.config.provider != .off {
            Menu {
                Picker("Writing Style", selection: Binding(
                    get: { viewModel.config.style },
                    set: { viewModel.selectStyle($0) }
                )) {
                    ForEach(DictationStyle.allCases) { style in
                        Text(style.displayName).tag(style)
                    }
                }
            } label: {
                optionLabel(viewModel.config.style.displayName, icon: "textformat")
            }
            .accessibilityLabel("Writing style")
            .accessibilityValue(viewModel.config.style.displayName)
        }
    }

    private var currentLanguage: DictationLanguage {
        DictationLanguage.resolved(from: viewModel.config.language)
    }

    private func optionLabel(_ text: String, icon: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon)
            Text(text)
            Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

private struct HeldTextView: View {
    let viewModel: AppViewModel
    let held: HeldDictation

    var body: some View {
        PlainCard {
            VStack(alignment: .leading, spacing: 8) {
                Label("Unsent Dictation", systemImage: "doc.badge.clock")
                    .font(.headline)
                Text(held.text)
                    .lineLimit(4)
                    .foregroundStyle(AppTheme.textMuted)
                HStack(spacing: 20) {
                    Button("Copy & Dismiss") {
                        viewModel.copyToClipboard(held.text, toast: "Copied")
                        viewModel.clearHeldDictation()
                    }
                    Button("Dismiss") { viewModel.clearHeldDictation() }
                        .foregroundStyle(AppTheme.textMuted)
                }
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: 44)
            }
            .padding(16)
        }
    }
}

private struct ModelProgress: View {
    let models: CohereNanoDownloadManager

    var body: some View {
        NavigationLink(value: AppRoute.settings) {
            VStack(alignment: .leading, spacing: 8) {
                Label("Cohere Nano", systemImage: models.isFailed ? "exclamationmark.triangle" : "arrow.down.circle")
                    .font(.headline)
                switch models.state {
                case .downloading(let received, let total) where total > 0:
                    ProgressView(value: min(1.0, Double(received) / Double(total)))
                case .failed(let message):
                    Text(message).foregroundStyle(AppTheme.danger)
                default:
                    ProgressView("Preparing speech model…")
                }
            }
            .font(.footnote)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(PlainRowButtonStyle())
    }
}
