import ClearDictationKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Unified Settings Page (Speech, Cleanup, Style, Keyboard)

struct SettingsPage: View {
    @Bindable var viewModel: AppViewModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var localModels = CohereNanoDownloadManager.shared
    @State private var localCleanup = LocalCleanupDownloadManager.shared
    @Environment(\.openURL) private var openURL
    private enum APIKeyField: Hashable {
        case openAI
        case gemini
    }

    @State private var showRemoveModelConfirmation = false
    @State private var showRemoveLegacyModelConfirmation = false
    @State private var showRemoveLocalCleanupConfirmation = false
    @State private var showRemoveOpenAIKeyConfirmation = false
    @State private var showRemoveGeminiKeyConfirmation = false
    @State private var showChooseCloudProviderDialog = false
    @State private var showCleanupPrivacySheet = false
    @State private var isReplacingOpenAIKey = false
    @State private var isReplacingGeminiKey = false
    @State private var openAIKeyDraft = ""
    @State private var geminiKeyDraft = ""
    @FocusState private var focusedKeyField: APIKeyField?

    private var languageBinding: Binding<DictationLanguage> {
        Binding(
            get: { viewModel.currentLanguage },
            set: { newLanguage in
                viewModel.selectLanguage(newLanguage)
            }
        )
    }

    private var supportedSpeechEngines: [TranscriptionEngine] {
        TranscriptionEngine.allCases.filter { viewModel.isSpeechEngineSupported($0) }
    }

    private var unsupportedSpeechEngines: [TranscriptionEngine] {
        TranscriptionEngine.allCases.filter { !viewModel.isSpeechEngineSupported($0) }
    }

    private var supportedLocalAndAppleProviders: [CleanupProvider] {
        [CleanupProvider.localCleanup, .applePrivateCloud, .appleIntelligence].filter {
            viewModel.isCleanupProviderSupported($0)
        }
    }

    private var unsupportedLocalAndAppleProviders: [CleanupProvider] {
        [CleanupProvider.localCleanup, .applePrivateCloud, .appleIntelligence].filter {
            !viewModel.isCleanupProviderSupported($0)
        }
    }

    private var cloudCleanupProviders: [CleanupProvider] {
        [.chatGPT, .openAIFast, .openAIAudio, .geminiAudio]
    }

