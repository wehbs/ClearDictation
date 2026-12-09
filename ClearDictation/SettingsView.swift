import ClearDictationKit
import SwiftUI

// MARK: - Dictation Settings Page (Engine, Local Models, Language, Style)

struct DictationSettingsPage: View {
    @Bindable var viewModel: AppViewModel
    @State private var localModels = CohereNanoDownloadManager.shared

    var body: some View {
        PlainPageScaffold(title: "Dictation") {
            PlainSectionHeader(title: "Speech Engine")

            PlainCard {
                HStack(spacing: 12) {
                    Text("Engine")
                        .foregroundStyle(AppTheme.textBase)
                    Spacer(minLength: 12)
                    Menu {
                        ForEach(TranscriptionEngine.allCases) { engine in
                            Button {
                                viewModel.selectTranscriptionEngine(engine)
                            } label: {
                                if viewModel.config.transcriptionEngine == engine {
                                    Label(engine.displayName, systemImage: "checkmark")
                                } else {
                                    Text(engine.displayName)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(shortEngineLabel(viewModel.config.transcriptionEngine))
                                .font(.body)
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(AppTheme.textMuted)
                    }
                    .accessibilityLabel("Engine: \(viewModel.config.transcriptionEngine.displayName)")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                PlainDivider()

                HStack {
                    Text("Language")
                        .foregroundStyle(AppTheme.textBase)
                    Spacer()
                    TextField("en", text: $viewModel.config.language)
                        .multilineTextAlignment(.trailing)
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(AppTheme.textMuted)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .frame(maxWidth: 100)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                if viewModel.config.transcriptionEngine == .cohereNano {
                    PlainDivider()
                    cohereNanoRow
                } else if viewModel.config.transcriptionEngine == .appleSpeech {
                    PlainDivider()
                    appleSpeechRow
                }
            }

            PlainSectionFooter(text: viewModel.config.transcriptionEngine.subtitle)

            if viewModel.config.transcriptionEngine.supportsStylePresets {
                PlainSectionHeader(title: "Style")

                PlainCard {
                    ForEach(Array(DictationStyle.allCases.enumerated()), id: \.element.id) { index, style in
                        if index > 0 {
                            PlainDivider()
                        }
                        let isSelected = viewModel.config.style == style
                        Button {
                            viewModel.selectStyle(style)
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(style.displayName)
                                        .font(.body)
                                        .foregroundStyle(AppTheme.textBase)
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
            } else {
                PlainSectionFooter(text: "Gemini 3.5 Transcribe uses Google's built-in Smart cleanup; Style presets and custom instructions apply to all other engines.")
            }
        }
        .onAppear {
            localModels.refreshStatus()
        }
        .onChange(of: viewModel.config) { _, _ in
            viewModel.saveConfig()
        }
    }

    private func shortEngineLabel(_ engine: TranscriptionEngine) -> String {
        switch engine {
        case .groqWhisper: return "Groq Whisper"
        case .openAITranscribe: return "OpenAI 1-Key"
        case .appleSpeech: return "Apple Speech"
        case .cohereNano: return "Cohere Nano"
        case .geminiTranscribe: return "Gemini 3.5 Smart"
        case .geminiNativeAudio: return "Gemini 4 Audio"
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
            return "\(localModels.downloadSizeFormatted) download · 14 languages · Neural Engine"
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
                    await localModels.prepareAppleSpeech(languageCode: viewModel.config.language)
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

    var body: some View {
        PlainPageScaffold(title: "API Keys & Cleanup") {
            PlainSectionHeader(title: "API Keys")

            PlainCard {
                PlainAPIKeyRow(
                    title: "OpenAI",
                    badge: openAIKeyBadge,
                    placeholder: "sk-…",
                    text: $viewModel.keys.openAI,
                    isSaved: viewModel.isKeySaved(viewModel.keys.openAI, comparedTo: viewModel.savedKeysSnapshot.openAI)
                )

                PlainDivider()

                PlainAPIKeyRow(
                    title: "Google Gemini",
                    badge: geminiKeyBadge,
                    placeholder: "AIza…",
                    text: $viewModel.keys.gemini,
                    isSaved: viewModel.isKeySaved(viewModel.keys.gemini, comparedTo: viewModel.savedKeysSnapshot.gemini)
                )

                PlainDivider()

                PlainAPIKeyRow(
                    title: "Groq (Whisper STT)",
                    badge: viewModel.config.transcriptionEngine == .groqWhisper ? "Required" : nil,
                    placeholder: "gsk_…",
                    text: $viewModel.keys.groq,
                    isSaved: viewModel.isKeySaved(viewModel.keys.groq, comparedTo: viewModel.savedKeysSnapshot.groq)
                )

                PlainDivider()

                PlainAPIKeyRow(
                    title: "Anthropic",
                    badge: anthropicKeyBadge,
                    placeholder: "sk-ant-…",
                    text: $viewModel.keys.anthropic,
                    isSaved: viewModel.isKeySaved(viewModel.keys.anthropic, comparedTo: viewModel.savedKeysSnapshot.anthropic)
                )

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
                                Text("Test API Connection")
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

                    if viewModel.groqCheckResult != nil || viewModel.cleanupCheckResult != nil {
                        HStack(spacing: 12) {
                            if let firstResult = viewModel.groqCheckResult {
                                let firstName = viewModel.config.transcriptionEngine == .openAITranscribe ? "OpenAI STT" : "Groq STT"
                                PlainConnectionBadge(name: firstName, result: firstResult)
                            }
                            if let secondResult = viewModel.cleanupCheckResult {
                                let secondName = viewModel.config.transcriptionEngine.isSingleHop
                                    ? "Google Gemini"
                                    : viewModel.config.provider.displayName
                                PlainConnectionBadge(name: secondName, result: secondResult)
                            }
                        }
                    }
                }
                .padding(16)
            }

            PlainSectionFooter(text: "Stored securely in your device Keychain and sent directly to your chosen provider.")

            if !viewModel.config.transcriptionEngine.isSingleHop {
                PlainSectionHeader(title: "Cleanup Model")

                PlainCard {
                    HStack {
                        Text("Provider")
                            .foregroundStyle(AppTheme.textBase)
                        Spacer()
                        Picker(
                            "Provider",
                            selection: Binding(
                                get: { viewModel.config.provider },
                                set: { viewModel.selectProvider($0) }
                            )
                        ) {
                            ForEach(CleanupProvider.allCases) { provider in
                                Text(provider.displayName).tag(provider)
                            }
                        }
                        .labelsHidden()
                        .tint(AppTheme.textMuted)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)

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

                PlainSectionFooter(text: "Choose a preset for \(viewModel.config.provider.displayName) or enter any custom model ID.")
            } else if viewModel.config.transcriptionEngine == .geminiNativeAudio {
                PlainSectionHeader(title: "Gemini Audio Model")

                PlainCard {
                    TextField("gemini-4-hydrogen", text: $viewModel.config.model)
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(AppTheme.textBase)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(16)
                }

                PlainSectionFooter(text: "Default: gemini-4-hydrogen. Processes raw audio + Style presets and Dictionary in one hop.")
            }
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

    private var geminiKeyBadge: String? {
        if viewModel.config.transcriptionEngine.isSingleHop {
            return "1-Key Active"
        }
        if viewModel.config.transcriptionEngine.isOnDeviceSTT {
            return viewModel.config.provider == .gemini ? "1-Key Active" : nil
        }
        return viewModel.config.provider == .gemini ? "Active" : nil
    }

    private var openAIKeyBadge: String? {
        switch viewModel.config.transcriptionEngine {
        case .openAITranscribe:
            return viewModel.config.provider == .openAI ? "1-Key Active" : "STT Required"
        case .appleSpeech, .cohereNano:
            return viewModel.config.provider == .openAI ? "1-Key Active" : nil
        case .groqWhisper:
            return viewModel.config.provider == .openAI ? "Active" : nil
        case .geminiTranscribe, .geminiNativeAudio:
            return nil
        }
    }

    private var anthropicKeyBadge: String? {
        if viewModel.config.transcriptionEngine.isOnDeviceSTT {
            return viewModel.config.provider == .anthropic ? "1-Key Active" : nil
        }
        return !viewModel.config.transcriptionEngine.isSingleHop && viewModel.config.provider == .anthropic
            ? "Active"
            : nil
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
