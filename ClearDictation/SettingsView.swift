import ClearDictationKit
import SwiftUI

// MARK: - Dictation Settings Page (Engine, Local Models, Language, Style)

struct DictationSettingsPage: View {
    @Bindable var viewModel: AppViewModel
    @State private var localModels = CohereNanoDownloadManager.shared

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

            PlainSectionFooter(text: viewModel.config.transcriptionEngine.subtitle)

            PlainSectionHeader(title: "Keyboard")

            PlainCard {
                Toggle("Auto-Start on Keyboard Open", isOn: $viewModel.config.autoStartOnOpen)
                    .foregroundStyle(AppTheme.textBase)
                    .tint(AppTheme.success)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
            }

            PlainSectionFooter(text: "Starts hands-free recording immediately as soon as you switch to the Clear Dictation keyboard.")

            PlainSectionHeader(title: "Style")

            PlainCard {
                ForEach(Array(DictationStyle.allCases.enumerated()), id: \.element.id) { index, style in
                    if index > 0 {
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
                }
            }

            PlainSectionFooter(text: "Switch styles anytime from the keyboard bar. Link style-specific dictionaries in Dictionary.")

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

                    if !viewModel.config.customInstructions.isEmpty {
                        HStack {
                            Spacer()
                            Button("Clear") {
                                viewModel.config.customInstructions = ""
                            }
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(AppTheme.textMuted)
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(16)
            }

            PlainSectionFooter(text: "Applied on top of the selected Style preset and your Dictionary.")
        }
        .onAppear {
            localModels.refreshStatus()
        }
        .onChange(of: viewModel.config) { _, _ in
            viewModel.saveConfig()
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
                        localModels.removeModel()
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
        case .ready(let bytesOnDisk):
            let size = ByteCountFormatter.string(fromByteCount: max(bytesOnDisk, CohereNanoModelStore.release.bytes), countStyle: .file)
            return "Ready in keyboard (\(size) · ANE ready)"
        case .failed:
            return "Download incomplete · tap Download to retry"
        }
    }

    private var appleSpeechRow: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Apple Speech On-Device")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.textBase)
                Text(localModels.appleSpeechStatusMessage ?? "System-managed iOS 26 model · 0 MB app download")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textMuted)
            }

            Spacer(minLength: 8)

            Button {
                Task {
                    let languageCode = DictationLanguage.resolved(from: viewModel.config.language).rawValue
                    await localModels.prepareAppleSpeech(languageCode: languageCode)
                }
            } label: {
                if localModels.appleSpeechPreparing {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Text("Prepare")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(AppTheme.textBase)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(AppTheme.layer02, in: Capsule())
                }
            }
            .buttonStyle(.plain)
            .disabled(localModels.appleSpeechPreparing)
        }
        .padding(16)
    }
}

// MARK: - API Keys & Cleanup Model Page