    var body: some View {
        PlainPageScaffold(title: "Settings") {
            PlainSectionHeader(title: "Speech")

            PlainCard {
                if !viewModel.config.provider.usesDirectAudio {
                    adaptivePickerRow(title: "Model") {
                        Menu {
                            ForEach(supportedSpeechEngines) { engine in
                                Toggle(isOn: Binding(
                                    get: { viewModel.config.transcriptionEngine == engine },
                                    set: { _ in viewModel.selectTranscriptionEngine(engine) }
                                )) {
                                    Text(engine.shortName)
                                    if engine == viewModel.recommendedSpeechEngine {
                                        Text("Recommended")
                                    }
                                }
                            }
                            if !unsupportedSpeechEngines.isEmpty {
                                Section("Unavailable on this iPhone") {
                                    ForEach(unsupportedSpeechEngines) { engine in
                                        Toggle(isOn: Binding(
                                            get: { viewModel.config.transcriptionEngine == engine },
                                            set: { _ in }
                                        )) {
                                            Text(engine.shortName)
                                            if let reason = viewModel.speechEngineUnavailableReason(engine) {
                                                Text(reason)
                                            }
                                        }
                                        .disabled(true)
                                    }
                                }
                            }
                        } label: {
                            menuPickerLabel(viewModel.config.transcriptionEngine.shortName)
                        }
                        .accessibilityLabel("Speech Model")
                        .accessibilityValue(viewModel.config.transcriptionEngine.shortName)
                    }

                    PlainDivider()
                }

                adaptivePickerRow(title: "Language") {
                    let currentLanguage = viewModel.currentLanguage
                    Menu {
                        Picker("Language", selection: languageBinding) {
                            ForEach(viewModel.availableLanguages) { language in
                                Text(language.displayName).tag(language)
                            }
                        }
                    } label: {
                        menuPickerLabel(currentLanguage.displayName)
                    }
                    .accessibilityLabel("Language")
                    .accessibilityValue(currentLanguage.displayName)
                }

                PlainDivider()

                if viewModel.config.provider.usesDirectAudio {
                    Text(directAudioSpeechNote)
                        .font(.footnote)
                        .foregroundStyle(AppTheme.textMuted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                } else if viewModel.config.transcriptionEngine == .cohereNano {
                    cohereNanoRow
                } else {
                    appleSpeechRow
                }
            }

            PlainSectionHeader(title: "Cleanup")

            PlainCard {
                settingsToggle(
                    "AI Cleanup",
                    isOn: Binding(
                        get: { viewModel.config.isCleanupEnabled },
                        set: { enabled in
                            if !viewModel.setCleanupEnabled(enabled) {
                                showChooseCloudProviderDialog = true
                            }
                        }
                    )
                )

                PlainDivider()

                let displayedProvider = viewModel.displayActiveProvider
                adaptivePickerRow(title: "Provider") {
                    Menu {
                        if !supportedLocalAndAppleProviders.isEmpty {
                            ForEach(supportedLocalAndAppleProviders) { provider in
                                Toggle(isOn: Binding(
                                    get: { displayedProvider == provider },
                                    set: { _ in viewModel.selectActiveProvider(provider) }
                                )) {
                                    Text(provider.displayName)
                                    if let subtitle = supportedProviderMenuSubtitle(provider) {
                                        Text(subtitle)
                                    }
                                }
                            }

                            Section("Other Providers") {
                                ForEach(cloudCleanupProviders) { provider in
                                    Toggle(isOn: Binding(
                                        get: { displayedProvider == provider },
                                        set: { _ in viewModel.selectActiveProvider(provider) }
                                    )) {
                                        Text(provider.displayName)
                                        Text(cloudProviderMenuSubtitle(provider))
                                    }
                                }
                            }
                        } else {
                            ForEach(cloudCleanupProviders) { provider in
                                Toggle(isOn: Binding(
                                    get: { displayedProvider == provider },
                                    set: { _ in viewModel.selectActiveProvider(provider) }
                                )) {
                                    Text(provider.displayName)
                                    Text(cloudProviderMenuSubtitle(provider))
                                }
                            }
                        }

                        if !unsupportedLocalAndAppleProviders.isEmpty {
                            Section("Unavailable on this iPhone") {
                                ForEach(unsupportedLocalAndAppleProviders) { provider in
                                    Toggle(isOn: Binding(
                                        get: { displayedProvider == provider },
                                        set: { _ in }
                                    )) {
                                        Text(provider.displayName)
                                        if let reason = viewModel.cleanupProviderUnavailableReason(provider) {
                                            Text(reason)
                                        }
                                    }
                                    .disabled(true)
                                }
                            }
                        }
                    } label: {
                        menuPickerLabel(displayedProvider?.displayName ?? "Choose…")
                    }
                    .accessibilityLabel("Cleanup Provider")
                    .accessibilityValue(displayedProvider?.displayName ?? "Choose a provider")
                }

                if displayedProvider == .localCleanup {
                    PlainDivider()
                    localCleanupRow
                } else if displayedProvider == .chatGPT {
                    PlainDivider()
                    ChatGPTAccountSection(viewModel: viewModel)
                } else if displayedProvider?.requiresOpenAIAPIKey == true {
                    PlainDivider()
                    openAIKeySection
                } else if displayedProvider?.isGemini == true {
                    PlainDivider()
                    geminiKeySection
                }

                let supportsAnyOnDeviceFallback = viewModel.hardwareProfile.supportsClearLocal
                    || (viewModel.hardwareProfile.supportsAppleOnDevice
                        && viewModel.appleAvailability != .deviceNotEligible
                        && viewModel.appleAvailability != .unsupportedPlatform)
                if viewModel.config.isCleanupEnabled
                    && viewModel.config.provider.supportsOfflineFallback
                    && supportsAnyOnDeviceFallback
                {
                    PlainDivider()
                    NavigationLink(value: AppRoute.cleanupFallback) {
                        settingsNavigationRow(
                            title: "If Cleanup Fails",
                            value: viewModel.config.fallbackToAppleOnDeviceCleanup ? "Try On-Device" : "Use Transcript"
                        )
                    }
                    .buttonStyle(PlainRowButtonStyle())
                    .accessibilityLabel("If Cleanup Fails")
                    .accessibilityValue(viewModel.config.fallbackToAppleOnDeviceCleanup ? "Try On-Device" : "Use Transcript")
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                PlainSectionFooter(text: cleanupFooterText)

                if viewModel.config.isCleanupEnabled {
                    Button("About Cleanup & Privacy") {
                        showCleanupPrivacySheet = true
                    }
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(AppTheme.textMuted)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 32, alignment: .leading)
                    .contentShape(Rectangle())
                    .buttonStyle(.plain)
                }
            }

            if viewModel.config.provider != .off {
                PlainSectionHeader(title: "Writing")
                PlainCard {
                    adaptivePickerRow(title: "Style") {
                        Menu {
                            ForEach(DictationStyle.allCases) { style in
                                Toggle(isOn: Binding(
                                    get: { viewModel.config.style == style },
                                    set: { _ in viewModel.selectStyle(style) }
                                )) {
                                    Text(style.displayName)
                                    Text(style.subtitle)
                                }
                            }
                        } label: {
                            menuPickerLabel(viewModel.config.style.displayName)
                        }
                        .accessibilityLabel("Writing style")
                        .accessibilityValue(viewModel.config.style.displayName)
                    }
                    let linked = viewModel.config.linkedDictionaries(for: viewModel.config.style)
                    if !linked.isEmpty {
                        Label(linked.map(\.name).formatted(.list(type: .and)), systemImage: "text.book.closed")
                            .font(.footnote)
                            .foregroundStyle(AppTheme.textMuted)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 12)
                    }
                    PlainDivider()
                    settingsToggle("Numbers as Digits", isOn: $viewModel.config.numbersAsDigits)
                    PlainDivider()
                    settingsToggle("Use Bullet Points", isOn: $viewModel.config.useBulletPoints)
                    PlainDivider()
                    NavigationLink(value: AppRoute.customInstructions) {
                        settingsNavigationRow(
                            title: "Custom Instructions",
                            value: viewModel.config.hasActiveCustomInstructions ? "On" : "Off"
                        )
                    }
                    .buttonStyle(PlainRowButtonStyle())
                    .accessibilityLabel("Custom Instructions")
                    .accessibilityValue(viewModel.config.hasActiveCustomInstructions ? "On" : "Off")
                }
                if viewModel.config.isCleanupBypassedForLanguage {
                    PlainSectionFooter(text: "Writing preferences apply to English dictation.")
                }
            }

            PlainSectionHeader(title: "Keyboard")

            PlainCard {
                settingsToggle("Record When Keyboard Opens", isOn: $viewModel.config.autoStartOnOpen)

                PlainDivider()

                settingsToggle("Save Dictation History", isOn: $viewModel.config.saveHistory)
                    .id(AppRoute.historySettings)

                PlainDivider()

                settingsToggle("Haptics", isOn: $viewModel.config.hapticsEnabled)
            }

            PlainCard {
                Button {
                    viewModel.isOnboardingPresented = true
                } label: {
                    PlainLinkRow(
                        title: "Keyboard Setup",
                        icon: "checklist"
                    )
                }
                .buttonStyle(PlainRowButtonStyle())

                PlainDivider(leading: 52)

                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                } label: {
                    PlainLinkRow(title: "iOS Settings", icon: "gearshape", trailingIcon: "arrow.up.right")
                }
                .buttonStyle(PlainRowButtonStyle())

                PlainDivider(leading: 52)
                NavigationLink(value: AppRoute.licenses) {
                    PlainLinkRow(
                        title: "Third-Party Licenses",
                        icon: "doc.text"
                    )
                }
                .buttonStyle(PlainRowButtonStyle())
            }
        }
        .onAppear {
            viewModel.refreshLiveState()
            localModels.refreshStatus()
            localCleanup.refreshStatus()
            if viewModel.config.transcriptionEngine == .appleSpeech {
                let code = DictationLanguage.resolved(from: viewModel.config.language).rawValue
                localModels.refreshAppleSpeechStatus(languageCode: code)
            }
        }
        .onChange(of: viewModel.config.resolvedActiveProvider) { _, newProvider in
            if newProvider == .localCleanup {
                localCleanup.refreshStatus()
            }
        }
        .onChange(of: localCleanup.isInstalled) { _, _ in
            viewModel.refreshLiveState()
        }
        .onChange(of: viewModel.config.transcriptionEngine) { _, newEngine in
            if newEngine == .appleSpeech {
                let code = DictationLanguage.resolved(from: viewModel.config.language).rawValue
                localModels.refreshAppleSpeechStatus(languageCode: code)
            }
        }
        .onChange(of: viewModel.config.language) { _, newLanguage in
            if viewModel.config.transcriptionEngine == .appleSpeech {
                let code = DictationLanguage.resolved(from: newLanguage).rawValue
                localModels.refreshAppleSpeechStatus(languageCode: code)
            }
        }
        .onChange(of: viewModel.config) { _, _ in
            viewModel.scheduleSaveConfig()
        }
        .onDisappear {
            openAIKeyDraft = ""
            geminiKeyDraft = ""
            isReplacingOpenAIKey = false
            isReplacingGeminiKey = false
            viewModel.flushPendingConfigSave()
        }
        .sheet(isPresented: $showCleanupPrivacySheet) {
            CleanupPrivacySheet(provider: viewModel.config.provider)
                .tint(AppTheme.accent)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .alert(
            "Remove Cohere Transcribe 2.0 Nano?",
            isPresented: $showRemoveModelConfirmation
        ) {
            Button("Remove Model", role: .destructive) {
                localModels.removeModel()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Frees ~390 MB of storage. Switch Model to Apple Speech or download Cohere Nano again to dictate.")
        }
        .alert(
            "Remove Previous Cohere Nano Model?",
            isPresented: $showRemoveLegacyModelConfirmation
        ) {
            Button("Remove Previous Model", role: .destructive) {
                localModels.removeLegacyModel()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Frees ~440 MB of storage from the previous version. Download the update or switch Model to Apple Speech to dictate.")
        }
        .alert(
            "Remove Clear Local?",
            isPresented: $showRemoveLocalCleanupConfirmation
        ) {
            Button("Remove Model", role: .destructive) {
                localCleanup.removeModel()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Frees ~1.4 GB of storage. Dictations will use raw speech-to-text until you re-download Clear Local or switch providers.")
        }
        .alert(
            "Remove OpenAI API Key?",
            isPresented: $showRemoveOpenAIKeyConfirmation
        ) {
            Button("Remove Key", role: .destructive) {
                openAIKeyDraft = ""
                isReplacingOpenAIKey = false
                viewModel.removeOpenAIAPIKey()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes the key from this iPhone.")
        }
        .alert(
            "Remove Gemini API Key?",
            isPresented: $showRemoveGeminiKeyConfirmation
        ) {
            Button("Remove Key", role: .destructive) {
                geminiKeyDraft = ""
                isReplacingGeminiKey = false
                viewModel.removeGeminiAPIKey()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes the key from this iPhone.")
        }
        .confirmationDialog(
            "Choose a Cleanup Provider",
            isPresented: $showChooseCloudProviderDialog,
            titleVisibility: .visible
        ) {
            ForEach(cloudCleanupProviders) { provider in
                Button(provider.displayName) {
                    viewModel.selectProvider(provider)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Pick a cloud provider to turn on AI Cleanup on this iPhone.")
        }
    }

    // MARK: - Adaptive Row Builders

    private func settingsToggle(_ title: LocalizedStringKey, isOn: Binding<Bool>) -> some View {
        Toggle(title, isOn: isOn)
            .foregroundStyle(AppTheme.textBase)
            .tint(nil)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
    }

    @ViewBuilder
    private func settingsNavigationRow(title: LocalizedStringKey, value: String) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.body)
                        .foregroundStyle(AppTheme.textBase)
                    Text(value)
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.textMuted)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(AppTheme.textFaint)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(minHeight: 50)
            .contentShape(Rectangle())
        } else {
            HStack(spacing: 12) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(AppTheme.textBase)
                Spacer(minLength: 12)
                HStack(spacing: 6) {
                    Text(value)
                        .font(.body)
                        .foregroundStyle(AppTheme.textMuted)
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(AppTheme.textFaint)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(minHeight: 50)
            .contentShape(Rectangle())
        }
    }

    private func menuPickerLabel(_ value: String) -> some View {
        HStack(spacing: 6) {
            Text(value)
                .font(.body)
                .foregroundStyle(AppTheme.textMuted)
                .multilineTextAlignment(dynamicTypeSize.isAccessibilitySize ? .leading : .trailing)
                .fixedSize(horizontal: false, vertical: true)
            Image(systemName: "chevron.up.chevron.down")
                .font(.caption.weight(.semibold))
                .foregroundStyle(AppTheme.textFaint)
                .accessibilityHidden(true)
        }
        .frame(minHeight: 44, alignment: dynamicTypeSize.isAccessibilitySize ? .leading : .trailing)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func adaptivePickerRow<PickerContent: View>(
        title: String,
        @ViewBuilder picker: () -> PickerContent
    ) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(AppTheme.textBase)
                picker()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        } else {
            HStack(spacing: 12) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(AppTheme.textBase)
                Spacer(minLength: 12)
                picker()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .frame(minHeight: 48)
        }
    }

    private var cohereNanoRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            let info = VStack(alignment: .leading, spacing: 3) {
                Text("Cohere Nano")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.textBase)
                if let subtitle = cohereNanoStatusSubtitle {
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(AppTheme.textMuted)
                }
            }

            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 10) {
                    info
                    cohereNanoActionControl
                }
            } else {
                HStack(spacing: 10) {
                    info
                    Spacer(minLength: 8)
                    cohereNanoActionControl
                }
            }

