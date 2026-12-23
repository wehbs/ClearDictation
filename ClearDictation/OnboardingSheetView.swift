import ClearDictationKit
import SwiftUI

struct OnboardingSheetView: View {
    let viewModel: AppViewModel
    let onOpenSettings: () -> Void
    let onOpenScratchpad: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var localModels = CohereNanoDownloadManager.shared
    @State private var localCleanup = LocalCleanupDownloadManager.shared
    @State private var setupCoordinator = ModelSetupCoordinator.shared
    @State private var showStartWithoutDownloadsAlert = false

    private var needsCohereSpeech: Bool {
        viewModel.config.transcriptionEngine == .cohereNano
    }

    private var needsLocalCleanup: Bool {
        viewModel.config.provider == .localCleanup
    }

    private var showsModelStep: Bool {
        needsCohereSpeech || needsLocalCleanup
    }

    private var hasResolvedNeededStatuses: Bool {
        (!needsCohereSpeech || localModels.hasResolvedStatus)
            && (!needsLocalCleanup || localCleanup.hasResolvedStatus)
    }

    private var pendingCohere: Bool {
        needsCohereSpeech && !localModels.isInstalled
    }

    private var pendingLocalCleanup: Bool {
        needsLocalCleanup && !localCleanup.isInstalled
    }

    private var pendingModelCount: Int {
        (pendingCohere ? 1 : 0) + (pendingLocalCleanup ? 1 : 0)
    }

    private var allRequiredModelsInstalled: Bool {
        pendingModelCount == 0
    }

    private var isHardwareEligibleForRequiredModels: Bool {
        (!needsCohereSpeech || localModels.isKeyboardHardwareEligible)
            && (!needsLocalCleanup || localCleanup.isKeyboardHardwareEligible)
    }

    private var needsKeyboardOptimization: Bool {
        (needsCohereSpeech && localModels.needsKeyboardOptimization)
            || (needsLocalCleanup && localCleanup.needsKeyboardOptimization)
    }

    private var optimizationSecondsEstimate: Int {
        if needsCohereSpeech && needsLocalCleanup {
            return 25
        }
        return 15
    }

    private var showsNonLocalCleanupStep: Bool {
        switch viewModel.config.provider {
        case .localCleanup, .off:
            return false
        case .applePrivateCloud, .appleIntelligence:
            return viewModel.isAppleCleanupSupported && !viewModel.isCleanupReady
        case .chatGPT, .openAIFast:
            return !viewModel.isCleanupReady
        }
    }

    private var isReadyForScratchpad: Bool {
        viewModel.isMicGranted
            && viewModel.isKeyboardEnabled
            && (!showsModelStep || allRequiredModelsInstalled)
            && !showsNonLocalCleanupStep
    }

    private var modelStepTitle: String {
        if allRequiredModelsInstalled {
            let names: [String] = [
                needsCohereSpeech ? "Cohere Nano" : nil,
                needsLocalCleanup ? "Clear Local" : nil,
            ].compactMap { $0 }
            return names.joined(separator: " & ")
        }
        return (needsCohereSpeech && needsLocalCleanup) ? "Recommended Models" : "Recommended Model"
    }

    private var modelStepSubtitle: String {
        if needsCohereSpeech && needsLocalCleanup {
            return "Dictate and clean up English on this iPhone."
        }
        if needsCohereSpeech {
            if viewModel.config.provider == .applePrivateCloud {
                return "Dictate on this iPhone. Apple Private Cloud cleans up your text online."
            }
            return "Dictate on this iPhone."
        }
        return "Clean up English on this iPhone."
    }

    private var hasPendingPartialDownload: Bool {
        (pendingCohere && localModels.hasPartialDownload)
            || (pendingLocalCleanup && localCleanup.hasPartialDownload)
    }

    private var remainingDownloadBytes: Int64 {
        let totalPending = setupCoordinator.pendingBytes(
            needsCohere: pendingCohere,
            needsLocalCleanup: pendingLocalCleanup
        )
        let savedPartial = (pendingCohere ? localModels.partialDownloadBytes : 0)
            + (pendingLocalCleanup ? localCleanup.partialDownloadBytes : 0)
        return max(Int64(0), totalPending - savedPartial)
    }

    private var pendingDownloadSizeLabel: String {
        let totalPending = setupCoordinator.pendingBytes(
            needsCohere: pendingCohere,
            needsLocalCleanup: pendingLocalCleanup
        )
        let remaining = remainingDownloadBytes
        return ByteCountFormatter.string(fromByteCount: (hasPendingPartialDownload && remaining > 0) ? remaining : totalPending, countStyle: .file)
    }

