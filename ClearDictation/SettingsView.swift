import ClearDictationKit
import SwiftUI

struct SettingsView: View {
    @Bindable var viewModel: AppViewModel
    let onOpenSetupChecklist: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var localModels = CohereNanoDownloadManager.shared

    private var palette: TactilePalette {
        TactilePalette.resolve(viewModel.config.colorway, systemScheme: colorScheme)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        dismiss()
                        onOpenSetupChecklist()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: viewModel.isSetupComplete ? "checkmark.seal.fill" : "checklist")
                                .font(.title3)
                                .foregroundStyle(viewModel.isSetupComplete ? palette.accent : .orange)

                            VStack(alignment: .leading, spacing: 2) {
                                Text("Setup Checklist")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Text(viewModel.isSetupComplete ? "All 3 steps complete" : "\(viewModel.completedSetupSteps) of 3 ready")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            Spacer()

                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .buttonStyle(.plain)
                }

                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(HardwareColorway.allCases) { cw in
                                ColorwaySwatchChip(
                                    colorway: cw,
                                    isSelected: viewModel.config.colorway == cw,
                                    systemScheme: colorScheme,
                                    accent: palette.accent,
                                    onSelect: { viewModel.selectColorway(cw) }
                                )
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14))
                } header: {
                    Text("Hardware Colorway")
                } footer: {
                    Text("\(viewModel.config.colorway.displayName): \(viewModel.config.colorway.subtitle). Syncs automatically to your keyboard.")
                }

                Section {
                    Picker(
                        "Engine",
                        selection: Binding(
                            get: { viewModel.config.transcriptionEngine },
                            set: { viewModel.selectTranscriptionEngine($0) }
                        )
                    ) {
                        ForEach(TranscriptionEngine.allCases) { engine in
                            Text(engine.displayName).tag(engine)
                        }
                    }

                    HStack {
                        Text("Language")
                        Spacer()
                        TextField("en", text: $viewModel.config.language)
                            .multilineTextAlignment(.trailing)
                            .font(.system(.body, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .frame(maxWidth: 100)
                    }

                    if viewModel.config.transcriptionEngine == .cohereNano {
                        cohereNanoModelRow
                    } else if viewModel.config.transcriptionEngine == .appleSpeech {
                        appleSpeechAssetRow
                    }
                } header: {
                    Text("Dictation Engine")
                } footer: {
                    Text(viewModel.config.transcriptionEngine.subtitle)
                }

                Section {
                    APIKeyFieldRow(
                        title: "Google Gemini",
                        badge: geminiKeyBadge,
                        placeholder: "AIza…",
                        text: $viewModel.keys.gemini,
                        isSaved: viewModel.isKeySaved(viewModel.keys.gemini, comparedTo: viewModel.savedKeysSnapshot.gemini)
                    )

                    APIKeyFieldRow(
                        title: "OpenAI",
                        badge: openAIKeyBadge,
                        placeholder: "sk-…",
                        text: $viewModel.keys.openAI,
                        isSaved: viewModel.isKeySaved(viewModel.keys.openAI, comparedTo: viewModel.savedKeysSnapshot.openAI)
                    )

                    APIKeyFieldRow(
                        title: "Groq (Whisper STT)",
                        badge: viewModel.config.transcriptionEngine == .groqWhisper ? "Required" : nil,
                        placeholder: "gsk_…",
                        text: $viewModel.keys.groq,
                        isSaved: viewModel.isKeySaved(viewModel.keys.groq, comparedTo: viewModel.savedKeysSnapshot.groq)
                    )

                    APIKeyFieldRow(
                        title: "Anthropic",
                        badge: anthropicKeyBadge,
                        placeholder: "sk-ant-…",
                        text: $viewModel.keys.anthropic,
                        isSaved: viewModel.isKeySaved(viewModel.keys.anthropic, comparedTo: viewModel.savedKeysSnapshot.anthropic)
                    )

                    if let error = viewModel.keychainSaveError {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                            Text(error)
                        }
                        .font(.footnote)
                        .foregroundStyle(.red)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Button {
                            Task {
                                await viewModel.testConnections()
                            }
                        } label: {
                            HStack(spacing: 6) {
                                if viewModel.isTestingConnections {
                                    ProgressView()
                                        .controlSize(.small)
                                    Text("Testing Connection…")
                                } else {
                                    Image(systemName: "antenna.radiowaves.left.and.right")
                                    Text("Test API Connection")
                                }
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(viewModel.isTestingConnections || !viewModel.areKeysConfigured)

                        if viewModel.groqCheckResult != nil || viewModel.cleanupCheckResult != nil {
                            HStack(spacing: 12) {
                                if let firstResult = viewModel.groqCheckResult {
                                    let firstName = viewModel.config.transcriptionEngine == .openAITranscribe ? "OpenAI STT" : "Groq STT"
                                    ConnectionStatusBadge(name: firstName, result: firstResult)
                                }
                                if let secondResult = viewModel.cleanupCheckResult {
                                    let secondName = viewModel.config.transcriptionEngine.isSingleHop
                                        ? "Google Gemini"
                                        : viewModel.config.provider.displayName
                                    ConnectionStatusBadge(name: secondName, result: secondResult)
                                }
                            }
                            .padding(.top, 2)
                        }
                    }
                    .padding(.vertical, 2)
                } header: {
                    Text("API Keys")
                } footer: {
                    Text("Keys are stored securely in the shared Keychain and sent directly to your chosen provider. Clear Dictation has no backend server.")
                }

                if !viewModel.config.transcriptionEngine.isSingleHop {
                    Section {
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

                        VStack(alignment: .leading, spacing: 8) {
                            Text("Model ID")
                                .font(.footnote)
                                .foregroundStyle(.secondary)

                            TextField("Model ID", text: $viewModel.config.model)
                                .font(.system(.body, design: .monospaced))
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
                                                    isSelected ? Color.accentColor : Color(.tertiarySystemFill),
                                                    in: Capsule()
                                                )
                                                .foregroundStyle(isSelected ? .white : .primary)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                        .padding(.vertical, 4)

                        if viewModel.config.provider == .openAI {
                            Picker("OpenAI Service Tier", selection: $viewModel.config.openAIServiceTier) {
                                ForEach(OpenAIServiceTier.allCases) { tier in
                                    Text(tier.rawValue.capitalized).tag(tier)
                                }
                            }
                        }

                        if viewModel.config.provider == .openAI || viewModel.config.provider == .anthropic {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Reasoning Effort")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                Picker("Reasoning Effort", selection: $viewModel.config.reasoningEffort) {
                                    ForEach(ReasoningEffort.allCases) { effort in
                                        Text(effort.rawValue.capitalized).tag(effort)
                                    }
                                }
                                .pickerStyle(.segmented)
                            }
                            .padding(.vertical, 2)

                            Toggle("Prompt Caching", isOn: $viewModel.config.enablePromptCache)
                        }
                    } header: {
                        Text("Cleanup Model")
                    } footer: {
                        Text("Choose a preset for \(viewModel.config.provider.displayName) or enter any custom model ID.")
                    }
                } else if viewModel.config.transcriptionEngine == .geminiNativeAudio {
                    Section {
                        TextField("gemini-4-hydrogen", text: $viewModel.config.model)
                            .font(.system(.body, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } header: {
                        Text("Gemini Audio Model")
                    } footer: {
                        Text("Default: gemini-4-hydrogen. Processes raw audio + your Style presets and custom instructions in one hop.")
                    }
                }

                Section {
                    Toggle("Voice Isolation", isOn: $viewModel.config.voiceIsolation)
                    Toggle("Haptics", isOn: $viewModel.config.hapticsEnabled)
                    Toggle("Save Dictation History", isOn: $viewModel.config.saveHistory)
                } header: {
                    Text("Capture & Privacy")
                } footer: {
                    Text("Voice Isolation reduces background noise during in-keyboard capture. Disable Save Dictation History if you prefer not to keep local transcripts.")
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        viewModel.flushPendingKeySave()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .onChange(of: viewModel.keys) { _, _ in
                viewModel.scheduleSaveKeys()
            }
            .onChange(of: viewModel.config) { _, _ in
                viewModel.saveConfig()
            }
            .onAppear {
                localModels.refreshStatus()
            }
            .onDisappear {
                viewModel.flushPendingKeySave()
            }
        }
    }

    @ViewBuilder
    private var cohereNanoModelRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Cohere Transcribe 2.0 Nano")
                        .font(.subheadline.weight(.medium))
                    Text(cohereNanoStatusSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                switch localModels.state {
                case .notInstalled, .failed:
                    Button("Download") {
                        localModels.startDownload()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                case .downloading:
                    Button("Cancel", role: .destructive) {
                        localModels.cancelDownload()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                case .preparing, .warmingNeuralEngine:
                    ProgressView()
                        .controlSize(.small)

                case .ready:
                    Button("Remove", role: .destructive) {
                        localModels.removeModel()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            if case .downloading(let received, let total) = localModels.state {
                let fraction = total > 0 ? min(1.0, Double(received) / Double(total)) : 0
                ProgressView(value: fraction)
                    .tint(palette.accent)
            }

            if case .failed(let message) = localModels.state {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if !localModels.isKeyboardHardwareEligible {
                Text("Keyboard ANE runtime requires an 8 GB+ iPhone. This device will automatically fall back to Apple Speech inside the keyboard.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 4)
    }

    private var cohereNanoStatusSubtitle: String {
        switch localModels.state {
        case .notInstalled:
            return "\(localModels.downloadSizeFormatted) download · 14 languages · Apple Neural Engine"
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

    @ViewBuilder
    private var appleSpeechAssetRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Apple Speech On-Device")
                        .font(.subheadline.weight(.medium))
                    Text(localModels.appleSpeechStatusMessage ?? "System-managed iOS 26 model · 0 MB app download")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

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
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(localModels.appleSpeechPreparing)
            }
        }
        .padding(.vertical, 2)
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

private struct APIKeyFieldRow: View {
    let title: String
    let badge: String?
    let placeholder: String
    @Binding var text: String
    let isSaved: Bool

    @State private var isRevealed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.subheadline.weight(.medium))

                if let badge {
                    Text(badge)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }

                Spacer()

                if isSaved {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.circle.fill")
                        Text("Saved")
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.green)
                }
            }

            HStack(spacing: 8) {
                Group {
                    if isRevealed {
                        TextField(placeholder, text: $text)
                    } else {
                        SecureField(placeholder, text: $text)
                    }
                }
                .font(.system(.callout, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textContentType(.password)

                Button {
                    isRevealed.toggle()
                } label: {
                    Image(systemName: isRevealed ? "eye.slash" : "eye")
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isRevealed ? "Hide \(title) API key" : "Show \(title) API key")
            }
        }
        .padding(.vertical, 2)
    }
}

private struct ConnectionStatusBadge: View {
    let name: String
    let result: KeyCheckResult

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: result.isValid ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(result.isValid ? .green : .red)
            Text(result.isValid ? "\(name): OK" : "\(name): \(result.detail)")
                .foregroundStyle(result.isValid ? .green : .red)
                .lineLimit(1)
        }
        .font(.caption.weight(.medium))
    }
}

private struct ColorwaySwatchChip: View {
    let colorway: HardwareColorway
    let isSelected: Bool
    let systemScheme: ColorScheme
    let accent: Color
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            VStack(spacing: 6) {
                ZStack {
                    if colorway == .auto {
                        HStack(spacing: 0) {
                            TactilePalette.studioCream.chassisTop
                            TactilePalette.matteGraphite.chassisTop
                        }
                        .frame(width: 34, height: 34)
                        .clipShape(Circle())
                    } else {
                        Circle()
                            .fill(TactilePalette.swatchColor(for: colorway, systemScheme: systemScheme))
                            .frame(width: 34, height: 34)
                    }

                    Circle()
                        .fill(accentDotColor)
                        .frame(width: 11, height: 11)
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.65), lineWidth: 1))
                }
                .overlay(
                    Circle()
                        .strokeBorder(isSelected ? accent : Color.primary.opacity(0.18), lineWidth: isSelected ? 2.5 : 1)
                        .padding(-3)
                )

                Text(colorway.displayName)
                    .font(.caption2.weight(isSelected ? .bold : .medium))
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .lineLimit(1)
            }
            .frame(width: 82)
            .padding(.vertical, 6)
        }
        .buttonStyle(.plain)
    }

    private var accentDotColor: Color {
        switch colorway {
        case .auto:
            return systemScheme == .dark ? TactilePalette.matteGraphite.accent : TactilePalette.studioCream.accent
        case .studioCream:
            return TactilePalette.studioCream.accent
        case .matteGraphite:
            return TactilePalette.matteGraphite.accent
        case .fieldCobalt:
            return TactilePalette.fieldCobalt.accent
        }
    }
}