            if case .downloading(let received, let total) = localModels.state, total > 0 {
                ProgressView(value: min(1.0, Double(received) / Double(total)))
                    .tint(nil)
            }

            if case .failed(let message) = localModels.state {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(AppTheme.danger)
            }

            if localModels.isInstalled && localModels.wasKeyboardLoadInterrupted {
                let interruptedInfo = Text("Paused after a memory limit.")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.warning)
                let retryButton = Button {
                    localModels.resetKeyboardCrashGuard()
                } label: {
                    Text("Retry")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(AppTheme.textBase)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(AppTheme.layer02, in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PlainActionButtonStyle())

                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 8) {
                        interruptedInfo
                        retryButton
                    }
                } else {
                    HStack(spacing: 10) {
                        interruptedInfo
                        Spacer(minLength: 6)
                        retryButton
                    }
                }

                if let detail = localModels.keyboardLoadDiagnostic, !detail.isEmpty {
                    DisclosureGroup("Details") {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(AppTheme.textFaint)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 4)
                    }
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textMuted)
                }
            }

            if !localModels.isKeyboardHardwareEligible {
                Text("Use Apple Speech on this iPhone.")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.warning)
            }
        }
        .padding(16)
    }

    @ViewBuilder
    private var cohereNanoActionControl: some View {
        switch localModels.state {
        case .notInstalled, .failed:
            if localModels.isKeyboardHardwareEligible || localModels.hasLegacyInstall {
                HStack(spacing: 8) {
                    if localModels.hasLegacyInstall {
                        Button(role: .destructive) {
                            showRemoveLegacyModelConfirmation = true
                        } label: {
                            Text("Remove")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(AppTheme.danger)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(AppTheme.dangerSurface, in: Capsule())
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PlainActionButtonStyle())
                    } else if case .failed = localModels.state, localModels.hasPartialDownload {
                        Button(role: .destructive) {
                            localModels.discardPartialDownload()
                        } label: {
                            Text("Discard")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(AppTheme.danger)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(AppTheme.dangerSurface, in: Capsule())
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PlainActionButtonStyle())
                    }
                    if localModels.isKeyboardHardwareEligible {
                        Button {
                            viewModel.persistInitialConfigIfUnset()
                            localModels.startDownload()
                        } label: {
                            Text(localModels.hasLegacyInstall ? "Update" : "Download")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(AppTheme.textContrast)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(AppTheme.bgContrast, in: Capsule())
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PlainActionButtonStyle())
                    }
                }
            }

        case .downloading:
            Button(role: .destructive) {
                localModels.cancelDownload()
            } label: {
                Text("Cancel")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(AppTheme.danger)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(AppTheme.dangerSurface, in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PlainActionButtonStyle())

        case .preparing, .warmingNeuralEngine:
            ProgressView()
                .controlSize(.small)

        case .ready:
            Button(role: .destructive) {
                showRemoveModelConfirmation = true
            } label: {
                Text("Remove")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(AppTheme.danger)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(AppTheme.dangerSurface, in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PlainActionButtonStyle())
        }
    }

    private var cohereNanoStatusSubtitle: String? {
        switch localModels.state {
        case .notInstalled:
            return localModels.hasLegacyInstall
                ? "Update available · \(localModels.downloadSizeFormatted)"
                : "\(localModels.downloadSizeFormatted) download"
        case .downloading(let received, let total):
            let got = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
            let exp = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
            return "Downloading \(got) of \(exp)…"
        case .preparing:
            return "Preparing…"
        case .warmingNeuralEngine:
            return "Verifying…"
        case .ready(let bytesOnDisk, let aneWarmed):
            let size = ByteCountFormatter.string(fromByteCount: max(bytesOnDisk, CohereNanoModelStore.release.bytes), countStyle: .file)
            if !localModels.isKeyboardHardwareEligible {
                return "Installed · requires 8 GB+ iPhone"
            }
            if localModels.needsKeyboardOptimization {
                return "Open the keyboard to finish setup."
            }
            return aneWarmed
                ? "Ready · \(size)"
                : "Installed · \(size)"
        case .failed(let message):
            return message.isEmpty ? "Download failed" : nil
        }
    }

    private var appleSpeechRow: some View {
        let selectedLanguage = DictationLanguage.resolved(from: viewModel.config.language)
        let activeLanguageCode = selectedLanguage.rawValue
        let speechStatus = localModels.appleSpeechStatus(for: activeLanguageCode)
        let voicePackTitle = selectedLanguage == .auto ? "Default" : selectedLanguage.displayName
        let voicePackInline = selectedLanguage == .auto ? "default" : selectedLanguage.displayName

        let info = VStack(alignment: .leading, spacing: 3) {
            switch speechStatus {
            case .checking:
                Text("Checking voice pack…")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textMuted)
            case .ready:
                Text("\(voicePackTitle) voice pack installed")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textMuted)
            case .downloading:
                Text("Downloading \(voicePackInline) voice pack…")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textMuted)
            case .unsupported:
                Text("\(voicePackTitle) isn't supported on this iPhone")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.warning)
            case .failed(_, let message):
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(AppTheme.danger)
            case .needsDownload:
                Text("\(voicePackTitle) voice pack")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textMuted)
            }
        }

        let action = Group {
            switch speechStatus {
            case .checking, .downloading:
                ProgressView()
                    .controlSize(.small)

            case .ready:
                Image(systemName: "checkmark").foregroundStyle(AppTheme.success)
                    .accessibilityHidden(true)

            case .unsupported:
                EmptyView()

            case .failed:
                Button {
                    Task {
                        if await localModels.prepareAppleSpeech(languageCode: activeLanguageCode) {
                            viewModel.announce("Apple Speech ready")
                        }
                    }
                } label: {
                    Text("Retry")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(AppTheme.textBase)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(AppTheme.layer02, in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PlainActionButtonStyle())

            case .needsDownload:
                Button {
                    Task {
                        if await localModels.prepareAppleSpeech(languageCode: activeLanguageCode) {
                            viewModel.announce("Apple Speech ready")
                        }
                    }
                } label: {
                    Text("Download")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(AppTheme.textContrast)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(AppTheme.bgContrast, in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PlainActionButtonStyle())
            }
        }

        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 10) {
                    info
                    action
                }
            } else {
                HStack(spacing: 10) {
                    info
                    Spacer(minLength: 8)
                    action
                }
            }
        }
        .padding(16)
    }

    private var localCleanupRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            let info = VStack(alignment: .leading, spacing: 3) {
                Text("Clear Local")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.textBase)
                if let subtitle = localCleanupStatusSubtitle {
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(AppTheme.textMuted)
                }
            }

            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 10) {
                    info
                    localCleanupActionControl
                }
            } else {
                HStack(spacing: 10) {
                    info
                    Spacer(minLength: 8)
                    localCleanupActionControl
                }
            }

            if case .downloading(let received, let total) = localCleanup.state, total > 0 {
                ProgressView(value: min(1.0, Double(received) / Double(total)))
                    .tint(nil)
            }

            if case .failed(let message) = localCleanup.state {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(AppTheme.danger)
            }

            if localCleanup.isInstalled && localCleanup.wasKeyboardLoadInterrupted {
                let interruptedInfo = Text("Paused after a memory limit.")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.warning)
                let retryButton = Button {
                    localCleanup.resetKeyboardCrashGuard()
                } label: {
                    Text("Retry")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(AppTheme.textBase)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(AppTheme.layer02, in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PlainActionButtonStyle())

                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 8) {
                        interruptedInfo
                        retryButton
                    }
                } else {
                    HStack(spacing: 10) {
                        interruptedInfo
                        Spacer(minLength: 6)
                        retryButton
                    }
                }

                if let detail = localCleanup.keyboardLoadDiagnostic, !detail.isEmpty {
                    DisclosureGroup("Details") {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(AppTheme.textFaint)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 4)
                    }
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textMuted)
                }
            }

            if !localCleanup.isKeyboardHardwareEligible {
                Text("Choose another provider or turn off cleanup.")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.warning)
            }
        }
        .padding(16)
    }

    @ViewBuilder
    private var localCleanupActionControl: some View {
        switch localCleanup.state {
        case .notInstalled, .failed:
            if localCleanup.isKeyboardHardwareEligible && localCleanup.isDownloadConfigured {
                HStack(spacing: 8) {
                    if case .failed = localCleanup.state, localCleanup.hasInstalledFiles {
                        Button(role: .destructive) {
                            showRemoveLocalCleanupConfirmation = true
                        } label: {
                            Text("Remove")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(AppTheme.danger)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(AppTheme.dangerSurface, in: Capsule())
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PlainActionButtonStyle())
                    } else if case .failed = localCleanup.state, localCleanup.hasPartialDownload {
                        Button(role: .destructive) {
                            localCleanup.discardPartialDownload()
                        } label: {
                            Text("Discard")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(AppTheme.danger)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(AppTheme.dangerSurface, in: Capsule())
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PlainActionButtonStyle())
                    }
                    Button {
                        viewModel.persistInitialConfigIfUnset()
                        localCleanup.startDownload()
                    } label: {
                        Text(localCleanup.hasInstalledFiles ? "Retry" : "Download")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(AppTheme.textContrast)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(AppTheme.bgContrast, in: Capsule())
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PlainActionButtonStyle())
                }
            }

        case .downloading:
            Button(role: .destructive) {
                localCleanup.cancelDownload()
            } label: {
                Text("Cancel")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(AppTheme.danger)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(AppTheme.dangerSurface, in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PlainActionButtonStyle())

        case .preparing, .warmingNeuralEngine:
            ProgressView()
                .controlSize(.small)

        case .ready:
            Button(role: .destructive) {
                showRemoveLocalCleanupConfirmation = true
            } label: {
                Text("Remove")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(AppTheme.danger)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(AppTheme.dangerSurface, in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PlainActionButtonStyle())
        }
    }

    private var localCleanupStatusSubtitle: String? {
        switch localCleanup.state {
        case .notInstalled:
            if !localCleanup.isDownloadConfigured {
                return "Download unavailable"
            }
            return "\(localCleanup.downloadSizeFormatted) · English only"
        case .downloading(let received, let total):
            let got = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
            let exp = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
            return "Downloading \(got) of \(exp)…"
        case .preparing:
            return "Preparing…"
        case .warmingNeuralEngine:
            return "Verifying…"
        case .ready(let bytesOnDisk, let aneWarmed):
            let size = ByteCountFormatter.string(
                fromByteCount: max(bytesOnDisk, LocalCleanupModelStore.release.bytes),
                countStyle: .file
            )
            if !localCleanup.isKeyboardHardwareEligible {
                return "Installed · requires 8 GB+ iPhone"
            }
            return aneWarmed
                ? "Ready · \(size)"
                : "Installed · \(size)"
        case .failed(let message):
            if !message.isEmpty { return nil }
            return localCleanup.hasInstalledFiles ? "Verification failed" : "Download failed"
        }
    }

    private var directAudioSpeechNote: String {
        switch viewModel.config.provider {
        case .geminiAudio:
            "Gemini Audio handles transcription."
        default:
            "OpenAI Audio handles transcription."
        }
    }

    private var openAIKeySection: some View {
        apiKeySection(
            title: "OpenAI API Key",
            accessibilityLabel: "OpenAI API key",
            placeholderPrefix: "sk-…",
            draft: $openAIKeyDraft,
            isReplacing: $isReplacingOpenAIKey,
            field: .openAI,
            hasKey: viewModel.hasOpenAIAPIKey,
            validationState: viewModel.openAIKeyValidationState,
            onSave: { draft in viewModel.saveOpenAIAPIKey(draft) },
            onValidate: { draft in await viewModel.validateOpenAIAPIKey(draft: draft) },
            onRequestRemove: { showRemoveOpenAIKeyConfirmation = true }
        )
    }

    private var geminiKeySection: some View {
        apiKeySection(
            title: "Gemini API Key",
            accessibilityLabel: "Gemini API key",
            placeholderPrefix: "AIza…",
            draft: $geminiKeyDraft,
            isReplacing: $isReplacingGeminiKey,
            field: .gemini,
            hasKey: viewModel.hasGeminiAPIKey,
            validationState: viewModel.geminiKeyValidationState,
            onSave: { draft in viewModel.saveGeminiAPIKey(draft) },
            onValidate: { draft in await viewModel.validateGeminiAPIKey(draft: draft) },
            onRequestRemove: { showRemoveGeminiKeyConfirmation = true }
        )
    }

    private func apiKeySection(
        title: String,
        accessibilityLabel: String,
        placeholderPrefix: String,
        draft: Binding<String>,
        isReplacing: Binding<Bool>,
        field: APIKeyField,
        hasKey: Bool,
        validationState: AppViewModel.APIKeyValidationState,
        onSave: @escaping (String) -> Bool,
        onValidate: @escaping (String) async -> Bool,
        onRequestRemove: @escaping () -> Void
    ) -> some View {
        let trimmedDraft = draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let isValidating = validationState == .validating
        let showEditor = !hasKey || isReplacing.wrappedValue || !trimmedDraft.isEmpty

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.textBase)
                Spacer(minLength: 8)
                apiKeyStatusBadge(hasKey: hasKey, validationState: validationState)
            }

            if showEditor {
                SecureField(
                    "",
                    text: draft,
                    prompt: Text(hasKey ? "New API key" : placeholderPrefix)
                        .foregroundStyle(AppTheme.textFaint)
                )
                .font(.system(.subheadline, design: .monospaced))
                .foregroundStyle(AppTheme.textBase)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .focused($focusedKeyField, equals: field)
                .onSubmit {
                    if !trimmedDraft.isEmpty, onSave(trimmedDraft) {
                        draft.wrappedValue = ""
                        isReplacing.wrappedValue = false
                    }
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(
                    AppTheme.layer01,
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(AppTheme.borderWeak, lineWidth: 1)
                )
                .accessibilityLabel(accessibilityLabel)

                Text("Saved in Keychain on this iPhone.")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
            }

            apiKeyActions(
                trimmedDraft: trimmedDraft,
                hasKey: hasKey,
                isReplacing: isReplacing.wrappedValue,
                isValidating: isValidating,
                clearDraft: {
                    draft.wrappedValue = ""
                    isReplacing.wrappedValue = false
                },
                beginReplace: {
                    isReplacing.wrappedValue = true
                    focusedKeyField = field
                },
                onSave: onSave,
                onValidate: onValidate,
                onRequestRemove: onRequestRemove
            )

            if case .failed(let message) = validationState {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.danger)
                        .accessibilityHidden(true)
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(AppTheme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(16)
    }

    @ViewBuilder
    private func apiKeyStatusBadge(
        hasKey: Bool,
        validationState: AppViewModel.APIKeyValidationState
    ) -> some View {
        if validationState == .validating {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                Text("Testing…")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textMuted)
            }
        } else if hasKey {
            HStack(spacing: 4) {
                Image(systemName: "checkmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AppTheme.success)
                    .accessibilityHidden(true)
                Text(validationState == .valid ? "Verified" : "Saved")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textMuted)
            }
        } else {
            Text("Not set")
                .font(.footnote)
                .foregroundStyle(AppTheme.textFaint)
        }
    }

    @ViewBuilder
    private func apiKeyActions(
        trimmedDraft: String,
        hasKey: Bool,
        isReplacing: Bool,
        isValidating: Bool,
        clearDraft: @escaping () -> Void,
        beginReplace: @escaping () -> Void,
        onSave: @escaping (String) -> Bool,
        onValidate: @escaping (String) async -> Bool,
        onRequestRemove: @escaping () -> Void
    ) -> some View {
        let buttons = Group {
            if !trimmedDraft.isEmpty {
                Button {
                    focusedKeyField = nil
                    if onSave(trimmedDraft) {
                        clearDraft()
                    }
                } label: {
                    Text("Save")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(AppTheme.textContrast)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(AppTheme.bgContrast, in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PlainActionButtonStyle())
                .disabled(isValidating)

                Button {
                    focusedKeyField = nil
                    Task {
                        if await onValidate(trimmedDraft) {
                            clearDraft()
                        }
                    }
                } label: {
                    Text("Test & Save")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(AppTheme.textBase)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(AppTheme.layer02, in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PlainActionButtonStyle())
                .disabled(isValidating)

                if hasKey {
                    Button {
                        focusedKeyField = nil
                        clearDraft()
                    } label: {
                        Text("Cancel")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(AppTheme.textMuted)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PlainActionButtonStyle())
                    .disabled(isValidating)
                }
            } else if isReplacing && hasKey {
                Button {
                    focusedKeyField = nil
                    clearDraft()
                } label: {
                    Text("Cancel")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(AppTheme.textMuted)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(AppTheme.layer02, in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PlainActionButtonStyle())
                .disabled(isValidating)
            } else if hasKey {
                Button {
                    focusedKeyField = nil
                    Task {
                        _ = await onValidate("")
                    }
                } label: {
                    Text("Test Key")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(AppTheme.textBase)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(AppTheme.layer02, in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PlainActionButtonStyle())
                .disabled(isValidating)

                Button {
                    beginReplace()
                } label: {
                    Text("Replace Key")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(AppTheme.textBase)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(AppTheme.layer02, in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PlainActionButtonStyle())
                .disabled(isValidating)

                Button(role: .destructive) {
                    focusedKeyField = nil
                    onRequestRemove()
                } label: {
                    Text("Remove")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(AppTheme.danger)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(AppTheme.dangerSurface, in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PlainActionButtonStyle())
                .disabled(isValidating)
            }
        }

        if !trimmedDraft.isEmpty || hasKey {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) { buttons }
            } else {
                HStack(spacing: 8) {
                    buttons
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private func supportedProviderMenuSubtitle(_ provider: CleanupProvider) -> String? {
        let recommended = viewModel.recommendedCleanupProvider
        switch provider {
        case .localCleanup:
            if viewModel.currentLanguage == .spanish {
                return "English only"
            }
            return recommended == .localCleanup ? "Recommended" : "English only"
        case .applePrivateCloud:
            if recommended == .applePrivateCloud {
                return "Recommended"
            }
            if viewModel.appleAvailability == .appleIntelligenceNotEnabled {
                return "Apple Intelligence is off"
            }
            return nil
        case .appleIntelligence:
            if viewModel.appleAvailability == .appleIntelligenceNotEnabled {
                return "Apple Intelligence is off"
            }
            return nil
        default:
            return nil
        }
    }

    private func cloudProviderMenuSubtitle(_ provider: CleanupProvider) -> String {
        switch provider {
        case .chatGPT:
            "Sign in with ChatGPT"
        case .openAIFast:
            "API key · Text only"
        case .openAIAudio, .geminiAudio:
            "API key · Sends audio"
        default:
            ""
        }
    }

    private var cleanupFooterText: String {
        switch viewModel.config.provider {
        case .applePrivateCloud:
            switch viewModel.pccAvailability {
            case .available(let approaching) where !approaching:
                return "Audio stays on your iPhone. Apple cleans up your text online."
            default:
                return viewModel.pccAvailability.detailMessage(
                    fallbackToOnDevice: viewModel.config.fallbackToAppleOnDeviceCleanup
                )
            }
        case .localCleanup:
            if viewModel.currentLanguage == .spanish {
                return "Spanish uses speech only. Cleanup resumes when you switch to English."
            }
            return "Cleans up English offline."
        case .appleIntelligence:
            if viewModel.appleAvailability.isAvailable {
                return "Works offline with Apple Intelligence."
            }
            return viewModel.appleAvailability.detailMessage
        case .chatGPT:
            return "Audio stays on your iPhone."
        case .openAIFast:
            return "Audio stays on your iPhone. OpenAI cleans up your text."
        case .openAIAudio:
            return "Audio is sent to OpenAI for transcription and cleanup."
        case .geminiAudio:
            return "Audio is sent to Google for transcription and cleanup."
        case .off:
            return "Speech only. Writing styles, dictionary corrections and snippets are off."
        }
    }
}

// MARK: - History Page

private struct ShareableHistoryExport: Transferable {
    let payload: DictationHistoryExport

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .json) { item in
            let data = try item.payload.encodePrettyJSON()
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("ClearDictationHistoryExport", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(item.payload.suggestedFileName)
            try data.write(to: url, options: .atomic)
            return SentTransferredFile(url)
        }
        .suggestedFileName { $0.payload.suggestedFileName }
    }
}

struct HistoryPage: View {
    @Bindable var viewModel: AppViewModel
    @State private var searchText = ""
    @State private var confirmDeleteHistory = false
    @State private var copiedExportBanner = false
    @State private var copiedBannerResetTask: Task<Void, Never>?

    private var filteredHistory: [DictationHistoryItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return viewModel.history }
        return viewModel.history.filter { item in
            item.cleanedText.localizedCaseInsensitiveContains(query)
                || item.rawTranscript.localizedCaseInsensitiveContains(query)
                || item.model.localizedCaseInsensitiveContains(query)
                || (item.transcriptionEngine?.shortName.localizedCaseInsensitiveContains(query) ?? false)
                || (item.fallbackReason?.displayName.localizedCaseInsensitiveContains(query) ?? false)
                || (item.fallbackDetail?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    private func historyRowDetail(for item: DictationHistoryItem) -> String {
        let timestamp = item.createdAt.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        guard let reason = item.fallbackReason else {
            return timestamp
        }
        let mode: String
        if item.model == "Clear Local (Fallback)" {
            mode = "Clear Local"
        } else if item.model == "Apple On-Device (Fallback)" {
            mode = "On-Device"
        } else {
            mode = "Raw"
        }
        return "\(timestamp) · \(mode) · \(reason.displayName)"
    }

    var body: some View {
        let recordings = filteredHistory

        LibraryPage(title: "History") {
            if !viewModel.history.isEmpty || !searchText.isEmpty {
                LibrarySearch(text: $searchText, prompt: "Search dictations")
            }

            Section {
                if recordings.isEmpty {
                    emptyStateRow
                        .listRowBackground(Color.clear)
                } else {
                    ForEach(recordings) { item in
                        NavigationLink(value: AppRoute.historyDetail(item.id)) {
                            LibraryRowLabel(
                                title: item.cleanedText,
                                detail: historyRowDetail(for: item),
                                showsChevron: false,
                                detailLineLimit: item.fallbackReason == nil ? 1 : nil
                            )
                        }
                        .swipeToDelete {
                            viewModel.deleteHistoryItem(item)
                        }
                        .contextMenu {
                            Button {
                                viewModel.copyToClipboard(item.cleanedText, announcement: "Copied cleaned text")
                            } label: {
                                Label("Copy Cleaned Text", systemImage: "doc.on.doc")
                            }
                            if item.cleanedText != item.rawTranscript {
                                Button {
                                    viewModel.copyToClipboard(item.rawTranscript, announcement: "Copied raw transcript")
                                } label: {
                                    Label("Copy Raw Transcript", systemImage: "text.quote")
                                }
                            }
                            Divider()
                            Button(role: .destructive) {
                                viewModel.deleteHistoryItem(item)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }
            }
            .listRowBackground(AppTheme.bgBase)
            .listRowSeparatorTint(AppTheme.borderWeak)
        }
        .toolbar {
            if !viewModel.history.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    let exportPayload = DictationHistoryExport(
                        items: recordings,
                        config: viewModel.config
                    )
                    let exportLabel = searchText.isEmpty ? "Export History JSON" : "Export Filtered JSON (\(recordings.count))"
                    let copyLabel = searchText.isEmpty ? "Copy History JSON" : "Copy Filtered JSON (\(recordings.count))"
                    Menu("History Options", systemImage: "ellipsis") {
                        if !recordings.isEmpty {
                            ShareLink(
                                item: ShareableHistoryExport(payload: exportPayload),
                                preview: SharePreview(
                                    exportPayload.suggestedFileName,
                                    image: Image(systemName: "doc.text")
                                )
                            ) {
                                Label(exportLabel, systemImage: "square.and.arrow.up")
                            }
                            Button {
                                if let json = try? exportPayload.encodePrettyJSONString() {
                                    viewModel.copyToClipboard(json, announcement: "Copied history JSON")
                                    flashCopiedExport()
                                }
                            } label: {
                                Label(copyLabel, systemImage: "doc.on.doc")
                            }
                        }
                        if searchText.isEmpty {
                            Divider()
                            Button("Delete All History…", role: .destructive) {
                                confirmDeleteHistory = true
                            }
                        }
                    }
                }
            }
        }
        .overlay(alignment: .bottom) {
            if copiedExportBanner {
                Label("Copied History JSON", systemImage: "checkmark")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.textContrast)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(AppTheme.accent, in: Capsule())
                    .padding(.bottom, 20)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: copiedExportBanner)
        .onDisappear {
            copiedBannerResetTask?.cancel()
            copiedBannerResetTask = nil
        }
        .alert("Delete All History?", isPresented: $confirmDeleteHistory) {
            Button("Delete All History", role: .destructive, action: viewModel.clearHistory)
            Button("Cancel", role: .cancel) {}
        } message: {
            if viewModel.history.count == 1 {
                Text("This permanently deletes 1 saved dictation from this iPhone.")
            } else {
                Text("This permanently deletes all \(viewModel.history.count) saved dictations from this iPhone.")
            }
        }
        .onAppear {
            viewModel.refreshLiveState()
        }
    }

    private func flashCopiedExport() {
        copiedBannerResetTask?.cancel()
        copiedExportBanner = true
        copiedBannerResetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled else { return }
            copiedExportBanner = false
        }
    }

    @ViewBuilder private var emptyStateRow: some View {
        if !viewModel.history.isEmpty {
            LibraryMessage(text: "No matching dictations")
        } else if viewModel.config.saveHistory {
            LibraryStart(title: "No dictations yet", action: viewModel.scratchpadActionTitle, icon: "keyboard") {
                viewModel.showScratchpad()
            }
        } else {
            LibraryStart(title: "History is off", action: "Open Settings", icon: "gearshape") {
                viewModel.navigationPath.append(.historySettings)
            }
        }
    }
}

// MARK: - Pushed History Detail Page (Eliminates Stacked Sheets)

struct HistoryDetailDestination: View {
    @Bindable var viewModel: AppViewModel
    let itemID: UUID
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let item = viewModel.historyItem(for: itemID) {
            HistoryDetailView(
                item: item,
                exportPayload: DictationHistoryExport(items: [item], config: viewModel.config),
                onCopyCleaned: { UIPasteboard.general.string = item.cleanedText },
                onCopyRaw: { UIPasteboard.general.string = item.rawTranscript },
                onCopyJSON: { json in viewModel.copyToClipboard(json, announcement: "Copied dictation details JSON") },
                onDelete: {
                    viewModel.deleteHistoryItem(item)
                    dismiss()
                }
            )
        } else {
            PlainPageScaffold(title: "Dictation") {
                PlainCard {
                    Text("This dictation was deleted.")
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.textMuted)
                        .padding(16)
                }
            }
        }
    }
}

private struct HistoryDetailView: View {
    private enum CopiedKind: Equatable {
        case cleaned
        case raw
        case json
    }

    let item: DictationHistoryItem
    let exportPayload: DictationHistoryExport
    let onCopyCleaned: () -> Void
    let onCopyRaw: () -> Void
    let onCopyJSON: (String) -> Void
    let onDelete: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var copiedKind: CopiedKind?
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        PlainPageScaffold(title: "Dictation") {
            Text(item.createdAt, format: .dateTime.month().day().year().hour().minute())
                .font(.footnote)
                .foregroundStyle(AppTheme.textMuted)
            Text(item.cleanedText)
                .font(.title3)
                .lineSpacing(4)
                .textSelection(.enabled)
                .padding(.bottom, 16)

            PlainCard {
                if let fallbackReason = item.fallbackReason {
                    fallbackSummarySection(reason: fallbackReason)
                    PlainDivider()
                }
                if item.cleanedText != item.rawTranscript {
                    DisclosureGroup("Original Transcript") {
                        Text(item.rawTranscript)
                            .font(.body)
                            .foregroundStyle(AppTheme.textMuted)
                            .textSelection(.enabled)
                            .padding(.vertical, 10)
                    }
                    .padding(16)
                    PlainDivider()
                }
                DisclosureGroup("Details") {
                    VStack(spacing: 10) {
                        if let engine = item.transcriptionEngine {
                            metricRow("Speech Model", engine.shortName)
                        }
                        metricRow("Cleanup Model", item.model)
                        if let style = item.style {
                            metricRow("Style", style.displayName)
                        }
                        if let fallbackReason = item.fallbackReason {
                            metricRow("Provider", item.provider.displayName)
                            metricRow("Fallback Reason", fallbackReason.displayName)
                            if let detail = item.fallbackDetail, !detail.isEmpty {
                                metricRow("Fallback Detail", detail)
                            }
                        }
                        if item.transcriptionEngine != nil || item.transcriptionMs > 0 {
                            metricRow("Transcription", "\(item.transcriptionMs) ms")
                            if let attemptedCloudMs = item.attemptedCloudMs {
                                metricRow("Cloud Attempt", "\(attemptedCloudMs) ms")
                            }
                            metricRow("Cleanup", "\(item.cleanupMs) ms")
                        } else {
                            metricRow("Processing", "\(item.cleanupMs) ms")
                        }
                    }
                    .padding(.top, 12)
                }
                .padding(16)
            }

            Button {
                onCopyCleaned()
                flashCopied(.cleaned)
            } label: {
                PlainPrimaryButtonLabel(
                    title: copiedKind == .cleaned ? "Copied" : "Copy Text",
                    icon: copiedKind == .cleaned ? "checkmark" : "doc.on.doc"
                )
            }
            .buttonStyle(PlainActionButtonStyle())
            .padding(.top, 4)

            let secondaryButtons = Group {
                if item.cleanedText != item.rawTranscript {
                    Button {
                        onCopyRaw()
                        flashCopied(.raw)
                    } label: {
                        HStack(spacing: 6) {
                            if copiedKind == .raw {
                                Image(systemName: "checkmark")
                                    .font(.footnote.weight(.semibold))
                            }
                            Text(copiedKind == .raw ? "Copied Raw" : "Copy Raw")
                                .multilineTextAlignment(.center)
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AppTheme.textBase)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(
                            AppTheme.layer01,
                            in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                        )
                    }
                    .buttonStyle(PlainActionButtonStyle())
                }

                Button(role: .destructive) {
                    onDelete()
                } label: {
                    Text("Delete")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AppTheme.danger)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(
                            AppTheme.dangerSurface,
                            in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                        )
                }
                .buttonStyle(PlainActionButtonStyle())
            }

            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: 10) { secondaryButtons }
            } else {
                HStack(spacing: 12) { secondaryButtons }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu("Dictation Options", systemImage: "ellipsis") {
                    ShareLink(
                        item: ShareableHistoryExport(payload: exportPayload),
                        preview: SharePreview(
                            exportPayload.suggestedFileName,
                            image: Image(systemName: "doc.text")
                        )
                    ) {
                        Label("Export Details JSON", systemImage: "square.and.arrow.up")
                    }
                    Button {
                        if let json = try? exportPayload.encodePrettyJSONString() {
                            onCopyJSON(json)
                            flashCopied(.json)
                        }
                    } label: {
                        Label(copiedKind == .json ? "Copied Details JSON" : "Copy Details JSON", systemImage: copiedKind == .json ? "checkmark" : "doc.on.doc")
                    }
                }
            }
        }
        .onDisappear {
            resetTask?.cancel()
            resetTask = nil
        }
    }

    private func flashCopied(_ kind: CopiedKind) {
        resetTask?.cancel()
        copiedKind = kind
        let announcement: String = switch kind {
        case .cleaned: "Copied cleaned text"
        case .raw: "Copied raw transcript"
        case .json: "Copied dictation details JSON"
        }
        AccessibilityNotification.Announcement(announcement).post()
        resetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            copiedKind = nil
        }
    }

    private func fallbackSummarySection(reason: CleanupFallbackReason) -> some View {
        let heading: String
        if item.model == "Clear Local (Fallback)" {
            heading = "Clear Local · \(reason.displayName)"
        } else if item.model == "Apple On-Device (Fallback)" {
            heading = "Apple On-Device · \(reason.displayName)"
        } else {
            heading = "Original Transcript · \(reason.displayName)"
        }
        return HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: "exclamationmark.triangle")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(AppTheme.warning)
                .accessibilityHidden(true)
            Text(heading)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(AppTheme.textBase)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func metricRow(_ label: String, _ value: String) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.textMuted)
                Text(value)
                    .font(.system(.subheadline, design: .monospaced))
                    .foregroundStyle(AppTheme.textBase)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(label)
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.textMuted)
                Spacer(minLength: 12)
                Text(value)
                    .font(.system(.subheadline, design: .monospaced))
                    .foregroundStyle(AppTheme.textBase)
                    .multilineTextAlignment(.trailing)
            }
        }
    }
}

