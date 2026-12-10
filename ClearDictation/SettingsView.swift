import ClearDictationKit
import SwiftUI

// MARK: - Dictation Settings Page (Engine, Local Models, Language, Style)

struct DictationSettingsPage: View {
    @Bindable var viewModel: AppViewModel
    @State private var localModels = CohereNanoDownloadManager.shared
    @State private var showRemoveModelConfirmation = false

    var body: some View {
        PlainPageScaffold(title: "Dictation") {
            PlainSectionHeader(title: "On-Device Speech")

            PlainCard {
                HStack(spacing: 12) {
                    Text("Speech Model")
                        .foregroundStyle(AppTheme.textBase)
                    Spacer(minLength: 12)
                    Menu {
                        ForEach(TranscriptionEngine.allCases) { engine in
                            Button {
                                viewModel.selectTranscriptionEngine(engine)
                            } label: {
                                if viewModel.config.transcriptionEngine == engine {
                                    Label(engine.shortName, systemImage: "checkmark")
                                } else {
                                    Text(engine.shortName)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(viewModel.config.transcriptionEngine.shortName)
                                .font(.body)
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(AppTheme.textMuted)
                    }
                    .accessibilityLabel("Speech Model: \(viewModel.config.transcriptionEngine.shortName)")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                PlainDivider()

                HStack(spacing: 12) {
                    Text("Language")
                        .foregroundStyle(AppTheme.textBase)
                    Spacer(minLength: 12)
                    let selectedLanguage = DictationLanguage.resolved(from: viewModel.config.language)
                    Menu {
                        ForEach(DictationLanguage.allCases) { language in
                            Button {
                                viewModel.config.language = language.rawValue
                            } label: {
                                if selectedLanguage == language {
                                    Label(language.displayName, systemImage: "checkmark")
                                } else {
                                    Text(language.displayName)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(selectedLanguage.displayName)
                                .font(.body)
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(AppTheme.textMuted)
                    }
                    .accessibilityLabel("Language: \(selectedLanguage.displayName)")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                PlainDivider()

                if viewModel.config.transcriptionEngine == .cohereNano {
                    cohereNanoRow
                } else {
                    appleSpeechRow
                }
            }

            PlainSectionHeader(title: "Keyboard")

            PlainCard {
                Toggle("Auto-Start on Keyboard Open", isOn: $viewModel.config.autoStartOnOpen)
                    .foregroundStyle(AppTheme.textBase)
                    .tint(AppTheme.success)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
            }

            PlainSectionHeader(title: "Style")

            PlainCard {
                ForEach(DictationStyle.allCases) { style in
                    if style != DictationStyle.allCases.first {
                        PlainDivider()
                    }
                    let isSelected = viewModel.config.style == style
                    let linkedDictionaries = viewModel.config.linkedDictionaries(for: style)
                    Button {
                        viewModel.selectStyle(style)
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(style.displayName)
                                        .font(.body)
                                        .lineLimit(1)
                                        .layoutPriority(1)
                                        .foregroundStyle(AppTheme.textBase)
                                    if !linkedDictionaries.isEmpty {
                                        HStack(spacing: 4) {
                                            Image(systemName: "text.book.closed")
                                                .font(.system(size: 10, weight: .medium))
                                            Text(linkedDictionaries.map(\.name).joined(separator: ", "))
                                                .font(.caption2.weight(.medium))
                                                .lineLimit(1)
                                        }
                                        .foregroundStyle(AppTheme.textMuted)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(AppTheme.layer02, in: Capsule())
                                    }
                                }
                                Text(style.subtitle)
                                    .font(.footnote)
                                    .foregroundStyle(AppTheme.textMuted)
                            }
                            Spacer(minLength: 8)
                            if isSelected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(AppTheme.textBase)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }

            PlainSectionHeader(title: "Custom Instructions")

            PlainCard {
                VStack(alignment: .leading, spacing: 8) {
                    TextField(
                        "",
                        text: $viewModel.config.customInstructions,
                        prompt: Text("Optional extra cleanup rules (e.g. \"use bullet points for lists\")")
                            .foregroundStyle(AppTheme.textFaint),
                        axis: .vertical
                    )
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.textBase)
                    .lineLimit(3...6)
                    .accessibilityLabel("Custom instructions")

                    if !viewModel.config.customInstructions.isEmpty {
                        HStack {
                            Spacer()
                            Button("Clear") {
                                viewModel.clearCustomInstructions()
                            }
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(AppTheme.textMuted)
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(16)
            }
        }
        .onAppear {
            viewModel.refreshLiveState()
            localModels.refreshStatus()
            if viewModel.config.transcriptionEngine == .appleSpeech {
                let code = DictationLanguage.resolved(from: viewModel.config.language).rawValue
                localModels.refreshAppleSpeechStatus(languageCode: code)
            }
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
            viewModel.flushPendingConfigSave()
        }
        .confirmationDialog(
            "Remove Cohere Transcribe 2.0 Nano?",
            isPresented: $showRemoveModelConfirmation,
            titleVisibility: .visible
        ) {
            Button("Remove Model", role: .destructive) {
                localModels.removeModel()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Frees ~440 MB of storage. The keyboard will use Apple Speech until you download it again.")
        }
    }

    private var cohereNanoRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Cohere Transcribe 2.0 Nano")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AppTheme.textBase)
                    Text(cohereNanoStatusSubtitle)
                        .font(.footnote)
                        .foregroundStyle(AppTheme.textMuted)
                }

                Spacer(minLength: 8)

                switch localModels.state {
                case .notInstalled, .failed:
                    Button {
                        localModels.startDownload()
                    } label: {
                        Text("Download")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(AppTheme.textContrast)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(AppTheme.bgContrast, in: Capsule())
                    }
                    .buttonStyle(.plain)

                case .downloading:
                    Button {
                        localModels.cancelDownload()
                    } label: {
                        Text("Cancel")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(AppTheme.danger)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(AppTheme.dangerSurface, in: Capsule())
                    }
                    .buttonStyle(.plain)

                case .preparing, .warmingNeuralEngine:
                    ProgressView()
                        .controlSize(.small)

                case .ready:
                    Button {
                        showRemoveModelConfirmation = true
                    } label: {
                        Text("Remove")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(AppTheme.danger)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(AppTheme.layer02, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            if case .downloading(let received, let total) = localModels.state, total > 0 {
                ProgressView(value: min(1.0, Double(received) / Double(total)))
                    .tint(AppTheme.bgContrast)
            }

            if case .failed(let message) = localModels.state {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(AppTheme.danger)
            }

            if localModels.isInstalled && localModels.wasKeyboardLoadInterrupted {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Paused in keyboard after a recent memory limit. Using Apple Speech for now.")
                            .font(.footnote)
                            .foregroundStyle(AppTheme.warning)
                        if let detail = localModels.keyboardLoadDiagnostic, !detail.isEmpty {
                            Text(detail)
                                .font(.caption)
                                .foregroundStyle(AppTheme.textFaint)
                        }
                    }
                    Spacer(minLength: 6)
                    Button {
                        localModels.resetKeyboardCrashGuard()
                    } label: {
                        Text("Retry")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(AppTheme.textBase)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(AppTheme.layer02, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            if !localModels.isKeyboardHardwareEligible {
                Text("Keyboard Neural Engine runtime requires an 8 GB+ iPhone. This device automatically falls back to Apple Speech in the keyboard.")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.warning)
            }
        }
        .padding(16)
    }

    private var cohereNanoStatusSubtitle: String {
        switch localModels.state {
        case .notInstalled:
            return "\(localModels.downloadSizeFormatted) download · English & Spanish · Neural Engine"
        case .downloading(let received, let total):
            let got = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
            let exp = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
            return "Downloading \(got) of \(exp)…"
        case .preparing:
            return "Verifying SHA-256 & compiling Core ML…"
        case .warmingNeuralEngine:
            return "Optimizing for Apple Neural Engine (one-time)…"
        case .ready(let bytesOnDisk, let aneWarmed):
            let size = ByteCountFormatter.string(fromByteCount: max(bytesOnDisk, CohereNanoModelStore.release.bytes), countStyle: .file)
            if !localModels.isKeyboardHardwareEligible {
                return "Installed (\(size) · falls back to Apple Speech in keyboard)"
            }
            return aneWarmed
                ? "Ready in keyboard (\(size) · ANE ready)"
                : "Installed (\(size))"
        case .failed:
            return "Install failed · tap Download to retry"
        }
    }

    private var appleSpeechRow: some View {
        let selectedLanguage = DictationLanguage.resolved(from: viewModel.config.language)
        let activeLanguageCode = selectedLanguage.rawValue

        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Apple Speech")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.textBase)
                switch localModels.appleSpeechStatus {
                case .checking(let code) where code == activeLanguageCode:
                    Text("Checking on-device asset…")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.textMuted)
                case .ready(let code) where code == activeLanguageCode:
                    Text("On-device asset ready (\(selectedLanguage.displayName))")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.textMuted)
                case .downloading(let code) where code == activeLanguageCode:
                    Text("Downloading \(selectedLanguage.displayName) asset…")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.textMuted)
                case .unsupported(let code) where code == activeLanguageCode:
                    Text("\(selectedLanguage.displayName) isn't supported on this device")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.warning)
                case .failed(let code, let message) where code == activeLanguageCode:
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(AppTheme.danger)
                default:
                    Text("Download \(selectedLanguage.displayName) voice asset")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.textMuted)
                }
            }

            Spacer(minLength: 8)

            switch localModels.appleSpeechStatus {
            case .checking(let code) where code == activeLanguageCode,
                 .downloading(let code) where code == activeLanguageCode:
                ProgressView()
                    .controlSize(.small)

            case .ready(let code) where code == activeLanguageCode:
                HStack(spacing: 5) {
                    PlainStatusDot(color: AppTheme.success, size: 6)
                    Text("Ready")
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.success)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(AppTheme.layer02, in: Capsule())

            case .unsupported(let code) where code == activeLanguageCode:
                EmptyView()

            case .failed(let code, _) where code == activeLanguageCode:
                Button {
                    Task {
                        if await localModels.prepareAppleSpeech(languageCode: activeLanguageCode) {
                            viewModel.showToast("Apple Speech ready")
                        }
                    }
                } label: {
                    Text("Retry")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(AppTheme.textBase)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(AppTheme.layer02, in: Capsule())
                }
                .buttonStyle(.plain)

            default:
                Button {
                    Task {
                        if await localModels.prepareAppleSpeech(languageCode: activeLanguageCode) {
                            viewModel.showToast("Apple Speech ready")
                        }
                    }
                } label: {
                    Text("Download")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(AppTheme.textContrast)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(AppTheme.bgContrast, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
    }
}

// MARK: - Cleanup Model Page

struct APIKeysAndCleanupPage: View {
    @Bindable var viewModel: AppViewModel

    var body: some View {
        PlainPageScaffold(title: "Cleanup") {
            PlainSectionHeader(title: "Cleanup Model")

            PlainCard {
                HStack(spacing: 12) {
                    Text("Provider")
                        .foregroundStyle(AppTheme.textBase)
                    Spacer(minLength: 12)
                    Menu {
                        ForEach(CleanupProvider.allCases) { provider in
                            Button {
                                viewModel.selectProvider(provider)
                            } label: {
                                if viewModel.config.provider == provider {
                                    Label(provider.displayName, systemImage: "checkmark")
                                } else {
                                    Text(provider.displayName)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(viewModel.config.provider.displayName)
                                .font(.body)
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(AppTheme.textMuted)
                    }
                    .accessibilityLabel("Provider: \(viewModel.config.provider.displayName)")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                if viewModel.config.provider == .applePrivateCloud {
                    PlainDivider()

                    HStack(spacing: 10) {
                        PlainStatusDot(
                            color: viewModel.pccAvailability.isAvailable ? AppTheme.success : AppTheme.warning,
                            size: 8
                        )
                        Text(viewModel.pccAvailability.shortStatus)
                            .font(.subheadline)
                            .foregroundStyle(viewModel.pccAvailability.isAvailable ? AppTheme.textMuted : AppTheme.warning)
                        Spacer()
                        Text("Built-in")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(AppTheme.textMuted)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(AppTheme.layer02, in: Capsule())
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                } else if viewModel.config.provider == .appleIntelligence {
                    PlainDivider()

                    HStack(spacing: 10) {
                        PlainStatusDot(
                            color: viewModel.appleAvailability.isAvailable ? AppTheme.success : AppTheme.warning,
                            size: 8
                        )
                        Text(viewModel.appleAvailability.shortStatus)
                            .font(.subheadline)
                            .foregroundStyle(viewModel.appleAvailability.isAvailable ? AppTheme.textMuted : AppTheme.warning)
                        Spacer()
                        Text("Built-in")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(AppTheme.textMuted)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(AppTheme.layer02, in: Capsule())
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                } else {
                    PlainDivider()

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Model ID")
                            .font(.footnote)
                            .foregroundStyle(AppTheme.textMuted)

                        TextField(
                            "",
                            text: $viewModel.config.model,
                            prompt: Text(viewModel.config.provider.defaultModel).foregroundStyle(AppTheme.textFaint)
                        )
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(AppTheme.textBase)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityLabel("Model ID")

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(ModelPreset.presets(for: viewModel.config.provider)) { preset in
                                    let isSelected = viewModel.config.model == preset.modelID
                                    Button {
                                        viewModel.applyPreset(preset)
                                    } label: {
                                        Text(preset.modelID)
                                            .font(.caption.monospaced().weight(isSelected ? .semibold : .regular))
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 6)
                                            .background(
                                                isSelected ? AppTheme.bgContrast : AppTheme.layer02,
                                                in: Capsule()
                                            )
                                            .foregroundStyle(isSelected ? AppTheme.textContrast : AppTheme.textBase)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                                }
                            }
                        }
                    }
                    .padding(16)

                    if viewModel.config.provider == .openAI {
                        PlainDivider()
                        HStack(spacing: 12) {
                            Text("OpenAI Service Tier")
                                .foregroundStyle(AppTheme.textBase)
                            Spacer(minLength: 12)
                            Menu {
                                ForEach(OpenAIServiceTier.allCases) { tier in
                                    Button {
                                        viewModel.config.openAIServiceTier = tier
                                    } label: {
                                        if viewModel.config.openAIServiceTier == tier {
                                            Label(tier.displayName, systemImage: "checkmark")
                                        } else {
                                            Text(tier.displayName)
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Text(viewModel.config.openAIServiceTier.displayName)
                                        .font(.body)
                                        .lineLimit(1)
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.system(size: 11, weight: .semibold))
                                }
                                .foregroundStyle(AppTheme.textMuted)
                            }
                            .accessibilityLabel("OpenAI Service Tier: \(viewModel.config.openAIServiceTier.displayName)")
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    }

                    if viewModel.config.provider == .openAI || viewModel.config.provider == .anthropic {
                        PlainDivider()
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Reasoning Effort")
                                .font(.footnote)
                                .foregroundStyle(AppTheme.textMuted)
                            Picker("Reasoning Effort", selection: $viewModel.config.reasoningEffort) {
                                ForEach(ReasoningEffort.allCases) { effort in
                                    Text(effort.displayName).tag(effort)
                                }
                            }
                            .pickerStyle(.segmented)
                        }
                        .padding(16)

                        PlainDivider()
                        Toggle("Prompt Caching", isOn: $viewModel.config.enablePromptCache)
                            .foregroundStyle(AppTheme.textBase)
                            .tint(AppTheme.success)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                    }
                }
            }

            if let warningFooter = cleanupWarningFooter {
                PlainSectionFooter(text: warningFooter)
            }

            if viewModel.config.provider != .appleIntelligence {
                PlainSectionHeader(title: "Offline Fallback")

                PlainCard {
                    Toggle("Fallback to Apple On-Device", isOn: $viewModel.config.fallbackToAppleOnDeviceCleanup)
                        .foregroundStyle(AppTheme.textBase)
                        .tint(AppTheme.success)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)

                    if viewModel.config.fallbackToAppleOnDeviceCleanup && !viewModel.appleAvailability.isAvailable {
                        PlainDivider()
                        HStack(spacing: 8) {
                            PlainStatusDot(color: AppTheme.warning, size: 7)
                            Text("Apple On-Device unavailable: \(viewModel.appleAvailability.shortStatus)")
                                .font(.footnote)
                                .foregroundStyle(AppTheme.warning)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                    }
                }
            }

            if viewModel.config.provider.requiresAPIKey {
                PlainSectionHeader(title: "API Key")

                PlainCard {
                    switch viewModel.config.provider {
                    case .openAI:
                        PlainAPIKeyRow(
                            title: "OpenAI",
                            placeholder: "sk-…",
                            text: $viewModel.keys.openAI,
                            isSaved: viewModel.isKeySaved(viewModel.keys.openAI, comparedTo: viewModel.savedKeysSnapshot.openAI)
                        )
                    case .anthropic:
                        PlainAPIKeyRow(
                            title: "Anthropic",
                            placeholder: "sk-ant-…",
                            text: $viewModel.keys.anthropic,
                            isSaved: viewModel.isKeySaved(viewModel.keys.anthropic, comparedTo: viewModel.savedKeysSnapshot.anthropic)
                        )
                    case .gemini:
                        PlainAPIKeyRow(
                            title: "Google Gemini",
                            placeholder: "AIza…",
                            text: $viewModel.keys.gemini,
                            isSaved: viewModel.isKeySaved(viewModel.keys.gemini, comparedTo: viewModel.savedKeysSnapshot.gemini)
                        )
                    case .applePrivateCloud, .appleIntelligence:
                        EmptyView()
                    }

                    if let error = viewModel.keychainSaveError {
                        PlainDivider()
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                            Text(error)
                        }
                        .font(.footnote)
                        .foregroundStyle(AppTheme.danger)
                        .padding(16)
                    }

                    PlainDivider()

                    VStack(alignment: .leading, spacing: 10) {
                        Button {
                            Task {
                                await viewModel.testConnections()
                            }
                        } label: {
                            HStack(spacing: 8) {
                                if viewModel.isTestingConnections {
                                    ProgressView()
                                        .controlSize(.small)
                                    Text("Testing connection…")
                                } else {
                                    Image(systemName: "antenna.radiowaves.left.and.right")
                                    Text("Test API Key")
                                }
                            }
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(viewModel.areKeysConfigured ? AppTheme.textBase : AppTheme.textFaint)
                            .frame(maxWidth: .infinity)
                            .frame(height: 38)
                            .background(AppTheme.layer02, in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(viewModel.isTestingConnections || !viewModel.areKeysConfigured)

                        if let result = viewModel.cleanupCheckResult {
                            PlainConnectionBadge(name: viewModel.config.provider.displayName, result: result)
                        }
                    }
                    .padding(16)
                }
            }
        }
        .onAppear {
            viewModel.refreshLiveState()
        }
        .onChange(of: viewModel.keys) { _, _ in
            viewModel.scheduleSaveKeys()
        }
        .onChange(of: viewModel.config) { _, _ in
            viewModel.scheduleSaveConfig()
        }
        .onDisappear {
            viewModel.flushPendingKeySave()
            viewModel.flushPendingConfigSave()
            viewModel.cancelConnectionTest()
        }
    }

    private var cleanupWarningFooter: String? {
        if viewModel.config.provider == .applePrivateCloud {
            switch viewModel.pccAvailability {
            case .available(let approaching) where !approaching:
                return nil
            default:
                return viewModel.pccAvailability.detailMessage(
                    fallbackToOnDevice: viewModel.config.fallbackToAppleOnDeviceCleanup
                )
            }
        }
        if viewModel.config.provider == .appleIntelligence, !viewModel.appleAvailability.isAvailable {
            return viewModel.appleAvailability.detailMessage
        }
        return nil
    }
}

// MARK: - History & Privacy Page

struct HistoryAndPrivacyPage: View {
    @Bindable var viewModel: AppViewModel
    @State private var selectedItem: DictationHistoryItem?
    @State private var showClearConfirmation = false

    var body: some View {
        PlainPageScaffold(title: "History & Privacy") {
            PlainSectionHeader(title: "Capture & Privacy")

            PlainCard {
                Toggle("Voice Isolation", isOn: $viewModel.config.voiceIsolation)
                    .foregroundStyle(AppTheme.textBase)
                    .tint(AppTheme.success)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)

                PlainDivider()

                Toggle("Haptics", isOn: $viewModel.config.hapticsEnabled)
                    .foregroundStyle(AppTheme.textBase)
                    .tint(AppTheme.success)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)

                PlainDivider()

                Toggle("Save Dictation History", isOn: $viewModel.config.saveHistory)
                    .foregroundStyle(AppTheme.textBase)
                    .tint(AppTheme.success)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
            }

            HStack {
                PlainSectionHeader(title: "Recent Recordings")
                Spacer()
                if !viewModel.history.isEmpty {
                    Button("Clear all") {
                        showClearConfirmation = true
                    }
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(AppTheme.danger)
                    .padding(.trailing, 16)
                    .padding(.top, 10)
                    .buttonStyle(.plain)
                }
            }

            if viewModel.history.isEmpty {
                PlainCard {
                    Text("No recordings yet.")
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.textMuted)
                        .padding(16)
                }
            } else {
                PlainCard {
                    ForEach(viewModel.history) { item in
                        if item.id != viewModel.history.first?.id {
                            PlainDivider()
                        }
                        Button {
                            selectedItem = item
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(item.cleanedText)
                                    .font(.subheadline)
                                    .foregroundStyle(AppTheme.textBase)
                                    .lineLimit(3)
                                    .multilineTextAlignment(.leading)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(Self.modelSummary(for: item))
                                        .font(.caption)
                                        .lineLimit(1)
                                        .foregroundStyle(AppTheme.textMuted)

                                    HStack(spacing: 8) {
                                        Text(item.createdAt, style: .relative)
                                        Text("·")
                                        Text("\(item.transcriptionMs + item.cleanupMs) ms")
                                            .monospacedDigit()
                                        if let cached = item.cachedInputTokens, cached > 0 {
                                            Text("·")
                                            Text("\(cached) cached")
                                                .monospacedDigit()
                                        }
                                    }
                                    .font(.caption)
                                    .lineLimit(1)
                                    .foregroundStyle(AppTheme.textFaint)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .onAppear {
            viewModel.refreshHistory()
        }
        .onChange(of: viewModel.config) { _, _ in
            viewModel.saveConfig()
        }
        .sheet(item: $selectedItem) { item in
            HistoryDetailSheet(
                item: item,
                onCopyCleaned: { UIPasteboard.general.string = item.cleanedText },
                onCopyRaw: { UIPasteboard.general.string = item.rawTranscript },
                onDelete: {
                    viewModel.deleteHistoryItem(item)
                    selectedItem = nil
                }
            )
            .preferredColorScheme(.dark)
            .tint(AppTheme.textBase)
        }
        .confirmationDialog("Clear Recording History?", isPresented: $showClearConfirmation, titleVisibility: .visible) {
            Button("Clear All", role: .destructive) {
                viewModel.clearHistory()
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private static func modelSummary(for item: DictationHistoryItem) -> String {
        if let engine = item.transcriptionEngine {
            return "\(engine.shortName) → \(item.model)"
        }
        return item.model
    }
}

// MARK: - Shared Plain Components

private struct PlainAPIKeyRow: View {
    let title: String
    let placeholder: String
    @Binding var text: String
    let isSaved: Bool

    @State private var isRevealed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.textBase)

                Spacer()

                if isSaved {
                    HStack(spacing: 4) {
                        PlainStatusDot(color: AppTheme.success, size: 6)
                        Text("Saved")
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AppTheme.success)
                }
            }

            HStack(spacing: 8) {
                Group {
                    if isRevealed {
                        TextField("", text: $text, prompt: Text(placeholder).foregroundStyle(AppTheme.textFaint))
                    } else {
                        SecureField("", text: $text, prompt: Text(placeholder).foregroundStyle(AppTheme.textFaint))
                    }
                }
                .font(.system(.subheadline, design: .monospaced))
                .foregroundStyle(AppTheme.textBase)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityLabel("\(title) API key")

                Button {
                    isRevealed.toggle()
                } label: {
                    Image(systemName: isRevealed ? "eye.slash" : "eye")
                        .font(.system(size: 14))
                        .foregroundStyle(AppTheme.textMuted)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isRevealed ? "Hide \(title) API key" : "Show \(title) API key")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

private struct PlainConnectionBadge: View {
    let name: String
    let result: KeyCheckResult

    var body: some View {
        HStack(spacing: 5) {
            PlainStatusDot(color: result.isValid ? AppTheme.success : AppTheme.danger, size: 6)
            Text(result.isValid ? "\(name) OK" : "\(name): \(result.detail)")
                .font(.caption)
                .foregroundStyle(result.isValid ? AppTheme.textMuted : AppTheme.danger)
                .lineLimit(2)
        }
    }
}

private struct HistoryDetailSheet: View {
    private enum CopiedKind: Equatable {
        case cleaned
        case raw
    }

    let item: DictationHistoryItem
    let onCopyCleaned: () -> Void
    let onCopyRaw: () -> Void
    let onDelete: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var copiedKind: CopiedKind?
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            PlainPageScaffold(title: "Recording") {
                PlainSectionHeader(title: "Cleaned")
                PlainCard {
                    Text(item.cleanedText)
                        .font(.body)
                        .foregroundStyle(AppTheme.textBase)
                        .textSelection(.enabled)
                        .padding(16)
                }

                PlainSectionHeader(title: "Raw Transcript")
                PlainCard {
                    Text(item.rawTranscript)
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.textMuted)
                        .textSelection(.enabled)
                        .padding(16)
                }

                PlainSectionHeader(title: "Details")
                PlainCard {
                    VStack(spacing: 8) {
                        if let engine = item.transcriptionEngine {
                            metricRow("Dictation model", engine.shortName)
                        }
                        metricRow("Cleanup model", item.model)
                        metricRow("Transcription", "\(item.transcriptionMs) ms")
                        metricRow("Cleanup", "\(item.cleanupMs) ms")
                        if let cached = item.cachedInputTokens, cached > 0 {
                            metricRow("Cached tokens", "\(cached)")
                        }
                    }
                    .padding(16)
                }

                Button {
                    onCopyCleaned()
                    flashCopied(.cleaned)
                } label: {
                    PlainPrimaryButtonLabel(
                        title: copiedKind == .cleaned ? "Copied Cleaned Text" : "Copy Cleaned Text",
                        icon: copiedKind == .cleaned ? "checkmark" : "doc.on.doc"
                    )
                }
                .buttonStyle(.plain)
                .padding(.top, 4)

                HStack(spacing: 12) {
                    Button {
                        onCopyRaw()
                        flashCopied(.raw)
                    } label: {
                        HStack(spacing: 6) {
                            if copiedKind == .raw {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            Text(copiedKind == .raw ? "Copied raw" : "Copy raw")
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AppTheme.textBase)
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                        .background(AppTheme.layer01, in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        onDelete()
                    } label: {
                        Text("Delete")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(AppTheme.danger)
                            .frame(maxWidth: .infinity)
                            .frame(height: 40)
                            .background(AppTheme.dangerSurface, in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onDisappear {
                resetTask?.cancel()
                resetTask = nil
            }
        }
    }

    private func flashCopied(_ kind: CopiedKind) {
        resetTask?.cancel()
        copiedKind = kind
        AccessibilityNotification.Announcement(kind == .cleaned ? "Copied cleaned text" : "Copied raw transcript").post()
        resetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            copiedKind = nil
        }
    }

    private func metricRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(AppTheme.textMuted)
            Spacer()
            Text(value)
                .font(.system(.subheadline, design: .monospaced))
                .foregroundStyle(AppTheme.textBase)
        }
    }
}