    private var primaryDownloadButtonTitle: String {
        if pendingModelCount == 1 && pendingLocalCleanup && localCleanup.hasInstalledFiles {
            return "Retry Verification"
        }
        if hasPendingPartialDownload {
            if remainingDownloadBytes == 0 {
                return "Finish Installing"
            }
            return "Resume Download · \(pendingDownloadSizeLabel)"
        }
        if pendingModelCount == 2 {
            return "Download Both · \(pendingDownloadSizeLabel)"
        }
        return "Download · \(pendingDownloadSizeLabel)"
    }

    private var secondaryAlternativeTitle: String? {
        if viewModel.config.provider == .applePrivateCloud && pendingCohere {
            return "Use Apple Speech Instead"
        }
        if viewModel.config.provider == .localCleanup && viewModel.hardwareProfile.supportsApplePrivateCloud {
            return "Use Apple Private Cloud…"
        }
        if pendingCohere {
            return "Use Apple Speech Instead"
        }
        return nil
    }

    private var onboardingSummaryFooter: String? {
        guard !showsNonLocalCleanupStep else { return nil }
        if !viewModel.hardwareProfile.supportsAnyOnDeviceOrAppleCleanup && !viewModel.config.isCleanupEnabled {
            return nil
        }
        if viewModel.config.provider == .applePrivateCloud && allRequiredModelsInstalled {
            if viewModel.currentLanguage == .spanish || viewModel.config.transcriptionEngine == .appleSpeech {
                return "Audio stays on your iPhone. Apple cleans up your text online."
            }
        }
        if !viewModel.config.isCleanupEnabled {
            return "\(viewModel.config.transcriptionEngine.shortName) transcribes on this iPhone. Cleanup is off."
        }
        return nil
    }

    var body: some View {
        PlainPageScaffold(title: "Set Up Keyboard", onClose: { dismiss() }) {
            SetupStep(title: "Microphone", complete: viewModel.isMicGranted) {
                Text(microphoneStepSubtitle)
                Button(viewModel.isMicDenied ? "Open iOS Settings" : "Allow Microphone") {
                    if viewModel.isMicDenied { openAppSettings() }
                    else { Task { await viewModel.requestMicrophonePermission() } }
                }
            }

            if showsModelStep && hasResolvedNeededStatuses {
                PlainDivider(leading: 36)
                SetupStep(title: modelStepTitle, complete: allRequiredModelsInstalled) {
                    if !isHardwareEligibleForRequiredModels {
                        Text("These models aren’t available on this iPhone.")
                        Button("Use Recommended Settings") {
                            viewModel.switchToHardwareRecommendedModels()
                        }
                    } else {
                        Text(modelStepSubtitle)

                        VStack(alignment: .leading, spacing: 8) {
                            if needsCohereSpeech {
                                modelStatusRow(
                                    name: "Cohere Nano",
                                    status: setupCoordinator.cohereStatus()
                                )
                            }
                            if needsLocalCleanup {
                                modelStatusRow(
                                    name: "Clear Local",
                                    status: setupCoordinator.localCleanupStatus()
                                )
                            }
                        }
                        .padding(.top, 4)

                        if setupCoordinator.isDownloadingAny {
                            Button("Cancel Download", role: .destructive) {
                                setupCoordinator.cancelAllDownloads()
                            }
                        } else if pendingModelCount > 0 {
                            Button {
                                viewModel.persistInitialConfigIfUnset()
                                setupCoordinator.startDownloads(
                                    needsCohere: pendingCohere,
                                    needsLocalCleanup: pendingLocalCleanup
                                )
                            } label: {
                                PlainPrimaryButtonLabel(
                                    title: LocalizedStringKey(primaryDownloadButtonTitle)
                                )
                            }
                            .buttonStyle(PlainActionButtonStyle())
                            .padding(.top, 4)

                            if let altTitle = secondaryAlternativeTitle {
                                Button(altTitle) {
                                    if viewModel.config.provider == .localCleanup
                                        && viewModel.hardwareProfile.supportsApplePrivateCloud {
                                        showStartWithoutDownloadsAlert = true
                                    } else {
                                        viewModel.selectTranscriptionEngine(.appleSpeech)
                                    }
                                }
                            }
                        }
                    }
                }
            }

            PlainDivider(leading: 36)
            SetupStep(title: "Keyboard & Full Access", complete: viewModel.isKeyboardEnabled) {
                Text("Turn on Clear Dictation and Allow Full Access under Keyboards.")
                Button("Open iOS Settings") { openAppSettings() }
            }

            if showsNonLocalCleanupStep {
                PlainDivider(leading: 36)
                SetupStep(title: "Text Cleanup", complete: viewModel.isCleanupReady) {
                    Text(cleanupStepSubtitle)
                    Button("Review Settings") { onOpenSettings() }
                }
            }

            if let summary = onboardingSummaryFooter {
                VStack(alignment: .leading, spacing: 2) {
                    Text(summary)
                        .font(.footnote)
                        .foregroundStyle(AppTheme.textFaint)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Review Settings") { onOpenSettings() }
                        .buttonStyle(SetupLinkStyle())
                }
                .padding(.leading, 36)
                .padding(.top, 4)
            }

            VStack(spacing: 12) {
                if isReadyForScratchpad {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AppTheme.success)
                            .accessibilityHidden(true)
                        Text("You’re all set")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AppTheme.textBase)
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.bottom, 2)
                    .accessibilityElement(children: .combine)
                }