// MARK: - Third-Party Licenses Page

struct ThirdPartyLicensesPage: View {
    private static let hexMITLicenseText = """
    MIT License

    Copyright (c) 2026 Christopher Langton

    Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
    """

    private static let apacheNoticeText = """
    Licensed under the Apache License, Version 2.0 (the "License"); you may not use these model weights except in compliance with the License. You may obtain a copy of the License at:

    https://www.apache.org/licenses/LICENSE-2.0

    Unless required by applicable law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTY OF ANY KIND, either express or implied. See the License for the specific language governing permissions and limitations under the License.
    """

    private static let lfmLicenseNoticeText = """
    Licensed under the LFM Open License v1.0. Model weights are fine-tuned from LiquidAI/LFM3-1.7B for on-device dictation cleanup and contextual dictionary disambiguation. Full license terms are available at:

    https://www.liquid.ai/lfm-license
    """

    private static let cmuDictLicenseText = """
    Copyright (C) 1993-2015 Carnegie Mellon University. All rights reserved.

    Redistribution and use in source and binary forms, with or without modification, are permitted provided that the following conditions are met:

    1. Redistributions of source code must retain the above copyright notice, this list of conditions and the following disclaimer.
    2. Redistributions in binary form must reproduce the above copyright notice, this list of conditions and the following disclaimer in the documentation and/or other materials provided with the distribution.

    THIS SOFTWARE IS PROVIDED BY CARNEGIE MELLON UNIVERSITY "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED.
    """

