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

            if !viewModel.isAppleCleanupSupported {
                PlainSectionFooter(
                    text: "Style presets and custom instructions apply when AI cleanup is available on an Apple Intelligence–compatible device."
                )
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

// MARK: - Cleanup Page

struct CleanupSettingsPage: View {
    @Bindable var viewModel: AppViewModel

    var body: some View {
        PlainPageScaffold(title: "Cleanup") {
            PlainSectionHeader(title: "Cleanup Mode")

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
            }

            if let warningFooter = cleanupWarningFooter {
                PlainSectionFooter(text: warningFooter)
            }

            if viewModel.config.provider == .applePrivateCloud
                && viewModel.isAppleCleanupSupported
                && viewModel.appleAvailability != .deviceNotEligible
                && viewModel.appleAvailability != .unsupportedPlatform
            {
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
        }
        .onAppear {
            viewModel.refreshLiveState()
        }
        .onChange(of: viewModel.config) { _, _ in
            viewModel.scheduleSaveConfig()
        }
        .onDisappear {
            viewModel.flushPendingConfigSave()
        }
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
        }
    }
}

// MARK: - History & Privacy Page

struct HistoryAndPrivacyPage: View {
    @Bindable var viewModel: AppViewModel
    @State private var selectedItem: DictationHistoryItem?
    @State private var showClearConfirmation = false

    var body: some View {
        PlainPageScaffold(title: "History & Privacy") {
            PlainSectionHeader(title: "Preferences & Privacy")

            PlainCard {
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
