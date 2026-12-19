import ClearDictationKit
import SwiftUI

struct HomeView: View {
    @Bindable var viewModel: AppViewModel
    @State private var localModels = CohereNanoDownloadManager.shared
    @State private var localCleanup = LocalCleanupDownloadManager.shared

    var body: some View {
        VStack(spacing: 0) {
            if viewModel.isEditingScratchpad {
                ScratchpadView(viewModel: viewModel)
            } else {
                GeometryReader { bounds in
                    ScrollView {
                        VStack(spacing: 12) {
                            if let held = viewModel.heldDictation {
                                HeldTextView(viewModel: viewModel, held: held)
                                    .frame(maxWidth: AppTheme.maxColumnWidth)
                                    .padding(.horizontal, AppTheme.pageMargin)
                            }

                            speechModelBanner

                            Spacer(minLength: 0)
                            VStack(spacing: 8) {
                                Text("Clear \(Text("Dictation").italic().foregroundStyle(AppTheme.accent))")
                                    .font(.system(.largeTitle, design: .serif, weight: .semibold))
                                    .tracking(-1.2)
                                    .multilineTextAlignment(.center)
                                    .accessibilityAddTraits(.isHeader)
                                    .padding(.horizontal, AppTheme.pageMargin)
                                    .padding(.bottom, 10)
                                ScratchpadStart(viewModel: viewModel, compact: bounds.size.height < 700)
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
                .navigationTitle("Clear Dictation")
                .toolbar(.hidden, for: .navigationBar)
            }
        }
        .background(AppTheme.bgDeep.ignoresSafeArea())
        .onAppear {
            viewModel.refreshLiveState()
            localModels.refreshStatus()
            localCleanup.refreshStatus()
        }
    }

    private var usesCohereNano: Bool {
        !viewModel.config.provider.usesDirectAudio
            && viewModel.config.transcriptionEngine == .cohereNano
    }

    private var usesLocalCleanup: Bool {
        viewModel.config.provider == .localCleanup
    }

    @ViewBuilder
    private var speechModelBanner: some View {
        let needsCohereOpt = usesCohereNano && localModels.needsKeyboardOptimization
        let needsLocalCleanupOpt = usesLocalCleanup && localCleanup.needsKeyboardOptimization
        if usesCohereNano && (localModels.isBusy || localModels.isFailed) {
            ModelProgress(models: localModels)
                .frame(maxWidth: AppTheme.maxColumnWidth)
                .padding(.horizontal, AppTheme.pageMargin)
        } else if usesCohereNano,
                  localModels.hasResolvedStatus,
                  localModels.state == .notInstalled,
                  localModels.isKeyboardHardwareEligible {
            SpeechModelDownloadCard(
                sizeLabel: localModels.downloadSizeFormatted
            ) {
                localModels.startDownload()
            }
            .frame(maxWidth: AppTheme.maxColumnWidth)
            .padding(.horizontal, AppTheme.pageMargin)
        } else if (needsCohereOpt || needsLocalCleanupOpt), viewModel.isKeyboardEnabled {
            let subtitle: String = if needsCohereOpt && needsLocalCleanupOpt {
                "Open Scratchpad for ~25s to finish one-time speech & Clear Local setup."
            } else if needsLocalCleanupOpt {
                "Open Scratchpad for ~15s to finish one-time Clear Local setup."
            } else {
                "Open Scratchpad for ~20s to finish one-time speech model setup."
            }
            OptimizeKeyboardBanner(subtitle: subtitle) {
                viewModel.showScratchpad()
            }
            .frame(maxWidth: AppTheme.maxColumnWidth)
            .padding(.horizontal, AppTheme.pageMargin)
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
            PlainDivider(leading: 52)
            NavigationLink(value: AppRoute.settings) {
                PlainLinkRow(title: "Settings", icon: "gearshape")
            }
        }
        .buttonStyle(PlainRowButtonStyle())
        .frame(maxWidth: AppTheme.maxColumnWidth)
        .padding(.horizontal, AppTheme.pageMargin)
    }
}

private struct ScratchpadStart: View {
    let viewModel: AppViewModel
    let compact: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let needsSetup = !viewModel.isSetupComplete
        VStack(spacing: 8) {
            Button {
                if needsSetup { viewModel.isOnboardingPresented = true }
                else { viewModel.showScratchpad() }
            } label: {
                VStack(spacing: compact ? 20 : 30) {
                    VoiceTrace()
                        .frame(height: typeSize.isAccessibilitySize ? 78 : (compact ? 110 : 144))

                    HStack {
                        if !typeSize.isAccessibilitySize {
                            Image(systemName: "keyboard").accessibilityHidden(true)
                        }
                        Text(needsSetup ? "Set Up Keyboard" : viewModel.scratchpadActionTitle)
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
                Button(viewModel.scratchpadActionTitle) { viewModel.showScratchpad() }
                    .fixedSize(horizontal: false, vertical: true)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.accent)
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

        Menu {
            ForEach(DictationStyle.allCases) { style in
                Toggle(isOn: Binding(
                    get: { viewModel.config.isCleanupEnabled && viewModel.config.style == style },
                    set: { _ in viewModel.selectStyle(style) }
                )) {
                    Text(style.displayName)
                    Text(style.subtitle)
                }
            }
            Divider()
            Toggle(isOn: Binding(
                get: { !viewModel.config.isCleanupEnabled },
                set: { _ in viewModel.setCleanupEnabled(false) }
            )) {
                Text("Off")
                Text("Speech only, no AI cleanup")
            }
        } label: {
            optionLabel(
                viewModel.config.isCleanupEnabled ? viewModel.config.style.displayName : "Off",
                icon: viewModel.config.isCleanupEnabled ? "pencil.and.scribble" : "pencil.slash"
            )
        }
        .accessibilityLabel("Writing style")
        .accessibilityValue(viewModel.config.isCleanupEnabled ? viewModel.config.style.displayName : "Off")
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
                        viewModel.copyToClipboard(held.text)
                        viewModel.clearHeldDictation()
                    }
                    Button("Dismiss", role: .destructive) { viewModel.clearHeldDictation() }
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
        PlainCard {
            NavigationLink(value: AppRoute.settings) {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Cohere Nano", systemImage: models.isFailed ? "exclamationmark.triangle" : "arrow.down.circle")
                        .font(.headline)
                        .foregroundStyle(AppTheme.textBase)
                    switch models.state {
                    case .downloading(let received, let total) where total > 0:
                        let got = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
                        let exp = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
                        Text("Downloading \(got) of \(exp)…")
                            .font(.subheadline)
                            .foregroundStyle(AppTheme.textMuted)
                        ProgressView(value: min(1.0, Double(received) / Double(total)))
                            .tint(nil)
                    case .failed(let message):
                        Text(message)
                            .font(.subheadline)
                            .foregroundStyle(AppTheme.danger)
                    default:
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Preparing speech model…")
                                .font(.subheadline)
                                .foregroundStyle(AppTheme.textMuted)
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(PlainRowButtonStyle())
        }
    }
}

private struct SpeechModelDownloadCard: View {
    let sizeLabel: String
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        PlainCard {
            let info = VStack(alignment: .leading, spacing: 4) {
                Label("Download Speech Model", systemImage: "arrow.down.circle")
                    .font(.headline)
                    .foregroundStyle(AppTheme.textBase)
                Text("Cohere Nano (\(sizeLabel)) runs privately on your iPhone.")
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            let button = Button(action: action) {
                Text("Download")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(AppTheme.textContrast)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(AppTheme.bgContrast, in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PlainActionButtonStyle())

            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 10) {
                        info
                        button
                    }
                } else {
                    HStack(spacing: 12) {
                        info
                        Spacer(minLength: 8)
                        button
                    }
                }
            }
            .padding(16)
        }
    }
}

private struct OptimizeKeyboardBanner: View {
    let subtitle: String
    let action: () -> Void

    var body: some View {
        PlainCard {
            Button(action: action) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("Optimize Keyboard", systemImage: "keyboard")
                            .font(.headline)
                            .foregroundStyle(AppTheme.textBase)
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundStyle(AppTheme.textMuted)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(AppTheme.textFaint)
                        .accessibilityHidden(true)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(PlainRowButtonStyle())
        }
    }
}