    var body: some View {
        PlainPageScaffold(title: "Third-Party Licenses") {
            PlainSectionHeader(title: "Clear Local (Liquid AI LFM3-1.7B)")

            PlainCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Optional on-device cleanup weights derived from LiquidAI/LFM3-1.7B (LFM Open License v1.0).")
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.textBase)

                    Text(Self.lfmLicenseNoticeText)
                        .font(.caption)
                        .foregroundStyle(AppTheme.textMuted)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(16)
            }

            PlainSectionHeader(title: "Cohere Transcribe 2.0 Nano")

            PlainCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Optional on-device speech recognition weights converted to Core ML from CohereLabs/cohere-transcribe-2.0-nano (Apache License 2.0).")
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.textBase)

                    Text(Self.apacheNoticeText)
                        .font(.caption)
                        .foregroundStyle(AppTheme.textMuted)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(16)
            }

            PlainSectionHeader(title: "Hex (On-Device Speech Runtime)")

            PlainCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Portions of the on-device speech runtime and Apple Speech integration are adapted from Hex (MIT License).")
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.textBase)

                    Text(Self.hexMITLicenseText)
                        .font(.caption)
                        .foregroundStyle(AppTheme.textMuted)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(16)
            }

            PlainSectionHeader(title: "CMU Pronouncing Dictionary")

            PlainCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text("On-device phonetic dictionary retrieval includes pronunciation data derived from the Carnegie Mellon University Pronouncing Dictionary (BSD 2-Clause License).")
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.textBase)

                    Text(Self.cmuDictLicenseText)
                        .font(.caption)
                        .foregroundStyle(AppTheme.textMuted)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(16)
            }
        }
    }
}

