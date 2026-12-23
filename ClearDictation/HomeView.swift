import ClearDictationKit
import SwiftUI

struct HomeView: View {
    @Bindable var viewModel: AppViewModel
    @State private var localModels = CohereNanoDownloadManager.shared
    @State private var localCleanup = LocalCleanupDownloadManager.shared
    @State private var setupCoordinator = ModelSetupCoordinator.shared
    @State private var pendingStyleForEnglishSwitch: DictationStyle?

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

                            modelBanner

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
                                WritingOptions(
                                    viewModel: viewModel,
                                    onRequestSwitchToEnglishForStyle: { style in
                                        pendingStyleForEnglishSwitch = style
                                    }
                                )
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
        .onChange(of: localModels.isInstalled) { _, _ in
            viewModel.refreshLiveState()
        }
        .onChange(of: localCleanup.isInstalled) { _, _ in
            viewModel.refreshLiveState()
        }
        .alert(
            "Switch to English?",
            isPresented: Binding(
                get: { pendingStyleForEnglishSwitch != nil },
                set: { if !$0 { pendingStyleForEnglishSwitch = nil } }
            )
        ) {
            Button("Use \(pendingStyleForEnglishSwitch?.displayName ?? "Style") in English") {
                if let style = pendingStyleForEnglishSwitch {
                    if !viewModel.switchToEnglishAndSelectStyle(style) {
                        viewModel.show(.settings)
                    }
                }
                pendingStyleForEnglishSwitch = nil
            }
            Button("Cancel", role: .cancel) {
                pendingStyleForEnglishSwitch = nil
            }
        } message: {
            Text("Clear Cleanup cleans up English only.")
        }
    }

    private var usesCohereNano: Bool {
        viewModel.config.transcriptionEngine == .cohereNano
    }

    private var usesLocalCleanup: Bool {
        viewModel.config.provider == .localCleanup
    }

    private var needsCohereDownload: Bool {
        usesCohereNano
            && localModels.hasResolvedStatus
            && localModels.state == .notInstalled
            && localModels.isKeyboardHardwareEligible
    }

    private var needsLocalCleanupDownload: Bool {
        usesLocalCleanup
            && localCleanup.hasResolvedStatus
            && localCleanup.state == .notInstalled
            && localCleanup.isKeyboardHardwareEligible
            && localCleanup.isDownloadConfigured
    }

    private var hasBusyOrFailedRequiredModel: Bool {
        (usesCohereNano && (localModels.isBusy || localModels.isPausedForBackground || localModels.isFailed))
            || (usesLocalCleanup && (localCleanup.isBusy || localCleanup.isPausedForBackground || localCleanup.isFailed))
    }

    @ViewBuilder
    private var modelBanner: some View {
        // Never surface a 1.6 GB download prompt on Home before the user has confirmed their setup choice.
        if viewModel.hasConfirmedSetupChoice {
            let needsCohereOpt = usesCohereNano && localModels.needsKeyboardOptimization
            let needsLocalCleanupOpt = viewModel.config.needsLocalCleanupModel && localCleanup.needsKeyboardOptimization

            if hasBusyOrFailedRequiredModel {
                let cohereFailed = usesCohereNano && localModels.isFailed
                let localCleanupFailed = usesLocalCleanup && localCleanup.isFailed
                let hasFailure = cohereFailed || localCleanupFailed
                let isVerificationFailureOnly = localCleanupFailed && localCleanup.hasInstalledFiles && !cohereFailed

                HomeModelProgressCard(
                    showsCohere: usesCohereNano,
                    showsLocalCleanup: usesLocalCleanup,
                    cohereStatus: setupCoordinator.cohereStatus(),
                    localCleanupStatus: setupCoordinator.localCleanupStatus(),
                    hasFailure: hasFailure,
                    isVerificationFailureOnly: isVerificationFailureOnly,
                    onRetry: {
                        viewModel.persistInitialConfigIfUnset()
                        setupCoordinator.startDownloads(
                            needsCohere: usesCohereNano && !localModels.isInstalled,
                            needsLocalCleanup: usesLocalCleanup && !localCleanup.isInstalled
                        )
                    }
                )
                .frame(maxWidth: AppTheme.maxColumnWidth)
                .padding(.horizontal, AppTheme.pageMargin)
            } else if needsCohereDownload || needsLocalCleanupDownload {
                let pendingCount = (needsCohereDownload ? 1 : 0) + (needsLocalCleanupDownload ? 1 : 0)
                let hasPartial = (needsCohereDownload && localModels.hasPartialDownload)
                    || (needsLocalCleanupDownload && localCleanup.hasPartialDownload)
                let totalPending = setupCoordinator.pendingBytes(
                    needsCohere: needsCohereDownload,
                    needsLocalCleanup: needsLocalCleanupDownload
                )
                let savedPartial = (needsCohereDownload ? localModels.partialDownloadBytes : 0)
                    + (needsLocalCleanupDownload ? localCleanup.partialDownloadBytes : 0)
                let remaining = max(Int64(0), totalPending - savedPartial)
                let sizeLabel = ByteCountFormatter.string(
                    fromByteCount: (hasPartial && remaining > 0) ? remaining : totalPending,
                    countStyle: .file
                )
                let isCohereUpdate = pendingCount == 1 && needsCohereDownload && localModels.hasLegacyInstall
                let title = pendingCount == 2
                    ? "On-Device Models"
                    : (needsCohereDownload ? "Clear Speech" : "Clear Cleanup")
                let subtitle: String = if hasPartial {
                    if pendingCount == 2 {
                        "Clear Speech & Clear Cleanup\n\(remaining > 0 ? "\(sizeLabel) remaining" : "Ready to install")"
                    } else {
                        remaining > 0 ? "\(sizeLabel) remaining" : "Ready to install"
                    }
                } else if pendingCount == 2 {
                    "Clear Speech & Clear Cleanup\n\(sizeLabel) total"
                } else {
                    isCohereUpdate ? "Update available · \(sizeLabel)" : "\(sizeLabel) download"
                }

                HomeModelDownloadCard(
                    title: title,
                    subtitle: subtitle,
                    buttonTitle: isCohereUpdate ? "Update" : (hasPartial ? "Resume" : "Download")
                ) {
                    viewModel.persistInitialConfigIfUnset()
                    setupCoordinator.startDownloads(
                        needsCohere: needsCohereDownload,
                        needsLocalCleanup: needsLocalCleanupDownload
                    )
                }
                .frame(maxWidth: AppTheme.maxColumnWidth)
                .padding(.horizontal, AppTheme.pageMargin)
            } else if (needsCohereOpt || needsLocalCleanupOpt), viewModel.isKeyboardEnabled {
                let seconds = (needsCohereOpt && needsLocalCleanupOpt) ? 25 : 15
                OptimizeKeyboardBanner(
                    subtitle: "Switch to Clear Dictation in Scratchpad. About \(seconds) seconds."
                ) {
                    viewModel.showScratchpad()
                }
                .frame(maxWidth: AppTheme.maxColumnWidth)
                .padding(.horizontal, AppTheme.pageMargin)
            }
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
        }
    }
}