                Button(action: onOpenScratchpad) {
                    HStack(spacing: 8) {
                        Image(systemName: "keyboard")
                            .font(.subheadline.weight(.semibold))
                        Text(viewModel.scratchpadActionTitle)
                            .font(.subheadline.weight(.semibold))
                            .multilineTextAlignment(.center)
                    }
                    .foregroundStyle(isReadyForScratchpad ? AppTheme.textContrast : AppTheme.textBase)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background(
                        isReadyForScratchpad ? AppTheme.accent : AppTheme.layer01,
                        in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                    )
                }
                .buttonStyle(PlainActionButtonStyle())

                Text(
                    needsKeyboardOptimization
                        ? "Switch keyboards to finish setup. About \(optimizationSecondsEstimate) seconds."
                        : "Hold to dictate or tap for hands-free."
                )
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textMuted)
                    .multilineTextAlignment(.center)
            }
            .padding(.top, 16)
        }
        .animation(.easeInOut(duration: 0.2), value: viewModel.isKeyboardEnabled)
        .animation(.easeInOut(duration: 0.2), value: isReadyForScratchpad)
        .onAppear {
            viewModel.refreshLiveState()
            localModels.refreshStatus()
            localCleanup.refreshStatus()
        }
        .onChange(of: localCleanup.isInstalled) { _, _ in
            viewModel.refreshLiveState()
        }
        .onChange(of: isReadyForScratchpad) { wasReady, isReady in
            if !wasReady && isReady {
                viewModel.announce("You’re all set. Open Scratchpad to try it out.")
            }
        }
        .alert(
            pendingCohere ? "Start Without Downloads" : "Use Apple Private Cloud",
            isPresented: $showStartWithoutDownloadsAlert
        ) {
            Button("Use Apple Private Cloud") {
                let switchSpeechToApple = pendingCohere
                setupCoordinator.cancelAllDownloads()
                viewModel.startWithoutDownloadsUsingAppleCloud(switchSpeechToApple: switchSpeechToApple)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                pendingCohere
                    ? "Use Apple Speech and Apple Private Cloud without downloading models. Audio stays on your iPhone."
                    : "Use Apple Private Cloud without downloading Clear Local. Audio stays on your iPhone."
            )
        }
    }

    @ViewBuilder
    private func modelStatusRow(name: String, status: ModelSetupCoordinator.ModelRowStatus) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.textBase)
                    modelStatusTrailingLabel(status)
                }
            } else {
                HStack(spacing: 8) {
                    Text(name)
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.textBase)
                    Spacer(minLength: 8)
                    modelStatusTrailingLabel(status)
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
    private func modelStatusTrailingLabel(_ status: ModelSetupCoordinator.ModelRowStatus) -> some View {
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
                ProgressView()
                    .controlSize(.mini)
                Text("Preparing…")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textMuted)
            }
        case .warming:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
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

    private var microphoneStepSubtitle: String {
        "Audio is transcribed on your iPhone."
    }

    private var cleanupStepSubtitle: String {
        if viewModel.config.provider == .chatGPT {
            return "Sign in to ChatGPT."
        }
        if viewModel.config.provider.requiresOpenAIAPIKey {
            return "Add your OpenAI API key."
        }
        if viewModel.appleAvailability == .appleIntelligenceNotEnabled {
            return "Turn on Apple Intelligence in iOS Settings."
        }
        return "\(viewModel.config.provider.displayName) isn’t ready yet."
    }

    private func openAppSettings() {
        viewModel.markPendingOnboardingReturnFromSettings()
        if let url = URL(string: UIApplication.openSettingsURLString) {
            openURL(url)
        }
    }
}

private struct SetupStep<Actions: View>: View {
    let title: String
    let complete: Bool
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: complete ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .foregroundStyle(complete ? AppTheme.success : AppTheme.textFaint)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.headline)
                    .accessibilityValue(complete ? "Complete" : "Incomplete")
                if !complete {
                    actions
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.textMuted)
                        .buttonStyle(SetupLinkStyle())
                }
            }
        }
        .padding(.vertical, 6)
    }
}

private struct SetupLinkStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.medium))
            .foregroundStyle(configuration.role == .destructive ? AppTheme.danger : AppTheme.accent)
            .frame(minHeight: 44)
            .opacity(configuration.isPressed ? 0.65 : 1)
    }
}