// MARK: - Custom Instructions Page

struct CustomInstructionsPage: View {
    @Bindable var viewModel: AppViewModel
    @FocusState private var isEditorFocused: Bool

    var body: some View {
        PlainPageScaffold(title: "Custom Instructions") {
            PlainCard {
                Toggle("Use Custom Instructions", isOn: $viewModel.config.customInstructionsEnabled)
                    .foregroundStyle(AppTheme.textBase)
                    .tint(nil)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)

                if viewModel.config.customInstructionsEnabled {
                    PlainDivider()
                    VStack(alignment: .leading, spacing: 8) {
                        TextField(
                            "Use British spelling",
                            text: $viewModel.config.customInstructions,
                            axis: .vertical
                        )
                        .lineLimit(3...8)
                        .focused($isEditorFocused)
                        .accessibilityLabel("Custom instructions")

                        if !viewModel.config.customInstructions.isEmpty {
                            Button("Clear", role: .destructive) {
                                viewModel.clearCustomInstructions()
                            }
                            .foregroundStyle(AppTheme.danger)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .trailing)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
            }

            PlainSectionFooter(
                text: "Applies to all writing styles."
            )
        }
        .onChange(of: viewModel.config.customInstructionsEnabled) { _, isEnabled in
            if isEnabled {
                if viewModel.config.customInstructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    isEditorFocused = true
                }
            } else {
                isEditorFocused = false
            }
        }
        .onChange(of: viewModel.config) { _, _ in
            viewModel.scheduleSaveConfig()
        }
        .onDisappear {
            if viewModel.config.customInstructionsEnabled
                && viewModel.config.customInstructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                viewModel.config.customInstructionsEnabled = false
                viewModel.saveConfig()
            } else {
                viewModel.flushPendingConfigSave()
            }
        }
    }
}