private struct WritingOptions: View {
    let viewModel: AppViewModel
    let onRequestSwitchToEnglishForStyle: (DictationStyle) -> Void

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
                    viewModel.selectLanguage(language)
                }
            )) {
                ForEach(viewModel.availableLanguages) { language in
                    Text(language.displayName).tag(language)
                }
            }
        } label: {
            optionLabel(currentLanguage.displayName, icon: "globe")
        }
        .accessibilityLabel("Language")
        .accessibilityValue(currentLanguage.displayName)

        let effectiveState = viewModel.effectiveCleanupState
        let styleLabel: String = switch effectiveState {
        case .active:
            viewModel.config.style.displayName
        case .bypassedForLanguage:
            "Speech only"
        case .off:
            "Off"
        }
        let styleIcon = effectiveState.isActive ? "pencil.and.scribble" : "pencil.slash"
        let styleA11yValue: String = switch effectiveState {
        case .active:
            viewModel.config.style.displayName
        case .bypassedForLanguage:
            "Speech only. Clear Cleanup cleans up English only."
        case .off:
            "Off"
        }

        Menu {
            if effectiveState.isBypassedForLanguage {
                Section("Clear Cleanup cleans up English only") {
                    Button {
                        viewModel.switchToEnglishAndResumeCleanup()
                    } label: {
                        Text("Switch to English")
                        Text("Resume \(viewModel.config.style.displayName)")
                    }
                }
                Divider()
                Button {
                    viewModel.setCleanupEnabled(false)
                } label: {
                    Text("Turn Cleanup Off")
                    Text("Speech only")
                }
            } else {
                ForEach(DictationStyle.allCases) { style in
                    Toggle(isOn: Binding(
                        get: { effectiveState.isActive && viewModel.config.style == style },
                        set: { _ in
                            if viewModel.config.requiresEnglishSwitchToEnableStyle {
                                onRequestSwitchToEnglishForStyle(style)
                            } else if !viewModel.selectStyle(style) {
                                viewModel.show(.settings)
                            }
                        }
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
                    Text("Speech only")
                }
            }
        } label: {
            optionLabel(styleLabel, icon: styleIcon)
        }
        .accessibilityLabel("Writing style")
        .accessibilityValue(styleA11yValue)
    }

    private var currentLanguage: DictationLanguage {
        viewModel.currentLanguage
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
                Label("Saved Dictation", systemImage: "doc.badge.clock")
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

private struct HomeModelProgressCard: View {
    let showsCohere: Bool
    let showsLocalCleanup: Bool
    let cohereStatus: ModelSetupCoordinator.ModelRowStatus
    let localCleanupStatus: ModelSetupCoordinator.ModelRowStatus
    let hasFailure: Bool
    let isVerificationFailureOnly: Bool
    let onRetry: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var cardTitle: String {
        if !hasFailure {
            return "Downloading"
        }
        return isVerificationFailureOnly ? "Model Verification Failed" : "Model Download Failed"
    }

    var body: some View {
        PlainCard {
            if hasFailure {
                VStack(alignment: .leading, spacing: 10) {
                    cardContent
                    failureActions
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                NavigationLink(value: AppRoute.settings) {
                    cardContent
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(PlainRowButtonStyle())
            }
        }
    }

    private var cardContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(
                cardTitle,
                systemImage: hasFailure ? "exclamationmark.triangle" : "arrow.down.circle"
            )
            .font(.headline)
            .foregroundStyle(AppTheme.textBase)

            if showsCohere {
                progressRow(name: "Clear Speech", status: cohereStatus)
            }
            if showsLocalCleanup {
                progressRow(name: "Clear Cleanup", status: localCleanupStatus)
            }
        }
    }

    @ViewBuilder
    private var failureActions: some View {
        let retryButton = Button(action: onRetry) {
            Text("Retry")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(AppTheme.textContrast)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(AppTheme.bgContrast, in: Capsule())
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlainActionButtonStyle())

        let settingsLink = NavigationLink(value: AppRoute.settings) {
            Text("Open Settings")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(AppTheme.textMuted)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlainActionButtonStyle())

        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                retryButton
                settingsLink
            }
            .padding(.top, 2)
        } else {
            HStack(spacing: 14) {
                retryButton
                settingsLink
            }
            .padding(.top, 2)
        }
    }

    @ViewBuilder
    private func progressRow(name: String, status: ModelSetupCoordinator.ModelRowStatus) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.textBase)
                    statusLabel(status)
                }
            } else {
                HStack(spacing: 8) {
                    Text(name)
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.textBase)
                    Spacer(minLength: 8)
                    statusLabel(status)
                }
            }
            if case .downloading(let received, let total) = status, total > 0 {
                ProgressView(value: min(1.0, Double(received) / Double(total)))
                    .tint(nil)
            }
            if case .failed(let message) = status {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(AppTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private func statusLabel(_ status: ModelSetupCoordinator.ModelRowStatus) -> some View {
        switch status {
        case .installed:
            Text("Downloaded")
                .font(.footnote)
                .foregroundStyle(AppTheme.textMuted)
        case .downloading(let received, let total):
            let got = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
            let exp = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
            Text("\(got) of \(exp)")
                .font(.footnote)
                .monospacedDigit()
                .foregroundStyle(AppTheme.textMuted)
        case .preparing:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Preparing…")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textMuted)
            }
        case .warming:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Verifying…")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textMuted)
            }
        case .queued:
            Text("Queued")
                .font(.footnote)
                .foregroundStyle(AppTheme.textFaint)
        case .notInstalled(let bytes):
            Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                .font(.footnote)
                .monospacedDigit()
                .foregroundStyle(AppTheme.textMuted)
        case .failed:
            Text("Failed")
                .font(.footnote)
                .foregroundStyle(AppTheme.danger)
        }
    }
}

private struct HomeModelDownloadCard: View {
    let title: String
    let subtitle: String
    var buttonTitle: String = "Download"
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        PlainCard {
            let info = VStack(alignment: .leading, spacing: 4) {
                Label(title, systemImage: "arrow.down.circle")
                    .font(.headline)
                    .foregroundStyle(AppTheme.textBase)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            let button = Button(action: action) {
                Text(buttonTitle)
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
                        Label("Finish Keyboard Setup", systemImage: "keyboard")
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
