import ClearDictationKit
import SwiftUI

// MARK: - Unified Settings Page (Speech, Cleanup, Style, Keyboard)

struct SettingsPage: View {
    @Bindable var viewModel: AppViewModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var localModels = CohereNanoDownloadManager.shared
    @State private var showRemoveModelConfirmation = false

    private var speechEngineBinding: Binding<TranscriptionEngine> {
        Binding(
            get: { viewModel.config.transcriptionEngine },
            set: { viewModel.selectTranscriptionEngine($0) }
        )
    }

    private var languageBinding: Binding<DictationLanguage> {
        Binding(
            get: { DictationLanguage.resolved(from: viewModel.config.language) },
            set: { viewModel.config.language = $0.rawValue }
        )
    }

    var body: some View {
        PlainPageScaffold(title: "Settings") {
            PlainSectionHeader(title: "On-Device Speech")

            PlainCard {
                adaptivePickerRow(title: "Speech Model") {
                    Menu {
                        Picker("Speech Model", selection: speechEngineBinding) {
                            ForEach(TranscriptionEngine.allCases) { engine in
                                Text(engine.shortName).tag(engine)
                            }
                        }
                    } label: {
                        menuPickerLabel(viewModel.config.transcriptionEngine.shortName)
                    }
                    .accessibilityLabel("Speech Model")
                    .accessibilityValue(viewModel.config.transcriptionEngine.shortName)
                }

                PlainDivider()

                adaptivePickerRow(title: "Language") {
                    let currentLanguage = DictationLanguage.resolved(from: viewModel.config.language)
                    Menu {
                        Picker("Language", selection: languageBinding) {
                            ForEach(DictationLanguage.allCases) { language in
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

                if viewModel.config.transcriptionEngine == .cohereNano {
                    cohereNanoRow
                } else {
                    appleSpeechRow
                }
            }

            PlainSectionHeader(title: "Cleanup")

            PlainCard {
                ForEach(CleanupProvider.allCases) { provider in
                    if provider != CleanupProvider.allCases.first {
                        PlainDivider()
                    }
                    let isSelected = viewModel.config.provider == provider
                    let status = statusInfo(for: provider)
                    Button {
                        viewModel.selectProvider(provider)
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                providerTitleHeader(provider: provider, isUnsupported: status.isUnsupportedHardware)

                                Text(provider.subtitle)
                                    .font(.footnote)
                                    .foregroundStyle(AppTheme.textMuted)

                                HStack(spacing: 6) {
                                    PlainStatusDot(
                                        color: status.dotColor,
                                        size: 6
                                    )
                                    Text(status.label)
                                        .font(.caption)
                                        .foregroundStyle(status.textColor)
                                }
                                .padding(.top, 2)
                            }

                            Spacer(minLength: 8)

                            if isSelected {
                                Image(systemName: "checkmark")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(AppTheme.textBase)
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PlainRowButtonStyle())
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }

                if viewModel.config.provider == .applePrivateCloud
                    && viewModel.isAppleCleanupSupported
                    && viewModel.appleAvailability != .deviceNotEligible
                    && viewModel.appleAvailability != .unsupportedPlatform
                {
                    PlainDivider()

                    Toggle("On-Device Offline Fallback", isOn: $viewModel.config.fallbackToAppleOnDeviceCleanup)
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

            if let footerText = cleanupFooterText {
                PlainSectionFooter(text: footerText)
            }

            if viewModel.config.provider != .off {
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
                                    styleTitleHeader(style: style, linkedDictionaries: linkedDictionaries)
                                    Text(style.subtitle)
                                        .font(.footnote)
                                        .foregroundStyle(AppTheme.textMuted)
                                }
                                Spacer(minLength: 8)
                                if isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(AppTheme.textBase)
                                        .accessibilityHidden(true)
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PlainRowButtonStyle())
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
                                Button {
                                    viewModel.clearCustomInstructions()
                                } label: {
                                    Text("Clear")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(AppTheme.textMuted)
                                        .padding(.horizontal, 8)
                                        .frame(minWidth: 44, minHeight: 44)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(PlainActionButtonStyle())
                            }
                        }
                    }
                    .padding(16)
                }

                if !viewModel.isAppleCleanupSupported {
                    PlainSectionFooter(
                        text: "Style presets and custom instructions apply when AI cleanup is available on an Apple Intelligence–compatible iPhone."
                    )
                }
            }

            PlainSectionHeader(title: "Keyboard")

            PlainCard {
                Toggle("Auto-Start on Keyboard Open", isOn: $viewModel.config.autoStartOnOpen)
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
            }

            PlainSectionHeader(title: "About")

            PlainCard {
                Button {
                    viewModel.isOnboardingPresented = true
                } label: {
                    PlainLinkRow(
                        title: "Setup Checklist",
                        icon: "checklist"
                    )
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
        .alert(
            "Remove Cohere Transcribe 2.0 Nano?",
            isPresented: $showRemoveModelConfirmation
        ) {
            Button("Remove Model", role: .destructive) {
                localModels.removeModel()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Frees ~440 MB of storage. The keyboard will use Apple Speech until you download it again.")
        }
    }

    // MARK: - Adaptive Row Builders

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

    @ViewBuilder
    private func providerTitleHeader(provider: CleanupProvider, isUnsupported: Bool) -> some View {
        let badge = Group {
            if provider == .applePrivateCloud && !isUnsupported {
                Text("Recommended")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(AppTheme.textMuted)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(AppTheme.layer02, in: Capsule())
            }
        }

        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                Text(provider.displayName)
                    .font(.body)
                    .foregroundStyle(AppTheme.textBase)
                badge
            }
        } else {
            HStack(spacing: 6) {
                Text(provider.displayName)
                    .font(.body)
                    .lineLimit(1)
                    .layoutPriority(1)
                    .foregroundStyle(AppTheme.textBase)
                badge
            }
        }
    }

    @ViewBuilder
    private func styleTitleHeader(style: DictationStyle, linkedDictionaries: [CustomDictionary]) -> some View {
        let badge = Group {
            if !linkedDictionaries.isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: "text.book.closed")
                        .font(.caption2.weight(.medium))
                        .accessibilityHidden(true)
                    Text(linkedDictionaries.map(\.name).joined(separator: ", "))
                        .font(.caption2.weight(.medium))
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                }
                .foregroundStyle(AppTheme.textMuted)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(AppTheme.layer02, in: Capsule())
            }
        }

        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                Text(style.displayName)
                    .font(.body)
                    .foregroundStyle(AppTheme.textBase)
                badge
            }
        } else {
            HStack(spacing: 6) {
                Text(style.displayName)
                    .font(.body)
                    .lineLimit(1)
                    .layoutPriority(1)
                    .foregroundStyle(AppTheme.textBase)
                badge
            }
        }
    }

    private var cohereNanoRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            let info = VStack(alignment: .leading, spacing: 3) {
                Text("Cohere Transcribe 2.0 Nano")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.textBase)
                Text(cohereNanoStatusSubtitle)
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textMuted)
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
                    .tint(AppTheme.bgContrast)
            }

            if case .failed(let message) = localModels.state {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(AppTheme.danger)
            }

            if localModels.isInstalled && localModels.wasKeyboardLoadInterrupted {
                let interruptedInfo = VStack(alignment: .leading, spacing: 2) {
                    Text("Paused in keyboard after a recent memory limit. Using Apple Speech for now.")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.warning)
                    if let detail = localModels.keyboardLoadDiagnostic, !detail.isEmpty {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(AppTheme.textFaint)
                    }
                }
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
            }

            if !localModels.isKeyboardHardwareEligible {
                Text("Cohere Nano requires an 8 GB+ iPhone. This iPhone automatically uses Apple Speech in the keyboard.")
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
            if localModels.isKeyboardHardwareEligible {
                HStack(spacing: 8) {
                    if case .failed = localModels.state, localModels.hasPartialDownload {
                        Button {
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
                    Button {
                        localModels.startDownload()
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

        case .downloading:
            Button {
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
            Button {
                showRemoveModelConfirmation = true
            } label: {
                Text("Remove")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(AppTheme.danger)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(AppTheme.layer02, in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PlainActionButtonStyle())
        }
    }

    private var cohereNanoStatusSubtitle: String {
        switch localModels.state {
        case .notInstalled:
            return "\(localModels.downloadSizeFormatted) download · English & Spanish · On-device"
        case .downloading(let received, let total):
            let got = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
            let exp = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
            return "Downloading \(got) of \(exp)…"
        case .preparing:
            return "Preparing speech model…"
        case .warmingNeuralEngine:
            return "Optimizing for this iPhone (one-time)…"
        case .ready(let bytesOnDisk, let aneWarmed):
            let size = ByteCountFormatter.string(fromByteCount: max(bytesOnDisk, CohereNanoModelStore.release.bytes), countStyle: .file)
            if !localModels.isKeyboardHardwareEligible {
                return "Installed (\(size) · uses Apple Speech in keyboard)"
            }
            return aneWarmed
                ? "Ready on device (\(size))"
                : "Installed (\(size))"
        case .failed:
            return "Install failed · Tap Download to retry"
        }
    }

    private var appleSpeechRow: some View {
        let selectedLanguage = DictationLanguage.resolved(from: viewModel.config.language)
        let activeLanguageCode = selectedLanguage.rawValue
        let speechStatus = localModels.appleSpeechStatus(for: activeLanguageCode)

        let info = VStack(alignment: .leading, spacing: 3) {
            Text("Apple Speech")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(AppTheme.textBase)
            switch speechStatus {
            case .checking:
                Text("Checking on-device voice pack…")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textMuted)
            case .ready:
                Text("On-device voice pack ready (\(selectedLanguage.displayName))")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textMuted)
            case .downloading:
                Text("Downloading \(selectedLanguage.displayName) voice pack…")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textMuted)
            case .unsupported:
                Text("\(selectedLanguage.displayName) isn't supported on this iPhone")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.warning)
            case .failed(_, let message):
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(AppTheme.danger)
            case .needsDownload:
                Text("Download \(selectedLanguage.displayName) voice pack")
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
                HStack(spacing: 5) {
                    PlainStatusDot(color: AppTheme.success, size: 6)
                    Text("Ready")
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.success)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(AppTheme.layer02, in: Capsule())

            case .unsupported:
                EmptyView()

            case .failed:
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
                            viewModel.showToast("Apple Speech ready")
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

    private struct ProviderStatusDisplay {
        let isAvailable: Bool
        let isUnsupportedHardware: Bool
        let label: String

        var dotColor: Color {
            if isAvailable { return AppTheme.success }
            return isUnsupportedHardware ? AppTheme.textFaint : AppTheme.warning
        }

        var textColor: Color {
            if isAvailable || isUnsupportedHardware { return AppTheme.textFaint }
            return AppTheme.warning
        }
    }

    private func statusInfo(for provider: CleanupProvider) -> ProviderStatusDisplay {
        switch provider {
        case .applePrivateCloud:
            let unsupported = viewModel.pccAvailability == .deviceNotEligible
                || viewModel.pccAvailability == .requiresIOS27
            return ProviderStatusDisplay(
                isAvailable: viewModel.pccAvailability.isAvailable,
                isUnsupportedHardware: unsupported,
                label: viewModel.pccAvailability.shortStatus
            )
        case .appleIntelligence:
            let unsupported = viewModel.appleAvailability == .deviceNotEligible
                || viewModel.appleAvailability == .unsupportedPlatform
            return ProviderStatusDisplay(
                isAvailable: viewModel.appleAvailability.isAvailable,
                isUnsupportedHardware: unsupported,
                label: viewModel.appleAvailability.shortStatus
            )
        case .off:
            return ProviderStatusDisplay(
                isAvailable: true,
                isUnsupportedHardware: false,
                label: "Always ready · 100% offline"
            )
        }
    }

    private var cleanupFooterText: String? {
        let contextNote = "Reads a short snippet around your cursor to match punctuation and names. Skips passwords, codes, and payment fields."
        switch viewModel.config.provider {
        case .applePrivateCloud:
            switch viewModel.pccAvailability {
            case .available(let approaching) where !approaching:
                return contextNote
            default:
                let warning = viewModel.pccAvailability.detailMessage(
                    fallbackToOnDevice: viewModel.config.fallbackToAppleOnDeviceCleanup
                )
                return "\(warning) \(contextNote)"
            }
        case .appleIntelligence:
            if viewModel.appleAvailability.isAvailable {
                return contextNote
            }
            return "\(viewModel.appleAvailability.detailMessage) \(contextNote)"
        case .off:
            return "Style presets, custom instructions, voice snippets, and Cohere Nano dictionary cleanup are skipped while Cleanup is Off."
        }
    }
}

// MARK: - History Page

struct HistoryPage: View {
    @Bindable var viewModel: AppViewModel
    @State private var searchText = ""
    @State private var showClearConfirmation = false

    private var filteredHistory: [DictationHistoryItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return viewModel.history }
        return viewModel.history.filter { item in
            item.cleanedText.localizedCaseInsensitiveContains(query)
                || item.rawTranscript.localizedCaseInsensitiveContains(query)
                || item.model.localizedCaseInsensitiveContains(query)
                || (item.transcriptionEngine?.shortName.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    var body: some View {
        let recordings = filteredHistory

        List {
            Section {
                Toggle("Save Dictation History", isOn: $viewModel.config.saveHistory)
                    .foregroundStyle(AppTheme.textBase)
                    .tint(AppTheme.success)
            }
            .listRowBackground(AppTheme.bgBase)

            Section {
                if recordings.isEmpty {
                    emptyStateRow
                } else {
                    ForEach(recordings) { item in
                        NavigationLink(value: AppRoute.historyDetail(item.id)) {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(item.cleanedText)
                                    .font(.subheadline)
                                    .foregroundStyle(AppTheme.textBase)
                                    .lineLimit(3)
                                    .multilineTextAlignment(.leading)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(Self.modelSummary(for: item))
                                        .font(.caption)
                                        .foregroundStyle(AppTheme.textMuted)

                                    HStack(spacing: 6) {
                                        Text(item.createdAt, style: .relative)
                                        Text("·")
                                        Text("\(item.transcriptionMs + item.cleanupMs) ms")
                                            .monospacedDigit()
                                    }
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.textFaint)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                viewModel.deleteHistoryItem(item)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                        .contextMenu {
                            Button {
                                viewModel.copyToClipboard(item.cleanedText, toast: "Copied cleaned text")
                            } label: {
                                Label("Copy Cleaned Text", systemImage: "doc.on.doc")
                            }
                            Button {
                                viewModel.copyToClipboard(item.rawTranscript, toast: "Copied raw transcript")
                            } label: {
                                Label("Copy Raw Transcript", systemImage: "text.quote")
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
            } header: {
                Text("Recent Recordings")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.textMuted)
                    .textCase(nil)
            }
            .listRowBackground(AppTheme.bgBase)
            .listRowSeparatorTint(AppTheme.borderWeak)
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .background(AppTheme.bgDeep.ignoresSafeArea())
        .navigationTitle("History")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "Search recordings")
        .toolbar {
            if !viewModel.history.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .destructive) {
                        showClearConfirmation = true
                    } label: {
                        Label("Clear All", systemImage: "trash")
                    }
                    .tint(AppTheme.danger)
                }
            }
        }
        .onAppear {
            viewModel.refreshLiveState()
        }
        .onChange(of: viewModel.config) { _, _ in
            viewModel.saveConfig()
        }
        .alert("Clear Recording History?", isPresented: $showClearConfirmation) {
            Button("Clear All", role: .destructive) {
                viewModel.clearHistory()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently deletes all saved dictation recordings on this iPhone.")
        }
    }

    @ViewBuilder
    private var emptyStateRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !viewModel.history.isEmpty {
                Text("No Matching Recordings")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.textBase)
                Text("Try a different search term to find a saved dictation.")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textMuted)
            } else if !viewModel.config.saveHistory {
                Text("History Is Off")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.textBase)
                Text("Turn on Save Dictation History above to keep recent dictations on this iPhone.")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textMuted)
            } else {
                Text("No Recordings Yet")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.textBase)
                Text("Recent dictations appear here so you can copy text or teach new spellings to your dictionary.")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textMuted)

                Button {
                    viewModel.navigationPath.append(.scratchpad)
                } label: {
                    Label("Try Dictating", systemImage: "waveform")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(AppTheme.textContrast)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(AppTheme.bgContrast, in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PlainActionButtonStyle())
            }
        }
        .padding(.vertical, 6)
    }

    private static func modelSummary(for item: DictationHistoryItem) -> String {
        if let engine = item.transcriptionEngine {
            return "\(engine.shortName) → \(item.model)"
        }
        return item.model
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
                customDictionaries: viewModel.config.customDictionaries,
                onCopyCleaned: { UIPasteboard.general.string = item.cleanedText },
                onCopyRaw: { UIPasteboard.general.string = item.rawTranscript },
                onAddToDictionary: { destination, term, rule in
                    viewModel.upsertVocabularyTerm(
                        in: destination,
                        originalTerm: nil,
                        term: term,
                        rule: rule
                    )
                },
                onDelete: {
                    viewModel.deleteHistoryItem(item)
                    dismiss()
                }
            )
        } else {
            PlainPageScaffold(title: "Recording") {
                PlainCard {
                    Text("This recording is no longer available.")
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
        case addedToDictionary
    }

    let item: DictationHistoryItem
    let customDictionaries: [CustomDictionary]
    let onCopyCleaned: () -> Void
    let onCopyRaw: () -> Void
    let onAddToDictionary: (DictionarySelection, String, String) -> Void
    let onDelete: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var copiedKind: CopiedKind?
    @State private var isAddingToDictionary = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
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
                VStack(spacing: 10) {
                    if let engine = item.transcriptionEngine {
                        metricRow("Speech Model", engine.shortName)
                    }
                    metricRow("Cleanup Model", item.model)
                    metricRow("Transcription", "\(item.transcriptionMs) ms")
                    metricRow("Cleanup", "\(item.cleanupMs) ms")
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
            .buttonStyle(PlainActionButtonStyle())
            .padding(.top, 4)

            Button {
                isAddingToDictionary = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: copiedKind == .addedToDictionary ? "checkmark" : "text.book.closed")
                        .font(.subheadline.weight(.semibold))
                    Text(copiedKind == .addedToDictionary ? "Added to Dictionary" : "Add Term to Dictionary")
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

            let secondaryButtons = Group {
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
        .sheet(isPresented: $isAddingToDictionary) {
            HistoryQuickAddDictionarySheet(
                rawTranscript: item.rawTranscript,
                customDictionaries: customDictionaries,
                onSave: { destination, term, rule in
                    onAddToDictionary(destination, term, rule)
                    flashCopied(.addedToDictionary)
                }
            )
            .tint(AppTheme.textBase)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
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
        case .addedToDictionary: "Added term to dictionary"
        }
        AccessibilityNotification.Announcement(announcement).post()
        resetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            copiedKind = nil
        }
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
}

private struct HistoryQuickAddDictionarySheet: View {
    private enum Field {
        case term, rule
    }

    let rawTranscript: String
    let customDictionaries: [CustomDictionary]
    let onSave: (DictionarySelection, String, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedField: Field?
    @State private var destination: DictionarySelection = .general
    @State private var term = ""
    @State private var rule = ""
    @State private var showDiscardConfirmation = false

    private var canSave: Bool {
        !term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasUnsavedChanges: Bool {
        !term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !rule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            PlainPageScaffold(title: "Add to Dictionary") {
                if !rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    PlainSectionHeader(title: "From Raw Transcript")
                    PlainCard {
                        Text(rawTranscript)
                            .font(.footnote)
                            .foregroundStyle(AppTheme.textMuted)
                            .textSelection(.enabled)
                            .lineLimit(4)
                            .padding(14)
                    }
                }

                PlainSectionHeader(title: "Target Spelling")
                PlainCard {
                    TextField(
                        "",
                        text: $term,
                        prompt: Text("e.g. Kirsten, Oso, PostgreSQL").foregroundStyle(AppTheme.textFaint)
                    )
                    .font(.body)
                    .foregroundStyle(AppTheme.textBase)
                    .autocorrectionDisabled()
                    .submitLabel(.next)
                    .focused($focusedField, equals: .term)
                    .onSubmit { focusedField = .rule }
                    .padding(16)
                    .accessibilityLabel("Target spelling")
                }

                PlainSectionHeader(title: "Context / Rule")
                PlainCard {
                    TextField(
                        "",
                        text: $rule,
                        prompt: Text("e.g. Sounds like 'Kristen' — optional").foregroundStyle(AppTheme.textFaint),
                        axis: .vertical
                    )
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.textBase)
                    .lineLimit(2...4)
                    .focused($focusedField, equals: .rule)
                    .padding(16)
                    .accessibilityLabel("Context or rule")
                }

                if !customDictionaries.isEmpty {
                    PlainSectionHeader(title: "Save To")
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            destinationPill(title: "General", isSelected: destination == .general) {
                                destination = .general
                            }
                            ForEach(customDictionaries) { dictionary in
                                let target = DictionarySelection.custom(dictionary.id)
                                destinationPill(title: dictionary.name, isSelected: destination == target) {
                                    destination = target
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .scrollEdgeEffectHidden(true, for: .all)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if hasUnsavedChanges {
                            showDiscardConfirmation = true
                        } else {
                            dismiss()
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        onSave(destination, term, rule)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(!canSave)
                }
            }
            .interactiveDismissDisabled(hasUnsavedChanges)
            .confirmationDialog(
                "Discard unsaved changes?",
                isPresented: $showDiscardConfirmation,
                titleVisibility: .visible
            ) {
                Button("Discard Changes", role: .destructive) {
                    dismiss()
                }
                Button("Keep Editing", role: .cancel) {}
            }
        }
    }

    private func destinationPill(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? AppTheme.textContrast : AppTheme.textBase)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(isSelected ? AppTheme.bgContrast : AppTheme.layer01, in: Capsule())
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlainActionButtonStyle())
        .accessibilityAddTraits(isSelected ? AccessibilityTraits.isSelected : [])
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

    var body: some View {
        PlainPageScaffold(title: "Third-Party Licenses") {
            PlainSectionHeader(title: "Cohere Transcribe 2.0 Nano")

            PlainCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Optional on-device speech recognition weights (CohereLabs/cohere-transcribe-2.0-nano, Apache License 2.0).")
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
        }
    }
}