// MARK: - If Cleanup Fails Page

struct CleanupFallbackPage: View {
    @Bindable var viewModel: AppViewModel
    @State private var localCleanup = LocalCleanupDownloadManager.shared

    private var isOnDeviceSelected: Bool {
        viewModel.config.fallbackToAppleOnDeviceCleanup
    }

    private var isSpanishSelected: Bool {
        viewModel.currentLanguage == .spanish
    }

    private var isClearLocalUsable: Bool {
        localCleanup.isInstalled
            && localCleanup.isKeyboardHardwareEligible
            && !localCleanup.wasKeyboardLoadInterrupted
    }

    private var backupStatusText: String {
        let appleReady = viewModel.appleAvailability.isAvailable
        if isSpanishSelected {
            return appleReady
                ? "Uses Apple On-Device for Spanish."
                : "No on-device cleanup is available. Your transcript will still be inserted."
        }
        if isClearLocalUsable && appleReady {
            return "Clear Local for English, then Apple On-Device."
        }
        if isClearLocalUsable {
            return "Uses Clear Local for English."
        }
        if appleReady {
            return "Uses Apple On-Device."
        }
        return "No on-device cleanup is available. Your transcript will still be inserted."
    }

    private var showsOptionalClearLocalDownload: Bool {
        !isSpanishSelected
            && !localCleanup.isInstalled
            && localCleanup.isKeyboardHardwareEligible
            && localCleanup.isDownloadConfigured
    }

