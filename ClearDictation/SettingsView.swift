import ClearDictationKit
import SwiftUI

// MARK: - Unified Settings Page (Speech, Cleanup, Style, Keyboard)

struct SettingsPage: View {
    @Bindable var viewModel: AppViewModel
    @State private var localModels = CohereNanoDownloadManager.shared
    @State private var showRemoveModelConfirmation = false

    var body: some View {
        PlainPageScaffold(title: "Settings") {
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
                                HStack(spacing: 6) {
                                    Text(provider.displayName)
                                        .font(.body)
                                        .lineLimit(1)
                                        .layoutPriority(1)
                                        .foregroundStyle(AppTheme.textBase)

                                    if provider == .applePrivateCloud && !status.isUnsupportedHardware {
                                        Text("Recommended")
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(AppTheme.textMuted)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(AppTheme.layer02, in: Capsule())
                                    }
                                }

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

            if let warningFooter = cleanupWarningFooter {
                PlainSectionFooter(text: warningFooter)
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

                if !viewModel.isAppleCleanupSupported {
                    PlainSectionFooter(
                        text: "Style presets and custom instructions apply when AI cleanup is available on an Apple Intelligence–compatible device."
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
                NavigationLink(value: AppRoute.licenses) {
                    PlainLinkRow(
                        title: "Third-Party Licenses",
                        icon: "doc.text"
                    )
                }
                .buttonStyle(.plain)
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
                    if localModels.isKeyboardHardwareEligible {
                        HStack(spacing: 6) {
                            if case .failed = localModels.state, localModels.hasPartialDownload {
                                Button {
                                    localModels.discardPartialDownload()
                                } label: {
                                    Text("Discard")
                                        .font(.footnote.weight(.medium))
                                        .foregroundStyle(AppTheme.danger)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(AppTheme.dangerSurface, in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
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
                        }
                    }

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
                Text("Keyboard Neural Engine runtime requires an 8 GB+ device. This device automatically uses Apple Speech in the keyboard.")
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
        let speechStatus = localModels.appleSpeechStatus(for: activeLanguageCode)

        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Apple Speech")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.textBase)
                switch speechStatus {
                case .checking:
                    Text("Checking on-device asset…")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.textMuted)
                case .ready:
                    Text("On-device asset ready (\(selectedLanguage.displayName))")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.textMuted)
                case .downloading:
                    Text("Downloading \(selectedLanguage.displayName) asset…")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.textMuted)
                case .unsupported:
                    Text("\(selectedLanguage.displayName) isn't supported on this device")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.warning)
                case .failed(_, let message):
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(AppTheme.danger)
                case .needsDownload:
                    Text("Download \(selectedLanguage.displayName) voice asset")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.textMuted)
                }
            }

            Spacer(minLength: 8)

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
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(AppTheme.layer02, in: Capsule())
                }
                .buttonStyle(.plain)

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
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(AppTheme.bgContrast, in: Capsule())
                }
                .buttonStyle(.plain)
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

    private var cleanupWarningFooter: String? {
        switch viewModel.config.provider {
        case .applePrivateCloud:
            switch viewModel.pccAvailability {
            case .available(let approaching) where !approaching:
                return nil
            default:
                return viewModel.pccAvailability.detailMessage(
                    fallbackToOnDevice: viewModel.config.fallbackToAppleOnDeviceCleanup
                )
            }
        case .appleIntelligence:
            return viewModel.appleAvailability.isAvailable ? nil : viewModel.appleAvailability.detailMessage
        case .off:
            return "Style presets, custom instructions, voice snippets, and Cohere Nano dictionary cleanup are skipped while Cleanup is Off."
        }
    }
}

// MARK: - History Page

struct HistoryPage: View {
    @Bindable var viewModel: AppViewModel
    @State private var selectedItem: DictationHistoryItem?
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
        PlainPageScaffold(title: "History") {
            PlainCard {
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

            if !viewModel.history.isEmpty {
                PlainCard {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 14))
                            .foregroundStyle(AppTheme.textFaint)

                        TextField(
                            "",
                            text: $searchText,
                            prompt: Text("Search recordings…").foregroundStyle(AppTheme.textFaint)
                        )
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.textBase)
                        .accessibilityLabel("Search recordings")

                        if !searchText.isEmpty {
                            Button {
                                searchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 14))
                                    .foregroundStyle(AppTheme.textFaint)
                                    .frame(width: 32, height: 32)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear search")
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                }
            }

            let recordings = filteredHistory

            if recordings.isEmpty {
                PlainCard {
                    Text(viewModel.history.isEmpty ? "No recordings yet." : "No matching recordings.")
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.textMuted)
                        .padding(16)
                }
            } else {
                PlainCard {
                    ForEach(recordings) { item in
                        if item.id != recordings.first?.id {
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
            viewModel.refreshLiveState()
        }
        .onChange(of: viewModel.config) { _, _ in
            viewModel.saveConfig()
        }
        .sheet(item: $selectedItem) { item in
            HistoryDetailSheet(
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
                    selectedItem = nil
                }
            )
            .preferredColorScheme(.dark)
            .tint(AppTheme.textBase)
        }
        .alert("Clear Recording History?", isPresented: $showClearConfirmation) {
            Button("Clear All", role: .destructive) {
                viewModel.clearHistory()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently deletes all saved dictation recordings on this device.")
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

private struct HistoryDetailSheet: View {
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

    @Environment(\.dismiss) private var dismiss
    @State private var copiedKind: CopiedKind?
    @State private var isAddingToDictionary = false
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

                Button {
                    isAddingToDictionary = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: copiedKind == .addedToDictionary ? "checkmark" : "text.book.closed")
                            .font(.system(size: 13, weight: .semibold))
                        Text(copiedKind == .addedToDictionary ? "Added to Dictionary" : "Add Term to Dictionary")
                            .multilineTextAlignment(.center)
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.textBase)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, minHeight: 42)
                    .background(AppTheme.layer01, in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous))
                }
                .buttonStyle(.plain)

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
                                .multilineTextAlignment(.center)
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AppTheme.textBase)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, minHeight: 42)
                        .background(AppTheme.layer01, in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        onDelete()
                    } label: {
                        Text("Delete")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(AppTheme.danger)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity, minHeight: 42)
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
            .sheet(isPresented: $isAddingToDictionary) {
                HistoryQuickAddDictionarySheet(
                    rawTranscript: item.rawTranscript,
                    customDictionaries: customDictionaries,
                    onSave: { destination, term, rule in
                        onAddToDictionary(destination, term, rule)
                        flashCopied(.addedToDictionary)
                    }
                )
                .preferredColorScheme(.dark)
                .tint(AppTheme.textBase)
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

private struct HistoryQuickAddDictionarySheet: View {
    let rawTranscript: String
    let customDictionaries: [CustomDictionary]
    let onSave: (DictionarySelection, String, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var destination: DictionarySelection = .general
    @State private var term = ""
    @State private var rule = ""

    private var canSave: Bool {
        !term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
                    Button("Cancel") { dismiss() }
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
        }
        .buttonStyle(.plain)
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

    Unless required by applicable law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and limitations under the License.
    """

    var body: some View {
        PlainPageScaffold(title: "Third-Party Licenses") {
            PlainSectionHeader(title: "Cohere Transcribe 2.0 Nano")

            PlainCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Optional on-device Core ML speech recognition weights (CohereLabs/cohere-transcribe-2.0-nano, Apache License 2.0).")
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
                    Text("Portions of the on-device Core ML speech runtime and Apple Speech integration are adapted from Hex (MIT License).")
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
