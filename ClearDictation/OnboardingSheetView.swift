import ClearDictationKit
import Network
import SwiftUI
import UIKit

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

    @State private var selectedOptionID: String = ""
    @State private var isEditingChoice = false
    @State private var isOnCellular = false

    // Inline ChatGPT OAuth state for Step 3
    @State private var chatGPTActivity: String?
    @State private var chatGPTErrorMessage: String?
    @State private var chatGPTSignInTask: Task<Void, Never>?
    @State private var savedChatGPTAccounts: [ChatGPTSignIn.Account] = []
    @State private var showChatGPTPlanConfirmation = false

    // MARK: - Derived State

    private var setupPlan: OnboardingSetupPlan {
        viewModel.onboardingSetupPlan
    }

    private var selectedOption: OnboardingSetupOption? {
        if let match = setupPlan.options.first(where: { $0.id == selectedOptionID && $0.isAvailable }) {
            return match
        }
        return setupPlan.defaultOption
    }

    private var usesClearSpeech: Bool {
        viewModel.config.transcriptionEngine == .cohereNano
    }

    private var usesClearCleanup: Bool {
        viewModel.config.provider == .localCleanup
    }

    private var isSpeechInstalledForConfig: Bool {
        !usesClearSpeech || localModels.isInstalled
    }

    private var isCleanupReadyForConfig: Bool {
        switch viewModel.config.provider {
        case .localCleanup:
            localCleanup.isInstalled && viewModel.hardwareProfile.supportsClearLocal
        default:
            viewModel.isCleanupReady
        }
    }

    private var isSetupStepComplete: Bool {
        viewModel.hasConfirmedSetupChoice
            && isSpeechInstalledForConfig
            && isCleanupReadyForConfig
            && !isEditingChoice
    }

    private var isDownloadingChosenModels: Bool {
        guard viewModel.hasConfirmedSetupChoice, !isEditingChoice else { return false }
        let speechActive = usesClearSpeech && (localModels.isBusy || localModels.isPausedForBackground)
        let cleanupActive = usesClearCleanup && (localCleanup.isBusy || localCleanup.isPausedForBackground)
        return speechActive || cleanupActive || setupCoordinator.isDownloadingAny
    }

    private var showsChoicePicker: Bool {
        !viewModel.hasConfirmedSetupChoice || isEditingChoice
    }

    private var needsCohereOptimization: Bool {
        usesClearSpeech && localModels.needsKeyboardOptimization
    }

    private var needsLocalCleanupOptimization: Bool {
        viewModel.config.needsLocalCleanupModel && localCleanup.needsKeyboardOptimization
    }

    private var needsKeyboardOptimization: Bool {
        needsCohereOptimization || needsLocalCleanupOptimization
    }

    private var optimizationSecondsEstimate: Int {
        ModelSetupCoordinator.keyboardOptimizationSeconds(
            needsCohere: needsCohereOptimization,
            needsLocalCleanup: needsLocalCleanupOptimization
        )
    }

    private var isReadyForScratchpad: Bool {
        viewModel.isMicGranted
            && viewModel.isKeyboardEnabled
            && isSetupStepComplete
    }

    private var isFullyReadyWithoutWarmup: Bool {
        isReadyForScratchpad && !needsKeyboardOptimization
    }

    private var completedSetupStepTitle: String {
        if usesClearSpeech && usesClearCleanup {
            return "On-Device Models"
        }
        if usesClearSpeech {
            return viewModel.config.isCleanupEnabled
                ? "Clear Speech & \(viewModel.config.provider.displayName)"
                : "Clear Speech"
        }
        if viewModel.config.isCleanupEnabled {
            return viewModel.config.provider.displayName
        }
        return "Speech Only"
    }

    private var downloadingStepTitle: String {
        if usesClearSpeech && usesClearCleanup {
            return "Downloading On-Device Models"
        }
        if usesClearSpeech && !localModels.isInstalled {
            return "Downloading Clear Speech"
        }
        return "Downloading Clear Cleanup"
    }

    private var pendingLocalModelsTitle: String {
        if usesClearSpeech && !localModels.isInstalled && usesClearCleanup && !localCleanup.isInstalled {
            return "On-Device Models"
        }
        if usesClearSpeech && !localModels.isInstalled {
            return "Clear Speech"
        }
        if usesClearCleanup && !localCleanup.isInstalled {
            return "Clear Cleanup"
        }
        return "Choose Your Setup"
    }

    private var instantSwitchAlternative: OnboardingSetupOption? {
        setupPlan.options.first {
            $0.isAvailable
                && !$0.requiresAnyDownload
                && !$0.requiresChatGPTSignIn
                && $0.kind == .applePrivateCloud
        }
    }

    // MARK: - Body

    var body: some View {
        PlainPageScaffold(title: "Set Up Keyboard", onClose: { dismiss() }) {
            SetupStep(title: "Microphone", complete: viewModel.isMicGranted) {
                Text("Audio is transcribed on your iPhone.")
                Button(viewModel.isMicDenied ? "Open iOS Settings" : "Allow Microphone") {
                    if viewModel.isMicDenied { openAppSettings() }
                    else { Task { await viewModel.requestMicrophonePermission() } }
                }
            }

            PlainDivider(leading: 36)

            SetupStep(title: "Keyboard & Full Access", complete: viewModel.isKeyboardEnabled) {
                Text("Turn on Clear Dictation and Allow Full Access under Keyboards.")
                Button("Open iOS Settings") { openAppSettings() }
            }

            PlainDivider(leading: 36)

            setupSelectionStep

            bottomScratchpadSection
        }
        .animation(.easeInOut(duration: 0.2), value: viewModel.isKeyboardEnabled)
        .animation(.easeInOut(duration: 0.2), value: isSetupStepComplete)
        .animation(.easeInOut(duration: 0.2), value: isDownloadingChosenModels)
        .animation(.easeInOut(duration: 0.2), value: isReadyForScratchpad)
        .onAppear {
            viewModel.refreshLiveState()
            localModels.refreshStatus()
            localCleanup.refreshStatus()
            refreshSavedChatGPTAccounts()
            syncDefaultSelectionIfNeeded()
        }
        .onDisappear {
            chatGPTSignInTask?.cancel()
        }
        .task {
            await monitorCellularPath()
        }
        .onChange(of: setupPlan) { _, _ in
            syncDefaultSelectionIfNeeded()
        }
        .onChange(of: localModels.isInstalled) { _, _ in
            viewModel.refreshLiveState()
        }
        .onChange(of: localCleanup.isInstalled) { _, _ in
            viewModel.refreshLiveState()
        }
        .onChange(of: isReadyForScratchpad) { wasReady, isReady in
            if !wasReady && isReady {
                let generator = UINotificationFeedbackGenerator()
                generator.prepare()
                generator.notificationOccurred(.success)
                if needsKeyboardOptimization {
                    viewModel.announce("Models ready. Open Scratchpad to finish one-time keyboard setup.")
                } else {
                    viewModel.announce("You’re all set. Open Scratchpad to try it out.")
                }
            }
        }
        .sheet(isPresented: $showChatGPTPlanConfirmation) {
            ChatGPTPlanWelcomeSheet()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    // MARK: - Step 3: Choose Your Setup

    @ViewBuilder
    private var setupSelectionStep: some View {
        if isSetupStepComplete {
            SetupStep(title: completedSetupStepTitle, complete: true) {
                EmptyView()
            }
        } else if isDownloadingChosenModels {
            SetupStep(title: downloadingStepTitle, complete: false) {
                downloadingProgressContent
            }
        } else if showsChoicePicker {
            SetupStep(title: "Choose Your Setup", complete: false) {
                setupChoicePickerContent
            }
        } else {
            SetupStep(title: pendingLocalModelsTitle, complete: false) {
                confirmedPendingContent
            }
        }
    }

    @ViewBuilder
    private var setupChoicePickerContent: some View {
        PlainCard {
            ForEach(Array(setupPlan.options.enumerated()), id: \.element.id) { index, option in
                if index > 0 {
                    PlainDivider(leading: 14)
                }
                setupOptionRow(option, selected: selectedOption?.id == option.id)
            }
        }
        .padding(.top, 2)

        if let active = selectedOption {
            if active.requiresChatGPTSignIn {
                chatGPTInlineDisclosure
            }

            Button {
                handlePrimaryChoiceCommit(active)
            } label: {
                if let chatGPTActivity {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(AppTheme.textContrast)
                        Text(chatGPTActivity)
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(AppTheme.textContrast)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background(
                        AppTheme.accent,
                        in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                    )
                } else {
                    PlainPrimaryButtonLabel(title: LocalizedStringKey(active.primaryActionTitle))
                }
            }
            .buttonStyle(PlainActionButtonStyle())
            .disabled(chatGPTActivity != nil)
            .padding(.top, 4)

            if active.requiresAnyDownload && isOnCellular {
                Text("Wi-Fi recommended for model downloads.")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textFaint)
            }

            if active.requiresChatGPTSignIn, !savedChatGPTAccounts.isEmpty, chatGPTActivity == nil {
                Button("Use Another ChatGPT Account") {
                    startInlineChatGPTSignIn(choice: .another, for: active)
                }
            }
        }

        if let chatGPTErrorMessage {
            Text(chatGPTErrorMessage)
                .font(.footnote)
                .foregroundStyle(AppTheme.warning)
                .fixedSize(horizontal: false, vertical: true)
        }

        if setupPlan.showsQuietSpeechOnlyLink {
            Button("Or start with Speech Only") {
                commitSpeechOnlyFallback()
            }
            .disabled(chatGPTActivity != nil)
        }

        Button {
            onOpenSettings()
        } label: {
            HStack(spacing: 4) {
                Text(setupPlan.moreOptionsLabel)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .accessibilityHidden(true)
            }
        }
        .disabled(chatGPTActivity != nil)

        if let footer = setupPlan.footerNote {
            Text(footer)
                .font(.footnote)
                .foregroundStyle(AppTheme.textFaint)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func setupOptionRow(_ option: OnboardingSetupOption, selected: Bool) -> some View {
        Button {
            guard option.isAvailable else { return }
            chatGPTErrorMessage = nil
            selectedOptionID = option.id
        } label: {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(option.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(AppTheme.textBase)
                            if let badge = option.badge {
                                recommendedBadge(badge)
                            }
                        }
                    } else {
                        HStack(spacing: 6) {
                            Text(option.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(AppTheme.textBase)
                            if let badge = option.badge {
                                recommendedBadge(badge)
                            }
                        }
                    }

                    Text(option.subtitle)
                        .font(.footnote)
                        .foregroundStyle(AppTheme.textMuted)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)

                    if let unavailable = option.unavailableReason {
                        Text(unavailable)
                            .font(.caption)
                            .foregroundStyle(AppTheme.warning)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text(option.metadata)
                            .font(.caption)
                            .foregroundStyle(AppTheme.textFaint)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                selectionRadio(selected: selected, available: option.isAvailable)
                    .padding(.top, 2)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected && option.isAvailable ? AppTheme.layer01.opacity(0.45) : Color.clear)
            .opacity(option.isAvailable ? 1.0 : 0.55)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainRowButtonStyle())
        .disabled(!option.isAvailable || chatGPTActivity != nil)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityValue(option.isAvailable ? (selected ? "Selected" : "") : "Unavailable")
    }

    private func recommendedBadge(_ text: String) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(AppTheme.textBase)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(AppTheme.layer02, in: Capsule())
            .overlay(
                Capsule().strokeBorder(AppTheme.borderWeak, lineWidth: 1)
            )
    }

    private func selectionRadio(selected: Bool, available: Bool) -> some View {
        ZStack {
            Circle()
                .strokeBorder(
                    selected && available ? AppTheme.accent : AppTheme.borderStrong,
                    lineWidth: 1.75
                )
                .frame(width: 20, height: 20)
            if selected && available {
                Circle()
                    .fill(AppTheme.accent)
                    .frame(width: 20, height: 20)
                Circle()
                    .fill(AppTheme.textContrast)
                    .frame(width: 7, height: 7)
            }
        }
        .accessibilityHidden(true)
    }

    private var chatGPTInlineDisclosure: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("OpenAI receives your transcript, nearby text, writing preferences, dictionary and snippets. Audio stays on your iPhone.")
                .font(.caption)
                .foregroundStyle(AppTheme.textFaint)
                .fixedSize(horizontal: false, vertical: true)
            Text("Uses your ChatGPT plan or credits.")
                .font(.caption)
                .foregroundStyle(AppTheme.textFaint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 2)
    }

    // MARK: - Step 3: Downloading Progress (Single Unified Bar + Escape Hatch)

    @ViewBuilder
    private var downloadingProgressContent: some View {
        let progress = setupCoordinator.combinedProgress(
            includesCohere: usesClearSpeech,
            includesLocalCleanup: usesClearCleanup
        )
        let receivedLabel = ByteCountFormatter.string(fromByteCount: progress.receivedBytes, countStyle: .file)
        let totalLabel = ByteCountFormatter.string(fromByteCount: progress.totalBytes, countStyle: .file)

        PlainCard {
            VStack(alignment: .leading, spacing: 10) {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(progress.phaseTitle)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(AppTheme.textBase)
                        progressTrailingLabel(
                            progress: progress,
                            receivedLabel: receivedLabel,
                            totalLabel: totalLabel
                        )
                    }
                } else {
                    HStack(spacing: 8) {
                        Text(progress.phaseTitle)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(AppTheme.textBase)
                        Spacer(minLength: 8)
                        progressTrailingLabel(
                            progress: progress,
                            receivedLabel: receivedLabel,
                            totalLabel: totalLabel
                        )
                    }
                }

                ProgressView(value: progress.fraction)
                    .tint(nil)

                Text(
                    progress.isPausedForBackground
                        ? "Resuming from where you left off…"
                        : "Downloads continue in the background — you can switch apps or lock your screen."
                )
                .font(.footnote)
                .foregroundStyle(AppTheme.textFaint)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
        }
        .padding(.top, 2)

        Button("Cancel Download", role: .destructive) {
            setupCoordinator.cancelAllDownloads()
            isEditingChoice = true
        }

        if let instant = instantSwitchAlternative {
            Button("Switch to \(instant.title) instead") {
                setupCoordinator.cancelAllDownloads()
                commitChoiceImmediately(instant)
            }
        } else {
            Button("Choose another setup") {
                setupCoordinator.cancelAllDownloads()
                isEditingChoice = true
            }
        }
    }

    @ViewBuilder
    private func progressTrailingLabel(
        progress: ModelSetupCoordinator.CombinedProgress,
        receivedLabel: String,
        totalLabel: String
    ) -> some View {
        if let statusLabel = progress.statusLabel {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                Text(statusLabel)
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textMuted)
            }
        } else {
            Text("\(receivedLabel) of \(totalLabel)")
                .font(.footnote)
                .monospacedDigit()
                .foregroundStyle(AppTheme.textMuted)
        }
    }

    // MARK: - Step 3: Confirmed Choice With Pending / Failed State

    @ViewBuilder
    private var confirmedPendingContent: some View {
        let pendingCohere = usesClearSpeech && !localModels.isInstalled
        let pendingLocalCleanup = usesClearCleanup && !localCleanup.isInstalled
        let needsLocalDownload = pendingCohere || pendingLocalCleanup

        if needsLocalDownload {
            let cohereFailed = pendingCohere && localModels.isFailed
            let cleanupFailed = pendingLocalCleanup && localCleanup.isFailed
            let failureMessage: String? = {
                if case .failed(let msg) = localModels.state, pendingCohere { return msg }
                if case .failed(let msg) = localCleanup.state, pendingLocalCleanup { return msg }
                return nil
            }()
            let hasPartial = (pendingCohere && localModels.hasPartialDownload)
                || (pendingLocalCleanup && localCleanup.hasPartialDownload)
            let totalPending = setupCoordinator.pendingBytes(
                needsCohere: pendingCohere,
                needsLocalCleanup: pendingLocalCleanup
            )
            let savedPartial = (pendingCohere ? localModels.partialDownloadBytes : 0)
                + (pendingLocalCleanup ? localCleanup.partialDownloadBytes : 0)
            let remaining = max(Int64(0), totalPending - savedPartial)
            let sizeLabel = ByteCountFormatter.string(
                fromByteCount: (hasPartial && remaining > 0) ? remaining : totalPending,
                countStyle: .file
            )
            let buttonTitle: String = {
                if (!pendingCohere || localModels.hasInstalledFiles)
                    && (!pendingLocalCleanup || localCleanup.hasInstalledFiles) {
                    return "Retry"
                }
                if cohereFailed || cleanupFailed {
                    return hasPartial && remaining > 0 ? "Retry Download · \(sizeLabel)" : "Retry Download"
                }
                if hasPartial {
                    return remaining > 0 ? "Resume Download · \(sizeLabel)" : "Finish Installing"
                }
                return "Download · \(sizeLabel)"
            }()

            if let failureMessage {
                Text(failureMessage)
                    .font(.footnote)
                    .foregroundStyle(AppTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Download required on-device models to finish setup.")
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                viewModel.persistInitialConfigIfUnset()
                setupCoordinator.startDownloads(
                    needsCohere: pendingCohere,
                    needsLocalCleanup: pendingLocalCleanup
                )
            } label: {
                PlainPrimaryButtonLabel(title: LocalizedStringKey(buttonTitle))
            }
            .buttonStyle(PlainActionButtonStyle())
            .padding(.top, 4)

            Button("Change Setup") {
                isEditingChoice = true
            }
        } else {
            Text(nonLocalCleanupPendingSubtitle)
                .fixedSize(horizontal: false, vertical: true)

            if viewModel.config.provider == .chatGPT {
                chatGPTInlineDisclosure
                Button {
                    let option = OnboardingSetupOption(
                        kind: usesClearSpeech ? .cohereChatGPT : .chatGPT,
                        title: "ChatGPT",
                        subtitle: "",
                        metadata: "",
                        badge: nil,
                        primaryActionTitle: "Continue with ChatGPT",
                        speechEngine: viewModel.config.transcriptionEngine,
                        cleanupProvider: .chatGPT,
                        requiresCohereDownload: false,
                        requiresClearLocalDownload: false,
                        requiresChatGPTSignIn: true
                    )
                    handlePrimaryChoiceCommit(option)
                } label: {
                    PlainPrimaryButtonLabel(
                        title: LocalizedStringKey(chatGPTActivity ?? "Continue with ChatGPT")
                    )
                }
                .buttonStyle(PlainActionButtonStyle())
                .disabled(chatGPTActivity != nil)
                .padding(.top, 4)

                if let chatGPTErrorMessage {
                    Text(chatGPTErrorMessage)
                        .font(.footnote)
                        .foregroundStyle(AppTheme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Button("Review Settings") { onOpenSettings() }
            }

            Button("Change Setup") {
                isEditingChoice = true
            }
        }
    }

    private var nonLocalCleanupPendingSubtitle: String {
        if viewModel.config.provider == .chatGPT {
            return "Sign in to ChatGPT to enable AI cleanup."
        }
        if viewModel.config.provider.requiresOpenAIAPIKey {
            return "Add your OpenAI API key in Settings."
        }
        if viewModel.appleAvailability == .appleIntelligenceNotEnabled {
            return "Turn on Apple Intelligence in iOS Settings."
        }
        return "\(viewModel.config.provider.displayName) isn’t ready yet."
    }

    // MARK: - Bottom Scratchpad Section (Pure Option C)

    private var bottomScratchpadSection: some View {
        VStack(spacing: 12) {
            if isFullyReadyWithoutWarmup {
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

            let buttonTitle: LocalizedStringKey = if isReadyForScratchpad && needsKeyboardOptimization {
                "Finish Setup in Scratchpad"
            } else {
                viewModel.scratchpadActionTitle
            }

            Button(action: onOpenScratchpad) {
                HStack(spacing: 8) {
                    Image(systemName: "keyboard")
                        .font(.subheadline.weight(.semibold))
                    Text(buttonTitle)
                        .font(.subheadline.weight(.semibold))
                        .multilineTextAlignment(.center)
                }
                .foregroundStyle(isReadyForScratchpad ? AppTheme.textContrast : AppTheme.textFaint)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, minHeight: 46)
                .background(
                    isReadyForScratchpad ? AppTheme.accent : AppTheme.layer01,
                    in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                )
            }
            .buttonStyle(PlainActionButtonStyle())
            .disabled(!isReadyForScratchpad)
            .opacity(isReadyForScratchpad ? 1.0 : 0.55)

            Text(bottomScratchpadFootnote)
                .font(.footnote)
                .foregroundStyle(AppTheme.textMuted)
                .multilineTextAlignment(.center)
        }
        .padding(.top, 16)
    }

    private var bottomScratchpadFootnote: String {
        if isReadyForScratchpad {
            if needsKeyboardOptimization {
                return "Switch to Clear Dictation. One-time setup takes about \(optimizationSecondsEstimate) seconds."
            }
            return "Hold to dictate or tap for hands-free."
        }
        if isDownloadingChosenModels {
            return "Scratchpad unlocks once models finish downloading."
        }
        return "Complete the steps above to try Clear Dictation."
    }

    // MARK: - Actions

    private func syncDefaultSelectionIfNeeded() {
        let validCurrent = setupPlan.options.contains { $0.id == selectedOptionID && $0.isAvailable }
        if !validCurrent {
            selectedOptionID = setupPlan.defaultOption?.id ?? setupPlan.defaultSelectionID
        }
    }

    private func handlePrimaryChoiceCommit(_ option: OnboardingSetupOption) {
        chatGPTErrorMessage = nil
        if option.requiresChatGPTSignIn && !viewModel.isChatGPTConnected {
            let choice: ChatGPTSignIn.Choice = savedChatGPTAccounts.first.map { .saved($0) } ?? .first
            startInlineChatGPTSignIn(choice: choice, for: option)
            return
        }
        commitChoiceImmediately(option)
    }

    private func commitChoiceImmediately(_ option: OnboardingSetupOption) {
        isEditingChoice = false
        viewModel.commitSetupOption(option)

        if option.speechEngine == .appleSpeech {
            let langCode = viewModel.currentLanguage.rawValue
            Task {
                await localModels.prepareAppleSpeech(languageCode: langCode)
            }
        }

        if option.requiresAnyDownload {
            setupCoordinator.startDownloads(
                needsCohere: option.requiresCohereDownload,
                needsLocalCleanup: option.requiresClearLocalDownload
            )
        }
    }

    private func commitSpeechOnlyFallback() {
        let speechOnly = OnboardingSetupOption(
            kind: .speechOnly,
            title: "Speech Only",
            subtitle: "",
            metadata: "",
            badge: nil,
            primaryActionTitle: "Use Speech Only",
            speechEngine: .appleSpeech,
            cleanupProvider: .off,
            requiresCohereDownload: false,
            requiresClearLocalDownload: false,
            requiresChatGPTSignIn: false
        )
        commitChoiceImmediately(speechOnly)
    }

    private func refreshSavedChatGPTAccounts() {
        savedChatGPTAccounts = (try? ChatGPTSignIn.savedAccounts()) ?? []
    }

    private func startInlineChatGPTSignIn(choice: ChatGPTSignIn.Choice, for option: OnboardingSetupOption) {
        chatGPTActivity = "Connecting to ChatGPT…"
        chatGPTErrorMessage = nil
        chatGPTSignInTask = Task {
            defer {
                chatGPTActivity = nil
                chatGPTSignInTask = nil
            }
            do {
                try await ChatGPTSignIn.connect(choice)
                viewModel.refreshChatGPTStatus()
                refreshSavedChatGPTAccounts()
                if ChatGPTSignIn.consumeFirstPlanConfirmation() {
                    showChatGPTPlanConfirmation = true
                }
                commitChoiceImmediately(option)
            } catch is CancellationError {
                return
            } catch let error as ChatGPTSignInError {
                chatGPTErrorMessage = error.message
            } catch is SharedKeychainError {
                chatGPTErrorMessage = "Couldn’t save your ChatGPT session in Keychain."
            } catch {
                chatGPTErrorMessage = "Couldn’t connect to ChatGPT. Check your connection and try again."
            }
        }
    }

    private func monitorCellularPath() async {
        let stream = AsyncStream<Bool> { continuation in
            let monitor = NWPathMonitor()
            let queue = DispatchQueue(label: "wehbellc.ClearDictation.onboardingNetwork")
            monitor.pathUpdateHandler = { path in
                continuation.yield(path.isExpensive)
            }
            continuation.onTermination = { _ in
                monitor.cancel()
            }
            monitor.start(queue: queue)
        }
        for await expensive in stream {
            isOnCellular = expensive
        }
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