    private var footerText: String {
        if viewModel.config.provider == .applePrivateCloud {
            return "If on-device cleanup is unavailable, your transcript is inserted without cleanup. If Apple’s safety filter declines a request, Clear Dictation may still try on-device cleanup."
        }
        return "If on-device cleanup is unavailable, your transcript is inserted without cleanup."
    }

    var body: some View {
        PlainPageScaffold(title: "If Cleanup Fails") {
            PlainCard {
                choiceRow(
                    title: "Use Transcript",
                    subtitle: "Insert what you said without AI cleanup.",
                    selected: !isOnDeviceSelected
                ) {
                    setFallbackEnabled(false)
                }

                PlainDivider()

                choiceRow(
                    title: "Try On-Device Cleanup",
                    subtitle: "Try an available model on your iPhone first.",
                    selected: isOnDeviceSelected
                ) {
                    setFallbackEnabled(true)
                }

                if isOnDeviceSelected {
                    PlainDivider()
                    VStack(alignment: .leading, spacing: 10) {
                        Text(backupStatusText)
                            .font(.footnote)
                            .foregroundStyle(AppTheme.textMuted)
                            .fixedSize(horizontal: false, vertical: true)

                        if localCleanup.isInstalled && localCleanup.wasKeyboardLoadInterrupted {
                            HStack(spacing: 10) {
                                Text("Clear Local is paused.")
                                    .font(.footnote)
                                    .foregroundStyle(AppTheme.warning)
                                Spacer(minLength: 6)
                                Button {
                                    localCleanup.resetKeyboardCrashGuard()
                                } label: {
                                    Text("Retry")
                                        .font(.footnote.weight(.medium))
                                        .foregroundStyle(AppTheme.textBase)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                        .background(AppTheme.layer02, in: Capsule())
                                        .frame(minHeight: 44)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(PlainActionButtonStyle())
                            }
                        } else if showsOptionalClearLocalDownload {
                            optionalClearLocalControl
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
            }

            PlainSectionFooter(text: footerText)
        }
        .onAppear {
            viewModel.refreshLiveState()
            localCleanup.refreshStatus()
        }
    }

    private func setFallbackEnabled(_ enabled: Bool) {
        guard viewModel.config.fallbackToAppleOnDeviceCleanup != enabled else { return }
        viewModel.config.fallbackToAppleOnDeviceCleanup = enabled
        viewModel.saveConfig()
    }

    private func choiceRow(
        title: String,
        subtitle: String,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.body)
                        .foregroundStyle(AppTheme.textBase)
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(AppTheme.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Image(systemName: "checkmark")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.accent)
                    .opacity(selected ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(minHeight: 54, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainRowButtonStyle())
        .accessibilityLabel(title)
        .accessibilityValue(selected ? "Selected" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private var optionalClearLocalControl: some View {
        switch localCleanup.state {
        case .notInstalled, .failed:
            VStack(alignment: .leading, spacing: 8) {
                if case .failed(let message) = localCleanup.state, !message.isEmpty {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(AppTheme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    Button {
                        viewModel.persistInitialConfigIfUnset()
                        localCleanup.startDownload()
                    } label: {
                        Text("Download Clear Local · \(localCleanup.downloadSizeFormatted)")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(AppTheme.textBase)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(AppTheme.layer02, in: Capsule())
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PlainActionButtonStyle())

                    if case .failed = localCleanup.state, localCleanup.hasPartialDownload {
                        Button(role: .destructive) {
                            localCleanup.discardPartialDownload()
                        } label: {
                            Text("Discard")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(AppTheme.danger)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(AppTheme.dangerSurface, in: Capsule())
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PlainActionButtonStyle())
                    }
                }
            }

        case .downloading(let received, let total):
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    let got = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
                    let exp = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
                    Text("Downloading \(got) of \(exp)…")
                        .font(.footnote)
                        .monospacedDigit()
                        .foregroundStyle(AppTheme.textMuted)
                    Spacer(minLength: 8)
                    Button(role: .destructive) {
                        localCleanup.cancelDownload()
                    } label: {
                        Text("Cancel")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(AppTheme.danger)
                    }
                }
                if total > 0 {
                    ProgressView(value: min(1.0, Double(received) / Double(total)))
                        .tint(nil)
                }
            }

        case .preparing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Preparing…")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textMuted)
            }

        case .warmingNeuralEngine:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Verifying…")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textMuted)
            }

        case .ready:
            EmptyView()
        }
    }
}

// MARK: - About Cleanup & Privacy Sheet

private struct CleanupPrivacySheet: View {
    let provider: CleanupProvider
    @Environment(\.dismiss) private var dismiss

    private var providerTitle: String {
        provider.displayName
    }

    private var providerDetails: String {
        switch provider {
        case .applePrivateCloud:
            "Audio is transcribed on your iPhone. Only your transcript, nearby text, writing preferences, dictionary entries and snippets are sent to Apple Private Cloud Compute for cleanup."
        case .localCleanup:
            "Audio and text cleanup run 100% offline on your iPhone’s Neural Engine. Nothing leaves your device."
        case .appleIntelligence:
            "Audio and text cleanup run offline on your iPhone using Apple Intelligence."
        case .chatGPT:
            "Audio stays on your iPhone. Your transcript, nearby text, writing preferences, dictionary entries and snippets are sent to OpenAI using your ChatGPT plan or credits."
        case .openAIFast:
            "Audio stays on your iPhone. Your transcript, nearby text, writing preferences, dictionary entries and snippets are sent to OpenAI using your API key, stored in this iPhone’s Keychain."
        case .openAIAudio:
            "Compressed audio, nearby text, writing preferences, dictionary entries and snippets are sent to OpenAI for transcription and cleanup using your API key, stored in this iPhone’s Keychain."
        case .geminiAudio:
            "Compressed audio, nearby text, writing preferences, dictionary entries and snippets are sent to Google Gemini for transcription and cleanup using your API key, stored in this iPhone’s Keychain. Paid Google AI Studio keys don’t train on your audio; free-tier keys may."
        case .off:
            "AI cleanup is off. Dictations are transcribed on your iPhone without sending text to a cleanup provider."
        }
    }

    var body: some View {
        PlainPageScaffold(title: "Cleanup & Privacy", onClose: { dismiss() }) {
            PlainSectionHeader(title: "Nearby Text")
            PlainCard {
                Text("Cleanup can use nearby text to improve names and punctuation. Clear Dictation skips context from recognized password, verification code and payment fields.")
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(16)
            }

            PlainSectionHeader(title: providerTitle)
            PlainCard {
                Text(providerDetails)
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(16)
            }
        }
    }
}