struct APIKeysAndCleanupPage: View {
    @Bindable var viewModel: AppViewModel
    @State private var appleAvailability: AppleOnDeviceAvailability = AppleOnDeviceCleaner.availability()
    @State private var pccAvailability: ApplePrivateCloudAvailability = ApplePrivateCloudCleaner.availability()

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
                            color: pccAvailability.isAvailable ? AppTheme.success : AppTheme.warning,
                            size: 8
                        )
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Apple Private Cloud (PCC)")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(AppTheme.textBase)
                            Text(pccAvailability.shortStatus)
                                .font(.footnote)
                                .foregroundStyle(pccAvailability.isAvailable ? AppTheme.textMuted : AppTheme.warning)
                        }
                        Spacer()
                        Text("Built-in")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(AppTheme.textMuted)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(AppTheme.layer02, in: Capsule())
                    }
                    .padding(16)
                } else if viewModel.config.provider == .appleIntelligence {
                    PlainDivider()

                    HStack(spacing: 10) {
                        PlainStatusDot(
                            color: appleAvailability.isAvailable ? AppTheme.success : AppTheme.warning,
                            size: 8
                        )
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Apple Intelligence (~3B)")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(AppTheme.textBase)
                            Text(appleAvailability.shortStatus)
                                .font(.footnote)
                                .foregroundStyle(appleAvailability.isAvailable ? AppTheme.textMuted : AppTheme.warning)
                        }
                        Spacer()
                        Text("Built-in")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(AppTheme.textMuted)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(AppTheme.layer02, in: Capsule())
                    }
                    .padding(16)
                } else {
                    PlainDivider()

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Model ID")
                            .font(.footnote)
                            .foregroundStyle(AppTheme.textMuted)

                        TextField("Model ID", text: $viewModel.config.model)
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(AppTheme.textBase)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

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
                                }
                            }
                        }
                    }
                    .padding(16)

                    if viewModel.config.provider == .openAI {
                        PlainDivider()
                        HStack {
                            Text("OpenAI Service Tier")
                                .foregroundStyle(AppTheme.textBase)
                            Spacer()
                            Picker("OpenAI Service Tier", selection: $viewModel.config.openAIServiceTier) {
                                ForEach(OpenAIServiceTier.allCases) { tier in
                                    Text(tier.rawValue.capitalized).tag(tier)
                                }
                            }
                            .labelsHidden()
                            .tint(AppTheme.textMuted)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                    }

                    if viewModel.config.provider == .openAI || viewModel.config.provider == .anthropic {
                        PlainDivider()
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Reasoning Effort")
                                .font(.footnote)
                                .foregroundStyle(AppTheme.textMuted)
                            Picker("Reasoning Effort", selection: $viewModel.config.reasoningEffort) {
                                ForEach(ReasoningEffort.allCases) { effort in
                                    Text(effort.rawValue.capitalized).tag(effort)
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

            PlainSectionFooter(text: cleanupSectionFooter)

            if viewModel.config.provider != .appleIntelligence {
                PlainSectionHeader(title: "Offline Fallback")

                PlainCard {
                    Toggle("Fallback to Apple On-Device", isOn: $viewModel.config.fallbackToAppleOnDeviceCleanup)
                        .foregroundStyle(AppTheme.textBase)
                        .tint(AppTheme.success)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                }

                PlainSectionFooter(
                    text: viewModel.config.fallbackToAppleOnDeviceCleanup
                        ? "When offline or at quota limit, runs Apple On-Device (~3B) cleanup before falling back to raw local transcription."
                        : "Default: inserts the raw transcription from your local speech model directly when offline or at quota limit."
                )
            }

            if viewModel.config.provider.requiresAPIKey {
                PlainSectionHeader(title: "API Key")

                PlainCard {
                    switch viewModel.config.provider {
                    case .openAI:
                        PlainAPIKeyRow(
                            title: "OpenAI",
                            badge: nil,
                            placeholder: "sk-…",
                            text: $viewModel.keys.openAI,
                            isSaved: viewModel.isKeySaved(viewModel.keys.openAI, comparedTo: viewModel.savedKeysSnapshot.openAI)
                        )
                    case .anthropic:
                        PlainAPIKeyRow(
                            title: "Anthropic",
                            badge: nil,
                            placeholder: "sk-ant-…",
                            text: $viewModel.keys.anthropic,
                            isSaved: viewModel.isKeySaved(viewModel.keys.anthropic, comparedTo: viewModel.savedKeysSnapshot.anthropic)
                        )
                    case .gemini:
                        PlainAPIKeyRow(
                            title: "Google Gemini",
                            badge: nil,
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
                            .background(AppTheme.layer02, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(viewModel.isTestingConnections || !viewModel.areKeysConfigured)

                        if let result = viewModel.cleanupCheckResult {
                            PlainConnectionBadge(name: viewModel.config.provider.displayName, result: result)
                        }
                    }
                    .padding(16)
                }

                PlainSectionFooter(
                    text: "Required for \(viewModel.config.provider.displayName). Raw speech stays on-device; only the transcript is sent for cleanup. Stored securely in Keychain."
                )
            }
        }
        .onAppear {
            appleAvailability = AppleOnDeviceCleaner.availability()
            pccAvailability = ApplePrivateCloudCleaner.availability()
        }
        .onChange(of: viewModel.keys) { _, _ in
            viewModel.scheduleSaveKeys()
        }
        .onChange(of: viewModel.config) { _, _ in
            viewModel.saveConfig()
        }
        .onDisappear {
            viewModel.flushPendingKeySave()
        }
    }

    private var cleanupSectionFooter: String {
        if viewModel.config.provider == .applePrivateCloud {
            return pccAvailability.detailMessage(
                fallbackToOnDevice: viewModel.config.fallbackToAppleOnDeviceCleanup
            )
        }
        if viewModel.config.provider == .appleIntelligence {
            return appleAvailability.detailMessage
        }
        return "Choose a preset for \(viewModel.config.provider.displayName) or enter any custom model ID. Uses the full cloud cleanup prompt."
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

            PlainSectionFooter(text: "Voice Isolation reduces background noise during capture. Audio files are deleted right after transcription.")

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
                    ForEach(Array(viewModel.history.enumerated()), id: \.element.id) { index, item in
                        if index > 0 {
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

                                HStack(spacing: 8) {
                                    Text(item.createdAt, style: .relative)
                                    Text("·")
                                    Text(item.model)
                                    Text("·")
                                    Text("\(item.transcriptionMs + item.cleanupMs) ms")
                                }
                                .font(.caption)
                                .foregroundStyle(AppTheme.textFaint)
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
        .onChange(of: viewModel.config) { _, _ in
            viewModel.saveConfig()
        }
        .sheet(item: $selectedItem) { item in
            HistoryDetailSheet(
                item: item,
                onCopyCleaned: { viewModel.copyToClipboard(item.cleanedText) },
                onCopyRaw: { viewModel.copyToClipboard(item.rawTranscript, toast: "Raw transcript copied") },
                onDelete: {
                    viewModel.deleteHistoryItem(item)
                    selectedItem = nil
                }
            )
            .preferredColorScheme(.dark)
        }
        .confirmationDialog("Clear Recording History?", isPresented: $showClearConfirmation, titleVisibility: .visible) {
            Button("Clear All", role: .destructive) {
                viewModel.clearHistory()
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}

// MARK: - Shared Plain Components

private struct PlainAPIKeyRow: View {
    let title: String
    let badge: String?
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

                if let badge {
                    Text(badge)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(AppTheme.layer02, in: Capsule())
                        .foregroundStyle(AppTheme.textBase)
                }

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
                .textContentType(.password)

                Button {
                    isRevealed.toggle()
                } label: {
                    Image(systemName: isRevealed ? "eye.slash" : "eye")
                        .font(.system(size: 14))
                        .foregroundStyle(AppTheme.textMuted)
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
    let item: DictationHistoryItem
    let onCopyCleaned: () -> Void
    let onCopyRaw: () -> Void
    let onDelete: () -> Void

    @Environment(\.dismiss) private var dismiss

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

                PlainSectionHeader(title: "Timing")
                PlainCard {
                    VStack(spacing: 8) {
                        metricRow("Model", item.model)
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
                } label: {
                    PlainPrimaryButtonLabel(title: "Copy Cleaned Text", icon: "doc.on.doc")
                }
                .buttonStyle(.plain)
                .padding(.top, 4)

                HStack(spacing: 12) {
                    Button {
                        onCopyRaw()
                    } label: {
                        Text("Copy raw")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(AppTheme.textBase)
                            .frame(maxWidth: .infinity)
                            .frame(height: 40)
                            .background(AppTheme.layer01, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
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
                            .background(AppTheme.dangerSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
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
